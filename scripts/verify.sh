#!/usr/bin/env bash
# Prove that Aurora holds the same rows as SQL Server: row counts and checksums per table, and DMS's own validation.
#
#   make verify                          make up runs it after starting replication. Exit 1 on any difference.
#                                        Uses the current AWS credentials.
#   scripts/verify.sh --freeze           make cutover runs it during the write freeze: DMS may still be validating the
#                                        last rows written (it waits on replication latency), so this does not wait
#                                        for every table to be Validated; any failed or suspended record still fails
#                                        it, and the checksums, which compare every row, decide
#   scripts/verify.sh --sql sqlserver    print the checksum query for one side (make verify-test runs both in Docker)
#   scripts/verify.sh --sql postgres
#   scripts/verify.sh --compare <sqlserver file> <postgres file>
#                                        compare two sets of query results (make verify-test uses it too)
#   scripts/verify.sh --spec             print the column spec
#   scripts/verify.sh --validation <wait|freeze> <file>
#                                        judge saved DMS table states (make verify-test uses it)
#
# CHECKSUM_AGG and md5 cannot be compared across engines, so this script defines one canonical text per row and each
# database hashes the same bytes: every column in a fixed format, a "v" before each value and "n" for NULL (so NULL
# and '' differ), columns joined by a tab, rows joined by a newline in primary key order, then SHA-256 over the
# UTF-8 text. Only the hashes travel: SQL Server through Systems Manager, Aurora through the Data API. The lag
# probe's heartbeat table is left out: it is probe data, not application data.
#
# Each table is hashed whole and in blocks of 500 ids, so a difference names the id ranges to look at.
# Run it when nothing is writing (or during the write freeze): a change still on its way through DMS is a difference.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

BLOCK=500

# One line per table: target name, legacy name, then legacy:target:kind for every column, the primary key first.
# Kinds and their text: int 1999 | money 13323.1600 | dec 7.50 | ts 2026-01-05 14:26:51.000 | date 2026-01-16 |
# bool 1/0 | bytes 00000000000D1F4D | text as is. The same map as docs/sqlserver-to-postgresql.md; make verify-test
# fails if a column of either schema is missing here.
spec() {
  cat <<'SPEC'
suppliers Suppliers Id:id:int Code:code:text Name:name:text Email:email:text IsActive:is_active:bool CreatedAt:created_at:ts
purchase_orders PurchaseOrders Id:id:int OrderNumber:order_number:text SupplierId:supplier_id:int Status:status:text OrderDate:order_date:ts RequiredBy:required_by:date Notes:notes:text TotalAmount:total_amount:money CreatedBy:created_by:text DecidedBy:decided_by:text DecidedAt:decided_at:ts RowVer:row_version:bytes
purchase_order_lines PurchaseOrderLines Id:id:int PurchaseOrderId:purchase_order_id:int LineNumber:line_number:int Sku:sku:text Description:description:text Quantity:quantity:int UnitPrice:unit_price:money DiscountPercent:discount_percent:dec LineAmount:line_amount:money
audit_log AuditLog Id:id:int OccurredAt:occurred_at:ts Action:action:text PurchaseOrderId:purchase_order_id:int Actor:actor:text Detail:detail:text
SPEC
}

# ---------------------------------------------------------------- the canonical text, in each dialect

sqlserver_value() { # <kind> <column>: nvarchar text of one value (NULL stays NULL)
  case "$1" in
    int)   printf 'CONVERT(nvarchar(20), %s)' "$2" ;;
    money) printf 'CONVERT(nvarchar(40), %s, 2)' "$2" ;;              # style 2: no commas, 4 decimals
    dec)   printf 'CONVERT(nvarchar(40), %s)' "$2" ;;
    ts)    printf 'CONVERT(nvarchar(23), %s, 121)' "$2" ;;           # yyyy-mm-dd hh:mi:ss.mmm
    date)  printf 'CONVERT(nvarchar(10), %s, 23)' "$2" ;;
    bool)  printf 'CONVERT(nvarchar(1), %s)' "$2" ;;
    # Hex, upper case, no 0x. A rowversion must become varbinary first: converted directly it gives ''.
    bytes) printf 'CONVERT(nvarchar(max), CONVERT(varchar(max), CONVERT(varbinary(max), %s), 2))' "$2" ;;
    text)  printf 'CAST(%s AS nvarchar(max))' "$2" ;;
    *)     fail "unknown kind $1" ;;
  esac
}

postgres_value() { # <kind> <column>
  case "$1" in
    int|money|dec) printf '%s::text' "$2" ;;                         # numeric keeps its scale: 13323.1600, 7.50
    ts)    printf "to_char(%s, 'YYYY-MM-DD HH24:MI:SS.MS')" "$2" ;;  # ::text would drop a .000
    date)  printf "to_char(%s, 'YYYY-MM-DD')" "$2" ;;
    bool)  printf '(%s::int)::text' "$2" ;;
    bytes) printf "upper(encode(%s, 'hex'))" "$2" ;;
    text)  printf '%s::text' "$2" ;;
    *)     fail "unknown kind $1" ;;
  esac
}

join() { # join <separator> <part>...
  local sep=$1 out=$2
  shift 2
  for part in "$@"; do out+="$sep$part"; done
  printf '%s' "$out"
}

# sql <sqlserver|postgres>: one query returning table, block (or "all"), rows and sha256 for every table.
sql() {
  local side=$1 table legacy columns c lc tc kind parts pk inner hash union=""
  if [[ "$side" == "sqlserver" ]]; then printf 'SET NOCOUNT ON;\n'; fi
  while read -r table legacy columns; do
    parts=()
    pk=""
    for c in $columns; do
      IFS=: read -r lc tc kind <<<"$c"
      if [[ "$side" == "sqlserver" ]]; then
        [[ -n "$pk" ]] || pk="$lc"
        parts+=("COALESCE(N'v' + $(sqlserver_value "$kind" "$lc"), N'n')")
      else
        [[ -n "$pk" ]] || pk="$tc"
        parts+=("coalesce('v' || $(postgres_value "$kind" "$tc"), 'n')")
      fi
    done
    if [[ "$side" == "sqlserver" ]]; then
      inner="SELECT $pk AS id, $pk / $BLOCK AS block, CAST($(join ' + NCHAR(9) + ' "${parts[@]}") AS nvarchar(max)) AS r FROM dbo.$legacy"
      # The aggregate is converted to varchar under a UTF-8 collation, so SQL Server hashes UTF-8, as PostgreSQL does.
      hash="COALESCE(LOWER(CONVERT(varchar(64), HASHBYTES('SHA2_256', CONVERT(varchar(max), (STRING_AGG(r, NCHAR(10)) WITHIN GROUP (ORDER BY id)) COLLATE Latin1_General_100_BIN2_UTF8)), 2)), '-')"
      printf "%sSELECT '%s', CONVERT(varchar(20), block), CONVERT(varchar(20), COUNT(*)), %s FROM (%s) x GROUP BY block\n" "$union" "$table" "$hash" "$inner"
      printf "UNION ALL\nSELECT '%s', 'all', CONVERT(varchar(20), COUNT(*)), %s FROM (%s) x\n" "$table" "$hash" "$inner"
      union="UNION ALL"$'\n'
    else
      inner="select $pk as id, $pk / $BLOCK as block, $(join " || E'\\t' || " "${parts[@]}") as r from purchasedesk.$table"
      hash="coalesce(encode(sha256(convert_to(string_agg(r, E'\\n' order by id), 'UTF8')), 'hex'), '-')"
      printf "%sselect '%s', block::text, count(*)::text, %s from (%s) x group by block\n" "$union" "$table" "$hash" "$inner"
      printf "union all\nselect '%s', 'all', count(*)::text, %s from (%s) x\n" "$table" "$hash" "$inner"
      union="union all"$'\n'
    fi
  done < <(spec)
  printf ';\n'
}

# ---------------------------------------------------------------- comparing the two sides

# compare <sqlserver file> <postgres file>: both hold "table<TAB>block<TAB>rows<TAB>sha256" lines, in any order.
# Prints one RESULT line per table and a summary; returns 1 on any difference.
compare() {
  local tables
  tables="$(spec | awk '{ printf "%s ", $1 }')"
  awk -F'\t' -v tables="$tables" -v block="$BLOCK" '
    function rows(v) { split(v, p, SUBSEP); return p[1] }
    function hash(v) { split(v, p, SUBSEP); return substr(p[2], 1, 12) }
    NR == FNR { s[$1, $2] = $3 SUBSEP $4; seen[$1, $2] = 1; next }
    { a[$1, $2] = $3 SUBSEP $4; seen[$1, $2] = 1 }
    END {
      n = split(tables, list, " "); matched = 0
      for (i = 1; i <= n; i++) {
        t = list[i]
        sv = ((t, "all") in s) ? s[t, "all"] : "missing" SUBSEP "missing"
        av = ((t, "all") in a) ? a[t, "all"] : "missing" SUBSEP "missing"
        ok = (sv == av && rows(sv) != "missing")
        printf "RESULT verify table=%s rows=%s/%s sha256=%s/%s status=%s\n", t, rows(sv), rows(av), hash(sv), hash(av), (ok ? "PASS" : "FAIL")
        if (ok) { matched++; continue }
        for (k in seen) {
          split(k, key, SUBSEP)
          if (key[1] != t || key[2] == "all") continue
          if (s[k] == a[k]) continue
          b = key[2] + 0
          printf "    differs: ids %d-%d (rows %s/%s)\n", b * block, b * block + block - 1, \
            ((k in s) ? rows(s[k]) : 0), ((k in a) ? rows(a[k]) : 0)
        }
      }
      printf "RESULT verify tables=%d matched=%d status=%s\n", n, matched, (matched == n ? "PASS" : "FAIL")
      exit (matched == n ? 0 : 1)
    }' "$1" "$2"
}

# ---------------------------------------------------------------- against AWS

# validation <wait|freeze> <file>: judge DMS's table states, "name<TAB>state<TAB>failed<TAB>suspended" lines.
# 0 when every table in the spec is among them (under its SQL Server or its Aurora name), no table has a failed or
# suspended record, and every table is Validated (wait) or Validated or still pending (freeze).
validation() {
  awk -F'\t' -v mode="$1" -v want="$(spec | awk '{ printf "%s:%s ", $2, $1 }')" '
    BEGIN { ok["Validated"] = 1
            if (mode == "freeze") ok["Pending records"] = ok["Pending validation"] = ok["Pending revalidation"] = 1 }
    { if (!($2 in ok) || $3 != 0 || $4 != 0) bad = 1; seen[$1] = 1 }
    END {
      n = split(want, w, " ")
      for (i = 1; i <= n; i++) { split(w[i], names, ":"); if (!(names[1] in seen) && !(names[2] in seen)) bad = 1 }
      exit bad ? 1 : 0
    }' \
    "$2"
}

# dms_validation <wait|freeze>: the task's table states (the lag probe's heartbeat table too), judged as above.
# Leaves them in $tmp/validation.
dms_validation() {
  aws dms describe-table-statistics --region "$REGION" --replication-task-arn "$TASK_ARN" \
    --query 'TableStatistics[].[TableName, ValidationState, ValidationFailedRecords, ValidationSuspendedRecords]' \
    --output text | sort > "$tmp/validation"
  validation "$1" "$tmp/validation"
}

sqlserver_hashes() {
  sql sqlserver > "$tmp/query.sql"
  sqlserver_sql "$INSTANCE_ID" "$tmp/query.sql" "$tmp/sqlserver.raw" \
    || fail "The checksum query on SQL Server did not succeed."
  grep '|' "$tmp/sqlserver.raw" | tr '|' '\t' > "$tmp/sqlserver" || fail "The checksum query on SQL Server returned nothing."
}

postgres_hashes() { # runs the query on Aurora through the Data API, with the cluster's managed secret
  aws rds-data execute-statement --region "$REGION" --resource-arn "$CLUSTER_ARN" --secret-arn "$SECRET_ARN" \
    --database "$DATABASE" --sql "$(sql postgres)" --query 'records[*][*].stringValue' --output text > "$tmp/postgres"
  [[ -s "$tmp/postgres" ]] || fail "The checksum query on Aurora returned nothing."
}

case "${1:-}" in
  --sql)     sql "${2:?sqlserver or postgres}"; exit ;;
  --compare) compare "${2:?sqlserver file}" "${3:?postgres file}"; exit ;;
  --spec)    spec; exit ;;
  --validation)
    [[ "${2:-}" == wait || "${2:-}" == freeze ]] || fail "usage: scripts/verify.sh --validation <wait|freeze> <file>"
    validation "$2" "${3:?states file}"; exit ;;
  --freeze)  ;;
  "")        ;;
  *)         fail "usage: scripts/verify.sh [--freeze | --sql sqlserver|postgres | --compare <a> <b> | --spec | --validation <wait|freeze> <file>]" ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

tf_init
TASK_ARN="$(tf_output dms_task_arn)"
INSTANCE_ID="$(tf_output legacy_instance_id)"
CLUSTER_ARN="$(tf_output database_cluster_arn)"
SECRET_ARN="$(tf_output database_secret_arn)"
DATABASE="$(tf_output database_name)"
[[ -n "$TASK_ARN" && -n "$INSTANCE_ID" && -n "$CLUSTER_ARN" ]] || fail "Nothing to verify: run make up first."

if [[ "${1:-}" == --freeze ]]; then
  # One look: rows written just before the freeze may still be pending; the checksums below compare every row.
  if ! dms_validation freeze; then
    sed 's/^/    /' "$tmp/validation"
    fail "DMS validation is not clean (a failed or suspended record, a table in another state, or a table missing)."
  fi
  note "DMS validation: no failed or suspended records (pending rows are left to the checksums)"
# DMS validates rows a little after it applies them, so give it up to 2 minutes to catch up.
elif ! wait_for 120 "DMS validation on every table" dms_validation wait; then
  sed 's/^/    /' "$tmp/validation"
  fail "DMS validation is not clean (every table must be Validated, with no failed or suspended records)."
else
  note "DMS validation: every table Validated, no failed or suspended records"
fi

sqlserver_hashes
postgres_hashes
compare "$tmp/sqlserver" "$tmp/postgres"

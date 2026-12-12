#!/usr/bin/env bash
# Apply the PostgreSQL schema migrations (database/migrations/NNNN_name.sql) in order, each exactly once (ADR-0013).
#
#   scripts/db-migrate.sh aurora   the platform's Aurora cluster, through the RDS Data API (make db-migrate; make up
#                                  runs it). Uses the current AWS credentials and the RDS-managed master secret.
#   scripts/db-migrate.sh local    a PostgreSQL that psql reaches with the usual PGHOST, PGUSER, PGPASSWORD and
#                                  PGDATABASE variables (make db-test runs it in Docker; so does CI).
#
# Each file runs in one transaction together with its row in migrations.applied (file name and SHA-256), so a file
# is either applied completely or not at all. An applied file is skipped. One that changed after it was applied, or
# disappeared, stops the run: write a new migration instead of editing an old one.
#
# The Data API takes one statement per call, so files are split into statements here. The rules that make splitting
# safe: every statement ends with ';' at the end of a line, and no other line does; no dollar-quoted bodies ($$),
# which suits a schema with no PL/pgSQL (ADR-0005). Lines that are only a comment are dropped.
#
# Prints one line per file and a RESULT line; exits non-zero on any failure.
set -euo pipefail

TRANSPORT="${1:-}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATIONS_DIR="${MIGRATIONS_DIR:-$ROOT/database/migrations}"
SEP=$'\036' # ASCII record separator: between split statements, never inside SQL

note() { printf '    %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# split <file>: the file's statements, each without its final ';' and followed by $SEP.
split_statements() {
  awk -v sep="$SEP" '
    /^[ \t\r]*--/                  { next }  # comment-only line
    stmt == "" && /^[ \t\r]*$/     { next }  # blank line between statements
                                   { stmt = stmt $0 "\n" }
    /;[ \t\r]*$/                   { sub(/;[ \t\r]*\n$/, "", stmt); printf "%s%s", stmt, sep; stmt = "" }
    END { if (stmt ~ /[^ \t\r\n]/) { print "a statement at the end does not end with ;" > "/dev/stderr"; exit 1 } }
  ' "$1"
}

# ---------------------------------------------------------------- transports: run <sql>, query <sql>, apply

local_run() { psql -X -q -v ON_ERROR_STOP=1 -c "$1" >/dev/null; }
local_query() { psql -X -q -v ON_ERROR_STOP=1 -At -F $'\t' -c "$1"; }
local_apply() { # local_apply <name> <sha256> <statements>: one psql session, one transaction
  local s
  {
    echo 'begin;'
    while IFS= read -r -d "$SEP" s; do printf '%s;\n' "$s"; done <<<"$3"
    printf "insert into migrations.applied (name, sha256) values ('%s', '%s');\n" "$1" "$2"
    echo 'commit;'
  } | psql -X -q -v ON_ERROR_STOP=1 >/dev/null
}

data_api() { aws rds-data "$@" --region "$REGION" --resource-arn "$CLUSTER_ARN" --secret-arn "$SECRET_ARN"; }
aurora_run() { data_api execute-statement --database "$DATABASE" --sql "$1" "${@:2}" >/dev/null; }
aurora_query() {
  local out
  out="$(data_api execute-statement --database "$DATABASE" --sql "$1" \
    --query 'records[*][*].stringValue' --output text)" || return 1
  [[ "$out" == "None" ]] || printf '%s\n' "$out"
}
aurora_apply() { # aurora_apply <name> <sha256> <statements>: a Data API transaction around every statement
  local tx s
  tx="$(data_api begin-transaction --database "$DATABASE" --query transactionId --output text)"
  while IFS= read -r -d "$SEP" s; do
    aurora_run "$s" --transaction-id "$tx" || {
      data_api rollback-transaction --transaction-id "$tx" >/dev/null 2>&1 || true
      return 1
    }
  done <<<"$3"
  if ! aurora_run "insert into migrations.applied (name, sha256) values ('$1', '$2')" --transaction-id "$tx" \
    || ! data_api commit-transaction --transaction-id "$tx" >/dev/null; then
    data_api rollback-transaction --transaction-id "$tx" >/dev/null 2>&1 || true
    return 1
  fi
}

case "$TRANSPORT" in
  local)
    run=local_run query=local_query apply=local_apply
    export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning" # no NOTICE for "if not exists"
    echo "Migrations from ${MIGRATIONS_DIR#"$ROOT"/} to ${PGHOST:-localhost}/${PGDATABASE:-?} through psql"
    ;;
  aurora)
    # shellcheck source=lib.sh
    source "$ROOT/scripts/lib.sh"
    tf_init
    CLUSTER_ARN="$(tf_output database_cluster_arn)"
    SECRET_ARN="$(tf_output database_secret_arn)"
    DATABASE="$(tf_output database_name)"
    [[ -n "$CLUSTER_ARN" && -n "$SECRET_ARN" && -n "$DATABASE" ]] || die "No Aurora cluster in the Terraform outputs. Run: make up"
    run=aurora_run query=aurora_query apply=aurora_apply
    echo "Migrations from ${MIGRATIONS_DIR#"$ROOT"/} to Aurora ${CLUSTER_ARN##*:}/$DATABASE through the Data API"
    # A paused cluster wakes on the first call (about 15 s); a new one may take a little longer to accept calls.
    deadline=$(( $(date +%s) + 300 ))
    until out="$(aurora_query 'select 1' 2>&1)"; do
      (( $(date +%s) < deadline )) || die "Aurora did not answer through the Data API within 5 minutes: $out"
      note "waiting for Aurora: $(grep -m1 . <<<"$out" | cut -c1-150)" # AWS CLI errors start with a blank line
      sleep 10
    done
    ;;
  *)
    die "Usage: $0 aurora|local"
    ;;
esac

shopt -s nullglob
files=("$MIGRATIONS_DIR"/*.sql)
(( ${#files[@]} > 0 )) || die "No migrations in $MIGRATIONS_DIR"

$run "create schema if not exists migrations"
$run "create table if not exists migrations.applied (
  name       varchar(100) primary key,
  sha256     char(64)     not null,
  applied_at timestamp(3) not null default (now() at time zone 'utc'))"
recorded_all="$($query 'select name, sha256 from migrations.applied order by name')"

# Every recorded migration must still be here, unchanged.
while IFS=$'\t' read -r name _; do
  [[ -z "$name" || -f "$MIGRATIONS_DIR/$name" ]] || die "$name was applied but is no longer in ${MIGRATIONS_DIR#"$ROOT"/}."
done <<<"$recorded_all"

applied=0 skipped=0
for file in "${files[@]}"; do
  name="${file##*/}"
  [[ "$name" =~ ^[0-9]{4}_[a-z0-9_]+\.sql$ ]] || die "$name: migration files are named NNNN_lower_case_words.sql"
  ! grep -q '\$\$' "$file" || die "$name: dollar quoting (\$\$) is not supported; there is no PL/pgSQL here (ADR-0005)"
  sum="$(sha256 "$file")"
  recorded="$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' <<<"$recorded_all")"
  if [[ -n "$recorded" ]]; then
    [[ "$recorded" == "$sum" ]] \
      || die "$name changed after it was applied (sha256 $recorded, now $sum). Write a new migration instead."
    note "$name: already applied"
    skipped=$((skipped + 1))
    continue
  fi
  statements="$(split_statements "$file")" || die "$name: could not split into statements"
  count="$(tr -cd "$SEP" <<<"$statements" | wc -c | tr -d ' ')"
  $apply "$name" "$sum" "$statements" || die "$name: failed; nothing from it was applied (rolled back)"
  note "$name: applied ($count statements)"
  applied=$((applied + 1))
done

echo "RESULT migrations applied=$applied skipped=$skipped status=OK"

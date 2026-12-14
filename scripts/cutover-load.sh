#!/usr/bin/env bash
# The write cutover under load (Phase 8.5): make cutover while k6 runs through the front door, then the freeze as k6
# saw it, and a count showing no order lost or duplicated. With ABORT=1 (Phase 8.6), the same with an aborted
# cutover: make cutover ABORT=1 undoes it just before the switch, and the count is made on SQL Server.
#
#   make cutover-load              RATE=10 requests a second (the legacy baseline's rate); reads must be at 100
#   make cutover-load ABORT=1      the abort rehearsal, under the same load
#   scripts/cutover-load.sh --analyse <write log> <cutover output> <rows> <k6 summary>
#                                  the analysis alone, on saved files (make cutover-test runs it on fixtures)
#
# One k6 run (make load, steady profile) of 10 minutes, every order tagged "k6 cutover <time>" in its Notes and every
# write logged (time, kind, status, side, order). make cutover starts after 2 minutes; the minutes after it put
# writes on new under load. Then:
#
# - Failed requests: k6's failed checks, which must be 0. A read must never fail. A write may be refused only as the
#   cutover refuses it: the front door's 503 (from the freeze until 90 s after the switch, while the switch reaches
#   every edge server), or legacy's 500 (from the deny until the switch: a write that reached legacy through an edge
#   server without the freeze). Each refusal is checked against the cutover's own times; one outside its window fails.
# - The freeze as k6 saw it: its first to its last 503, and its first refused write to its first 201 from new.
# - The count: Aurora, the system of record after the switch, must hold exactly the orders k6 was answered 201 for,
#   each with the id and order number k6 was given, no order number twice, none k6 was not answered for, and each in
#   the state of its last accepted decision (Pending if the decision was refused).
#
# If the cutover stops before the switch without being asked to, the count is not made and the run fails.
#
# ABORT=1: the windows end at the undo instead of the switch (a 503 until 90 s after the freeze is lifted, legacy's
# 500 until its writes are restored), no write may be answered by new (it would land in Aurora, where SQL Server, the
# system of record again, never sees it), and the count is made on SQL Server. Afterwards everything must be as it
# was before the cutover (write weights 0, not frozen, legacy open, DMS running), and once a heartbeat has drained,
# make verify must find Aurora equal to SQL Server again. The k6 view of the freeze ends at the first write legacy
# accepts after its writes are restored.
#
# Prints one RESULT line (two with ABORT=1: the second for the state afterwards); exit 1 when anything falls short.
# Uses the current AWS credentials.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

EARLY=5     # seconds of clock difference allowed before the cutover's own time
SPREAD=90   # seconds after the switch (or the undo) that an edge server may still answer writes 503
PAGE=500    # rows per SQL Server query: Systems Manager returns at most 24,000 characters of output

# analyse <write log> <cutover output> <rows> <k6 summary>: prints RESULT cutover-load ...; returns 1 on a shortfall.
# The write log is k6's console file; the rows are "id|order number|status" lines from the system of record: Aurora
# after a switch, SQL Server after an abort (the cutover output says which).
analyse() {
  local writes=$1 cutover=$2 rows=$3 summary=$4 freeze deny switch abort thawed unfrozen freeze_s cutover_status
  local failed mode
  freeze="$(sed -n 's/^RESULT cutover-freeze epoch=\([0-9]*\).*/\1/p' "$cutover")"
  deny="$(sed -n 's/^RESULT cutover-legacy-writes .*from_epoch=\([0-9]*\).*/\1/p' "$cutover")"
  switch="$(sed -n 's/^RESULT cutover-switch .*epoch=\([0-9]*\).*/\1/p' "$cutover")"
  abort="$(sed -n 's/^RESULT cutover-abort .*epoch=\([0-9]*\).*/\1/p' "$cutover")"
  thawed="$(sed -n 's/^RESULT cutover-undo .*thawed_epoch=\([0-9]*\).*/\1/p' "$cutover")"
  unfrozen="$(sed -n 's/^RESULT cutover-undo .*unfrozen_epoch=\([0-9]*\).*/\1/p' "$cutover")"
  failed="$(jq '.metrics["checks{phase:measure}"].values.fails // 0' "$summary")"
  if [[ -n "$abort" ]]; then
    mode=abort
    if [[ -z "$freeze" || -z "$deny" || -z "$thawed" || -z "$unfrozen" ]]; then
      echo "RESULT cutover-load mode=abort cutover=not-undone failed_checks=$failed status=FAIL"
      return 1
    fi
    freeze_s=$(( unfrozen - freeze ))
    cutover_status=FAIL
    if grep -q '^RESULT cutover status=ABORTED stage=dms requested=yes' "$cutover" \
      && grep -q '^RESULT cutover-undo .* status=PASS' "$cutover"; then
      cutover_status=ABORTED
    fi
  else
    mode=switch
    if [[ -z "$freeze" || -z "$deny" || -z "$switch" ]]; then
      echo "RESULT cutover-load cutover=did-not-switch failed_checks=$failed status=FAIL"
      return 1
    fi
    freeze_s="$(sed -n 's/^RESULT cutover freeze_s=\([0-9a-z]*\).*/\1/p' "$cutover")"
    cutover_status="$(sed -n 's/^RESULT cutover freeze_s=.* status=\([A-Z]*\).*/\1/p' "$cutover")"
  fi
  sed -n 's/.*msg="WRITE \(.*\)".*/\1/p' "$writes" \
    | awk -v mode="$mode" -v freeze="$freeze" -v deny="$deny" -v switched="${switch:-0}" -v abort="${abort:-0}" \
        -v thawed="${thawed:-0}" -v unfrozen="${unfrozen:-0}" -v early="$EARLY" -v spread="$SPREAD" \
        -v freeze_s="${freeze_s:-none}" -v cutover_status="${cutover_status:-FAIL}" -v failed="$failed" -v rows="$rows" '
      function field(name,   i, kv) {
        for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == name) return kv[2] }
        return ""
      }
      BEGIN {
        while ((getline line < rows) > 0) {
          if (line == "") continue
          split(line, r, "|")
          in_record++
          record_number[r[1]] = r[2]; record_status[r[1]] = r[3]
          if (seen_number[r[2]]++) duplicated++
        }
        first503 = 0; last503 = 0; first_refused = 0; first_new = 0; first_back = 0
        # Each refusal has a window: from the freeze (or the deny) until the switch, or until the undo after an abort.
        end503 = (mode == "abort" ? unfrozen : switched) + spread
        end500 = (mode == "abort" ? thawed : switched) + early
      }
      {
        t = field("ms") / 1000; kind = field("kind"); status = field("status"); side = field("side")
        id = field("id"); number = field("number")
        writes++
        if (status == 503) {
          frozen++
          if (t < freeze - early || t > end503) out_of_window++
          if (!first503 || t < first503) first503 = t
          if (t > last503) last503 = t
          if (!first_refused || t < first_refused) first_refused = t
        } else if (status == 500 && side == "legacy") {
          refused++
          if (t < deny - early || t > end500) out_of_window++
          if (!first_refused || t < first_refused) first_refused = t
        }
        if (mode == "abort" && side == "new") on_new++
        if (mode == "abort" && side == "legacy" && status ~ /^2/ && t >= thawed && (!first_back || t < first_back))
          first_back = t
        if (kind == "create" && status == 201) {
          if (id in acknowledged) duplicated++
          acknowledged[id] = number; expected[id] = "Pending"; created++
          if (side == "new" && t >= switched && (!first_new || t < first_new)) first_new = t
        }
        if ((kind == "approve" || kind == "reject") && status == 200)
          expected[id] = (kind == "approve" ? "Approved" : "Rejected")
      }
      END {
        for (id in acknowledged) {
          if (!(id in record_number) || record_number[id] != acknowledged[id]) lost++
          else if (record_status[id] != expected[id]) wrong_status++
        }
        for (id in record_number) if (!(id in acknowledged)) unacknowledged++
        k6_frozen = (first503 ? sprintf("%.0f", last503 - first503) : "none")
        back = (mode == "abort" ? first_back : first_new)
        k6_unavailable = (first_refused && back ? sprintf("%.0f", back - first_refused) : "none")
        ok = (failed == 0 && out_of_window + 0 == 0 && lost + 0 == 0 && unacknowledged + 0 == 0 \
              && duplicated + 0 == 0 && wrong_status + 0 == 0 && created + 0 > 0)
        if (mode == "abort") {
          ok = ok && cutover_status == "ABORTED" && on_new + 0 == 0
          printf "RESULT cutover-load mode=abort freeze_s=%s abort_s=%d k6_frozen_s=%s k6_unavailable_s=%s", \
            freeze_s, unfrozen - abort, k6_frozen, k6_unavailable
          printf " failed_checks=%d writes=%d frozen_503=%d refused_legacy=%d on_new=%d out_of_window=%d", \
            failed, writes, frozen, refused, on_new, out_of_window
          printf " created=%d in_sqlserver=%d", created, in_record
        } else {
          ok = ok && cutover_status == "PASS"
          printf "RESULT cutover-load freeze_s=%s k6_frozen_s=%s k6_unavailable_s=%s failed_checks=%d writes=%d", \
            freeze_s, k6_frozen, k6_unavailable, failed, writes
          printf " frozen_503=%d refused_legacy=%d out_of_window=%d created=%d in_aurora=%d", \
            frozen, refused, out_of_window, created, in_record
        }
        printf " lost=%d unacknowledged=%d duplicated=%d wrong_status=%d cutover=%s status=%s\n", \
          lost, unacknowledged, duplicated, wrong_status, cutover_status, (ok ? "PASS" : "FAIL")
        exit !ok
      }'
}

case "${1:-}" in
  --analyse) analyse "${2:?write log}" "${3:?cutover output}" "${4:?aurora rows}" "${5:?k6 summary}"; exit ;;
  "") ;;
  *) fail "usage: scripts/cutover-load.sh [--analyse <write log> <cutover output> <aurora rows> <k6 summary>]" ;;
esac

rate="${RATE:-10}"
[[ "$rate" =~ ^[1-9][0-9]?$ ]] || fail "RATE is 1 to 99 requests a second."
abort="${ABORT:-}"
[[ -z "$abort" || "$abort" == 1 ]] || fail "ABORT is 1 (the abort rehearsal) or unset."
log_to cutover-load
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
WARMUP=120
DURATION=10m

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
docker info >/dev/null 2>&1 || fail "Docker is not running (k6 runs in a container)."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
CLUSTER_ARN="$(tf_output database_cluster_arn)"
SECRET_ARN="$(tf_output database_secret_arn)"
DATABASE="$(tf_output database_name)"
INSTANCE_ID="$(tf_output legacy_instance_id)"
TASK_ARN="$(tf_output dms_task_arn)"
[[ -n "$url" && -n "$kvs" && -n "$CLUSTER_ARN" && -n "$INSTANCE_ID" && -n "$TASK_ARN" ]] \
  || fail "No front door, database, legacy server or DMS task in the Terraform outputs: run make up first."

# The same checks make cutover makes first, so a run that would refuse does not cost 10 minutes of load.
step "Ready for the cutover"
for name in $READ_ROUTE_NAMES; do
  weight="$(kvs_value "$kvs" "weight:$(route_key "$name")")"
  [[ "$weight" == "100" ]] || fail "$name is at ${weight:-missing}, not 100: run make shift ROUTE=reads PCT=100 first."
done
for key in $WRITE_ROUTE_KEYS; do
  weight="$(kvs_value "$kvs" "weight:$key")"
  [[ "$weight" == "0" || -z "$weight" ]] || fail "weight:$key is $weight: the write cutover has already run."
done
[[ "$(kvs_value "$kvs" writes-frozen)" != "true" ]] || fail "writes-frozen is true: run make rollback first."
note "every read route at 100, the write routes at legacy, not frozen"

stamp="$(date +%Y%m%d-%H%M%S)"
notes="k6 cutover $stamp"
summary="cutover-load-$stamp.json"
writes="cutover-load-$stamp-writes.log"
cutover_out="$ROOT/logs/cutover-load-$stamp-cutover.log"

step "k6: $rate requests a second for $DURATION, orders tagged '$notes'; make cutover${abort:+ ABORT=1} at 2m"
PROFILE=steady RATE="$rate" DURATION="$DURATION" SUMMARY_NAME="$summary" WRITE_LOG_NAME="$writes" NOTES="$notes" \
  CUTOVER=1 "$ROOT/scripts/load-test.sh" >/dev/null 2>&1 &
k6_pid=$!
sleep "$WARMUP"

step "make cutover${abort:+ ABORT=1}"
cutover_status=0
ABORT="$abort" "$ROOT/scripts/cutover.sh" > "$cutover_out" 2>&1 || cutover_status=$?
grep -E '^(RESULT|ERROR)' "$cutover_out" | sed 's/^/    /' || true
note "its full output: logs/${cutover_out##*/}"
(( cutover_status == 0 )) || note "ERROR: the cutover did not complete; k6 runs to its end"

step "Waiting for k6 to finish"
wait "$k6_pid" || note "k6 exit code $? (99 means a threshold failed: legacy's refusals count against it there)"
[[ -s "$ROOT/logs/$summary" && -s "$ROOT/logs/$writes" ]] \
  || fail "k6 wrote no summary or write log; see logs/load-steady-*.log."

rows="$ROOT/logs/cutover-load-$stamp-aurora.txt"
[[ -z "$abort" ]] || rows="$ROOT/logs/cutover-load-$stamp-sqlserver.txt"
: > "$rows"
after=PASS after_line=""
if [[ -n "$abort" ]] && grep -q '^RESULT cutover-abort ' "$cutover_out"; then
  step "The count: the run's orders on SQL Server, the system of record again ($PAGE rows a query)"
  offset=0
  while true; do
    cat > "$tmp/count.sql" <<SQL
SET NOCOUNT ON;
SELECT CONCAT(Id, '|', OrderNumber, '|', Status) FROM dbo.PurchaseOrders WHERE Notes = N'$notes'
ORDER BY Id OFFSET $offset ROWS FETCH NEXT $PAGE ROWS ONLY;
SQL
    sqlserver_sql "$INSTANCE_ID" "$tmp/count.sql" "$tmp/page" || fail "Could not read the run's orders from SQL Server."
    grep -E '^[0-9]+\|' "$tmp/page" >> "$rows" || true
    (( $(grep -cE '^[0-9]+\|' "$tmp/page" || true) == PAGE )) || break
    offset=$(( offset + PAGE ))
  done
  note "$(grep -c . "$rows" || true) orders tagged '$notes' on SQL Server"

  step "After the abort: as before the cutover, and Aurora equal to SQL Server again"
  writes_now="" frozen_now="" legacy_now="" dms_now=""
  for key in $WRITE_ROUTE_KEYS; do writes_now+="$(kvs_value "$kvs" "weight:$key"),"; done
  writes_now="${writes_now%,}"
  frozen_now="$(kvs_value "$kvs" writes-frozen)"
  legacy_now="$(legacy_writes "$INSTANCE_ID" state)" || legacy_now="unknown"
  dms_now="$(aws dms describe-replication-tasks --region "$REGION" \
    --filters Name=replication-task-arn,Values="$TASK_ARN" --query 'ReplicationTasks[0].Status' --output text)" \
    || dms_now="unknown"
  [[ "$writes_now" =~ ^(0|),(0|),(0|)$ && "$frozen_now" == "false" && "$legacy_now" == "open" \
    && "$dms_now" == "running" ]] || after=FAIL
  verify=skipped
  if [[ "$dms_now" == "running" ]]; then
    # A heartbeat through DMS first, so every write legacy took since the abort has reached Aurora.
    verify=FAIL
    if SAMPLES=1 "$ROOT/scripts/lag.sh" 2>&1 | sed 's/^/    /' && "$ROOT/scripts/verify.sh" 2>&1 | sed 's/^/    /'; then
      verify=PASS
    fi
  fi
  [[ "$verify" == "PASS" ]] || after=FAIL
  after_line="RESULT cutover-load-after writes=$writes_now frozen=${frozen_now:-missing} legacy=$legacy_now"
  after_line+=" dms=$dms_now aurora_verify=$verify status=$after"
elif [[ -z "$abort" ]] && grep -q '^RESULT cutover-switch ' "$cutover_out"; then
  step "The count: the run's orders in Aurora"
  aws rds-data execute-statement --region "$REGION" --resource-arn "$CLUSTER_ARN" --secret-arn "$SECRET_ARN" \
    --database "$DATABASE" \
    --sql "select id::text || '|' || order_number || '|' || status from purchasedesk.purchase_orders
           where notes = :notes order by id" \
    --parameters "$(jq -nc --arg notes "$notes" '[{name: "notes", value: {stringValue: $notes}}]')" \
    --query 'records[*][0].stringValue' --output text | tr '\t' '\n' > "$rows" \
    || fail "Could not read the run's orders from Aurora."
  note "$(grep -c . "$rows" || true) orders tagged '$notes' in Aurora"
fi

step "Result"
status=0
analyse "$ROOT/logs/$writes" "$cutover_out" "$rows" "$ROOT/logs/$summary" | sed 's/^/    /' || status=1
[[ -z "$after_line" ]] || note "$after_line"
[[ "$after" == "PASS" ]] || status=1
note "files: logs/$summary, logs/$writes, logs/${cutover_out##*/}, logs/${rows##*/}"
(( status == 0 )) || fail "The cutover under load fell short (details above)."
echo "================ make cutover-load: done in $(elapsed) ================"

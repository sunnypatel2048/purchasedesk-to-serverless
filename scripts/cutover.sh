#!/usr/bin/env bash
# The write cutover (Phase 8): move the three write routes from legacy to new, once, with a short write freeze.
#
#   make cutover            every read route must already be at 100 on new (make shift ROUTE=reads PCT=100)
#   make cutover ABORT=1    a rehearsal: steps 1 to 9 for real, then the undo instead of the switch
#
#  1. Refuse unless every read route is at 100, the write routes at 0, writes-frozen false, DMS running, the
#     legacy app's writes open, and the write function answers through the front door (forced to new, an order with
#     no lines, which both sides refuse with 400). Nothing has changed if it refuses.
#  2. writes-frozen = true: the front door answers writes 503 (Retry-After 30). The freeze clock starts.
#  3. The legacy app's writes are denied on SQL Server (scripts/sql/legacy-writes.sql), for the edge servers that
#     have not seen the flag yet: such a write fails rather than lands. The database stays read-write, so DMS and
#     the lag probe keep working.
#  4. The order with no lines is sent until the nearest edge answers it 503 itself.
#  5. The write weights go to 100 while still frozen: the freeze is checked before the weights, so this routes
#     nothing yet. It gives the weights time to reach every edge server before the freeze is lifted, because the
#     KeyValueStore does not promise that two keys arrive together.
#  6. Drain: one heartbeat is inserted on SQL Server and awaited in Aurora. DMS applies changes in commit order,
#     so every write legacy made before the deny has arrived too.
#  7. make verify --freeze: no failed or suspended DMS validation record (rows written just before the freeze may
#     still be pending, and waiting for them took up to a minute), then row counts and SHA-256 checksums equal on
#     all four tables, which compare every row.
#  8. The DMS task is stopped: Aurora is about to take writes SQL Server will never see.
#  9. Every identity sequence moves past the highest copied id (scripts/sql/reset-sequences.sql).
# 10. The switch: at least 90 seconds after step 5 (every edge server has a change within about 75, Phase 0.5),
#     writes-frozen = false. From here there is no rollback to legacy; fix forward.
# 11. A test order is created through the front door (with an Idempotency-Key, so a retry cannot duplicate it)
#     until it answers 201 from new, then read back. The freeze ends at that 201.
#
# Any failure in steps 3 to 9 is undone before exiting 1: write weights back to 0, legacy's writes restored, DMS
# resumed, and, once the weights have had 90 seconds to spread, writes-frozen = false; then DMS must be running
# again. If the run is interrupted instead, make rollback undoes the same. A failure after the switch is reported and
# nothing is undone.
#
# ABORT=1 stops after step 9, the last moment before the switch, and runs the same undo: DMS stopped and the
# sequences reset make it the fullest one. It exits 0 when the undo is complete (RESULT cutover status=ABORTED
# stage=dms requested=yes), 1 otherwise. Earlier stopping points undo a part of the same; make cutover-test covers
# each of them.
#
# Prints one RESULT line per step and RESULT cutover freeze_s=<seconds> target_s=180 ... status=PASS|FAIL. The
# freeze, deny and switch lines also carry epoch= (Unix seconds), which make cutover-load lines up with k6's writes.
# The abort and the undo also print epoch= times (RESULT cutover-abort, RESULT cutover-undo), for make cutover-load.
# The credentials stay in private files (scripts/lib.sh) and are never printed. Uses the current AWS credentials.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

FREEZE_TARGET=180  # seconds, from the freeze to the first write answered by new (Phase 8)
SPREAD=90          # seconds the weights get to reach every edge server before the freeze is lifted
CLIENT_ID="cutover-check"
# Refused by both sides with 400 (golden file write-08), and while legacy is denied with 500: never written.
NO_LINES='{"SupplierId":1,"CreatedBy":"make.cutover","Notes":"Write cutover probe","Lines":[]}'
ABORT="${ABORT:-}"
[[ -z "$ABORT" || "$ABORT" == 1 ]] || fail "ABORT is 1 (a rehearsal: undo instead of the switch) or unset."

check_bucket_pins
log_to cutover
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
api="$(tf_output api_endpoint)"
write_function="$(tf_output write_function_name)"
TASK_ARN="$(tf_output dms_task_arn)"
INSTANCE_ID="$(tf_output legacy_instance_id)"
CLUSTER_ARN="$(tf_output database_cluster_arn)"
SECRET_ARN="$(tf_output database_secret_arn)"
DATABASE="$(tf_output database_name)"
[[ -n "$url" && -n "$kvs" && -n "$TASK_ARN" && -n "$INSTANCE_ID" && -n "$CLUSTER_ARN" ]] \
  || fail "No front door, DMS task or database in the Terraform outputs: run make up first."
[[ -n "$api" && -n "$write_function" ]] || fail "No new API or write function in the Terraform outputs (app_enabled)."

aurora() { # aurora <sql>: one row per line, columns separated by tabs
  aws rds-data execute-statement --region "$REGION" --resource-arn "$CLUSTER_ARN" --secret-arn "$SECRET_ARN" \
    --database "$DATABASE" --sql "$1" --query 'records[*][*].stringValue' --output text
}
dms_status() {
  aws dms describe-replication-tasks --region "$REGION" --filters Name=replication-task-arn,Values="$TASK_ARN" \
    --query 'ReplicationTasks[0].Status' --output text
}
write_puts() { # write_puts <weight>: the three write weights, as a JSON list for kvs_put
  local key
  for key in $WRITE_ROUTE_KEYS; do
    jq -nc --arg key "weight:$key" --arg value "$1" '{Key: $key, Value: $value}'
  done | jq -sc .
}
frozen_put() { jq -nc --arg value "$1" '[{Key: "writes-frozen", Value: $value}]'; }
since() { echo $(( $(date +%s) - $1 )); }

# ---------------------------------------------------------------- 1. preconditions

step "1. Preconditions"
for name in $READ_ROUTE_NAMES; do
  weight="$(kvs_value "$kvs" "weight:$(route_key "$name")")"
  note "$name: ${weight:-missing}"
  [[ "$weight" == "100" ]] || fail "$name is at ${weight:-missing}, not 100: every read route moves to new first \
(make shift ROUTE=reads PCT=100). Nothing changed."
done
for key in $WRITE_ROUTE_KEYS; do
  weight="$(kvs_value "$kvs" "weight:$key")"
  note "$key: ${weight:-missing}"
  [[ "$weight" == "0" || -z "$weight" ]] || fail "weight:$key is $weight: the write cutover has already run. Nothing changed."
done
frozen="$(kvs_value "$kvs" writes-frozen)"
note "writes-frozen: ${frozen:-missing}"
[[ "$frozen" != "true" ]] || fail "writes-frozen is already true: an earlier cutover stopped part-way; run make rollback first."
status="$(dms_status)"
note "DMS task: $status"
[[ "$status" == "running" ]] || fail "The DMS task is $status, not running. Nothing changed."
legacy="$(legacy_writes "$INSTANCE_ID" state)" || fail "Could not read the legacy app's write permissions."
note "legacy writes: $legacy"
[[ "$legacy" == "open" ]] || fail "The legacy app's writes are $legacy, not open: run make rollback first."

# ---------------------------------------------------------------- 2 to 11, inside the credential wrappers

# Where the run got to, for the undo: nothing, frozen, legacy (denied), weights (written), dms (stopped), switched.
stage=nothing
weights_at=0
aborted=0

# Inside the credential wrappers nothing exits: each failure returns, so the wrappers still delete their files.
cutover() {
  local started got deadline heartbeat seconds reset id body order_number key denying

  step "1. The write function answers through the front door (forced to new, retried for up to 2 minutes)"
  deadline=$(( $(date +%s) + 120 ))
  while true; do
    got="$(curl -s -o /dev/null --max-time 35 -w '%{http_code} %header{x-served-by}' -X POST \
      -H 'Content-Type: application/json' -H @"$TOKEN_HEADER" -H @"$OVERRIDE_HEADER" -H 'X-Force-Origin: new' \
      -d "$NO_LINES" "$url/api/purchase-orders")" || got="no answer"
    [[ "$got" == "400 new" ]] && break
    if (( $(date +%s) >= deadline )); then
      note "ERROR: an order with no lines, forced to new, answered '$got' for 2 minutes, not 400 from new"
      note "(a 401 or 403 means the token lacks purchasedesk/write: run make secrets). Nothing changed."
      return 1
    fi
    sleep 5
  done
  echo "RESULT cutover-preconditions reads=100 writes=0 dms=running legacy=open new_write=400 status=PASS"

  step "2. writes-frozen = true"
  kvs_put "$kvs" "$(frozen_put true)" || { note "ERROR: writes-frozen could not be written"; return 1; }
  started=$(date +%s)
  stage=frozen
  echo "RESULT cutover-freeze epoch=$started status=PASS"

  step "3. The legacy app's writes denied on SQL Server"
  denying=$(date +%s)
  got="$(legacy_writes "$INSTANCE_ID" freeze)" || { note "ERROR: the deny did not succeed"; return 1; }
  stage=legacy
  [[ "$got" == "frozen" ]] || { note "ERROR: after the deny the legacy app's writes are $got"; return 1; }
  echo "RESULT cutover-legacy-writes state=frozen at_s=$(since "$started") from_epoch=$denying epoch=$(date +%s)" \
    "status=PASS"

  step "4. The nearest edge server answers writes 503 (checked every 5 s)"
  deadline=$(( started + 180 ))
  while true; do
    got="$(curl -s -o "$tmp/frozen" --max-time 35 -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
      -H @"$API_KEY_HEADER" -H "X-Client-Id: $CLIENT_ID" -d "$NO_LINES" "$url/api/purchase-orders")" || got="no answer"
    [[ "$got" == "503" ]] && grep -q 'Writes are paused' "$tmp/frozen" && break
    if (( $(date +%s) >= deadline )); then
      note "ERROR: after 3 minutes the front door still answered '$got' instead of the freeze's 503"
      return 1
    fi
    sleep 5
  done
  echo "RESULT cutover-edge-frozen edge_s=$(since "$started") status=PASS"

  step "5. Write weights to 100 (still frozen: they route nothing until the freeze is lifted)"
  kvs_put "$kvs" "$(write_puts 100)" || { note "ERROR: the write weights could not be written"; return 1; }
  weights_at=$(date +%s)
  stage=weights
  echo "RESULT cutover-write-weights to=100 at_s=$(since "$started") status=PASS"

  step "6. Drain: one heartbeat from SQL Server, awaited in Aurora"
  cat > "$tmp/heartbeat.sql" <<'SQL'
SET NOCOUNT ON;
INSERT dbo.ReplicationHeartbeat DEFAULT VALUES;
SELECT CONCAT('heartbeat|', SCOPE_IDENTITY());
SQL
  sqlserver_sql "$INSTANCE_ID" "$tmp/heartbeat.sql" "$tmp/heartbeat" \
    || { note "ERROR: the heartbeat could not be inserted on SQL Server"; return 1; }
  heartbeat="$(sed -n 's/^heartbeat|//p' "$tmp/heartbeat")"
  [[ "$heartbeat" =~ ^[0-9]+$ ]] || { note "ERROR: SQL Server did not return the heartbeat's id"; return 1; }
  deadline=$(( $(date +%s) + 180 ))
  until [[ "$(aurora "select count(*)::text from purchasedesk.replication_heartbeat where id = $heartbeat")" == "1" ]]; do
    if (( $(date +%s) >= deadline )); then
      note "ERROR: heartbeat $heartbeat did not reach Aurora within 3 minutes"
      return 1
    fi
    sleep 2
  done
  echo "RESULT cutover-drain heartbeat=$heartbeat at_s=$(since "$started") status=PASS"

  step "7. make verify --freeze: no failed DMS records, then counts and checksums"
  "$ROOT/scripts/verify.sh" --freeze 2>&1 | sed 's/^/    /' || { note "ERROR: Aurora does not match SQL Server"; return 1; }
  echo "RESULT cutover-verify at_s=$(since "$started") status=PASS"

  step "8. Stop the DMS task"
  aws dms stop-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" >/dev/null \
    || { note "ERROR: the task could not be stopped"; return 1; }
  stage=dms
  deadline=$(( $(date +%s) + 300 ))
  until [[ "$(dms_status)" == "stopped" ]]; do
    if (( $(date +%s) >= deadline )); then note "ERROR: the task did not stop within 5 minutes"; return 1; fi
    sleep 5
  done
  echo "RESULT cutover-dms status=PASS stopped_at_s=$(since "$started")"

  step "9. Every identity sequence past the highest copied id"
  reset="$(aurora "$(cat "$ROOT/scripts/sql/reset-sequences.sql")")" \
    || { note "ERROR: the sequences could not be reset"; return 1; }
  [[ -n "$reset" ]] || { note "ERROR: the reset returned nothing"; return 1; }
  while IFS='|' read -r table highest value; do
    note "$table: highest id ${highest}, sequence at $value"
    [[ "$value" == "$highest" || ( "$highest" == "none" && "$value" == "1" ) ]] \
      || { note "ERROR: $table's sequence is not at its highest id"; return 1; }
  done <<<"$reset"
  echo "RESULT cutover-sequences tables=$(wc -l <<<"$reset" | tr -d ' ') at_s=$(since "$started") status=PASS"

  if [[ "$ABORT" == 1 ]]; then
    step "10. Abort, as asked (ABORT=1): the undo instead of the switch"
    echo "RESULT cutover-abort at_s=$(since "$started") epoch=$(date +%s) status=PASS"
    aborted=1
    return 1
  fi

  step "10. The switch: writes-frozen = false"
  seconds=$(( SPREAD - $(since "$weights_at") ))
  if (( seconds > 0 )); then
    note "waiting ${seconds}s more, so the write weights have had ${SPREAD}s to reach every edge server"
    sleep "$seconds"
  fi
  kvs_put "$kvs" "$(frozen_put false)" || { note "ERROR: writes-frozen could not be cleared"; return 1; }
  stage=switched
  echo "RESULT cutover-switch at_s=$(since "$started") epoch=$(date +%s) status=PASS"
  note "the writes are on new: there is no rollback to legacy from here; fix forward"

  step "11. A test order through the front door, until new answers it (checked every 5 s)"
  key="cutover-$(date -u +%Y%m%dT%H%M%SZ)"
  body='{"SupplierId":1,"CreatedBy":"make.cutover","Notes":"Write cutover check","Lines":[{"Sku":"CUTOVER-CHECK","Description":"Write cutover check","Quantity":1,"UnitPrice":1.00,"DiscountPercent":0}]}'
  deadline=$(( $(date +%s) + 180 ))
  while true; do
    got="$(curl -s -o "$tmp/created" --max-time 35 -w '%{http_code} %header{x-served-by}' -X POST \
      -H 'Content-Type: application/json' -H @"$API_KEY_HEADER" -H @"$TOKEN_HEADER" \
      -H "X-Client-Id: $CLIENT_ID" -H "Idempotency-Key: $key" -d "$body" "$url/api/purchase-orders")" \
      || got="no answer"
    [[ "$got" == "201 new" ]] && break
    if (( $(date +%s) >= deadline )); then
      note "ERROR: after 3 minutes the test order was answered '$got', not 201 from new"
      echo "RESULT cutover freeze_s=none target_s=$FREEZE_TARGET status=FAIL"
      return 1
    fi
    sleep 5
  done
  seconds=$(since "$started")
  id="$(jq -r '.Id' "$tmp/created")"
  order_number="$(jq -r '.OrderNumber' "$tmp/created")"
  note "created $order_number (id $id) on new, ${seconds}s after the freeze began"

  got="$(curl -s -o "$tmp/read" --max-time 35 -w '%{http_code} %header{x-served-by}' -H @"$API_KEY_HEADER" \
    -H @"$TOKEN_HEADER" -H "X-Client-Id: $CLIENT_ID" "$url/api/purchase-orders/$id")" || got="no answer"
  if [[ "$got" != "200 new" || "$(jq -r '.OrderNumber' "$tmp/read")" != "$order_number" ]]; then
    note "ERROR: reading $order_number back answered '$got'"
    echo "RESULT cutover freeze_s=$seconds target_s=$FREEZE_TARGET order=$order_number read_back=FAIL status=FAIL"
    return 1
  fi
  (( seconds <= FREEZE_TARGET )) || note "the cutover completed, but the freeze took more than the ${FREEZE_TARGET}s target"
  echo "RESULT cutover freeze_s=$seconds target_s=$FREEZE_TARGET order=$order_number read_back=PASS status=PASS"
}

# Undo a cutover that stopped before the switch, step by step in reverse; returns 1 if any part failed.
undo() {
  local bad=0 seconds thawed unfrozen dms deadline
  step "Undoing the cutover (stopped at: $stage)"
  if [[ "$stage" == "dms" ]]; then
    if aws dms start-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" \
      --start-replication-task-type resume-processing >/dev/null; then
      note "DMS task resuming"
    else
      note "ERROR: the DMS task could not be resumed"; bad=1
    fi
  fi
  if [[ "$stage" == "weights" || "$stage" == "dms" ]]; then
    if kvs_put "$kvs" "$(write_puts 0)"; then
      note "write weights back to 0"; weights_at=$(date +%s)
    else
      note "ERROR: the write weights could not be set back to 0"; bad=1
    fi
  fi
  if [[ "$stage" == "frozen" ]]; then
    # The deny may have landed even though its command failed.
    legacy_writes "$INSTANCE_ID" thaw >/dev/null || true
  elif legacy_writes "$INSTANCE_ID" thaw >/dev/null; then
    note "the legacy app's writes restored"
  else
    note "ERROR: the legacy app's writes could not be restored"; bad=1
  fi
  thawed=$(date +%s)
  if (( bad )); then
    note "ERROR: writes-frozen stays true, so neither side takes writes; fix the above, then run make rollback"
    return 1
  fi
  seconds=$(( SPREAD - $(since "$weights_at") ))
  if (( weights_at > 0 && seconds > 0 )); then
    note "waiting ${seconds}s, so the write weights at 0 have reached every edge server before the freeze is lifted"
    sleep "$seconds"
  fi
  kvs_put "$kvs" "$(frozen_put false)" || { note "ERROR: writes-frozen could not be cleared: run make rollback"; return 1; }
  unfrozen=$(date +%s)
  note "writes-frozen = false: writes go to legacy again"
  dms="untouched"
  if [[ "$stage" == "dms" ]]; then
    # Checked after the freeze is lifted, so a slow resume does not hold writes back: legacy is the system of record.
    deadline=$(( $(date +%s) + 300 ))
    until [[ "$(dms_status)" == "running" ]]; do
      if (( $(date +%s) >= deadline )); then
        note "ERROR: the DMS task is $(dms_status) 5 minutes after the resume: writes go to legacy, but Aurora is not"
        note "kept in step with them until the task runs again"
        echo "RESULT cutover-undo stage=$stage thawed_epoch=$thawed unfrozen_epoch=$unfrozen dms=$(dms_status)" \
          "status=FAIL"
        return 1
      fi
      sleep 5
    done
    dms="running"
    note "DMS task running"
  fi
  echo "RESULT cutover-undo stage=$stage thawed_epoch=$thawed unfrozen_epoch=$unfrozen dms=$dms status=PASS"
}

if with_api_key with_token with_override cutover; then
  echo "================ make cutover: done in $(elapsed) ================"
  exit 0
fi
if [[ "$stage" == "switched" ]]; then
  fail "The writes are on new, but the check after the switch failed (details above; full log in logs/). Fix forward."
fi
if [[ "$stage" == "nothing" ]]; then
  echo "RESULT cutover status=FAIL stage=nothing"
  fail "The cutover did not start, and nothing changed (details above; full log in logs/)."
fi
if undo; then
  if (( aborted )); then
    echo "RESULT cutover status=ABORTED stage=$stage requested=yes"
    echo "================ make cutover ABORT=1: undone in $(elapsed); writes go to legacy ================"
    exit 0
  fi
  echo "RESULT cutover status=ABORTED stage=$stage requested=no"
  fail "The cutover stopped before the switch and was undone: writes go to legacy (details above; full log in logs/)."
fi
echo "RESULT cutover status=FAIL stage=$stage undo=FAIL"
fail "The cutover stopped before the switch and could not be fully undone (details above; full log in logs/)."

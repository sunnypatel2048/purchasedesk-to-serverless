#!/usr/bin/env bash
# Every route back to legacy, and the write freeze cleared (Phase 7). Only before the write switch:
#
#   make rollback
#
# The four read weights go to 0 and writes-frozen to false in one write to the KeyValueStore. Then 20 fixed client IDs
# are sent every 5 seconds on each read route until every answer is 200 from legacy, and the time that took is the
# rollback's figure (target: under 90 seconds; every edge server has a change within about 75). Only the legacy API
# key is needed, so a rollback does not depend on the new side or on Cognito.
#
# It also undoes a write cutover that stopped before the switch (make cutover was interrupted, or could not undo
# itself): writes-frozen still true, perhaps with the write weights at 100. Then, while the freeze holds, the legacy
# app's writes are restored and a stopped DMS task is resumed first; the write weights go to 0 in the same write as
# the read weights; and the freeze is lifted only once the write weights at 0 have had 90 seconds to reach every
# edge server (the KeyValueStore does not promise that two keys arrive together).
#
# Once the write switch has happened (write weights at 100 and the freeze lifted), Aurora holds orders SQL Server
# does not, so this refuses: the way forward is to fix the new side.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
check_bucket_pins
log_to rollback

SPREAD=90 # seconds the write weights at 0 get to reach every edge server before the freeze is lifted

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
[[ -n "$url" && -n "$kvs" ]] || fail "No front door in the Terraform outputs: run make up first."

step "Weights now"
for name in $READ_ROUTE_NAMES; do
  note "$name ($(route_key "$name")): $(kvs_value "$kvs" "weight:$(route_key "$name")")"
done
writes_moved=0
for key in $WRITE_ROUTE_KEYS; do
  weight="$(kvs_value "$kvs" "weight:$key")"
  note "$key: ${weight:-missing}"
  [[ "$weight" == "0" || -z "$weight" ]] || writes_moved=1
done
frozen="$(kvs_value "$kvs" writes-frozen)"
note "writes-frozen: ${frozen:-missing}"
if (( writes_moved )) && [[ "$frozen" != "true" ]]; then
  fail "The write routes are on new and writes are not frozen: the write cutover has switched, and Aurora holds \
data SQL Server does not. There is no rollback to legacy after the write switch; fix forward."
fi
cutover=0
if (( writes_moved )) || [[ "$frozen" == "true" ]]; then
  cutover=1
  note "a write cutover stopped before the switch: it is undone too"
  INSTANCE_ID="$(tf_output legacy_instance_id)"
  TASK_ARN="$(tf_output dms_task_arn)"
  [[ -n "$INSTANCE_ID" && -n "$TASK_ARN" ]] || fail "No legacy server or DMS task in the Terraform outputs."
fi

# undo_cutover: the legacy app's writes restored and a stopped DMS task resumed; returns 1 if either failed.
undo_cutover() {
  local state status
  state="$(legacy_writes "$INSTANCE_ID" thaw)" || { note "ERROR: the legacy app's writes could not be restored"; return 1; }
  [[ "$state" == "open" ]] || { note "ERROR: after restoring them the legacy app's writes are $state"; return 1; }
  note "the legacy app's writes: open"
  status="$(aws dms describe-replication-tasks --region "$REGION" \
    --filters Name=replication-task-arn,Values="$TASK_ARN" --query 'ReplicationTasks[0].Status' --output text)"
  if [[ "$status" == "stopped" ]]; then
    aws dms start-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" \
      --start-replication-task-type resume-processing >/dev/null \
      || { note "ERROR: the DMS task could not be resumed"; return 1; }
    note "DMS task: stopped, now resuming"
  else
    note "DMS task: $status"
  fi
}

# Inside the credential wrapper nothing exits: each failure returns, so the wrapper still deletes its file.
back() {
  local name key puts started deadline mismatches seconds wait
  if (( cutover )); then
    step "Undoing the write cutover on legacy and DMS (writes stay frozen meanwhile)"
    undo_cutover || { note "writes-frozen stays true, so neither side takes writes; fix the above and rerun"; return 1; }
  fi

  if (( writes_moved )); then
    step "Every read and write route to 0 (writes-frozen stays true for now)"
  else
    step "Every read route to 0, writes-frozen to false"
  fi
  puts="$(for name in $READ_ROUTE_NAMES; do
    jq -nc --arg key "weight:$(route_key "$name")" '{Key: $key, Value: "0"}'
  done
  if (( writes_moved )); then
    for key in $WRITE_ROUTE_KEYS; do jq -nc --arg key "weight:$key" '{Key: $key, Value: "0"}'; done
  else
    jq -nc '{Key: "writes-frozen", Value: "false"}'
  fi)"
  kvs_put "$kvs" "$(jq -sc . <<<"$puts")" || { note "ERROR: the weights could not be written"; return 1; }
  started=$(date +%s)

  step "Waiting until every check client gets legacy on every read route (checked every 5 s)"
  deadline=$(( started + 180 ))
  while true; do
    mismatches=0
    for name in $READ_ROUTE_NAMES; do
      mismatches=$(( mismatches + $(edge_mismatches "$url" "$name" 0 -H @"$API_KEY_HEADER") ))
    done
    (( mismatches == 0 )) && break
    if (( $(date +%s) >= deadline )); then
      note "ERROR: after 3 minutes $mismatches answers still did not come from legacy"
      echo "RESULT rollback edge_s=none target_s=90 status=FAIL"
      return 1
    fi
    sleep 5
  done
  seconds=$(( $(date +%s) - started ))
  (( seconds <= 90 )) || note "every route is back on legacy, but after more than the 90-second target"

  if (( writes_moved )); then
    step "writes-frozen to false, once the write weights at 0 have had ${SPREAD}s"
    wait=$(( SPREAD - ($(date +%s) - started) ))
    if (( wait > 0 )); then
      note "waiting ${wait}s"
      sleep "$wait"
    fi
    kvs_put "$kvs" '[{"Key":"writes-frozen","Value":"false"}]' \
      || { note "ERROR: writes-frozen could not be cleared"; return 1; }
  fi
  echo "RESULT rollback edge_s=$seconds target_s=90 cutover_undone=$( (( cutover )) && echo yes || echo no) status=PASS"
}

with_api_key back || fail "The rollback did not complete (details above; full log in logs/)."
echo "================ make rollback: done in $(elapsed) ================"

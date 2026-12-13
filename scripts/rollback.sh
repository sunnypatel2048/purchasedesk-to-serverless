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
# Once the write routes are on new (the cutover, Phase 8), Aurora holds orders SQL Server does not, so this refuses:
# the way forward is to fix the new side.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
check_bucket_pins
log_to rollback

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
for key in $WRITE_ROUTE_KEYS; do
  weight="$(kvs_value "$kvs" "weight:$key")"
  note "$key: ${weight:-missing}"
  [[ "$weight" == "0" || -z "$weight" ]] || fail "weight:$key is $weight: the writes are on new, and Aurora holds data \
SQL Server does not. There is no rollback to legacy after the write switch; fix forward."
done
note "writes-frozen: $(kvs_value "$kvs" writes-frozen)"

# Inside the credential wrapper nothing exits: each failure returns, so the wrapper still deletes its file.
back() {
  local name puts started deadline mismatches seconds
  step "Every read route to 0, writes-frozen to false"
  puts="$(for name in $READ_ROUTE_NAMES; do
    jq -nc --arg key "weight:$(route_key "$name")" '{Key: $key, Value: "0"}'
  done; jq -nc '{Key: "writes-frozen", Value: "false"}')"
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
  echo "RESULT rollback edge_s=$seconds target_s=90 status=PASS"
}

with_api_key back || fail "The rollback did not complete (details above; full log in logs/)."
echo "================ make rollback: done in $(elapsed) ================"

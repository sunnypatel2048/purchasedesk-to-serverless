#!/usr/bin/env bash
# Move read traffic between legacy and new at the front door (Phase 7): set routes' weights in the KeyValueStore.
#
#   make shift ROUTE=orders-get PCT=10   one read route: suppliers-list, suppliers-get, orders-search or orders-get
#   make shift ROUTE=reads PCT=50        all four read routes, in one write
#   make rollback                        every route back to legacy (scripts/rollback.sh)
#
# A weight is the share of clients the front door sends to new: a client goes to new when the hash of its X-Client-Id
# is below the weight, so it stays on its side as the weight rises (ADR-0004). Write routes move only with the write
# cutover (Phase 8), because two systems never accept writes at once.
#
# Before raising a weight, the new side must answer each route through the front door. After the write, 20 fixed
# client IDs are sent every 5 seconds until each answers from the side the router's hash predicts: the change has
# reached the nearest edge server (every edge server within about 75 seconds, Phase 0.5). The credentials stay in
# private files (scripts/lib.sh) and are never printed.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

route="${ROUTE:-}"
pct="${PCT:-}"
if [[ "$route" == "reads" ]]; then
  names="$READ_ROUTE_NAMES"
elif route_key "$route" >/dev/null; then
  names="$route"
else
  fail "ROUTE is one of: $READ_ROUTE_NAMES, or reads for all four. Write routes move only with the write cutover."
fi
[[ "$pct" =~ ^(100|[1-9]?[0-9])$ ]] || fail "PCT is a whole number from 0 to 100."
check_bucket_pins
log_to shift

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
api="$(tf_output api_endpoint)"
[[ -n "$url" && -n "$kvs" ]] || fail "No front door in the Terraform outputs: run make up first."
(( pct == 0 )) || [[ -n "$api" ]] || fail "No new API in the Terraform outputs (app_enabled is false): nothing to shift to."

step "Weights now"
from=""
for name in $names; do
  weight="$(kvs_value "$kvs" "weight:$(route_key "$name")")"
  note "$name ($(route_key "$name")): ${weight:-missing}"
  from+="${from:+,}${weight:-missing}"
done

# forced_new <name>: 200 from new for the route's request through the front door, retried for up to 2 minutes
# while the new side starts (a cold start, or Aurora resuming).
forced_new() {
  local got deadline=$(( $(date +%s) + 120 ))
  while true; do
    got="$(curl -s -o /dev/null --max-time 35 -w '%{http_code} %header{x-served-by}' \
      -H @"$API_KEY_HEADER" -H @"$TOKEN_HEADER" -H @"$OVERRIDE_HEADER" -H 'X-Force-Origin: new' \
      "$url$(route_path "$1")")" || got="no answer"
    [[ "$got" == "200 new" ]] && return 0
    if (( $(date +%s) >= deadline )); then
      note "ERROR: $(route_path "$1"), forced to new, answered '$got' for 2 minutes; nothing changed"
      return 1
    fi
    sleep 5
  done
}

# Inside the credential wrappers nothing exits: each failure returns, so the wrappers still delete their files.
move() {
  local name puts started deadline mismatches expected
  if (( pct > 0 )); then
    step "The new side answers through the front door (forced to new)"
    for name in $names; do
      forced_new "$name" || return 1
      note "$(route_path "$name"): 200 from new"
    done
  fi

  step "Weight to $pct"
  puts="$(for name in $names; do
    jq -nc --arg key "weight:$(route_key "$name")" --arg value "$pct" '{Key: $key, Value: $value}'
  done | jq -sc .)"
  kvs_put "$kvs" "$puts" || { note "ERROR: the weights could not be written"; return 1; }
  started=$(date +%s)
  expected="$(expected_new "$pct")"
  note "written; at $pct the router sends $expected of the $EDGE_CLIENTS check clients to new"

  step "Waiting for the nearest edge server to apply it (checked every 5 s)"
  deadline=$(( started + 300 ))
  while true; do
    mismatches=0
    for name in $names; do
      mismatches=$(( mismatches + $(edge_mismatches "$url" "$name" "$pct" -H @"$API_KEY_HEADER" -H @"$TOKEN_HEADER") ))
    done
    (( mismatches == 0 )) && break
    if (( $(date +%s) >= deadline )); then
      note "ERROR: after 5 minutes $mismatches answers still came from the wrong side or were not 200"
      echo "RESULT shift route=$route from=$from to=$pct expected_new=$expected/$EDGE_CLIENTS edge_s=none status=FAIL"
      return 1
    fi
    sleep 5
  done
  echo "RESULT shift route=$route from=$from to=$pct expected_new=$expected/$EDGE_CLIENTS" \
    "edge_s=$(( $(date +%s) - started )) status=PASS"
}

with_api_key with_token with_override move || fail "The shift did not complete (details above; full log in logs/)."
echo "================ make shift: done in $(elapsed) ================"

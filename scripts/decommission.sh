#!/usr/bin/env bash
# Decommission the legacy side once the migration is finished (ADR-0007): remove the Windows server, AWS DMS, the
# front door's legacy origin and the Systems Manager endpoints only the server used. Aurora, the functions, the API,
# the front door (same URL, same KeyValueStore) and everything else stay.
#
#   make decommission    (after make cutover; about 20 minutes: the VPC origin takes about 7 to delete)
#
# Two applies of the same Terraform, each plan checked before it is applied:
#   detach  legacy_origin_attached false, targeted at the distribution and the router: the front door stops using
#           the legacy origin. It may only change those two in place. CloudFront refuses to delete a VPC origin a
#           distribution still uses, and in one apply Terraform deletes it before it updates the distribution.
#   delete  legacy_enabled and replication_enabled false: it may only delete the resources below, and change the
#           front door and the dashboard in place. It is planned and checked once before the detach and again after it.
# Anything else (a deletion of Aurora or a function, a replacement, a creation) and it refuses. A refusal of the first
# delete plan or of the detach plan changes nothing.
# Afterwards every request through the front door must be answered by new, even one forced to legacy, and the
# legacy app's shared API key opens nothing any more. The key's parameter stays: make up needs it for the next cycle.
#
# Going back after this means rebuilding the legacy server from the image and restoring its data.
# Safe to rerun: it skips the detach once it is done (or the origin or server is gone), and once nothing of the
# legacy side is left it only runs the checks again.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
log_to decommission

# The plan may delete only these, and change only those in place.
DELETABLE='^module\.(legacy|dms)\[0\]\.|^module\.edge\[0\]\.aws_cloudfront_vpc_origin\.legacy\[0\]$|^module\.network\.aws_vpc_endpoint\.interface\["(ssm|ssmmessages)"\]$'
# The dashboard loses the legacy server's and DMS's widgets.
UPDATABLE='^module\.edge\[0\]\.aws_cloudfront_(distribution\.this|function\.router)$|^module\.observability\[0\]\.aws_cloudwatch_dashboard\.this$'
NOTHING='^$'
DETACH=(-var legacy_origin_attached=false -target='module.edge[0].aws_cloudfront_distribution.this'
  -target='module.edge[0].aws_cloudfront_function.router')
NO_LINES='{"SupplierId":1,"CreatedBy":"make.decommission","Notes":"Decommission check","Lines":[]}'
CLIENT_ID="decommission-check"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# ---------------------------------------------------------------- 1. preconditions

step "1. Preconditions: the migration is finished"
aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
[[ -n "$url" && -n "$kvs" ]] || fail "No front door in the Terraform outputs: run make up first."
[[ -n "$(tf_output api_endpoint)" ]] || fail "No new API in the Terraform outputs (app_enabled): nothing to keep."

for name in $READ_ROUTE_NAMES; do
  weight="$(kvs_value "$kvs" "weight:$(route_key "$name")")"
  note "$name: ${weight:-missing}"
  [[ "$weight" == "100" ]] || fail "$name is at ${weight:-missing}, not 100: every route moves to new first. Nothing changed."
done
for key in $WRITE_ROUTE_KEYS; do
  weight="$(kvs_value "$kvs" "weight:$key")"
  note "$key: ${weight:-missing}"
  [[ "$weight" == "100" ]] || fail "weight:$key is ${weight:-missing}, not 100: run make cutover first. Nothing changed."
done
frozen="$(kvs_value "$kvs" writes-frozen)"
note "writes-frozen: ${frozen:-missing}"
[[ "$frozen" != "true" ]] || fail "Writes are frozen: a cutover is running or stopped part-way. Nothing changed."
task="$(tf_output dms_task_arn)"
if [[ -n "$task" ]]; then
  dms="$(aws dms describe-replication-tasks --region "$REGION" --filters Name=replication-task-arn,Values="$task" \
    --query 'ReplicationTasks[0].Status' --output text)"
  note "DMS task: $dms"
  [[ "$dms" == "stopped" ]] || fail "The DMS task is $dms, not stopped: make cutover stops it. Nothing changed."
else
  note "DMS task: already removed"
fi

# ---------------------------------------------------------------- 2. to 4. plan, detach, delete: each plan checked

# checked_plan <name> <deletable> <updatable> <terraform plan arguments...>: plan to $tmp/<name>.tfplan, list the
# changes in $tmp/<name>.changes, and refuse (changing nothing) if any is not a deletion matching <deletable> or an
# in-place update matching <updatable>.
checked_plan() {
  local name=$1 deletable=$2 updatable=$3 unexpected
  shift 3
  "${TF_PLATFORM[@]}" plan -input=false -out="$tmp/$name.tfplan" "$@" > "$tmp/$name.txt" \
    || { cat "$tmp/$name.txt"; fail "terraform plan failed. Nothing changed by this plan."; }
  "${TF_PLATFORM[@]}" show -json "$tmp/$name.tfplan" > "$tmp/$name.json"
  jq -r '.resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])
    | "\(.change.actions | join("+")) \(.address)"' "$tmp/$name.json" > "$tmp/$name.changes"
  sed 's/^/    /' "$tmp/$name.changes"
  unexpected="$(jq -r --arg d "$deletable" --arg u "$updatable" '
    .resource_changes[]? | select(.mode == "managed" and .change.actions != ["no-op"])
    | (.change.actions | join("+")) as $a
    | select((($a == "delete" and (.address | test($d))) or ($a == "update" and (.address | test($u)))) | not)
    | "\($a) \(.address)"' "$tmp/$name.json")"
  if [[ -n "$unexpected" ]]; then
    note "not part of a decommission:"
    while IFS= read -r line; do note "  $line"; done <<<"$unexpected"
    echo "RESULT decommission removed=0 status=REFUSED"
    fail "The plan changes more than it should (above). Nothing changed by this plan."
  fi
}

state="$("${TF_PLATFORM[@]}" state list)"
remaining="$(grep -E "$DELETABLE" <<<"$state" || true)"
removed=0
detach_s=0
apply_s=0
if [[ -z "$remaining" ]]; then
  step "2. Nothing of the legacy side is left: already decommissioned"
else
  # The delete plan is checked before anything changes, and again after the detach (the plan applied is that one).
  step "2. Delete plan with legacy_enabled and replication_enabled false, checked before anything changes"
  checked_plan delete "$DELETABLE" "$UPDATABLE" "${TF_DECOMMISSIONED[@]}"
  removed="$(grep -c '^delete ' "$tmp/delete.changes" || true)"
  (( removed > 0 )) || fail "The plan removes nothing, though the state still holds legacy resources. Nothing changed."
  note "the plan deletes $removed resources, all on the legacy side"

  # Until the delete starts, the VPC origin and the server are both there; the targeted plan then recreates nothing.
  if grep -qxF 'module.edge[0].aws_cloudfront_vpc_origin.legacy[0]' <<<"$state" \
    && grep -qxF 'module.legacy[0].aws_instance.legacy' <<<"$state"; then
    step "3. Detach: the front door stops using the legacy origin (plan checked before it is applied)"
    checked_plan detach "$NOTHING" "$UPDATABLE" "${DETACH[@]}"
    if [[ -s "$tmp/detach.changes" ]]; then
      started=$(date +%s)
      "${TF_PLATFORM[@]}" apply -input=false "$tmp/detach.tfplan" \
        || fail "terraform apply failed part-way (details above): run make decommission again to finish."
      detach_s=$(( $(date +%s) - started ))
      note "detached in ${detach_s}s (the distribution is deployed: nothing reaches the legacy origin now)"
      step "3. The delete plan again, after the detach"
      checked_plan delete "$DELETABLE" "$UPDATABLE" "${TF_DECOMMISSIONED[@]}"
      removed="$(grep -c '^delete ' "$tmp/delete.changes" || true)"
    else
      note "already detached"
    fi
  else
    step "3. Detach: the VPC origin or the server is already gone, so the front door no longer uses it"
  fi

  step "4. Delete: apply the checked plan ($removed resources)"
  started=$(date +%s)
  "${TF_PLATFORM[@]}" apply -input=false "$tmp/delete.tfplan" \
    || fail "terraform apply failed part-way (details above): run make decommission again to finish."
  apply_s=$(( $(date +%s) - started ))
  note "applied in ${apply_s}s"
fi

# ---------------------------------------------------------------- 5. what replication left in Aurora

step "5. Aurora: the dms role may no longer log in"
retire_dms_role() {
  aws rds-data execute-statement --region "$REGION" --resource-arn "$(tf_output database_cluster_arn)" \
    --secret-arn "$(tf_output database_secret_arn)" --database "$(tf_output database_name)" \
    --sql "alter role dms nologin"
}
# Retried: a paused Aurora answers DatabaseResumingException for about 15 seconds (ADR-0013).
wait_for 120 "Aurora to take the dms role's login away" retire_dms_role \
  || fail "Could not alter the dms role through the Data API."
note "role dms: nologin (its password in Parameter Store opens nothing now)"

# ---------------------------------------------------------------- 6. checks from the outside

step "6. Through the front door: everything answered by new"
failures=0
# expect <want> <what> <curl arguments...>: "<status> <x-served-by>" must be <want>, retried for up to 2 minutes
# (an edge may still run the old router for a moment).
expect() {
  local want=$1 what=$2 got deadline
  shift 2
  deadline=$(( $(date +%s) + 120 ))
  while true; do
    got="$(curl -s -o /dev/null --max-time 35 -w '%{http_code} %header{x-served-by}' "$@")" || got="no answer"
    got="${got% }"
    [[ "$got" == "$want" ]] && { note "$what: $got"; return 0; }
    (( $(date +%s) < deadline )) || break
    sleep 10
  done
  note "ERROR: $what answered '$got', not '$want'"
  failures=$((failures + 1))
}
checks() {
  local name
  for name in $READ_ROUTE_NAMES; do
    expect "200 new" "GET $(route_path "$name")" -H @"$TOKEN_HEADER" -H "X-Client-Id: $CLIENT_ID" "$url$(route_path "$name")"
  done
  expect "200 new" "GET /api/suppliers forced to legacy" -H @"$TOKEN_HEADER" -H @"$OVERRIDE_HEADER" \
    -H 'X-Force-Origin: legacy' "$url/api/suppliers"
  expect "400 new" "an order with no lines" -X POST -H 'Content-Type: application/json' -H @"$TOKEN_HEADER" \
    -H "X-Client-Id: $CLIENT_ID" -d "$NO_LINES" "$url/api/purchase-orders"
  expect "401" "GET /api/suppliers with the legacy API key alone" -H @"$API_KEY_HEADER" "$url/api/suppliers"
}
with_api_key with_token with_override checks || fail "Could not read the credentials for the checks."

step "7. Nothing of the legacy side left in the account"
instances="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Project,Values=$PROJECT" Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
replication="$(aws dms describe-replication-instances --region "$REGION" \
  --query "ReplicationInstances[?starts_with(ReplicationInstanceIdentifier, '$PROJECT')].ReplicationInstanceIdentifier" \
  --output text)"
origins="$(aws cloudfront list-vpc-origins --region us-east-1 \
  --query "VpcOriginList.Items[?starts_with(Name, '$PROJECT-')].Name" --output text)"
for found in "instances:$instances" "DMS replication instances:$replication" "VPC origins:$origins"; do
  what="${found%%:*}" left="${found#*:}"
  if [[ -z "$left" || "$left" == "None" ]]; then note "$what: none"
  else note "ERROR: $what still there: $left"; failures=$((failures + 1))
  fi
done

if (( failures )); then
  echo "RESULT decommission detach_s=$detach_s apply_s=$apply_s removed=$removed failed_checks=$failures status=FAIL"
  fail "Decommissioned, but $failures check(s) above failed (full log in logs/)."
fi
echo "RESULT decommission detach_s=$detach_s apply_s=$apply_s removed=$removed failed_checks=0 status=PASS"
printf '\n================ make decommission: done in %s; the platform runs on new alone ================\n' "$(elapsed)"

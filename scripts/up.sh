#!/usr/bin/env bash
# Bring the platform up from nothing and prove the legacy app answers through the front door over HTTPS.
#
#   make up        (uses the current AWS credentials; about 13 minutes)
#
# terraform apply already waits for the legacy server's boot script (ADR-0012) and for CloudFront to deploy; this
# script adds the pre-flight checks, Aurora's schema migrations (ADR-0013), starting DMS replication (ADR-0014),
# checking that both databases hold the same rows, measuring the replication lag, and tests from the outside: the
# legacy app through the front door, and the new read functions through their API with a Cognito token.
# Safe to rerun: apply converges, and a running DMS task is left alone.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
log_to up

step "Pre-flight checks"
account="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
[[ -f "$ROOT/infra/bootstrap/backend.hcl" ]] \
  || fail "infra/bootstrap/backend.hcl is missing (see infra/bootstrap/README.md)."
# After make decommission Aurora holds the only current data. An apply with the switches on would rebuild the legacy
# server from its seed data and start DMS loading that into Aurora.
tf_init
! legacy_retired || fail "The platform is decommissioned (make decommission). A new cycle starts from nothing: make down first."
for parameter in "$API_KEY_PARAMETER" "$DMS_PASSWORD_PARAMETER" "$DMS_AURORA_PASSWORD_PARAMETER" "$OVERRIDE_PARAMETER"; do
  [[ "$(aws ssm describe-parameters --region "$REGION" --parameter-filters "Key=Name,Option=Equals,Values=$parameter" \
    --query 'length(Parameters)' --output text)" == "1" ]] \
    || fail "The parameter $parameter does not exist. Run: make secrets"
done
[[ "$(aws ec2 describe-images --region "$REGION" --owners self \
  --filters "Name=tag:Project,Values=$PROJECT" Name=tag:Layer,Values=image Name=state,Values=available \
  --query 'length(Images)' --output text)" -ge 1 ]] \
  || fail "No Windows image (tag Layer=image). Run: make image (about an hour)"
aws s3api head-object --bucket "$PROJECT-artifacts-$account-$REGION" --key releases/legacy-latest.json >/dev/null 2>&1 \
  || fail "No legacy release (releases/legacy-latest.json). A merge to main that touches legacy/ or release.yml publishes one."
aws s3api head-object --bucket "$PROJECT-artifacts-$account-$REGION" --key releases/app-latest.json >/dev/null 2>&1 \
  || fail "No app release (releases/app-latest.json). A merge to main that touches src/ publishes one (app-release.yml)."
for parameter in "$USER_POOL_PARAMETER" "$CLIENT_ID_PARAMETER"; do
  [[ "$(aws ssm describe-parameters --region "$REGION" --parameter-filters "Key=Name,Option=Equals,Values=$parameter" \
    --query 'length(Parameters)' --output text)" == "1" ]] \
    || fail "The parameter $parameter does not exist. Apply the bootstrap layer, then run: make secrets"
done
note "credentials, backend config, secrets, image and releases: OK"

step "Terraform: platform layer (about 13 minutes: the VPC origin takes about 8, the server's boot about 10)"
tf_init
"${TF_PLATFORM[@]}" apply -auto-approve -input=false
tf_done=$(elapsed)

step "Schema migrations: Aurora, through the Data API (ADR-0013)"
"$ROOT/scripts/db-migrate.sh" aurora | sed 's/^/    /'

if [[ -n "$(tf_output dms_task_arn)" ]]; then
  step "Replication: AWS DMS from SQL Server to Aurora, full load then ongoing changes (ADR-0014)"
  "$ROOT/scripts/dms.sh" start

  step "Verification: SQL Server against Aurora, row counts and checksums per table (make verify)"
  "$ROOT/scripts/verify.sh" | sed 's/^/    /'

  step "Replication lag: heartbeats from SQL Server to Aurora (make lag)"
  "$ROOT/scripts/lag.sh"
fi

url="$(tf_output front_door_url)"
[[ -n "$url" ]] || fail "No front door URL in the Terraform outputs (is legacy_enabled false?)."

# The override token (make parity) goes into the KeyValueStore here, never through Terraform, which would keep it in
# state. Each session's store is new, so this runs every time; rerunning writes the same value again.
step "Front door: the override token, from Parameter Store into the KeyValueStore"
kvs="$(tf_output front_door_key_value_store_arn)"
token_file="$(mktemp)"
trap 'rm -f "$token_file"' EXIT
secret_to_file "$OVERRIDE_PARAMETER" "$token_file"
etag="$(aws cloudfront-keyvaluestore describe-key-value-store --kvs-arn "$kvs" --query ETag --output text)"
aws cloudfront-keyvaluestore put-key --kvs-arn "$kvs" --key override-token --value "file://$token_file" \
  --if-match "$etag" >/dev/null
rm -f "$token_file"
note "override-token set (the router forces a side only with it; make parity uses it)"

step "Through the front door: $url"
# 200 with the key and X-Served-By: legacy, from the internet, over HTTPS. Forced to legacy with the override, so a
# rerun of make up still checks legacy after make shift has moved the route.
legacy_answers() {
  local headers
  headers="$(curl -fsS -D - -o /dev/null --max-time 20 -H @"$API_KEY_HEADER" -H @"$OVERRIDE_HEADER" \
    -H 'X-Force-Origin: legacy' "$url/api/suppliers")" || return 1
  grep -qi '^x-served-by: legacy$' <<<"${headers//$'\r'/}"
}
with_api_key with_override wait_for 300 "200 with X-Served-By: legacy from $url" legacy_answers \
  || fail "The front door did not answer with the legacy app within 5 minutes."
note "GET /api/suppliers with the key, forced to legacy: 200, X-Served-By: legacy"
without_key="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$url/api/suppliers")"
[[ "$without_key" == "401" ]] || fail "Without the key the front door answered $without_key, expected 401."
note "without the key: 401"

api="$(tf_output api_endpoint)"
if [[ -n "$api" ]]; then
  step "The new read path on its own: $api (ADR-0015)"
  # 200 with a token and X-Served-By: new, from each function. The first request may wait for Aurora to resume.
  new_answers() {
    local headers
    headers="$(curl -fsS -D - -o /dev/null --max-time 35 -H @"$TOKEN_HEADER" "$api$1")" || return 1
    grep -qi '^x-served-by: new$' <<<"${headers//$'\r'/}"
  }
  for path in /api/suppliers /api/purchase-orders/4; do
    with_token wait_for 180 "200 with X-Served-By: new from $path" new_answers "$path" \
      || fail "The new API did not answer $path with a token within 3 minutes."
    note "GET $path with a token: 200, X-Served-By: new"
  done
  without_token="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$api/api/suppliers")"
  [[ "$without_token" == "401" ]] || fail "Without a token the new API answered $without_token, expected 401."
  note "without a token: 401"
fi

instance="$(tf_output legacy_instance_id)"
cat <<SUMMARY

================ make up: done in $(elapsed) ================
Terraform finished at:  $tf_done
Front door:             $url   (header X-Api-Key: the value of $API_KEY_PARAMETER)
Legacy release:         $(tf_output legacy_release_commit)
App release:            $(tf_output app_release_commit)
New API (direct):       ${api:-none}   (header Authorization: Bearer <token>; scripts use with_token in scripts/lib.sh)
Legacy server:          $instance
Shell on the server:    aws ssm start-session --target $instance
Database:               Aurora $(tf_output database_name) at $(tf_output database_endpoint) (inside the VPC; make db-migrate)
Replication:            DMS task $(tf_output dms_task_arn | sed 's/.*://') (make status shows its tables and lag)
Boot script output:     see infra/platform/README.md
Parity, both sides:     make parity
What is running:        make status
Tear it all down:       make down
==============================================================
SUMMARY

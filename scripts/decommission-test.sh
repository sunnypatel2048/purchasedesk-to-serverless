#!/usr/bin/env bash
# Test scripts/decommission.sh without AWS: fake aws, terraform and curl commands on the PATH, and a state directory
# standing in for the Terraform state, the plan, the KeyValueStore, the DMS task and the front door. Takes seconds.
#
#   make decommission-test    (CI runs it on every pull request that touches the scripts)
#
# 1. A finished migration is decommissioned: the plan has both switches off, is applied, the dms role loses its
#    login, and every check through the front door passes. A second run only checks again.
# 2. It refuses, changing nothing, when a route is not at 100, writes are frozen or DMS is still running, and when
#    the plan deletes or replaces anything outside the legacy side, creates anything, or removes nothing.
# 3. A check that fails afterwards (the legacy origin still answering) fails the run.
# 4. Afterwards make up refuses, changing nothing, and make down destroys with the same switches off.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/scripts"
mkdir -p "$work/repo/infra/bootstrap"
: > "$work/repo/infra/bootstrap/backend.hcl"
cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/decommission.sh" "$ROOT/scripts/up.sh" "$ROOT/scripts/down.sh" \
  "$work/repo/scripts/"
# make down's helpers: stopping DMS and finding leftovers are not what is tested here.
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/repo/scripts/dms.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/repo/scripts/leftovers.sh"
chmod +x "$work/repo/scripts/"*.sh

# ---------------------------------------------------------------- the fakes
# State, in $STATE: tfstate (addresses), plan.json (what terraform plan would do), kvs (key<TAB>value lines), dms
# (task status, or nothing once removed), origin (legacy while the legacy origin exists, then gone), account (what
# describe-instances and friends find), events (what changed, in order). FAKE_APPLY=keep-origin applies the plan but
# leaves the legacy origin answering.

cat > "$work/bin/terraform" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
event() { echo "$*" >> "$STATE/events"; }
args=" $* "
vars="$(grep -o -- '-var [a-z_]*=[a-z]*' <<<"$args" | tr '\n' ' ' || true)"
case "$args" in
  *" init "*) ;;
  *" output "*)
    case "${*: -1}" in
      front_door_url) printf 'https://fake.cloudfront.net' ;;
      dms_task_arn) [[ -s "$STATE/dms" ]] && printf 'fake-task' ;;
      *) printf 'fake-%s' "${*: -1}" ;;
    esac ;;
  *" state list "*) cat "$STATE/tfstate" ;;
  *" plan "*)
    event "plan${vars:+ ${vars% }}"
    out="$(grep -o -- '-out=[^ ]*' <<<"$args")"; : > "${out#-out=}" ;;
  *" show -json "*) cat "$STATE/plan.json" ;;
  *" destroy "*) event "destroy${vars:+ ${vars% }}"; : > "$STATE/tfstate" ;;
  *" apply "*)
    event "apply"
    jq -r '.resource_changes[] | select(.change.actions == ["delete"]) | .address' "$STATE/plan.json" > "$STATE/gone"
    grep -vxF -f "$STATE/gone" "$STATE/tfstate" > "$STATE/tfstate.new" || true
    mv "$STATE/tfstate.new" "$STATE/tfstate"
    : > "$STATE/dms"; : > "$STATE/account"
    [[ "${FAKE_APPLY:-}" == keep-origin ]] || echo gone > "$STATE/origin" ;;
  *) echo "fake terraform: unexpected: $*" >&2; exit 1 ;;
esac
SH

cat > "$work/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo $(( $(cat "$STATE/slept") + $1 )) > "$STATE/slept"
SH

cat > "$work/bin/date" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "+%s" ]] && { echo $(( $(/bin/date +%s) + $(cat "$STATE/slept") )); exit 0; }
exec /bin/date "$@"
SH

cat > "$work/bin/aws" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
arg() { local want=$1; shift; while (( $# )); do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
case "$1 $2" in
  "sts get-caller-identity") echo '{}' ;;
  "cloudfront-keyvaluestore get-key")
    awk -F'\t' -v k="$(arg --key "$@")" '$1 == k { print $2; found = 1 } END { exit !found }' "$STATE/kvs" \
      || { echo "ResourceNotFound" >&2; exit 254; } ;;
  "dms describe-replication-tasks") cat "$STATE/dms" ;;
  "rds-data execute-statement") echo "aurora: $(arg --sql "$@")" >> "$STATE/events" ;;
  "ec2 describe-instances") grep '^i-' "$STATE/account" || true ;;
  "dms describe-replication-instances") grep '^purchasedesk-replication' "$STATE/account" || true ;;
  "cloudfront list-vpc-origins") grep '^purchasedesk-legacy' "$STATE/account" || true ;;
  "ssm get-parameter") echo "fake-parameter" ;;
  "cognito-idp describe-user-pool") echo fake-domain ;;
  "cognito-idp describe-user-pool-client") echo fake-secret ;;
  *) echo "fake aws: unexpected: $*" >&2; exit 1 ;;
esac
SH

# The front door after the cutover: every weighted request is new's. Only a request forced to legacy, while the
# legacy origin exists, reaches legacy. New answers 401 without a token.
cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
format="" method=GET url="" headers=""
while (( $# )); do
  case "$1" in
    -w) format=$2; shift ;;
    -X) method=$2; shift ;;
    -d) method=${method/GET/POST}; shift ;;
    -H) if [[ "$2" == @* ]]; then headers+="$(cat "${2#@}")"$'\n'; else headers+="$2"$'\n'; fi; shift ;;
    -o|-K|--max-time|--data-urlencode) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
answer() { if [[ "$format" == *x-served-by* ]]; then printf '%s %s' "$1" "$2"; fi; }
if [[ "$url" == *oauth2/token ]]; then printf '{"access_token":"fake-token"}'; exit 0; fi
side=new
if grep -q '^X-Force-Origin: legacy$' <<<"$headers" && grep -q '^X-Override-Token: fake-parameter$' <<<"$headers" \
  && [[ "$(cat "$STATE/origin")" == legacy ]]; then
  side=legacy
fi
if [[ "$side" == new ]] && ! grep -q '^Authorization: Bearer fake-token$' <<<"$headers"; then answer 401 ""; exit 0; fi
if [[ "$method" == POST ]]; then answer 400 "$side"; else answer 200 "$side"; fi
SH
chmod +x "$work/bin/"*

# ---------------------------------------------------------------- running it

failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }
expect() { # expect <what> <test...>
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
has() { grep -qF -- "$1" <<<"$output"; }
event() { grep -qxF -- "$1" "$STATE/events"; }
no_changes() { ! grep -q '^apply\|^aurora' "$STATE/events"; }
not_planned() { ! grep -q '^plan\|^apply' "$STATE/events"; }

READS="GET:/api/suppliers GET:/api/suppliers/{id} GET:/api/purchase-orders GET:/api/purchase-orders/{id}"
WRITES="POST:/api/purchase-orders POST:/api/purchase-orders/{id}/approve POST:/api/purchase-orders/{id}/reject"
# What a platform after make up holds, in part: the legacy side, and what stays.
LEGACY_SIDE='module.legacy[0].aws_instance.legacy
module.legacy[0].aws_iam_role.legacy
module.dms[0].aws_dms_replication_instance.this
module.dms[0].aws_dms_replication_task.this
module.edge[0].aws_cloudfront_vpc_origin.legacy[0]
module.network.aws_vpc_endpoint.interface["ssm"]
module.network.aws_vpc_endpoint.interface["ssmmessages"]'
STAYS='module.database.aws_rds_cluster.this
module.edge[0].aws_cloudfront_distribution.this
module.edge[0].aws_cloudfront_function.router
module.edge[0].aws_cloudfront_key_value_store.weights
module.network.aws_vpc_endpoint.gateway["s3"]
module.serverless[0].aws_lambda_function.write'

# plan <action address>...: the plan terraform show -json gives; every other address in the state is a no-op.
plan() {
  local line
  {
    for line in "$@"; do jq -nc --arg a "${line%% *}" --arg r "${line#* }" '{address: $r, mode: "managed",
      change: {actions: ($a | split("+"))}}'; done
    jq -nc '{address: "data.aws_caller_identity.current", mode: "data", change: {actions: ["read"]}}'
    jq -nc --arg r "module.database.aws_rds_cluster.this" '{address: $r, mode: "managed", change: {actions: ["no-op"]}}'
  } | jq -s '{resource_changes: .}' > "$STATE/plan.json"
}
# The plan a decommission should have: the legacy side deleted, the front door updated in place.
decommission_plan() {
  local address args=()
  while IFS= read -r address; do args+=("delete $address"); done <<<"$LEGACY_SIDE"
  plan "${args[@]}" "update module.edge[0].aws_cloudfront_distribution.this" \
    "update module.edge[0].aws_cloudfront_function.router" "$@"
}

# fresh [read weight] [write weight] [frozen] [dms status]: a new state directory, ready for a decommission by default.
fresh() {
  STATE="$(mktemp -d "$work/state.XXXX")"
  export STATE
  local key
  : > "$STATE/kvs"
  for key in $READS; do printf 'weight:%s\t%s\n' "$key" "${1:-100}" >> "$STATE/kvs"; done
  for key in $WRITES; do printf 'weight:%s\t%s\n' "$key" "${2:-100}" >> "$STATE/kvs"; done
  printf 'writes-frozen\t%s\n' "${3:-false}" >> "$STATE/kvs"
  echo "${4:-stopped}" > "$STATE/dms"
  printf '%s\n%s\n' "$LEGACY_SIDE" "$STAYS" > "$STATE/tfstate"
  printf 'i-0fake\npurchasedesk-replication\npurchasedesk-legacy\n' > "$STATE/account"
  echo legacy > "$STATE/origin"
  : > "$STATE/events"
  echo 0 > "$STATE/slept"
  decommission_plan
}

run() { # run [VAR=value...]: leaves the output in $output and the exit status in $status
  status=0
  output="$(env "$@" PATH="$work/bin:$PATH" AWS_PROFILE=fake "$work/repo/scripts/${SCRIPT:-decommission}.sh" 2>&1)" \
    || status=$?
}

echo "1. A finished migration is decommissioned"
fresh; run
expect "it passes" test "$status" == 0
expect "  ...with both switches off in the plan" event "plan -var legacy_enabled=false -var replication_enabled=false"
expect "  ...the plan applied" event "apply"
expect "  ...the dms role's login taken away" event "aurora: alter role dms nologin"
expect "  ...a forced request to legacy answered by new" has "GET /api/suppliers forced to legacy: 200 new"
expect "  ...the legacy API key alone opens nothing" has "with the legacy API key alone: 401"
expect "  ...and it says what it removed" grep -Eq 'RESULT decommission apply_s=[0-9]+ removed=7 failed_checks=0 status=PASS' \
  <<<"$output"
expect "  ...what stays is still in the state" test "$(cat "$STATE/tfstate")" == "$STAYS"
: > "$STATE/events"; run
expect "a second run passes" test "$status" == 0
expect "  ...without planning or applying" not_planned
expect "  ...and says so" has "already decommissioned"

echo "2. It refuses, changing nothing"
fresh 50; run
expect "a read route at 50" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 0; run
expect "the write cutover has not run" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 100 true; run
expect "writes frozen" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 100 false running; run
expect "DMS still running" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; decommission_plan "delete module.database.aws_rds_cluster.this"; run
expect "the plan deletes Aurora" test "$status" == 1
expect "  ...with nothing changed" no_changes
expect "  ...and names it" has "delete module.database.aws_rds_cluster.this"
fresh; decommission_plan "delete module.serverless[0].aws_lambda_function.write"; run
expect "the plan deletes a function" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; plan "delete module.legacy[0].aws_instance.legacy" "delete+create module.edge[0].aws_cloudfront_distribution.this"; run
expect "the plan replaces the distribution" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; decommission_plan "create module.legacy[0].aws_instance.legacy"; run
expect "the plan creates something" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; decommission_plan "update module.serverless[0].aws_lambda_function.write"; run
expect "the plan changes a function in place" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; plan "update module.edge[0].aws_cloudfront_function.router"; run
expect "the plan removes nothing" test "$status" == 1
expect "  ...with nothing changed" no_changes

echo "3. A check that fails afterwards fails the run"
fresh; run FAKE_APPLY=keep-origin
expect "the legacy origin still answers: exit 1" test "$status" == 1
expect "  ...and says which check" has "GET /api/suppliers forced to legacy answered '200 legacy', not '200 new'"
expect "  ...status FAIL" has "status=FAIL"

echo "4. Afterwards make up refuses and make down uses the same switches"
fresh; SCRIPT=down run
expect "make down before a decommission: a plain destroy" event "destroy"
fresh; run; : > "$STATE/events"; SCRIPT=up run
expect "make up after a decommission: exit 1" test "$status" == 1
expect "  ...and says why" has "The platform is decommissioned"
expect "  ...with nothing applied" test ! -s "$STATE/events"
SCRIPT=down run
expect "make down after a decommission: passes" test "$status" == 0
expect "  ...destroying with both switches off" event "destroy -var legacy_enabled=false -var replication_enabled=false"

echo
if (( failures )); then
  echo "RESULT decommission-test failures=$failures status=FAIL"
  exit 1
fi
echo "RESULT decommission-test status=PASS"

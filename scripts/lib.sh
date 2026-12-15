# shellcheck shell=bash
# Shared helpers for scripts/up.sh, down.sh and status.sh (adapted from the other project's lifecycle scripts).
# Source, don't run.

REGION="${AWS_REGION:-us-east-1}"
# shellcheck disable=SC2034 # used by the scripts that source this file
PROJECT="purchasedesk"
API_KEY_PARAMETER="/purchasedesk/secrets/legacy-api-key"
# shellcheck disable=SC2034 # used by the scripts that source this file
DMS_PASSWORD_PARAMETER="/purchasedesk/secrets/dms-sqlserver-password"
# shellcheck disable=SC2034 # used by the scripts that source this file
DMS_AURORA_PASSWORD_PARAMETER="/purchasedesk/secrets/dms-aurora-password"
OVERRIDE_PARAMETER="/purchasedesk/secrets/override-token"
# shellcheck disable=SC2034 # used by the scripts that source this file
USER_POOL_PARAMETER="/purchasedesk/config/user-pool-id"
# shellcheck disable=SC2034 # used by the scripts that source this file
CLIENT_ID_PARAMETER="/purchasedesk/config/api-client-id"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_PLATFORM=(terraform -chdir="$ROOT/infra/platform")
export AWS_PAGER=""
_started=$(date +%s)

elapsed() { local s=$(( $(date +%s) - _started )); printf '%dm%02ds' $((s / 60)) $((s % 60)); }
step() { printf '\n==> [%s] %s\n' "$(elapsed)" "$*"; }
note() { printf '    %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# wait_for <timeout seconds> <description> <command...>: retry every 10 s until the command succeeds.
wait_for() {
  local timeout=$1 what=$2; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  until "$@" >/dev/null 2>&1; do
    (( $(date +%s) >= deadline )) && { note "timed out after ${timeout}s waiting for: $what"; return 1; }
    sleep 10
  done
}

# log_to <name>: also copy everything the script prints to logs/<name>-<time>.log (gitignored).
log_to() {
  mkdir -p "$ROOT/logs"
  LOG="$ROOT/logs/$1-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
  note "full log: logs/${LOG##*/}"
}

tf_init() { "${TF_PLATFORM[@]}" init -input=false -backend-config=../bootstrap/backend.hcl >/dev/null; }

# tf_output <name>: a platform output, or nothing if it does not exist (or is null).
tf_output() { "${TF_PLATFORM[@]}" output -raw "$1" 2>/dev/null || true; }

# The platform without its legacy side (make decommission, ADR-0007): the same code with both switches off.
# shellcheck disable=SC2034 # used by the scripts that source this file
TF_DECOMMISSIONED=(-var legacy_enabled=false -var replication_enabled=false)

# legacy_retired: the platform has its front door but no legacy server, so make decommission has run (all or part of
# the way). With the switches on, the front door cannot exist without the server it points at.
legacy_retired() {
  local state
  state="$("${TF_PLATFORM[@]}" state list 2>/dev/null)" || return 1
  grep -qxF 'module.edge[0].aws_cloudfront_distribution.this' <<<"$state" \
    && ! grep -qxF 'module.legacy[0].aws_instance.legacy' <<<"$state"
}

# with_api_key <command...>: runs the command with $API_KEY_HEADER naming a private file that holds
# "X-Api-Key: <key>", for curl -H @file. The key never appears on a command line or in the output.
with_api_key() {
  local file status
  file="$(mktemp)"
  chmod 600 "$file"
  {
    printf 'X-Api-Key: '
    aws ssm get-parameter --region "$REGION" --name "$API_KEY_PARAMETER" --with-decryption \
      --query Parameter.Value --output text
  } > "$file" || { rm -f "$file"; return 1; }
  API_KEY_HEADER="$file" "$@"
  status=$?
  rm -f "$file"
  return "$status"
}

# sqlserver_sql <instance id> <file with T-SQL> <output file>: runs the T-SQL against PurchaseDesk on the legacy
# server through Systems Manager, as SYSTEM (as the boot script does), and writes sqlcmd's output, columns separated
# by '|' and no headers. Returns 1, with SQL Server's error on stderr, if it did not succeed.
sqlserver_sql() {
  local instance=$1 sql=$2 out=$3 script status=0
  script="$(mktemp)"
  {
    printf '%s\n' "\$file = Join-Path \$env:TEMP ('purchasedesk-' + [guid]::NewGuid() + '.sql')"
    printf '%s\n' "Set-Content -Path \$file -Encoding UTF8 -Value @'"
    cat "$sql"
    printf '%s\n' "'@"
    printf '%s\n' "sqlcmd -S localhost -E -b -d PurchaseDesk -f 65001 -h -1 -W -s '|' -i \$file"
    printf '%s\n' "\$code = \$LASTEXITCODE; Remove-Item \$file; exit \$code"
  } > "$script"
  legacy_powershell "$instance" "$script" "$out" || status=$?
  rm -f "$script"
  return "$status"
}

# legacy_writes <instance id> <freeze|thaw|state>: stops or restores the legacy app's writes (scripts/sql/
# legacy-writes.sql, the write cutover) and prints the state that follows: frozen, open or partial. Returns 1, with
# SQL Server's error on stderr, if it did not succeed.
LEGACY_APP_USER='IIS APPPOOL\PurchaseDesk'
legacy_writes() {
  local instance=$1 action=$2 sql out status=0
  sql="$(mktemp)"
  out="$(mktemp)"
  {
    printf ':setvar Action "%s"\n:setvar AppLogin "%s"\n' "$action" "$LEGACY_APP_USER"
    cat "$ROOT/scripts/sql/legacy-writes.sql"
  } > "$sql"
  sqlserver_sql "$instance" "$sql" "$out" || status=$?
  (( status == 0 )) && sed -n 's/^legacy-writes|//p' "$out"
  rm -f "$sql" "$out"
  return "$status"
}

# legacy_powershell <instance id> <script.ps1> <output file>: runs a PowerShell script on the legacy server through
# Systems Manager (as SYSTEM) and writes its standard output, without carriage returns, to the output file. Returns
# 1, with the script's standard error on stderr, if it did not succeed. SSM returns at most 24,000 characters.
legacy_powershell() {
  local instance=$1 script=$2 out=$3 parameters command_id status
  parameters="$(mktemp)"
  jq -n --rawfile script "$script" '{commands: [$script]}' > "$parameters"
  command_id="$(aws ssm send-command --region "$REGION" --instance-ids "$instance" \
    --document-name AWS-RunPowerShellScript --comment "${0##*/}" \
    --parameters "file://$parameters" --query Command.CommandId --output text)" || { rm -f "$parameters"; return 1; }
  rm -f "$parameters"
  aws ssm wait command-executed --region "$REGION" --command-id "$command_id" --instance-id "$instance" \
    >/dev/null 2>&1 || true
  status="$(aws ssm get-command-invocation --region "$REGION" --command-id "$command_id" --instance-id "$instance" \
    --query Status --output text)"
  aws ssm get-command-invocation --region "$REGION" --command-id "$command_id" --instance-id "$instance" \
    --query StandardOutputContent --output text | tr -d '\r' > "$out"
  if [[ "$status" != "Success" ]]; then
    aws ssm get-command-invocation --region "$REGION" --command-id "$command_id" --instance-id "$instance" \
      --query StandardErrorContent --output text >&2
    return 1
  fi
}

# dms_latency <task arn>: DMS's own lag figures, the latest of the last 15 minutes, as "source=<s> target=<s>"
# ("none" when DMS published nothing: it publishes only while changes flow).
dms_latency() {
  local task_id instance metric value out=""
  task_id="${1##*:}"
  instance="$(aws dms describe-replication-tasks --region "$REGION" --filters Name=replication-task-arn,Values="$1" \
    --query 'ReplicationTasks[0].ReplicationInstanceArn' --output text)"
  instance="$(aws dms describe-replication-instances --region "$REGION" \
    --filters Name=replication-instance-arn,Values="$instance" \
    --query 'ReplicationInstances[0].ReplicationInstanceIdentifier' --output text)"
  for metric in CDCLatencySource CDCLatencyTarget; do
    value="$(aws cloudwatch get-metric-statistics --region "$REGION" --namespace AWS/DMS --metric-name "$metric" \
      --dimensions Name=ReplicationInstanceIdentifier,Value="$instance" Name=ReplicationTaskIdentifier,Value="$task_id" \
      --start-time "$(( $(date +%s) - 900 ))" --end-time "$(date +%s)" --period 60 --statistics Maximum \
      --query 'sort_by(Datapoints, &Timestamp)[-1].Maximum' --output text)"
    [[ "$value" == "None" || -z "$value" ]] && value="none" || value="${value%.0}"
    out+="${metric#CDCLatency}=$value "
  done
  printf '%s' "${out% }" | tr '[:upper:]' '[:lower:]'
}

# with_token <command...>: runs the command with $TOKEN_HEADER naming a private file that holds
# "Authorization: Bearer <access token>", for curl -H @file: a client credentials token for the new API (ADR-0015),
# scopes purchasedesk/read and purchasedesk/write, so one token calls every route. The client secret is read from
# Cognito into a private file that curl reads its credentials from; neither it nor the token appears on a command
# line or in the output.
with_token() {
  local dir pool client domain status
  dir="$(mktemp -d)" # mode 700: only this user can read what goes in it
  if ! {
    pool="$(aws ssm get-parameter --region "$REGION" --name "$USER_POOL_PARAMETER" --query Parameter.Value --output text)" \
      && client="$(aws ssm get-parameter --region "$REGION" --name "$CLIENT_ID_PARAMETER" --query Parameter.Value --output text)" \
      && domain="$(aws cognito-idp describe-user-pool --region "$REGION" --user-pool-id "$pool" \
        --query UserPool.Domain --output text)" \
      && {
        printf 'user = "%s:' "$client"
        aws cognito-idp describe-user-pool-client --region "$REGION" --user-pool-id "$pool" --client-id "$client" \
          --query UserPoolClient.ClientSecret --output text | tr -d '\n'
        printf '"\n'
      } > "$dir/curl.conf" \
      && curl -fsS --max-time 20 -K "$dir/curl.conf" -d grant_type=client_credentials \
        --data-urlencode "scope=purchasedesk/read purchasedesk/write" \
        "https://$domain.auth.$REGION.amazoncognito.com/oauth2/token" \
        | jq -er '"Authorization: Bearer " + .access_token' > "$dir/header"
  }; then
    rm -rf "$dir"
    return 1
  fi
  rm -f "$dir/curl.conf"
  TOKEN_HEADER="$dir/header" "$@"
  status=$?
  rm -rf "$dir"
  return "$status"
}

# secret_to_file <parameter> <file>: a SecureString's value, with no trailing newline, into a private file.
secret_to_file() {
  : > "$2"
  chmod 600 "$2"
  aws ssm get-parameter --region "$REGION" --name "$1" --with-decryption --query Parameter.Value --output text \
    | tr -d '\n' > "$2"
}

# with_override <command...>: runs the command with $OVERRIDE_HEADER naming a private file that holds
# "X-Override-Token: <token>", for curl -H @file: with "X-Force-Origin: legacy|new" it forces the front door's choice.
with_override() {
  local file status
  file="$(mktemp)"
  chmod 600 "$file"
  {
    printf 'X-Override-Token: '
    aws ssm get-parameter --region "$REGION" --name "$OVERRIDE_PARAMETER" --with-decryption \
      --query Parameter.Value --output text
  } > "$file" || { rm -f "$file"; return 1; }
  OVERRIDE_HEADER="$file" "$@"
  status=$?
  rm -f "$file"
  return "$status"
}

# ---------------------------------------------------------------- front door weights (make shift, make rollback)

# The read routes by the names make shift takes, as the router keys them (infra/modules/edge/router.js.tftpl).
# shellcheck disable=SC2034 # used by the scripts that source this file
READ_ROUTE_NAMES="suppliers-list suppliers-get orders-search orders-get"
# shellcheck disable=SC2034 # used by the scripts that source this file
WRITE_ROUTE_KEYS="POST:/api/purchase-orders POST:/api/purchase-orders/{id}/approve POST:/api/purchase-orders/{id}/reject"

# route_key <name>: the router's key for a read route name; nothing (status 1) for anything else.
route_key() {
  case "$1" in
    suppliers-list) echo "GET:/api/suppliers" ;;
    suppliers-get) echo "GET:/api/suppliers/{id}" ;;
    orders-search) echo "GET:/api/purchase-orders" ;;
    orders-get) echo "GET:/api/purchase-orders/{id}" ;;
    *) return 1 ;;
  esac
}

# route_path <name>: a request on that route that every seed answers with 200.
route_path() {
  case "$1" in
    suppliers-list) echo "/api/suppliers" ;;
    suppliers-get) echo "/api/suppliers/1" ;;
    orders-search) echo "/api/purchase-orders" ;;
    orders-get) echo "/api/purchase-orders/4" ;;
    *) return 1 ;;
  esac
}

# client_bucket <client id>: the router's bucket (0-99) for a client; it goes to new when bucket < weight. The same
# arithmetic as bucket() in router.js.tftpl, and pinned by BUCKET_PINS, which router.test.mjs checks too.
client_bucket() {
  local id=$1 h=2166136 c i
  for (( i = 0; i < ${#id}; i++ )); do
    printf -v c '%d' "'${id:i:1}"
    h=$(( (h * 16777199 + c) % 16777213 ))
  done
  h=$(( h ^ (h >> 13) ))
  h=$(( (h * 40503) % 16777213 ))
  h=$(( h ^ (h >> 11) ))
  echo $(( h % 100 ))
}

BUCKET_PINS="shift-check-1=13 shift-check-2=44 shift-check-20=22 c-1=46 c-2=67 203.0.113.7=11 k6-vu-17=97"

# check_bucket_pins: fails unless client_bucket still agrees with the router (both are checked against BUCKET_PINS).
check_bucket_pins() {
  local pin
  for pin in $BUCKET_PINS; do
    [[ "$(client_bucket "${pin%=*}")" == "${pin#*=}" ]] \
      || fail "client_bucket ${pin%=*} is not ${pin#*=}: scripts/lib.sh and the router's hash have drifted apart."
  done
}

# kvs_value <store arn> <key>: a key's value, or nothing if it is missing.
kvs_value() {
  aws cloudfront-keyvaluestore get-key --kvs-arn "$1" --key "$2" --query Value --output text 2>/dev/null || true
}

# kvs_put <store arn> <JSON list of {"Key","Value"}>: every key in one write, or none. The store's ETag guards
# against a write in between; on a clash it reads the ETag again and tries once more.
kvs_put() {
  local etag attempt
  for attempt in 1 2; do
    etag="$(aws cloudfront-keyvaluestore describe-key-value-store --kvs-arn "$1" --query ETag --output text)" \
      || return 1
    aws cloudfront-keyvaluestore update-keys --kvs-arn "$1" --if-match "$etag" --puts "$2" >/dev/null && return 0
    (( attempt == 1 )) && note "the store changed in between; trying again"
  done
  return 1
}

# EDGE_CLIENTS: the client IDs make shift and make rollback check the front door with.
EDGE_CLIENTS=20

# edge_mismatches <front door url> <route name> <weight> <curl args...>: sends the route's request once for each of
# shift-check-1 to shift-check-$EDGE_CLIENTS and prints how many did not answer 200 from the side the router's hash
# predicts at that weight (0: the nearest edge has the weight). One at a time: sent all at once they were a burst of
# 20 on the new side, which a small Lambda concurrency limit throttles (Phase 7 session).
edge_mismatches() {
  local url=$1 name=$2 weight=$3 i expected got bad=0
  shift 3
  for (( i = 1; i <= EDGE_CLIENTS; i++ )); do
    if (( $(client_bucket "shift-check-$i") < weight )); then expected=new; else expected=legacy; fi
    got="$(curl -s -o /dev/null --max-time 35 -w '%{http_code} %header{x-served-by}' "$@" \
      -H "X-Client-Id: shift-check-$i" "$url$(route_path "$name")" 2>/dev/null)" || true
    [[ "$got" == "200 $expected" ]] || bad=$((bad + 1))
  done
  echo "$bad"
}

# expected_new <weight>: how many of the check clients the router sends to new at that weight.
expected_new() {
  local i n=0
  for (( i = 1; i <= EDGE_CLIENTS; i++ )); do
    (( $(client_bucket "shift-check-$i") < $1 )) && n=$((n + 1))
  done
  echo "$n"
}

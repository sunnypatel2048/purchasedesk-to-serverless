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
  local instance=$1 sql=$2 out=$3 dir command_id status
  dir="$(mktemp -d)"
  {
    printf '%s\n' "\$file = Join-Path \$env:TEMP ('purchasedesk-' + [guid]::NewGuid() + '.sql')"
    printf '%s\n' "Set-Content -Path \$file -Encoding UTF8 -Value @'"
    cat "$sql"
    printf '%s\n' "'@"
    printf '%s\n' "sqlcmd -S localhost -E -b -d PurchaseDesk -f 65001 -h -1 -W -s '|' -i \$file"
    printf '%s\n' "\$code = \$LASTEXITCODE; Remove-Item \$file; exit \$code"
  } > "$dir/script.ps1"
  jq -n --rawfile script "$dir/script.ps1" '{commands: [$script]}' > "$dir/parameters.json"
  command_id="$(aws ssm send-command --region "$REGION" --instance-ids "$instance" \
    --document-name AWS-RunPowerShellScript --comment "${0##*/}" \
    --parameters "file://$dir/parameters.json" --query Command.CommandId --output text)" || { rm -rf "$dir"; return 1; }
  rm -rf "$dir"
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

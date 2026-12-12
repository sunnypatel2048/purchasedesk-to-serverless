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

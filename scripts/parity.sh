#!/usr/bin/env bash
# Parity against the deployed pair (Phase 6.4): every read golden request through the front door, forced to legacy
# and to new with the override header, and the answers compared under ADR-0009's rules.
#
#   make parity    (needs make up; uses the current AWS credentials; about a minute)
#
# Each request carries both credentials, as clients do during the transition: the legacy X-Api-Key and a Cognito
# token. Before comparing, one request checks that CloudFront hands the token to API Gateway (a GET's Authorization
# header is dropped unless the cache policy allows it). The checker is src/PurchaseDesk.ParityCheck; the credentials
# reach it as private files (scripts/lib.sh), never on a command line, and are never printed.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
log_to parity

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
api="$(tf_output api_endpoint)"
[[ -n "$url" && -n "$api" ]] || fail "No front door or new API in the Terraform outputs: run make up first."

# status <curl args...>: the HTTP status, retried while the new side wakes (5xx, or no answer) for up to 2 minutes.
status() {
  local code deadline=$(( $(date +%s) + 120 ))
  while true; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 35 "$@")" || code=000
    [[ "$code" =~ ^[1-4] ]] && { echo "$code"; return; }
    (( $(date +%s) < deadline )) || { echo "$code"; return; }
    sleep 5
  done
}

# Inside the credential wrappers nothing exits: each failure returns, so the wrappers still delete their files.
compare_both_sides() {
  step "Authorization through the front door"
  local direct via
  direct="$(status -H @"$TOKEN_HEADER" "$api/api/suppliers/1")"
  via="$(status -H @"$API_KEY_HEADER" -H @"$TOKEN_HEADER" -H @"$OVERRIDE_HEADER" -H 'X-Force-Origin: new' \
    "$url/api/suppliers/1")"
  note "with a token, direct to API Gateway: $direct; through the front door, forced to new: $via"
  if [[ "$direct" == "200" && "$via" == "401" ]]; then
    note "ERROR: CloudFront is not forwarding Authorization to API Gateway. The fix is a cache policy with"
    note "Authorization in its key (caching still off in practice) for the API behaviour."
    return 1
  fi
  [[ "$via" == "200" ]] || { note "ERROR: through the front door, forced to new, /api/suppliers/1 answered $via"; return 1; }

  step "Parity: read golden files through the front door, legacy against new (ADR-0009)"
  dotnet run --project "$ROOT/src/PurchaseDesk.ParityCheck" -c Release -- "$url" | sed 's/^/    /'
}

with_api_key with_token with_override compare_both_sides || fail "Parity failed (details above; full log in logs/)."
echo "================ make parity: done in $(elapsed) ================"

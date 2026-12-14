#!/usr/bin/env bash
# k6 load test through the front door, then the legacy server's own timings for the same window.
#
#   make load                        the legacy baseline: 1 min warm-up, then 10 requests/s for 5 min
#   make load PROFILE=step           10 rising to 60 requests/s over 6 min, to find where latency turns up
#   make load PROFILE=steady RATE=20 DURATION=10m
#
# k6 runs in Docker (image pinned below; k6 is not installed locally). The API key reaches it as a private file
# mounted read-only, never on a command line or in an environment variable. When the new API exists, a Cognito token
# goes the same way and every request carries both credentials, so requests the front door sends to new succeed.
# SUMMARY_NAME names k6's JSON summary in logs/ (make shift-load reads it). make cutover-load also sets NOTES (the
# tag on its orders), CUTOVER=1 and WRITE_LOG_NAME, a file in logs/ that gets one line per write. Each request's time is split in the
# report: the server's own duration (from the legacy app's log, fetched through Systems Manager) against what the
# client saw, the difference being the network from this machine plus CloudFront.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

PROFILE="${PROFILE:-baseline}"
K6_IMAGE="grafana/k6:2.4.0"
[[ "$PROFILE" =~ ^(baseline|step|steady)$ ]] || fail "PROFILE must be baseline, step or steady (got $PROFILE)."
log_to "load-$PROFILE"

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
docker info >/dev/null 2>&1 || fail "Docker is not running (k6 runs in a container)."
tf_init
url="$(tf_output front_door_url)"
[[ -n "$url" ]] || fail "The platform is not running. Run: make up"
instance="$(tf_output legacy_instance_id)"

stamp="$(date +%Y%m%d-%H%M%S)"
summary_name="${SUMMARY_NAME:-load-$PROFILE-$stamp.json}"
[[ "$summary_name" =~ ^[A-Za-z0-9._-]+\.json$ ]] || fail "SUMMARY_NAME is a file name ending in .json."
write_log="${WRITE_LOG_NAME:-}"
[[ -z "$write_log" || "$write_log" =~ ^[A-Za-z0-9._-]+\.log$ ]] || fail "WRITE_LOG_NAME is a file name ending in .log."
api="$(tf_output api_endpoint)"

step "k6 ($PROFILE) through $url"
start_utc="$(date -u '+%Y-%m-%d %H:%M:%S')"
# shellcheck disable=SC2317 # called through with_api_key
run_k6() {
  local -a token=() writes=()
  [[ -n "${TOKEN_HEADER:-}" ]] && token=(-v "$TOKEN_HEADER:/run/token:ro" -e TOKEN_FILE=/run/token)
  [[ -n "$write_log" ]] && writes=(--console-output "/out/$write_log")
  docker run --rm \
    -v "$ROOT/tests/load:/scripts:ro" \
    -v "$API_KEY_HEADER:/run/api-key:ro" \
    -v "$ROOT/logs:/out" \
    ${token[@]+"${token[@]}"} \
    -e BASE_URL="$url" -e KEY_FILE=/run/api-key -e PROFILE="$PROFILE" \
    -e RATE="${RATE:-10}" -e DURATION="${DURATION:-5m}" -e SUMMARY_FILE="/out/$summary_name" \
    -e NOTES="${NOTES:-}" -e CUTOVER="${CUTOVER:-}" -e WRITE_LOG="$([[ -n "$write_log" ]] && echo 1)" \
    "$K6_IMAGE" run --quiet ${writes[@]+"${writes[@]}"} /scripts/purchasedesk.js
}
k6_status=0
if [[ -n "$api" ]]; then
  with_api_key with_token run_k6 || k6_status=$?
else
  with_api_key run_k6 || k6_status=$?
fi
end_utc="$(date -u '+%Y-%m-%d %H:%M:%S')"
note "k6 exit code $k6_status (99 means a threshold failed); JSON summary: logs/$summary_name"

if [[ -n "$instance" ]]; then
  step "Server-side durations from the legacy app's own log, $start_utc to $end_utc UTC"
  # The app logs "<yyyy-MM-dd HH:mm:ss.fff> INFO <METHOD> <path> <status> <n>ms" in server time, which is UTC on EC2.
  ps_script="$(cat <<EOF
\$start = '$start_utc'; \$end = '$end_utc.999'
\$rows = foreach (\$line in Get-Content 'D:\\Logs\\PurchaseDesk\\app-*.log') {
  if (\$line.Length -lt 24) { continue }
  \$at = \$line.Substring(0, 23)
  if (\$at -lt \$start -or \$at -gt \$end) { continue }
  if (\$line -match ' INFO (\\S+) (\\S+) (\\d{3}) (\\d+)ms\$') {
    \$path = ((\$Matches[2] -split '\\?')[0]).ToLowerInvariant() -replace '/\\d+(?=/|\$)', '/:id'
    [pscustomobject]@{ Route = "\$(\$Matches[1]) \$path"; Ms = [int]\$Matches[4] }
  }
}
function Pct(\$sorted, \$q) { \$sorted[[math]::Max(0, [math]::Ceiling(\$q * \$sorted.Count) - 1)] }
\$all = @(\$rows | ForEach-Object Ms | Sort-Object)
if (\$all.Count -eq 0) { 'RESULT server requests=0'; exit 0 }
"RESULT server route='all routes' n=\$(\$all.Count) p50=\$(Pct \$all 0.5) p95=\$(Pct \$all 0.95) p99=\$(Pct \$all 0.99)"
foreach (\$g in (\$rows | Group-Object Route | Sort-Object Name)) {
  \$ms = @(\$g.Group | ForEach-Object Ms | Sort-Object)
  "RESULT server route='\$(\$g.Name)' n=\$(\$ms.Count) p50=\$(Pct \$ms 0.5) p95=\$(Pct \$ms 0.95) p99=\$(Pct \$ms 0.99)"
}
EOF
)"
  params="$(jq -n --arg s "$ps_script" '{commands: [$s]}')"
  command_id="$(aws ssm send-command --region "$REGION" --instance-ids "$instance" \
    --document-name AWS-RunPowerShellScript --comment "load test server timings" \
    --parameters "$params" --query Command.CommandId --output text)"
  aws ssm wait command-executed --region "$REGION" --command-id "$command_id" --instance-id "$instance" 2>/dev/null || true
  aws ssm get-command-invocation --region "$REGION" --command-id "$command_id" --instance-id "$instance" \
    --query StandardOutputContent --output text | grep '^RESULT' || note "no server timings returned"
fi

step "Done"
note "client-side percentiles: the k6 summary above; server-side: the RESULT server lines"
exit "$k6_status"

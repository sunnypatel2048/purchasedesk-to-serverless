#!/usr/bin/env bash
# The export function's file against the legacy program's, day by day (Phase 7.4): the same bytes, or it fails.
#
#   make export-check                            the two golden days, a day with no approvals, and today (UTC)
#   make export-check DAYS="2026-03-02 2026-03-03"
#
# For each day it runs the legacy program on the server with --date (as SYSTEM, through Systems Manager; a rerun
# overwrites that day's file on D:, as the program always has) and invokes the export function's live alias with
# {"date": "<day>"}, then compares the SHA-256 of the two files. On a difference it fetches both and prints the first
# line that differs. It also checks the schedule (01:30 UTC, input {}, the live alias) and invokes the function once
# with {}, which must export yesterday in UTC.
#
# Today's orders keep changing while load runs: run it with no load, after replication has caught up (make up
# prints the lag).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

days="${DAYS:-2026-01-14 2026-05-27 2001-01-01 $(date -u +%Y-%m-%d)}"
for day in $days; do
  [[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || fail "DAYS holds dates as yyyy-mm-dd (got $day)."
done
log_to export-check

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
function="$(tf_output export_function_name)"
bucket="$(tf_output export_bucket)"
schedule="$(tf_output export_schedule_name)"
instance="$(tf_output legacy_instance_id)"
[[ -n "$function" && -n "$bucket" && -n "$schedule" ]] || fail "No export function in the Terraform outputs: run make up first."
[[ -n "$instance" ]] || fail "No legacy server in the Terraform outputs: run make up first."

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
failures=0

step "The schedule"
aws scheduler get-schedule --region "$REGION" --name "$schedule" --output json > "$dir/schedule.json"
jq -r '"    \(.ScheduleExpression) \(.ScheduleExpressionTimezone) \(.State), input \(.Target.Input), target ...\(.Target.Arn | split(":") | .[-2:] | join(":"))"' \
  "$dir/schedule.json"
if jq -e '.ScheduleExpression == "cron(30 1 * * ? *)" and .ScheduleExpressionTimezone == "UTC" and .State == "ENABLED"
          and .Target.Input == "{}" and (.Target.Arn | endswith(":live"))' "$dir/schedule.json" >/dev/null; then
  echo "RESULT export-schedule expression=cron(30 1 * * ? *) timezone=UTC input={} target=live status=PASS"
else
  echo "RESULT export-schedule status=FAIL"
  failures=$((failures + 1))
fi

# ---------------------------------------------------------------- legacy: one run per day, on the server

step "The legacy program, with --date, on the server"
ps_days=""
for day in $days; do ps_days+="${ps_days:+, }'$day'"; done
{
  echo "\$days = @($ps_days)"
  cat <<'PS'
$exe = 'C:\purchasedesk\export\PurchaseDesk.Export.exe'
foreach ($day in $days) {
    & $exe --date $day | Out-Null
    if ($LASTEXITCODE -ne 0) { "LEGACY $day exit=$LASTEXITCODE"; continue }
    $file = 'D:\Exports\PurchaseDesk\approved-orders-' + $day.Replace('-', '') + '.csv'
    $bytes = [IO.File]::ReadAllBytes($file)
    $text = [Text.Encoding]::GetEncoding(1252).GetString($bytes)
    $rows = ([regex]::Matches($text, "`r`n")).Count - 1
    $sha = (Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant()
    "LEGACY $day rows=$rows bytes=$($bytes.Length) sha256=$sha"
}
PS
} > "$dir/legacy.ps1"
legacy_powershell "$instance" "$dir/legacy.ps1" "$dir/legacy.txt" || fail "The legacy program did not run (details above)."
sed 's/^/    /' "$dir/legacy.txt"

# ---------------------------------------------------------------- new: one invoke per day, then compare

# invoke <payload> <output>: the live alias, synchronously (an Aurora resume can take 15 s, the export up to 120 s).
invoke() {
  local error
  error="$(aws lambda invoke --region "$REGION" --function-name "$function" --qualifier live \
    --cli-binary-format raw-in-base64-out --cli-read-timeout 150 --payload "$1" "$2" \
    --query FunctionError --output text)"
  [[ "$error" == "None" ]] || { echo "    the function failed ($error): $(cat "$2")"; return 1; }
}

# first_difference <day> <S3 key>: both files, and the first line that differs (with its line ending shown).
first_difference() {
  local day=$1 key=$2
  aws s3 cp --region "$REGION" --only-show-errors "s3://$bucket/$key" "$dir/new.csv"
  printf '%s\n' "[Convert]::ToBase64String([IO.File]::ReadAllBytes('D:\\Exports\\PurchaseDesk\\approved-orders-${day//-/}.csv'))" \
    > "$dir/fetch.ps1"
  legacy_powershell "$instance" "$dir/fetch.ps1" "$dir/legacy.b64" || return 0
  base64 -d < "$dir/legacy.b64" > "$dir/legacy.csv" 2>/dev/null \
    || { echo "    (the legacy file is too large to fetch through Systems Manager)"; return 0; }
  python3 - "$dir/legacy.csv" "$dir/new.csv" <<'PY'
import sys
legacy, new = (open(p, 'rb').read().split(b'\n') for p in sys.argv[1:3])
for i in range(max(len(legacy), len(new))):
    a = legacy[i] if i < len(legacy) else b'<none>'
    b = new[i] if i < len(new) else b'<none>'
    if a != b:
        print(f'    line {i + 1} differs:\n      legacy: {a!r}\n      new:    {b!r}')
        break
PY
}

step "The export function, with {\"date\": ...}, compared with legacy"
matched=0
for day in $days; do
  if ! invoke "{\"date\":\"$day\"}" "$dir/new.json"; then
    echo "RESULT export day=$day status=FAIL"
    failures=$((failures + 1))
    continue
  fi
  read -r new_rows new_bytes new_sha key < <(jq -r '"\(.rows) \(.bytes) \(.sha256) \(.key)"' "$dir/new.json")
  legacy="$(grep "^LEGACY $day " "$dir/legacy.txt" || true)"
  legacy_rows="$(sed -n 's/.* rows=\([0-9-]*\).*/\1/p' <<<"$legacy")"
  legacy_bytes="$(sed -n 's/.* bytes=\([0-9]*\).*/\1/p' <<<"$legacy")"
  legacy_sha="$(sed -n 's/.* sha256=\([0-9a-f]*\).*/\1/p' <<<"$legacy")"
  status=FAIL
  [[ -n "$legacy_sha" && "$new_sha" == "$legacy_sha" ]] && status=PASS
  echo "RESULT export day=$day rows=$new_rows/${legacy_rows:-?} bytes=$new_bytes/${legacy_bytes:-?}" \
    "sha256=${new_sha:0:12}/${legacy_sha:0:12} status=$status"
  if [[ "$status" == PASS ]]; then
    matched=$((matched + 1))
  else
    failures=$((failures + 1))
    [[ -n "$legacy_sha" ]] && first_difference "$day" "$key"
  fi
done

step "The function with {}, as the schedule sends it"
yesterday="$(date -u -v-1d +%Y-%m-%d 2>/dev/null || date -u -d yesterday +%Y-%m-%d)"
if invoke '{}' "$dir/default.json" && [[ "$(jq -r .day "$dir/default.json")" == "$yesterday" ]] \
   && aws s3api head-object --region "$REGION" --bucket "$bucket" --key "$(jq -r .key "$dir/default.json")" >/dev/null; then
  echo "RESULT export-default day=$yesterday key=$(jq -r .key "$dir/default.json") status=PASS"
else
  echo "RESULT export-default expected=$yesterday got=$(jq -r '.day // "none"' "$dir/default.json" 2>/dev/null) status=FAIL"
  failures=$((failures + 1))
fi

count="$(wc -w <<<"$days" | tr -d ' ')"
if (( failures == 0 )); then
  echo "RESULT export-check days=$count matched=$matched status=PASS"
else
  echo "RESULT export-check days=$count matched=$matched failures=$failures status=FAIL"
  fail "The export does not match legacy, or a check failed (details above)."
fi
echo "================ make export-check: done in $(elapsed) ================"

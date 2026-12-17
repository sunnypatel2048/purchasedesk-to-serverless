#!/usr/bin/env bash
# Test scripts/cost.sh without AWS: a fake aws command on the PATH answers Cost Explorer from fixtures written here
# and logs each request. Takes seconds.
#
#   make cost-test    (CI runs it on every pull request that touches the scripts)
#
# 1. The month so far: services by cost, usage before credits, credits, billed, the last day with data, one request.
# 2. A failed request fails the run instead of reading as $0.
# 3. FROM and TO: every usage type gets its label (legacy, serverless, migration, persistent, other), summed over
#    the days, with its rate; one request, for usage only, with Cost Explorer's exclusive end.
# 4. Not settled yet, or a day with no data: status=INCOMPLETE, and the missing day is named, not counted as free.
# 5. Refusals, before any request: TO without FROM, a malformed day, FROM after TO, TO after today.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export STATE="$work/state"
mkdir -p "$STATE"

# The fake: logs every call's arguments, one per line after a "call" line, then answers from $STATE/answer.json.
# FAKE_CE=fail makes Cost Explorer refuse.
cat > "$work/bin/aws" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
{ echo call; printf '%s\n' "$@"; } >> "$STATE/calls"
[[ "${FAKE_CE:-}" == fail ]] && { echo "An error occurred (AccessDeniedException)" >&2; exit 254; }
cat "$STATE/answer.json"
SH
chmod +x "$work/bin/aws"

# group <service> <second key> <usd> [quantity unit]
group() {
  local qty=""
  [[ $# -ge 5 ]] && qty=",\"UsageQuantity\":{\"Amount\":\"$4\",\"Unit\":\"$5\"}"
  printf '{"Keys":["%s","%s"],"Metrics":{"UnblendedCost":{"Amount":"%s","Unit":"USD"}%s}}' "$1" "$2" "$3" "$qty"
}
# day <date> <next date> [group...]: one day of a DAILY answer.
day() {
  local start=$1 end=$2; shift 2
  local IFS=,
  printf '{"TimePeriod":{"Start":"%s","End":"%s"},"Total":{},"Groups":[%s],"Estimated":true}' "$start" "$end" "$*"
}
answer() { local IFS=,; printf '{"ResultsByTime":[%s]}' "$*" > "$STATE/answer.json"; }

failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }
expect() { # expect <what> <test...>
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
has() { grep -qF -- "$1" <<<"$output"; }
lacks() { ! grep -qF -- "$1" <<<"$output"; }
calls() { grep -c '^call$' "$STATE/calls" || true; }
asked() { grep -qxF -- "$1" "$STATE/calls"; }

cost() { # cost [VAR=value...]: run it at 2026-12-18 15:00 UTC
  : > "$STATE/calls"
  output="$(env PATH="$work/bin:$PATH" COST_NOW=1797606000 "$@" "$ROOT/scripts/cost.sh" 2>&1)" && status=0 || status=$?
}

# ---------------------------------------------------------------- 1. the month so far
echo "1. The month so far"
answer \
  "$(day 2026-12-01 2026-12-02 "$(group 'Amazon Relational Database Service' Usage 1.2345)" \
    "$(group 'AWS Lambda' Usage 0.004)" "$(group 'Amazon Relational Database Service' Credit -1.2345)")" \
  "$(day 2026-12-02 2026-12-03 "$(group 'Amazon Elastic Compute Cloud - Compute' Usage 0.50)" \
    "$(group 'Amazon Relational Database Service' Usage 0.10)")" \
  "$(day 2026-12-03 2026-12-04)"
cost
expect "it passes" test "$status" -eq 0
expect "services by cost, before credits; under half a cent left out" \
  test "$(grep -E '^  \$[0-9]' <<<"$output" | head -2 | tr '\t' ' ' | tr '\n' '|')" \
  == "  \$1.33 Amazon Relational Database Service|  \$0.5 Amazon Elastic Compute Cloud - Compute|"
expect "Lambda's \$0.004 is not listed" lacks "AWS Lambda"
expect "usage, credits and billed" \
  has "RESULT cost from=2026-12-01 usage=1.84 credits=-1.23 billed=0.6 last_day=2026-12-02"
expect "the last day with data, not the last day asked for" has "has data through 2026-12-02"
expect "one request" test "$(calls)" -eq 1
expect "from the first of the month to tomorrow (Cost Explorer's end is exclusive)" \
  asked "Start=2026-12-01,End=2026-12-19"
expect "grouped by service and record type" asked "Type=DIMENSION,Key=RECORD_TYPE"

# ---------------------------------------------------------------- 2. a failed request
echo "2. A failed request"
cost FAKE_CE=fail
expect "it fails" test "$status" -ne 0
expect "and says nothing is known" has "nothing is known about this month's cost"
expect "no total is printed" lacks "Usage before credits"

# ---------------------------------------------------------------- 3. by usage type
echo "3. FROM and TO, by usage type"
EC2='Amazon Elastic Compute Cloud - Compute'
RDS='Amazon Relational Database Service'
S3='Amazon Simple Storage Service'
answer \
  "$(day 2026-12-16 2026-12-17 \
    "$(group "$EC2" BoxUsage:t3.medium 0.18 3 Hrs)" \
    "$(group 'Amazon Virtual Private Cloud' USE1-VpcEndpoint-Hours 0.06 6 Hrs)" \
    "$(group 'EC2 - Other' EBS:VolumeUsage.gp3 0.02 0.25 GB-Month)" \
    "$(group "$RDS" Aurora:ServerlessV2Usage 0.60 5 ACU-Hr)" \
    "$(group 'Amazon API Gateway' USE1-ApiGatewayHttpRequest 0.03 30000 Requests)" \
    "$(group "$S3" Requests-Tier1 0.004 800 Requests)" \
    "$(group 'Amazon CloudFront' KeyValueStore-APIOperations 0.40 400 'API Requests')" \
    "$(group 'AWS Database Migration Service' InstanceUsg:dms.t3.small 0.0744 2 Hrs)" \
    "$(group "$RDS" USE1-RDS:Data-API-Usage 0.002 2000 Requests)" \
    "$(group 'EC2 - Other' EBS:SnapshotUsage 0.05 1 GB-Month)" \
    "$(group "$S3" TimedStorage-ByteHrs 0.001 0.05 GB-Month)" \
    "$(group 'Amazon EC2 Container Registry (ECR)' TimedStorage-ByteHrs 0.003 0.03 GB-Month)" \
    "$(group 'Amazon Bedrock' USE1-InputTokenCount 0.01 1000 Tokens)" \
    "$(group 'Amazon DynamoDB' ReadRequestUnits 0.0001 400 ReadRequestUnits)")" \
  "$(day 2026-12-17 2026-12-18 \
    "$(group "$EC2" BoxUsage:t3.medium 0.06 1 Hrs)" \
    "$(group "$RDS" Aurora:ServerlessV2Usage 0.12 1 ACU-Hr)")"
cost FROM=2026-12-16 TO=2026-12-17 COST_NOW=1797724800
line() { grep -F -- ": $1" <<<"$output" | head -1 | awk '{print $1}'; }
expect "it passes" test "$status" -eq 0
expect "the Windows server, its endpoints and its disk are legacy" \
  test "$(line BoxUsage:t3.medium) $(line USE1-VpcEndpoint-Hours) $(line EBS:VolumeUsage.gp3)" == "legacy legacy legacy"
expect "Aurora, API Gateway and S3 requests are serverless" \
  test "$(line Aurora:ServerlessV2Usage) $(line USE1-ApiGatewayHttpRequest) $(line Requests-Tier1)" \
  == "serverless serverless serverless"
expect "KeyValueStore API calls, DMS and the Data API are migration" \
  test "$(line KeyValueStore-APIOperations) $(line InstanceUsg:dms.t3.small) $(line USE1-RDS:Data-API-Usage)" \
  == "migration migration migration"
expect "the image snapshot and S3 storage are persistent" \
  test "$(line EBS:SnapshotUsage) $(grep -F "$S3: TimedStorage" <<<"$output" | awk '{print $1}')" \
  == "persistent persistent"
expect "ECR and a service the table does not know are other" \
  test "$(grep -F '(ECR): TimedStorage' <<<"$output" | awk '{print $1}') $(line USE1-InputTokenCount)" == "other other"
expect "summed over both days, with the rate: 4 hours at \$0.06" \
  has "legacy        \$0.240           4.000 Hrs              \$0.06"
expect "per-request rates per million" has "\$1.00 per million    Amazon API Gateway"
expect "a line under \$0.0005 is folded into a count" has "(1 more lines under \$0.0005)"
expect "within a part, by cost: Aurora before API Gateway" \
  test "$(grep -nF ': Aurora:ServerlessV2Usage' <<<"$output" | cut -d: -f1)" \
  -lt "$(grep -nF ': USE1-ApiGatewayHttpRequest' <<<"$output" | cut -d: -f1)"
expect "the parts in order: legacy, serverless, migration, persistent, other" \
  test "$(grep -E '^  [a-z]+ +\$' <<<"$output" | awk '{print $1}' | uniq | tr '\n' ' ')" \
  == "legacy serverless migration persistent other "
expect "each day's total" has "2026-12-17  \$0.180  (2 usage types)"
expect "the totals" has "RESULT cost from=2026-12-16 to=2026-12-17 legacy=0.320 serverless=0.754 migration=0.476"
expect "  and the rest" has "persistent=0.051 other=0.013 total=1.614 days_without_data=0 settled=yes status=PASS"
expect "one request" test "$(calls)" -eq 1
expect "to the day after TO (Cost Explorer's end is exclusive)" asked "Start=2026-12-16,End=2026-12-18"
expect "usage only: no credits, refunds or tax" asked '{"Dimensions":{"Key":"RECORD_TYPE","Values":["Usage"]}}'
expect "by usage type" asked "Type=DIMENSION,Key=USAGE_TYPE"
expect "with quantities" asked "UsageQuantity"
cost FROM=2026-12-16 COST_NOW=1797724800
expect "FROM alone is one day" asked "Start=2026-12-16,End=2026-12-17"

# ---------------------------------------------------------------- 4. not settled, or no data
echo "4. Not settled yet, or a day with no data"
cost FROM=2026-12-16 TO=2026-12-17 COST_NOW=1797724799
expect "a second before TO is 48 hours old: INCOMPLETE" has "settled=no status=INCOMPLETE"
expect "and it says why" has "2026-12-17 is not settled"
answer "$(day 2026-12-16 2026-12-17 "$(group "$EC2" BoxUsage:t3.medium 0.06 1 Hrs)")" "$(day 2026-12-17 2026-12-18)"
cost FROM=2026-12-16 TO=2026-12-17 COST_NOW=1797724800
expect "a day with no data is named" has "2026-12-17  no data yet"
expect "and makes it INCOMPLETE even when settled" has "days_without_data=1 settled=yes status=INCOMPLETE"
cost FROM=2026-12-16 TO=2026-12-17 COST_NOW=1797724800 FAKE_CE=fail
expect "a failed request fails, with no RESULT" \
  test "$status" -ne 0 -a "$(grep -c '^RESULT' <<<"$output" || true)" -eq 0

# ---------------------------------------------------------------- 5. refusals
echo "5. Refusals, before any request"
refused() { # refused <what> <message> <VAR=value...>
  local what=$1 message=$2; shift 2
  cost "$@"
  expect "$what" test "$status" -ne 0 -a "$(calls)" -eq 0
  expect "  says so" has "$message"
}
refused "TO without FROM" "TO needs FROM" TO=2026-12-16
refused "a malformed day" "FROM and TO are days" FROM=2026-12-1
refused "FROM after TO" "is after TO" FROM=2026-12-17 TO=2026-12-16
refused "TO after today" "is after today" FROM=2026-12-18 TO=2026-12-19

echo
if (( failures > 0 )); then
  echo "make cost-test: $failures failed"
  exit 1
fi
echo "make cost-test: all passed"

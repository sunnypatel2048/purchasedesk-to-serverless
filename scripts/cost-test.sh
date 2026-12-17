#!/usr/bin/env bash
# Test scripts/cost.sh without AWS: a fake aws command on the PATH answers Cost Explorer from fixtures written here
# and logs each request. Takes seconds.
#
#   make cost-test    (CI runs it on every pull request that touches the scripts)
#
# 1. The month so far: services by cost, usage before credits, credits, billed, the last day with data, one request.
# 2. A failed request fails the run instead of reading as $0.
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
expect "usage, credits and billed" has "RESULT cost from=2026-12-01 usage=1.84 credits=-1.23 billed=0.6 last_day=2026-12-02"
expect "the last day with data, not the last day asked for" has "has data through 2026-12-02"
expect "one request" test "$(calls)" -eq 1
expect "from the first of the month to tomorrow (Cost Explorer's end is exclusive)" asked "Start=2026-12-01,End=2026-12-19"
expect "grouped by service and record type" asked "Type=DIMENSION,Key=RECORD_TYPE"

# ---------------------------------------------------------------- 2. a failed request
echo "2. A failed request"
cost FAKE_CE=fail
expect "it fails" test "$status" -ne 0
expect "and says nothing is known" has "nothing is known about this month's cost"
expect "no total is printed" lacks "Usage before credits"

echo
if (( failures > 0 )); then
  echo "make cost-test: $failures failed"
  exit 1
fi
echo "make cost-test: all passed"

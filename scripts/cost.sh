#!/usr/bin/env bash
# What the account has spent, from Cost Explorer. Each Cost Explorer request costs $0.01; each run makes one.
#
#   scripts/cost.sh    (or: make cost)    this month so far, by service
#
# Shows usage before credits: an account with AWS credits is billed $0, which says nothing about what the project
# costs. Cost Explorer can lag a day or two, and a missing day looks exactly like a free one, so it also prints the
# last day it has any data for. The account is shared with another project, whose services show here too.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

# COST_NOW (epoch seconds) stands in for the clock in scripts/cost-test.sh.
now="${COST_NOW:-$(date +%s)}"
day_of() { date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d; } # macOS or GNU date

today="$(day_of "$now")"
tomorrow="$(day_of $((now + 86400)))"
start="${today%-*}-01"

json="$(aws ce get-cost-and-usage --time-period Start="$start",End="$tomorrow" --granularity DAILY \
  --metrics UnblendedCost --group-by Type=DIMENSION,Key=SERVICE Type=DIMENSION,Key=RECORD_TYPE \
  --output json)" || fail "Cost Explorer did not answer (above); nothing is known about this month's cost."

jq -r --arg start "$start" '
  def r2: . * 100 | round / 100;
  ([.ResultsByTime[] | select(.Groups | length > 0) | .TimePeriod.Start] | last // "none") as $last
  | [.ResultsByTime[].Groups[]
    | {service: .Keys[0], type: .Keys[1], usd: (.Metrics.UnblendedCost.Amount | tonumber)}]
  | (map(select(.type != "Credit" and .type != "Refund"))) as $usage
  | (map(select(.type == "Credit" or .type == "Refund")) | map(.usd) | add // 0) as $credits
  | ($usage | map(.usd) | add // 0) as $total
  | ($usage | group_by(.service) | map({service: .[0].service, usd: (map(.usd) | add)})
      | map(select(.usd >= 0.005)) | sort_by(-.usd)
      | .[] | "  $\(.usd | r2)\t\(.service)"),
    "  ----",
    "  $\($total | r2)\tUsage before credits, \($start) to today",
    "  $\($credits | r2)\tCredits and refunds",
    "  $\(($total + $credits) | r2)\tBilled",
    "  (Cost Explorer has data through \($last); it can lag a day or two, and the last two days can still change)",
    "RESULT cost from=\($start) usage=\($total | r2) credits=\($credits | r2) billed=\(($total + $credits) | r2) last_day=\($last)"
' <<<"$json"

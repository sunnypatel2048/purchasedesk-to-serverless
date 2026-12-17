#!/usr/bin/env bash
# What the account has spent, from Cost Explorer. Each Cost Explorer request costs $0.01; each run makes one.
#
#   scripts/cost.sh                               (or: make cost)    this month so far, by service
#   FROM=2026-12-16 TO=2026-12-17 scripts/cost.sh (or: make cost FROM=... TO=...)
#       those days (UTC, both included) by usage type, each line labelled with the part of the system it pays for,
#       with its quantity and its rate (cost / quantity)
#
# Shows usage before credits: an account with AWS credits is billed $0, which says nothing about what the project
# costs. Cost Explorer can lag a day or two, and a missing day looks exactly like a free one, so it also prints the
# last day it has any data for. The account is shared with another project, whose services show here too.
#
# By usage type, the labels are (the table is `part` below):
#   legacy      the Windows server, its disk and its two interface endpoints: billed by the hour, busy or idle
#   serverless  Aurora, the functions, API Gateway, CloudFront, Cognito, DynamoDB and the rest of the new system
#   migration   DMS, KeyValueStore API calls and the RDS Data API: the scripts that move the system, not either one
#   persistent  the Windows image's snapshot and S3 storage, kept between sessions
#   other       another project's services (ECR, Glue, SQS), tax, and anything the table does not know
# Only usage counts there (no credits, refunds or tax). A day counts as settled 48 hours after it ends (UTC): until
# then Cost Explorer can still add to it. The RESULT line says status=INCOMPLETE while the last day is not settled
# or any day has no data.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

# COST_NOW (epoch seconds) stands in for the clock in scripts/cost-test.sh.
now="${COST_NOW:-$(date +%s)}"
FROM="${FROM:-}"
TO="${TO:-}"
day_of() { date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d; } # macOS or GNU date
epoch_of() { date -u -j -f '%Y-%m-%d %H:%M:%S' "$1 00:00:00" +%s 2>/dev/null || date -u -d "$1" +%s; }
today="$(day_of "$now")"

month_so_far() {
  local start="${today%-*}-01" json
  json="$(aws ce get-cost-and-usage --time-period Start="$start",End="$(day_of $((now + 86400)))" \
    --granularity DAILY --metrics UnblendedCost \
    --group-by Type=DIMENSION,Key=SERVICE Type=DIMENSION,Key=RECORD_TYPE --output json)" \
    || fail "Cost Explorer did not answer (above); nothing is known about this month's cost."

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
      "RESULT cost from=\($start) usage=\($total | r2) credits=\($credits | r2)"
        + " billed=\(($total + $credits) | r2) last_day=\($last)"
  ' <<<"$json"
}

by_usage_type() {
  local date_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}$' end settled json lines
  [[ -n "$FROM" ]] || fail "TO needs FROM: make cost FROM=YYYY-MM-DD [TO=YYYY-MM-DD]"
  [[ -n "$TO" ]] || TO="$FROM"
  [[ "$FROM" =~ $date_re && "$TO" =~ $date_re ]] || fail "FROM and TO are days: YYYY-MM-DD (got '$FROM' and '$TO')"
  [[ ! "$FROM" > "$TO" ]] || fail "FROM ($FROM) is after TO ($TO)"
  [[ ! "$TO" > "$today" ]] || fail "TO ($TO) is after today ($today, UTC)"
  end="$(day_of $(( $(epoch_of "$TO") + 86400 )))"  # Cost Explorer's end is exclusive
  settled=yes
  (( now >= $(epoch_of "$TO") + 3 * 86400 )) || settled=no

  json="$(aws ce get-cost-and-usage --time-period Start="$FROM",End="$end" --granularity DAILY \
    --metrics UnblendedCost UsageQuantity \
    --group-by Type=DIMENSION,Key=SERVICE Type=DIMENSION,Key=USAGE_TYPE \
    --filter '{"Dimensions":{"Key":"RECORD_TYPE","Values":["Usage"]}}' --output json)" \
    || fail "Cost Explorer did not answer (above); nothing is known about these days' cost."

  lines="$(jq -r '
    def part($s; $u):
      if ($s | test("Container Registry|^AWS Glue$|Simple Queue Service|^Tax$")) then "other"
      elif $s == "AWS Database Migration Service" or ($u | test("KeyValueStore-APIOperations|Data-API-Usage"))
        then "migration"
      elif ($s == "Amazon Simple Storage Service" and ($u | test("TimedStorage|Bucket-Hrs")))
        or ($s == "EC2 - Other" and ($u | test("SnapshotUsage"))) then "persistent"
      elif $s == "Amazon Elastic Compute Cloud - Compute" or $s == "EC2 - Other" or $s == "Amazon Virtual Private Cloud"
        then "legacy"
      elif ($s | test("^(Amazon Relational Database Service|AWS Lambda|Amazon API Gateway|Amazon CloudFront"
        + "|Amazon Cognito|Amazon DynamoDB|AWS X-Ray|AmazonCloudWatch|Amazon Simple Notification Service"
        + "|Amazon Simple Storage Service|AWS Key Management Service|AWS Secrets Manager)$|EventBridge"))
        then "serverless"
      else "other" end;
    def rank: {legacy: 1, serverless: 2, migration: 3, persistent: 4, other: 5}[.];
    (.ResultsByTime[] | ([.Groups[].Metrics.UnblendedCost.Amount | tonumber] | add // 0) as $day
      | "D\t\(.TimePeriod.Start)\t\($day)\t\(.Groups | length)"),
    ([.ResultsByTime[].Groups[]
      | {s: .Keys[0], u: .Keys[1], usd: (.Metrics.UnblendedCost.Amount | tonumber),
         qty: (.Metrics.UsageQuantity.Amount | tonumber), unit: .Metrics.UsageQuantity.Unit}]
      | group_by([.s, .u])
      | map(.[0] + {usd: (map(.usd) | add), qty: (map(.qty) | add)} | . + {part: part(.s; .u)})
      | sort_by([(.part | rank), -.usd]) | .[]
      | "L\t\(.part)\t\(.s)\t\(.u)\t\(.usd)\t\(.qty)\t\(.unit)")
  ' <<<"$json")" || fail "Cost Explorer's answer could not be read (above)."

  printf '\n==> Cost Explorer, %s to %s (UTC), usage before credits and tax, by usage type\n' "$FROM" "$TO"
  awk -F'\t' -v from="$FROM" -v to="$TO" -v settled="$settled" '
    function usd(x) { return sprintf("$%.3f", x) }
    function small_lines() {
      if (small > 0) printf "  %-10s  %8s  (%d more lines under $0.0005)\n", prev, usd(small_usd), small
      small = 0; small_usd = 0
    }
    $1 == "D" {
      if ($4 + 0 == 0) { printf "    %s  no data yet\n", $2; missing++ }
      else printf "    %s  %s  (%d usage types)\n", $2, usd($3), $4
      next
    }
    $1 == "L" {
      if (!header++) printf "\n  %-10s  %8s  %14s %-16s %-20s %s\n", "label", "cost", "quantity", "unit", "rate",
        "service: usage type"
      if ($2 != prev) { small_lines(); prev = $2 }
      total[$2] += $5; all += $5
      if ($5 < 0.0005) { small++; small_usd += $5; next }
      # Per-request prices read better per million.
      if ($6 <= 0) rate = "-"
      else if ($5 / $6 < 0.001) rate = sprintf("$%.2f per million", $5 / $6 * 1000000)
      else rate = sprintf("$%.5g", $5 / $6)
      printf "  %-10s  %8s  %14.3f %-16s %-20s %s: %s\n", $2, usd($5), $6, $7, rate, $3, $4
    }
    END {
      small_lines()
      print "  ----"
      split("legacy serverless migration persistent other", order, " ")
      for (i = 1; i <= 5; i++) printf "  %8s  %s\n", usd(total[order[i]]), order[i]
      printf "  %8s  total, %s to %s\n", usd(all), from, to
      status = "PASS"
      if (missing) {
        printf "  (%d day(s) with no data yet: the totals leave them out)\n", missing
        status = "INCOMPLETE"
      }
      if (settled != "yes") {
        printf "  (%s is not settled: Cost Explorer can add to a day for about 48 hours after it ends)\n", to
        status = "INCOMPLETE"
      }
      printf "RESULT cost from=%s to=%s legacy=%.3f serverless=%.3f migration=%.3f persistent=%.3f other=%.3f",
        from, to, total["legacy"], total["serverless"], total["migration"], total["persistent"], total["other"]
      printf " total=%.3f days_without_data=%d settled=%s status=%s\n", all, missing, settled, status
    }' <<<"$lines"
}

if [[ -z "$FROM" && -z "$TO" ]]; then month_so_far; else by_usage_type; fi

#!/usr/bin/env bash
# Cold starts of the new read functions (Phase 6.6), as Lambda reports them: with SnapStart off, the init duration;
# with it on, the restore duration. Run it once in each mode:
#
#   make coldstart                                       (SnapStart off, the default)
#   TF_VAR_app_snapstart=true make up && make coldstart  (SnapStart on: publishes new versions with snapshots)
#
# For each function: publish a fresh version (with SnapStart, Lambda snapshots it first), wake Aurora through the
# version the live alias is on, then point live at the fresh version and send a burst of BURST concurrent requests
# (default 5) straight to API Gateway with a Cognito token. The fresh version has no environments, and a cold first
# request is busy for seconds, so each request of the burst starts one: a cold start. (Against a warm environment a
# burst is no test: each request takes a few milliseconds, and one environment answers them all in turn.) Lambda's
# platform.report records from the fresh version's log streams (system log level INFO) give the figures: cold start =
# init (or restore) + the first request's duration, which includes opening the first database connection. Then live
# goes back and the fresh version is deleted, so Terraform finds nothing changed. The token never appears on a command
# line or in the output.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
log_to coldstart

burst="${BURST:-5}"
[[ "$burst" =~ ^[1-9][0-9]?$ ]] || fail "BURST is a number from 1 to 99."

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
api="$(tf_output api_endpoint)"
functions="$("${TF_PLATFORM[@]}" output -json app_function_names 2>/dev/null | jq -r '.[]' || true)"
[[ -n "$api" && -n "$functions" ]] || fail "No new API in the Terraform outputs: run make up first."

# Each environment of a burst counts against the account's concurrency; a new account's limit can be as low as 10.
unreserved="$(aws lambda get-account-settings --region "$REGION" \
  --query AccountLimit.UnreservedConcurrentExecutions --output text)"
if (( burst > unreserved )); then
  note "BURST $burst is above the account's unreserved concurrency ($unreserved); using $unreserved"
  burst=$unreserved
fi

# path <function name>: a request that reads the database, as clients' requests do.
path() {
  case "$1" in
    *-suppliers-read) echo "/api/suppliers/1" ;;
    *-orders-read) echo "/api/purchase-orders/4" ;;
    *) return 1 ;;
  esac
}

# live <function name>: the version the live alias points at.
live() {
  aws lambda get-alias --region "$REGION" --function-name "$1" --name live --query FunctionVersion --output text
}

# point_live <function name> <version>
point_live() {
  aws lambda update-alias --region "$REGION" --function-name "$1" --name live --function-version "$2" >/dev/null
}

# mode <function name> <version>: snapstart when the version has a snapshot, managed otherwise.
mode() {
  local status
  status="$(aws lambda get-function-configuration --region "$REGION" --function-name "$1" --qualifier "$2" \
    --query SnapStart.OptimizationStatus --output text)"
  [[ "$status" == "On" ]] && echo snapstart || echo managed
}

# fresh_version <function name>: publishes the function again as a new version, waits until it is ready (with
# SnapStart, its snapshot taken) and prints its number. Lambda publishes only a change, so $LATEST's description
# changes for the publish and is put back.
fresh_version() {
  local description version
  description="$(aws lambda get-function-configuration --region "$REGION" --function-name "$1" \
    --query Description --output text)"
  aws lambda update-function-configuration --region "$REGION" --function-name "$1" \
    --description "$description (make coldstart)" >/dev/null
  aws lambda wait function-updated-v2 --region "$REGION" --function-name "$1"
  version="$(aws lambda publish-version --region "$REGION" --function-name "$1" --description "make coldstart" \
    --query Version --output text)"
  aws lambda update-function-configuration --region "$REGION" --function-name "$1" \
    --description "$description" >/dev/null
  aws lambda wait function-updated-v2 --region "$REGION" --function-name "$1"
  aws lambda wait published-version-active --region "$REGION" --function-name "$1" --qualifier "$version"
  echo "$version"
}

# put_back <function name> <version live was on> <fresh version>: live back where Terraform left it, and the fresh
# version deleted.
put_back() {
  point_live "$1" "$2" || note "ERROR: could not point $1's live alias back at version $2"
  aws lambda delete-function --region "$REGION" --function-name "$1" --qualifier "$3" >/dev/null \
    || note "ERROR: could not delete version $3 of $1"
}

# reports <function name> <version> <start ms>: the version's platform.report records since then, one JSON object a
# line. Lambda names each log stream <date>/<function>[<version>]<environment id>.
reports() {
  aws logs filter-log-events --region "$REGION" --log-group-name "/aws/lambda/$1" --start-time "$3" \
    --log-stream-name-prefix "$(date -u +%Y/%m/%d)/$1[$2]" \
    --filter-pattern '{ $.type = "platform.report" }' --query 'events[].message' --output json \
    | jq -c '.[] | fromjson | .record'
}

# Inside the token wrapper nothing exits: each failure returns, so the wrapper still deletes its file.
measure() {
  local f p m url code start dir i deadline count original fresh failures=0
  local -a args
  for f in $functions; do
    p="$(path "$f")" || { note "ERROR: no request defined for $f"; return 1; }
    url="$api$p"
    original="$(live "$f")"
    step "$f: a fresh version to measure (with SnapStart, Lambda snapshots it first)"
    fresh="$(fresh_version "$f")" && [[ "$fresh" =~ ^[0-9]+$ ]] \
      || { note "ERROR: could not publish a fresh version of $f (live is still on $original)"; return 1; }
    m="$(mode "$f" "$fresh")"
    note "version $fresh ($m); live stays on version $original until the burst"

    # Aurora may be paused (about 15 s to resume); that wait is not a cold start, so it happens first, through the
    # version live is still on.
    step "$f: wake Aurora, then $burst concurrent requests to $p on version $fresh"
    deadline=$(( $(date +%s) + 120 ))
    until code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 35 -H @"$TOKEN_HEADER" "$url")" \
      && [[ "$code" == "200" ]]; do
      if (( $(date +%s) >= deadline )); then
        note "ERROR: $p answered ${code:-nothing} for 2 minutes"
        put_back "$f" "$original" "$fresh"
        return 1
      fi
      sleep 5
    done
    point_live "$f" "$fresh" || { put_back "$f" "$original" "$fresh"; return 1; }
    sleep 3
    start=$(( ($(date +%s) - 1) * 1000 ))

    args=()
    for (( i = 0; i < burst; i++ )); do args+=(-o /dev/null "$url"); done
    dir="$(mktemp -d)"
    curl -s --parallel --parallel-immediate --parallel-max "$burst" --max-time 35 -H @"$TOKEN_HEADER" \
      -w '%{http_code} %{time_total}\n' "${args[@]}" > "$dir/client" || true
    point_live "$f" "$original" || note "ERROR: could not point $f's live alias back at version $original"
    if [[ "$(grep -c '^200 ' "$dir/client")" != "$burst" ]]; then
      note "ERROR: not every request answered 200: $(cut -d' ' -f1 "$dir/client" | sort | uniq -c | xargs)"
      failures=$((failures + 1))
    fi

    # Logs arrive within seconds, sometimes a minute or more.
    deadline=$(( $(date +%s) + 180 ))
    while true; do
      reports "$f" "$fresh" "$start" > "$dir/reports" || : > "$dir/reports"
      count="$(wc -l < "$dir/reports" | tr -d ' ')"
      (( count >= burst )) && break
      (( $(date +%s) < deadline )) || { note "only $count of $burst reports arrived; using those"; break; }
      sleep 10
    done

    jq -rs --arg f "${f#"$PROJECT"-}" --arg mode "$m" --arg version "$fresh" --rawfile client "$dir/client" '
      def p50: sort | .[((length + 1) / 2 | floor) - 1];
      def ms: if . == null then "none" else round | tostring end;
      ($client | split("\n") | map(select(length > 0) | split(" ") | .[1] | tonumber * 1000)) as $c
      | map(.metrics) as $all
      | map(.metrics | select(.initDurationMs != null or .restoreDurationMs != null)) as $cold
      | ($cold | map(.initDurationMs // .restoreDurationMs)) as $startup
      | (if $mode == "snapstart" then "restore" else "init" end) as $kind
      | "RESULT coldstart function=\($f) mode=\($mode) version=\($version) requests=\($c | length) reports=\($all | length)"
        + " cold_starts=\($cold | length)"
        + " \($kind)_ms_p50=\($startup | if length > 0 then p50 else null end | ms)"
        + " \($kind)_ms_max=\($startup | max | ms)"
        + " first_duration_ms_p50=\($cold | map(.durationMs) | if length > 0 then p50 else null end | ms)"
        + " cold_total_ms_p50=\($cold | map((.initDurationMs // .restoreDurationMs) + .durationMs)
            | if length > 0 then p50 else null end | ms)"
        + " cold_total_ms_max=\($cold | map((.initDurationMs // .restoreDurationMs) + .durationMs) | max | ms)"
        + " client_ms_p50=\($c | if length > 0 then p50 else null end | ms) client_ms_max=\($c | max | ms)"
        + " status=\(if ($cold | length) > 0 then "PASS" else "FAIL" end)"
    ' "$dir/reports" | tee "$dir/result" | sed 's/^/    /'
    grep -q 'status=PASS' "$dir/result" || { note "ERROR: no cold start in the burst's reports"; failures=$((failures + 1)); }
    rm -rf "$dir"
    aws lambda delete-function --region "$REGION" --function-name "$f" --qualifier "$fresh" >/dev/null \
      || note "ERROR: could not delete version $fresh of $f"
  done
  (( failures == 0 ))
}

with_token measure || fail "Cold start measurement failed (details above; full log in logs/)."
echo "================ make coldstart: done in $(elapsed) ================"

#!/usr/bin/env bash
# Move the read routes while k6 runs through the front door (Phase 7): failed requests during the shift (target 0)
# and latency per side.
#
#   make shift-load                         STEPS="10 50 100": every read route to 10%, then 50%, then 100%
#   make shift-load STEPS="50 rollback"     the rollback rehearsal: to 50%, then make rollback
#   make shift-load RATE=20                 requests a second (default 10, the legacy baseline's rate)
#
# It starts only from all-legacy (every read weight 0). One k6 run (make load, steady profile) covers 2 minutes of
# warm-up, a 4-minute slot per step and a minute more. Each step runs at the start of its slot (make shift
# ROUTE=reads PCT=<n>, or make rollback), returns once the nearest edge server has applied it, and the rest of the
# slot is load at the new weight. k6's own output goes to its log (logs/load-steady-*.log); this prints each step's
# RESULT line, then one RESULT line from k6's summary.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

steps="${STEPS:-10 50 100}"
rate="${RATE:-10}"
[[ -n "${steps// /}" ]] || fail "STEPS is empty."
for s in $steps; do
  [[ "$s" == rollback || "$s" =~ ^(100|[1-9]?[0-9])$ ]] || fail "STEPS holds weights from 0 to 100 and rollback (got $s)."
done
[[ "$rate" =~ ^[1-9][0-9]?$ ]] || fail "RATE is 1 to 99 requests a second."
log_to shift-load

WARMUP=120
SLOT=240
count="$(wc -w <<<"$steps" | tr -d ' ')"
minutes=$(( (WARMUP + count * SLOT) / 60 + 1 ))

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
docker info >/dev/null 2>&1 || fail "Docker is not running (k6 runs in a container)."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
api="$(tf_output api_endpoint)"
[[ -n "$url" && -n "$kvs" && -n "$api" ]] || fail "No front door or new API in the Terraform outputs: run make up first."

step "Every read route starts at legacy"
for name in $READ_ROUTE_NAMES; do
  weight="$(kvs_value "$kvs" "weight:$(route_key "$name")")"
  [[ "$weight" == "0" ]] || fail "$name is at ${weight:-missing}: run make rollback first, so the run starts from legacy."
done
note "all four read weights are 0"

summary="shift-load-$(date +%Y%m%d-%H%M%S).json"
step "k6: $rate requests a second for $minutes minutes; steps at 2m, then every 4m: $steps"
PROFILE=steady RATE="$rate" DURATION="${minutes}m" SUMMARY_NAME="$summary" "$ROOT/scripts/load-test.sh" \
  >/dev/null 2>&1 &
k6_pid=$!
started=$(date +%s)

i=0
failed_steps=0
for s in $steps; do
  wait_until=$(( started + WARMUP + i * SLOT ))
  now=$(date +%s)
  (( wait_until > now )) && sleep $(( wait_until - now ))
  i=$((i + 1))
  if [[ "$s" == rollback ]]; then
    step "Step $i of $count: make rollback"
    out="$("$ROOT/scripts/rollback.sh" 2>&1)" && status=0 || status=$?
  else
    step "Step $i of $count: make shift ROUTE=reads PCT=$s"
    out="$(ROUTE=reads PCT="$s" "$ROOT/scripts/shift.sh" 2>&1)" && status=0 || status=$?
  fi
  grep -E '^(RESULT|ERROR)' <<<"$out" | sed 's/^/    /' || true
  if (( status != 0 )); then
    failed_steps=$((failed_steps + 1))
    note "ERROR: the step failed (its log is in logs/); no more steps. k6 runs to its end; make rollback if needed."
    break
  fi
done

step "Waiting for k6 to finish"
k6_status=0
wait "$k6_pid" || k6_status=$?
file="$ROOT/logs/$summary"
[[ -s "$file" ]] || fail "k6 wrote no summary (exit code $k6_status); see logs/load-steady-*.log."

# A failed request is a failed check: not 2xx, not a 409, and not the write freeze's 503 with Retry-After. k6's
# http_req_failed counts every 503 as expected (for the freeze), so a throttled Lambda's 503 would not show there.
# Here $f.passes are the failed requests. Latency trends are in milliseconds.
jq -r --arg steps "${steps// /,}" --argjson failed_steps "$failed_steps" '
  def ms: if . == null then "none" else round | tostring end;
  .metrics as $m
  | ($m["checks{phase:measure}"].values // {passes: 0, fails: 0} | {passes: .fails, fails: .passes}) as $f
  | ($m["latency_legacy{phase:measure}"].values // {}) as $legacy
  | ($m["latency_new{phase:measure}"].values // {}) as $new
  | ($m.requests_unknown.values.count // 0) as $unknown
  | "RESULT shift-load steps=\($steps) requests=\($f.passes + $f.fails) failed=\($f.passes)"
    + " failed_pct=\(if ($f.passes + $f.fails) > 0 then ($f.passes * 10000 / ($f.passes + $f.fails) | round) / 100 else 0 end)"
    + " legacy_n=\($legacy.count // 0) legacy_p50=\($legacy.med | ms) legacy_p95=\($legacy["p(95)"] | ms)"
    + " new_n=\($new.count // 0) new_p50=\($new.med | ms) new_p95=\($new["p(95)"] | ms) unknown_n=\($unknown)"
    + " status=\(if $f.passes == 0 and $failed_steps == 0 then "PASS" else "FAIL" end)"
' "$file" | tee "$file.result" | sed 's/^/    /'
note "per route and side: the k6 summary in logs/load-steady-*.log; JSON: logs/$summary"
grep -q 'status=PASS' "$file.result" || fail "Failed requests during the shift, or a step failed (details above)."
rm -f "$file.result"
echo "================ make shift-load: done in $(elapsed) ================"

#!/usr/bin/env bash
# The whole migration as one command, under load (Phase 9.3): from a fresh make up to a platform with no legacy side.
#
#   make migrate             RATE=10 requests a second (the legacy baseline's rate) through every loaded stage
#
# It runs the commands earlier phases built, in order, and stops at the first that fails:
#   1. make parity          every read golden request, legacy against new: nothing moves if they differ
#   2. make export-check    the export function's file against the legacy program's (it needs legacy, and no load)
#   3. make shift-load      every read route to 10%, 50%, then 100%, under k6
#   4. make cutover-load    the write cutover under k6, and every acknowledged order counted in Aurora
#   5. make decommission    under k6 too: every request answered while the legacy side is removed
# Then, whether or not a stage failed:
#   6. alarms and Aurora    no project alarm may have gone into ALARM since the run started (a normal migration keeps
#                           them quiet, ADR-0017); Aurora's highest capacity and the minutes it spent at its maximum
#                           are reported, not judged
# Each loaded stage runs its own k6, so there are a few seconds to a minute without load between them (make
# cutover-load's analysis needs a k6 run of its own). Each stage's output is shown in full and its RESULT line
# repeated in the summary, ending with one RESULT migrate line.
#
# Safe to rerun: it starts at the first stage not done yet, judged from the front door's weights and whether the
# legacy server is gone. Reads at 100 means stages 1 to 3 are done; writes at 100 means stage 4 is; a decommission
# already started is finished without load. Weights part-way, or writes frozen, and it refuses. Uses the current AWS
# credentials.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

rate="${RATE:-10}"
[[ "$rate" =~ ^[1-9][0-9]?$ ]] || fail "RATE is 1 to 99 requests a second."
log_to migrate
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

WARMUP=60          # seconds of load before the decommission starts
LOAD_MINUTES=20    # k6 during the decommission: it took 11m50s and 11m54s in the Phase 9 sessions

# ---------------------------------------------------------------- where to start

step "Preconditions and where to start"
aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."
tf_init
url="$(tf_output front_door_url)"
kvs="$(tf_output front_door_key_value_store_arn)"
[[ -n "$url" && -n "$kvs" && -n "$(tf_output api_endpoint)" ]] \
  || fail "No front door or new API in the Terraform outputs: run make up first."

# weights <keys...>: sets WEIGHTS to one word for the keys' weights: 0, 100, or mixed. A missing write weight is
# legacy's (0).
weights() {
  local key value
  WEIGHTS=""
  for key in "$@"; do
    value="$(kvs_value "$kvs" "weight:$key")"
    value="${value:-0}"
    note "$key: $value"
    if [[ -z "$WEIGHTS" || "$WEIGHTS" == "$value" ]]; then WEIGHTS="$value"; else WEIGHTS=mixed; fi
  done
  [[ "$WEIGHTS" == 0 || "$WEIGHTS" == 100 ]] || WEIGHTS=mixed
}

retired=no
if legacy_retired; then
  retired=yes
  first=5
  note "the legacy server is gone: a decommission has started, so only stage 5 is left"
else
  read_keys=()
  for name in $READ_ROUTE_NAMES; do read_keys+=("$(route_key "$name")"); done
  weights "${read_keys[@]}"
  reads="$WEIGHTS"
  # shellcheck disable=SC2086 # the keys hold no spaces
  weights $WRITE_ROUTE_KEYS
  writes="$WEIGHTS"
  frozen="$(kvs_value "$kvs" writes-frozen)"
  note "reads: $reads, writes: $writes, writes-frozen: ${frozen:-missing}"
  [[ "$frozen" != "true" ]] \
    || fail "Writes are frozen: a cutover stopped part-way. make cutover finishes it, or make rollback undoes it."
  case "$reads/$writes" in
    0/0) first=1 ;;
    100/0) first=4 ;;
    100/100) first=5 ;;
    *) fail "The routes are part-way (reads $reads, writes $writes): make rollback, then make migrate." ;;
  esac
fi
(( first == 1 )) || note "starting at stage $first: the stages before it are done"
[[ "$retired" == yes ]] || docker info >/dev/null 2>&1 || fail "Docker is not running (k6 runs in a container)."

# ---------------------------------------------------------------- the stages

run_started=$(date +%s)

summary=()   # one line per stage: name, outcome, time, RESULT line
failed_stage=""

# run_stage <number> <name> <RESULT prefix> <command...>: runs a stage with its output shown indented, and records
# its outcome and its own RESULT line (the last that starts with the prefix).
run_stage() {
  local number=$1 name=$2 prefix=$3 out status started result
  shift 3
  out="$tmp/$name.out"
  if (( number < first )); then
    summary+=("$(printf '%-2s %-14s %-8s %7s  %s' "$number" "$name" skipped - "(done before)")")
    return 0
  fi
  step "Stage $number of 5: $name"
  started=$(date +%s)
  { "$@" 2>&1 && echo 0 > "$tmp/status" || echo $? > "$tmp/status"; } | tee "$out" | sed 's/^/    /'
  status="$(cat "$tmp/status")"
  result="$(grep -E "^[[:space:]]*$prefix" "$out" | tail -1 | sed 's/^[[:space:]]*//' || true)"
  summary+=("$(printf '%-2s %-14s %-8s %7s  %s' "$number" "$name" "$( (( status == 0 )) && echo PASS || echo FAIL)" \
    "$(( $(date +%s) - started ))s" "${result:-no RESULT line}")")
  (( status == 0 )) || { failed_stage="$name"; return 1; }
}

# decommission_under_load: make decommission while k6 runs through the front door. Every request must be answered
# (no failed check) and by new: nothing reaches legacy after the cutover. Prints RESULT decommission-load.
decommission_under_load() {
  local stamp k6_summary k6_pid k6_started status=0 ended covered
  if legacy_retired; then
    note "a decommission has already started: finishing it without load"
    "$ROOT/scripts/decommission.sh" || status=$?
    echo "RESULT decommission-load load=none status=$( (( status == 0 )) && echo PASS || echo FAIL)"
    return "$status"
  fi
  stamp="$(date +%Y%m%d-%H%M%S)"
  k6_summary="migrate-decommission-$stamp.json"
  note "k6: $rate requests a second for ${LOAD_MINUTES}m, orders tagged 'k6 decommission $stamp'; make decommission at ${WARMUP}s"
  # load-test.sh fetches the legacy server's log at the end, which fails once the server is gone: only k6's summary
  # is used here.
  PROFILE=steady RATE="$rate" DURATION="${LOAD_MINUTES}m" SUMMARY_NAME="$k6_summary" \
    NOTES="k6 decommission $stamp" CUTOVER='' WRITE_LOG_NAME='' "$ROOT/scripts/load-test.sh" >/dev/null 2>&1 &
  k6_pid=$!
  k6_started=$(date +%s)
  sleep "$WARMUP"
  "$ROOT/scripts/decommission.sh" || status=$?
  ended=$(date +%s)
  (( ended <= k6_started + LOAD_MINUTES * 60 )) && covered=yes || covered=no
  note "waiting for k6 to finish"
  wait "$k6_pid" || true
  if [[ ! -s "$ROOT/logs/$k6_summary" ]]; then
    echo "RESULT decommission-load k6=no-summary status=FAIL"
    return 1
  fi
  jq -r --argjson status "$status" --arg covered "$covered" '
    def ms: if . == null then "none" else round | tostring end;
    .metrics as $m
    | ($m["checks{phase:measure}"].values // {passes: 0, fails: 0}) as $c
    | ($m["latency_legacy{phase:measure}"].values.count // 0) as $legacy
    | "RESULT decommission-load requests=\($c.passes + $c.fails) failed=\($c.fails) legacy_n=\($legacy)"
      + " new_n=\($m["latency_new{phase:measure}"].values.count // 0)"
      + " new_p95=\($m["latency_new{phase:measure}"].values["p(95)"] | ms)"
      + " unknown_n=\($m.requests_unknown.values.count // 0) covered=\($covered)"
      + " status=\(if $status == 0 and $c.fails == 0 and $legacy == 0 then "PASS" else "FAIL" end)"
  ' "$ROOT/logs/$k6_summary" | tee "$tmp/decommission-load"
  note "k6's JSON summary: logs/$k6_summary"
  grep -q 'status=PASS' "$tmp/decommission-load"
}

# run_stages: every stage in order, stopping at the first that fails (run_stage records which).
run_stages() {
  run_stage 1 parity "RESULT parity compared=" "$ROOT/scripts/parity.sh" || return
  run_stage 2 export-check "RESULT export-check " env DAYS='' "$ROOT/scripts/export-check.sh" || return
  run_stage 3 shift-load "RESULT shift-load " env STEPS="10 50 100" RATE="$rate" "$ROOT/scripts/shift-load.sh" \
    || return
  run_stage 4 cutover-load "RESULT cutover-load " env ABORT='' RATE="$rate" "$ROOT/scripts/cutover-load.sh" || return
  run_stage 5 decommission "RESULT decommission-load " decommission_under_load
}
run_stages || true

# ---------------------------------------------------------------- alarms and Aurora

step "6. Alarms and Aurora capacity during this run"
# Every state change to ALARM since the run started, including alarms the decommission has since deleted.
alarms_fired=unknown
if fired="$(aws cloudwatch describe-alarm-history --region "$REGION" --history-item-type StateUpdate \
  --start-date "$run_started" \
  --query "AlarmHistoryItems[?starts_with(AlarmName, '$PROJECT-') && contains(HistorySummary, 'to ALARM')].[Timestamp,AlarmName]" \
  --output text)"; then
  fired="$(grep -v '^None$' <<<"$fired" | sed '/^[[:space:]]*$/d' || true)"
  alarms_fired=0
  if [[ -n "$fired" ]]; then
    alarms_fired="$(wc -l <<<"$fired" | tr -d ' ')"
    while IFS=$'\t' read -r at name; do note "ALARM: $name at $at"; done <<<"$fired"
  fi
else
  note "ERROR: could not read the alarm history"
fi
note "alarms that went into ALARM: $alarms_fired"
echo "RESULT migrate-alarms fired=$alarms_fired status=$([[ "$alarms_fired" == 0 ]] && echo PASS || echo FAIL)"

# Aurora's capacity a minute at a time: the evidence for its maximum (2 ACU since Phase 5).
cluster="$(tf_output database_cluster_arn)"
cluster="${cluster##*:}"
cap="$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$cluster" \
  --query 'DBClusters[0].ServerlessV2ScalingConfiguration.MaxCapacity' --output text 2>/dev/null)" || cap=""
acu="$(aws cloudwatch get-metric-statistics --region "$REGION" --namespace AWS/RDS \
  --metric-name ServerlessDatabaseCapacity --dimensions Name=DBClusterIdentifier,Value="$cluster" \
  --start-time "$run_started" --end-time "$(date +%s)" --period 60 --statistics Maximum \
  --query 'Datapoints[].Maximum' --output text 2>/dev/null)" || acu=""
read -r aurora_max aurora_cap aurora_at_cap < <(awk -v cap="$cap" '
  BEGIN { c = (cap ~ /^[0-9.]+$/) ? cap + 0 : 0 }
  { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9.]+$/) { n++; if ($i + 0 > m) m = $i + 0; if (c > 0 && $i + 0 >= c) at++ } }
  END { printf "%s %s %d\n", n ? sprintf("%g", m) : "none", c ? sprintf("%g", c) : "unknown", at }' <<<"$acu")
note "Aurora: highest $aurora_max ACU, maximum $aurora_cap; minutes at the maximum: $aurora_at_cap"
echo "RESULT migrate-aurora max_acu=$aurora_max cap_acu=$aurora_cap minutes_at_cap=$aurora_at_cap"

# ---------------------------------------------------------------- summary

step "Summary"
for line in "${summary[@]}"; do note "$line"; done
ran=0
skipped=0
for line in "${summary[@]}"; do
  if [[ "$line" == *" skipped "* ]]; then skipped=$((skipped + 1)); else ran=$((ran + 1)); fi
done
checks="alarms_fired=$alarms_fired aurora_max_acu=$aurora_max aurora_minutes_at_cap=$aurora_at_cap"
[[ -n "$failed_stage" || "$alarms_fired" == 0 ]] || failed_stage=alarms
if [[ -n "$failed_stage" ]]; then
  echo "RESULT migrate first=$first ran=$ran skipped=$skipped $checks failed=$failed_stage status=FAIL"
  case "$failed_stage" in
    parity|export-check) note "Nothing has moved: every route is still at legacy. Fix the difference, then make migrate." ;;
    shift-load) note "make status shows the read weights; make rollback returns every route to legacy, then make migrate." ;;
    cutover-load) note "If the cutover switched, writes are on new and make migrate goes on with the decommission;" \
      "if it stopped before the switch, make rollback, then make migrate." ;;
    decommission) note "There is no going back now: make migrate again finishes the decommission (safe to rerun)." ;;
    alarms) note "Every stage passed, but an alarm fired (above): a normal migration keeps them quiet (ADR-0017)." \
      "Its history: aws cloudwatch describe-alarm-history --alarm-name <name>." ;;
  esac
  fail "make migrate failed at $failed_stage (its full output is above, and in its own log in logs/)."
fi
echo "RESULT migrate first=$first ran=$ran skipped=$skipped $checks status=PASS"
echo "================ make migrate: done in $(elapsed) ================"

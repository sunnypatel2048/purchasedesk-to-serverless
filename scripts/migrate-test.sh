#!/usr/bin/env bash
# Test scripts/migrate.sh without AWS: fake stage scripts (parity, export-check, shift-load, cutover-load,
# decommission, load-test) and fake aws, terraform and docker commands, with a state directory standing in for the
# front door's weights and the Terraform state. Takes seconds.
#
#   make migrate-test    (CI runs it on every pull request that touches the scripts)
#
# 1. From a fresh make up every stage runs, in order, with its settings, and the decommission runs under k6.
# 2. A stage that fails stops the run, and the next steps for that stage are printed.
# 3. A rerun starts at the first stage not done: reads at 100, writes at 100, or a decommission already started.
# 4. It refuses, running nothing, when the routes are part-way, writes are frozen, Docker is not running or RATE is
#    wrong.
# 5. The decommission fails if k6 saw a failed request, a request reached legacy, or k6 wrote no summary.
# 6. An alarm that went into ALARM during the run fails it, even when every stage passed, and so does an alarm
#    history it cannot read. Aurora's highest capacity and its minutes at the maximum are reported.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/scripts" "$work/repo/infra/bootstrap"
: > "$work/repo/infra/bootstrap/backend.hcl"
cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/migrate.sh" "$work/repo/scripts/"

# ---------------------------------------------------------------- the fakes
# State, in $STATE: kvs (key<TAB>value lines), tfstate (addresses), events (what ran, in order).
# FAKE_FAIL=<stage> makes that stage fail; FAKE_K6="<failed> <legacy>" sets what k6 saw during the decommission
# (default "0 0"), and FAKE_K6=none writes no summary; FAKE_DOCKER=down stops Docker. $STATE/alarms holds the
# alarm history's ALARM changes (time<TAB>name), or "error" when it cannot be read; $STATE/acu the capacity a minute.

cat > "$work/bin/terraform" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" init "*) ;;
  *" output "*) printf 'fake-%s' "${*: -1}" ;;
  *" state list "*) cat "$STATE/tfstate" ;;
  *) echo "fake terraform: unexpected: $*" >&2; exit 1 ;;
esac
SH

cat > "$work/bin/aws" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
arg() { local want=$1; shift; while (( $# )); do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
case "$1 $2" in
  "sts get-caller-identity") echo '{}' ;;
  "cloudwatch describe-alarm-history")
    query="$(arg --query "$@")"
    [[ "$query" == *"starts_with(AlarmName, 'purchasedesk-')"* && "$query" == *"'to ALARM'"* \
      && "$(arg --history-item-type "$@")" == StateUpdate && -n "$(arg --start-date "$@")" ]] \
      || { echo "fake aws: unexpected alarm history query: $*" >&2; exit 1; }
    [[ "$(cat "$STATE/alarms")" != error ]] || { echo "AccessDenied" >&2; exit 254; }
    cat "$STATE/alarms" ;;
  "rds describe-db-clusters") echo 2.0 ;;
  "cloudwatch get-metric-statistics") cat "$STATE/acu" ;;
  "cloudfront-keyvaluestore get-key")
    awk -F'\t' -v k="$(arg --key "$@")" '$1 == k { print $2; found = 1 } END { exit !found }' "$STATE/kvs" \
      || { echo "ResourceNotFound" >&2; exit 254; } ;;
  *) echo "fake aws: unexpected: $*" >&2; exit 1 ;;
esac
SH

cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
[[ "${FAKE_DOCKER:-up}" == up ]]
SH

cat > "$work/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $1" >> "$STATE/events"
SH

# The stages: each logs what it was run with, does what the real one leaves behind, and prints a RESULT line.
stage() { # stage <name> <what it does when it passes>
  cat > "$work/repo/scripts/$1.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
echo "$1 \$(env | grep -E '^(DAYS|STEPS|RATE|ABORT)=' | sort | tr '\n' ' ')" | sed 's/ *\$//' >> "\$STATE/events"
if [[ "\${FAKE_FAIL:-}" == "$1" ]]; then echo "RESULT $1 status=FAIL"; exit 1; fi
set_weights() { local key; for key in "\$@"; do printf '%s\t100\n' "weight:\$key" >> "\$STATE/kvs"; done; }
$2
SH
}
READS="GET:/api/suppliers GET:/api/suppliers/{id} GET:/api/purchase-orders GET:/api/purchase-orders/{id}"
WRITES="POST:/api/purchase-orders POST:/api/purchase-orders/{id}/approve POST:/api/purchase-orders/{id}/reject"
stage parity 'echo "    RESULT parity file=a.json legacy=200 new=200 status=PASS"; echo "    RESULT parity compared=12 equal=12 status=PASS"'
stage export-check 'echo "RESULT export-check days=4 matched=4 status=PASS"'
stage shift-load "set_weights $READS; echo 'RESULT shift-load steps=10,50,100 failed=0 status=PASS'"
stage cutover-load "set_weights $WRITES; echo 'RESULT cutover-load freeze_s=150 failed_checks=0 status=PASS'"
# shellcheck disable=SC2016 # expanded when the fake stage runs
stage decommission 'grep -vxF "module.legacy[0].aws_instance.legacy" "$STATE/tfstate" > "$STATE/t" || true
mv "$STATE/t" "$STATE/tfstate"; echo "RESULT decommission removed=30 status=PASS"'
cat > "$work/repo/scripts/load-test.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "load-test PROFILE=$PROFILE RATE=$RATE DURATION=$DURATION NOTES=${NOTES%% 2*}" >> "$STATE/events"
[[ "${FAKE_K6:-}" == none ]] && exit 1
read -r failed legacy <<<"${FAKE_K6:-0 0}"
mkdir -p "$(dirname "$0")/../logs"
jq -n --argjson f "$failed" --argjson l "$legacy" '{metrics: {
  "checks{phase:measure}": {values: {passes: 1000, fails: $f}},
  "latency_new{phase:measure}": {values: {count: 1000, "p(95)": 61.4}},
  "latency_legacy{phase:measure}": {values: {count: $l}}}}' > "$(dirname "$0")/../logs/$SUMMARY_NAME"
exit 99
SH
chmod +x "$work/bin/"* "$work/repo/scripts/"*.sh

# ---------------------------------------------------------------- running it

failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }
expect() { # expect <what> <test...>
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
has() { grep -qF -- "$1" <<<"$output"; }
ran() { grep -q -- "^$1" "$STATE/events"; }
ran_exactly() { [[ "$(grep -v '^sleep' "$STATE/events" | cut -d' ' -f1 | tr '\n' ' ')" == "$1 " ]]; }
nothing_ran() { [[ ! -s "$STATE/events" ]]; }

# fresh <read weight> <write weight> [frozen] [retired]: a new state directory; by default, just after make up.
fresh() {
  local key
  STATE="$(mktemp -d "$work/state.XXXX")"
  export STATE
  rm -rf "$work/repo/logs"
  : > "$STATE/events"
  : > "$STATE/kvs"
  : > "$STATE/alarms"
  printf '1.0\t2.0\t1.5\t2.0\n' > "$STATE/acu"
  for key in $READS; do printf 'weight:%s\t%s\n' "$key" "${1:-0}" >> "$STATE/kvs"; done
  if [[ "${2:-0}" != none ]]; then
    for key in $WRITES; do printf 'weight:%s\t%s\n' "$key" "${2:-0}" >> "$STATE/kvs"; done
  fi
  [[ -n "${3:-}" ]] && printf 'writes-frozen\t%s\n' "$3" >> "$STATE/kvs"
  printf '%s\n' 'module.edge[0].aws_cloudfront_distribution.this' > "$STATE/tfstate"
  [[ "${4:-}" == retired ]] || printf '%s\n' 'module.legacy[0].aws_instance.legacy' >> "$STATE/tfstate"
}
migrate() { output="$(PATH="$work/bin:$PATH" "$work/repo/scripts/migrate.sh" 2>&1)" && status=0 || status=$?; }

echo "1. From a fresh make up"
fresh 0 none
migrate
expect "it passes" [ "$status" = 0 ]
expect "every stage ran, in order, with k6 started before the decommission" \
  ran_exactly "parity export-check shift-load cutover-load load-test decommission"
expect "export-check ran with its default days" ran "export-check DAYS=$"
expect "shift-load moved reads to 10, 50 and 100 at 10 a second" ran "shift-load RATE=10 STEPS=10 50 100$"
expect "cutover-load ran the cutover, not the abort" ran "cutover-load ABORT= RATE=10$"
expect "k6 ran 20 minutes around the decommission, orders tagged" \
  ran "load-test PROFILE=steady RATE=10 DURATION=20m NOTES=k6 decommission$"
expect "the decommission started after a minute of load" grep -qxF "sleep 60" "$STATE/events"
expect "each stage's RESULT line is in the summary" \
  has "1  parity         PASS"
expect "parity's summary is its last line, not a file's" has "RESULT parity compared=12 equal=12 status=PASS"
expect "the decommission's line comes from k6" \
  has "RESULT decommission-load requests=1000 failed=0 legacy_n=0 new_n=1000 new_p95=61 unknown_n=0 covered=yes status=PASS"
expect "Aurora's capacity is reported" has "RESULT migrate-aurora max_acu=2 cap_acu=2 minutes_at_cap=2"
expect "one RESULT migrate line" \
  has "RESULT migrate first=1 ran=5 skipped=0 alarms_fired=0 aurora_max_acu=2 aurora_minutes_at_cap=2 status=PASS"
fresh 0 0
RATE=20 migrate
# shellcheck disable=SC2016 # expanded by the inner bash
expect "RATE reaches every loaded stage" \
  bash -c 'grep -q "^shift-load RATE=20" "$STATE/events" && grep -q "^cutover-load ABORT= RATE=20" "$STATE/events" &&
    grep -q "^load-test PROFILE=steady RATE=20" "$STATE/events"'

echo "2. A stage that fails stops the run"
for case in "parity:Nothing has moved" "export-check:Nothing has moved" "shift-load:make rollback returns" \
  "cutover-load:If the cutover switched" "decommission:no going back"; do
  name="${case%%:*}"
  fresh 0 0
  FAKE_FAIL="$name" migrate
  expect "$name: it fails" [ "$status" = 1 ]
  expect "$name: nothing after it ran" bash -c "! tail -1 \"\$STATE/events\" | grep -qv '^$name'"
  expect "$name: the summary names it" has "failed=$name status=FAIL"
  expect "$name: what to do next" has "${case#*:}"
done

echo "3. A rerun starts where the last one stopped"
fresh 100 0
migrate
expect "reads at 100: stages 1 to 3 skipped" ran_exactly "cutover-load load-test decommission"
expect "reads at 100: the summary says so" has "RESULT migrate first=4 ran=2 skipped=3 alarms_fired=0"
expect "reads at 100: skipped stages are listed" has "3  shift-load     skipped"
fresh 100 100
migrate
expect "writes at 100: only the decommission, under load" ran_exactly "load-test decommission"
fresh 100 100 false retired
migrate
expect "a decommission already started: finished without load" ran_exactly "decommission"
expect "a decommission already started: it passes" [ "$status" = 0 ]
expect "a decommission already started: no load in its RESULT line" has "RESULT decommission-load load=none status=PASS"

echo "4. Refusals run nothing"
fresh 50 0
migrate
expect "reads part-way: refused" has "The routes are part-way (reads mixed, writes 0)"
expect "reads part-way: nothing ran" nothing_ran
fresh 100 0 true
migrate
expect "writes frozen: refused" has "Writes are frozen"
expect "writes frozen: nothing ran" nothing_ran
fresh 0 0
FAKE_DOCKER=down migrate
expect "no Docker: refused" has "Docker is not running"
expect "no Docker: nothing ran" nothing_ran
fresh 100 100 false retired
FAKE_DOCKER=down migrate
expect "no Docker, nothing left to load: it still finishes the decommission" [ "$status" = 0 ]
fresh 0 0
RATE=0 migrate
expect "RATE=0: refused" has "RATE is 1 to 99"
expect "RATE=0: nothing ran" nothing_ran

echo "5. The decommission under load"
fresh 100 100
FAKE_K6="3 0" migrate
expect "a failed request fails it" has "failed=3 legacy_n=0"
expect "a failed request fails the run" has "failed=decommission status=FAIL"
fresh 100 100
FAKE_K6="0 2" migrate
expect "a request answered by legacy fails it" has "legacy_n=2 new_n=1000 new_p95=61 unknown_n=0 covered=yes status=FAIL"
fresh 100 100
FAKE_K6=none migrate
expect "no k6 summary fails it" has "RESULT decommission-load k6=no-summary status=FAIL"

echo "6. Alarms and Aurora"
fresh 0 0
printf '2026-12-16T21:31:40Z\tpurchasedesk-front-door-5xx\n' > "$STATE/alarms"
migrate
expect "an alarm that fired fails the run" [ "$status" = 1 ]
expect "the alarm is named" has "ALARM: purchasedesk-front-door-5xx at 2026-12-16T21:31:40Z"
expect "the summary says why" has "alarms_fired=1 aurora_max_acu=2 aurora_minutes_at_cap=2 failed=alarms status=FAIL"
expect "every stage still ran" ran_exactly "parity export-check shift-load cutover-load load-test decommission"
fresh 0 0
echo error > "$STATE/alarms"
migrate
expect "an alarm history it cannot read fails the run" has "alarms_fired=unknown"
expect "an alarm history it cannot read: status FAIL" has "failed=alarms status=FAIL"
fresh 0 0
printf '2026-12-16T21:31:40Z\tpurchasedesk-api-5xx\n' > "$STATE/alarms"
FAKE_FAIL=parity migrate
expect "a failed stage is still what the summary names, with the alarm counted" \
  has "alarms_fired=1 aurora_max_acu=2 aurora_minutes_at_cap=2 failed=parity status=FAIL"
fresh 0 0
: > "$STATE/acu"
migrate
expect "no capacity datapoints: reported as none, and it still passes" \
  has "aurora_max_acu=none aurora_minutes_at_cap=0 status=PASS"

echo
if (( failures > 0 )); then
  echo "make migrate-test: $failures failed"
  exit 1
fi
echo "make migrate-test: all passed"

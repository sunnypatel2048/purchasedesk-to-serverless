#!/usr/bin/env bash
# Test scripts/cutover.sh, scripts/rollback.sh and make cutover-load's analysis without AWS: fake aws, terraform, curl and sleep commands on the PATH, and a state
# directory standing in for the KeyValueStore, the DMS task, the legacy app's permissions and the front door.
# make verify is replaced by a stand-in that passes or fails on demand. Nothing is left behind. Takes seconds.
#
#   make cutover-test    (CI runs it on every pull request that touches the scripts)
#
# The fake sleep returns at once and moves a fake clock on instead (date +%s reads it), so a 2-minute retry loop
# runs out in moments.
#
# 1. The cutover runs its steps in order: frozen, legacy denied, write weights at 100, drained, verified, DMS
#    stopped, sequences reset, and the freeze lifted only after the write weights had 90 seconds; then one test
#    order, read back.
# 2. It refuses, changing nothing, when a read route is not at 100, the write routes have moved, DMS is not running,
#    the legacy app's writes are already denied, or the write function does not answer.
# 3. A failure before the switch is undone: write weights back to 0, the legacy app's writes restored, DMS resumed
#    if it was stopped, and the freeze lifted only after the weights at 0 had 90 seconds. ABORT=1 runs the same undo
#    after the sequence reset, instead of the switch, and exits 0; a real failure in such a run still exits 1.
# 4. A failure after the switch is reported and nothing is undone.
# 5. make rollback still moves the reads back on its own; undoes a cutover that stopped before the switch (the
#    freeze lifted only after the write weights at 0 had 90 seconds); and refuses once the switch has happened.
# 6. make cutover-load's analysis (scripts/cutover-load.sh --analyse, on fixture files) passes a clean run and
#    catches a lost order, an order k6 was not answered for, a duplicated order number, a wrong state, a refusal
#    outside its window, a failed read, and a cutover that did not switch.
# 7. The same analysis of an aborted cutover (make cutover-load ABORT=1), counted on SQL Server: passes a clean abort
#    and catches a write answered by new, refusals outside the windows that end at the undo, a lost order, and an
#    undo that did not complete.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/scripts/sql"
cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/cutover.sh" "$ROOT/scripts/rollback.sh" "$work/repo/scripts/"
cp "$ROOT"/scripts/sql/*.sql "$work/repo/scripts/sql/"
cat > "$work/repo/scripts/verify.sh" <<'SH'
#!/usr/bin/env bash
echo "verify $*" >> "$STATE/events"
echo "RESULT verify (stand-in) status=${FAKE_VERIFY:-PASS}"
[[ "${FAKE_VERIFY:-PASS}" == PASS ]]
SH
chmod +x "$work/repo/scripts/"*.sh

# ---------------------------------------------------------------- the fakes
# State, in $STATE: kvs (key<TAB>value lines), dms (task status), legacy (open or frozen), events (what changed, in
# order). Failures on demand: FAKE_NEW_WRITE, FAKE_VERIFY, FAKE_RESET, FAKE_READ_BACK, FAKE_DMS_RESUME.

cat > "$work/bin/terraform" <<'SH'
#!/usr/bin/env bash
[[ " $* " == *" output "* ]] && { printf 'fake-%s' "${*: -1}"; exit 0; }
exit 0
SH

cat > "$work/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $1" >> "$STATE/events"
echo $(( $(cat "$STATE/slept") + $1 )) > "$STATE/slept"
SH

cat > "$work/bin/date" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "+%s" ]] && { echo $(( $(/bin/date +%s) + $(cat "$STATE/slept") )); exit 0; }
exec /bin/date "$@"
SH

cat > "$work/bin/aws" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
arg() { local want=$1; shift; while (( $# )); do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
kvs_get() { awk -F'\t' -v k="$1" '$1 == k { print $2; found = 1 } END { exit !found }' "$STATE/kvs"; }
event() { echo "$*" >> "$STATE/events"; }
case "$1 $2" in
  "sts get-caller-identity") echo '{}' ;;
  "cloudfront-keyvaluestore get-key") kvs_get "$(arg --key "$@")" || { echo "ResourceNotFound" >&2; exit 254; } ;;
  "cloudfront-keyvaluestore describe-key-value-store") echo etag ;;
  "cloudfront-keyvaluestore update-keys")
    while IFS=$'\t' read -r key value; do
      awk -F'\t' -v k="$key" '$1 != k' "$STATE/kvs" > "$STATE/kvs.new"
      printf '%s\t%s\n' "$key" "$value" >> "$STATE/kvs.new"
      mv "$STATE/kvs.new" "$STATE/kvs"
      event "kvs $key=$value"
    done < <(arg --puts "$@" | jq -r '.[] | [.Key, .Value] | @tsv') ;;
  "dms describe-replication-tasks") cat "$STATE/dms" ;;
  "dms stop-replication-task") echo stopped > "$STATE/dms"; event "dms stop" ;;
  "dms start-replication-task") echo "${FAKE_DMS_RESUME:-running}" > "$STATE/dms"; event "dms resume" ;;
  "ssm get-parameter") echo "fake-parameter" ;;
  "ssm send-command") jq -r '.commands[0]' "$(arg --parameters "$@" | sed 's|^file://||')" > "$STATE/command"; echo cmd-1 ;;
  "ssm wait") ;;
  "ssm get-command-invocation")
    case "$(arg --query "$@")" in
      Status) echo Success ;;
      StandardErrorContent) echo "" ;;
      StandardOutputContent)
        if grep -q ':setvar Action "freeze"' "$STATE/command"; then echo frozen > "$STATE/legacy"; event "legacy freeze"
        elif grep -q ':setvar Action "thaw"' "$STATE/command"; then echo open > "$STATE/legacy"; event "legacy thaw"
        elif grep -q 'INSERT dbo.ReplicationHeartbeat' "$STATE/command"; then event "heartbeat"; echo "heartbeat|77"; exit 0
        fi
        echo "legacy-writes|$(cat "$STATE/legacy")" ;;
    esac ;;
  "cognito-idp describe-user-pool") echo fake-domain ;;
  "cognito-idp describe-user-pool-client") echo fake-secret ;;
  "rds-data execute-statement")
    sql="$(arg --sql "$@")"
    if [[ "$sql" == *setval* ]]; then
      [[ "${FAKE_RESET:-ok}" == ok ]] || { echo "reset failed" >&2; exit 255; }
      event "sequences reset"
      printf 'audit_log|3482|3482\npurchase_order_lines|8109|8109\npurchase_orders|2000|2000\nsuppliers|50|50\n'
    elif [[ "$sql" == *replication_heartbeat* ]]; then echo 1
    else echo "unexpected sql: $sql" >&2; exit 1
    fi ;;
  *) echo "fake aws: unexpected: $*" >&2; exit 1 ;;
esac
SH

cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
out=/dev/stdout format="" method=GET forced="" url=""
while (( $# )); do
  case "$1" in
    -o) out=$2; shift ;;
    -w) format=$2; shift ;;
    -X) method=$2; shift ;;
    -d) method=${method/GET/POST}; shift ;;
    -H) [[ "$2" == "X-Force-Origin: new" ]] && forced=1; shift ;;
    -K|--max-time|--data-urlencode) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
kvs_get() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$STATE/kvs"; }
answer() { # answer <status> <served by> <body>
  printf '%s' "$3" > "$out"
  if [[ "$format" == *x-served-by* ]]; then printf '%s %s' "$1" "$2"; elif [[ -n "$format" ]]; then printf '%s' "$1"; fi
}
if [[ "$url" == *oauth2/token ]]; then printf '{"access_token":"fake-token"}'; exit 0; fi
if [[ "$method" == POST && "$url" == */api/purchase-orders ]]; then
  if [[ -n "$forced" ]]; then read -r code side <<<"${FAKE_NEW_WRITE:-400 new}"; answer "$code" "$side" '{}'
  elif [[ "$(kvs_get writes-frozen)" == true ]]; then answer 503 "" '{"Message":"Writes are paused for a moment."}'
  elif [[ "$(kvs_get 'weight:POST:/api/purchase-orders')" == 100 ]]; then
    echo "order created" >> "$STATE/events"; answer 201 new '{"Id":2001,"OrderNumber":"PO-002001"}'
  elif [[ "$(cat "$STATE/legacy")" == frozen ]]; then answer 500 legacy '{}'
  else answer 400 legacy '{}'
  fi
elif [[ "$url" == */api/purchase-orders/2001 ]]; then
  read -r code side <<<"${FAKE_READ_BACK:-200 new}"; answer "$code" "$side" '{"OrderNumber":"PO-002001"}'
elif [[ "$method" == GET && "$url" == */api/* ]]; then # the read routes: all on one side, as the weights say
  if [[ "$(kvs_get 'weight:GET:/api/suppliers')" == 0 ]]; then answer 200 legacy '{}'; else answer 200 new '{}'; fi
else
  echo "fake curl: unexpected: $method $url" >&2; exit 7
fi
SH
chmod +x "$work/bin/"*

# ---------------------------------------------------------------- running it

failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }

READS="GET:/api/suppliers GET:/api/suppliers/{id} GET:/api/purchase-orders GET:/api/purchase-orders/{id}"
WRITES="POST:/api/purchase-orders POST:/api/purchase-orders/{id}/approve POST:/api/purchase-orders/{id}/reject"

# fresh [read weight] [write weight] [dms status] [legacy] [frozen]: a new state directory, ready for a cutover by
# default.
fresh() {
  STATE="$(mktemp -d "$work/state.XXXX")"
  export STATE
  local key
  : > "$STATE/kvs"
  for key in $READS; do printf 'weight:%s\t%s\n' "$key" "${1:-100}" >> "$STATE/kvs"; done
  if [[ -n "${2:-}" ]]; then for key in $WRITES; do printf 'weight:%s\t%s\n' "$key" "$2" >> "$STATE/kvs"; done; fi
  printf 'writes-frozen\t%s\n' "${5:-false}" >> "$STATE/kvs"
  echo "${3:-running}" > "$STATE/dms"
  echo "${4:-open}" > "$STATE/legacy"
  : > "$STATE/events"
  echo 0 > "$STATE/slept"
}

run() { # run [VAR=value...]: runs the cutover; leaves its output in $output and its exit status in $status
  status=0
  output="$(env "$@" PATH="$work/bin:$PATH" AWS_PROFILE=fake "$work/repo/scripts/${SCRIPT:-cutover}.sh" 2>&1)" \
    || status=$?
}
rollback() { SCRIPT=rollback run; }

kvs() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$STATE/kvs"; }
writes_at() { local key w=""; for key in $WRITES; do w+="$(kvs "weight:$key") "; done; echo "${w% }"; }

expect() { # expect <what> <test...>
  local what=$1; shift
  if "$@"; then ok "$what"; else bad "$what"; fi
}
has() { grep -qF -- "$1" <<<"$output"; }
# in_order <event>...: each event happens, after the one before it (a leading ^ matches the start of a line).
in_order() {
  local line=0 event found
  for event in "$@"; do
    found="$(awk -v from="$line" -v e="$event" 'NR > from && index($0, e) == 1 { print NR; exit }' "$STATE/events")"
    [[ -n "$found" ]] || { echo "      missing or out of order: $event" >&2; return 1; }
    line=$found
  done
}
no_changes() { ! grep -q '^kvs \|^legacy \|^dms ' "$STATE/events"; }
reads_at() { local name w=""; for name in $READS; do w+="$(kvs "weight:$name") "; done; echo "${w% }"; }
# The freeze is lifted only after at least 89 s of sleep since the weights were last written.
waited_before_unfreeze() {
  awk '/^kvs weight:POST/ { slept = 0 } /^sleep / { slept += $2 } /^kvs writes-frozen=false/ { exit !(slept >= 89) }' \
    "$STATE/events"
}

echo "1. The cutover runs its steps in order"
fresh; run
expect "it passes" test "$status" == 0
expect "  ...and prints the freeze window" has "RESULT cutover freeze_s="
expect "  ...and the freeze, deny and switch times" grep -Eq \
  'cutover-freeze epoch=[0-9]+ .*cutover-legacy-writes .*from_epoch=[0-9]+ epoch=[0-9]+ .*cutover-switch .*epoch=[0-9]+' \
  <<<"$(tr '\n' ' ' <<<"$output")"
expect "frozen, denied, weights, drained, verified (--freeze), DMS stopped, reset, unfrozen, then the test order" \
  in_order "kvs writes-frozen=true" "legacy freeze" "kvs weight:POST:/api/purchase-orders=100" "heartbeat" \
  "verify --freeze" "dms stop" \
  "sequences reset" "kvs writes-frozen=false" "order created"
expect "the freeze is lifted only after the write weights had 90 s" waited_before_unfreeze
expect "afterwards: writes at 100, not frozen, DMS stopped, legacy denied" test \
  "$(writes_at) $(kvs writes-frozen) $(cat "$STATE/dms") $(cat "$STATE/legacy")" == "100 100 100 false stopped frozen"

echo "2. It refuses, changing nothing"
fresh 50; run
expect "a read route at 50" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 100; run
expect "write routes already at 100" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 "" stopped; run
expect "DMS not running" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh 100 "" running frozen; run
expect "legacy writes already denied" test "$status" == 1
expect "  ...with nothing changed" no_changes
fresh; run FAKE_NEW_WRITE="403 new"
expect "the write function answers 403 (a token without the write scope)" test "$status" == 1
expect "  ...with nothing changed" no_changes
expect "  ...and says so" has "nothing changed"

echo "3. A failure before the switch is undone"
fresh; run FAKE_VERIFY=FAIL
expect "verify fails: exit 1, ABORTED" has "RESULT cutover status=ABORTED stage=weights"
expect "  ...weights back to 0 and legacy restored before the freeze is lifted" in_order \
  "kvs weight:POST:/api/purchase-orders=100" "kvs weight:POST:/api/purchase-orders=0" "legacy thaw" \
  "kvs writes-frozen=false"
expect "  ...the freeze is lifted only after the weights at 0 had 90 s" waited_before_unfreeze
expect "  ...DMS was never stopped" test "$(cat "$STATE/dms")" == running
expect "  ...afterwards: writes at 0, not frozen, legacy open" test \
  "$(writes_at) $(kvs writes-frozen) $(cat "$STATE/legacy")" == "0 0 0 false open"
fresh; run FAKE_RESET=fail
expect "the sequence reset fails after DMS stopped: ABORTED" has "RESULT cutover status=ABORTED stage=dms"
expect "  ...DMS resumed, weights back to 0, legacy restored, then unfrozen" in_order \
  "dms stop" "dms resume" "kvs weight:POST:/api/purchase-orders=0" "legacy thaw" "kvs writes-frozen=false"
expect "  ...afterwards: DMS running, writes at 0, not frozen, legacy open" test \
  "$(cat "$STATE/dms") $(writes_at) $(kvs writes-frozen) $(cat "$STATE/legacy")" == "running 0 0 0 false open"

fresh; run ABORT=1
expect "ABORT=1: undone after the sequence reset, exit 0" test "$status" == 0
expect "  ...reported as asked for" has "RESULT cutover status=ABORTED stage=dms requested=yes"
expect "  ...with the abort and undo times" grep -Eq \
  'cutover-abort at_s=[0-9]+ epoch=[0-9]+ .*cutover-undo stage=dms thawed_epoch=[0-9]+ unfrozen_epoch=[0-9]+ dms=running status=PASS' \
  <<<"$(tr '\n' ' ' <<<"$output")"
expect "  ...reset, then DMS resumed, weights back to 0, legacy restored, then unfrozen" in_order \
  "sequences reset" "dms resume" "kvs weight:POST:/api/purchase-orders=0" "legacy thaw" "kvs writes-frozen=false"
expect "  ...the freeze is lifted only after the weights at 0 had 90 s" waited_before_unfreeze
expect "  ...never switched: lifted once, and no test order" test \
  "$(grep -c 'writes-frozen=false\|order created' "$STATE/events")" == 1
expect "  ...afterwards: DMS running, writes at 0, not frozen, legacy open" test \
  "$(cat "$STATE/dms") $(writes_at) $(kvs writes-frozen) $(cat "$STATE/legacy")" == "running 0 0 0 false open"
fresh; run ABORT=1 FAKE_DMS_RESUME=starting
expect "ABORT=1, DMS not running 5 minutes after the resume: exit 1, undo FAIL" test \
  "$status $(has 'dms=starting status=FAIL' && echo dms) $(has 'undo=FAIL' && echo undo)" == "1 dms undo"
expect "  ...but writes go to legacy: not frozen, writes at 0, legacy open" test \
  "$(kvs writes-frozen) $(writes_at) $(cat "$STATE/legacy")" == "false 0 0 0 open"
fresh; run ABORT=1 FAKE_VERIFY=FAIL
expect "ABORT=1 with a real failure first: exit 1, not as asked" test \
  "$status $(has 'requested=no' && echo no)" == "1 no"
fresh; run ABORT=yes
expect "ABORT=yes: refused" test "$status" == 1
expect "  ...with nothing changed" no_changes

echo "4. A failure after the switch is not undone"
fresh; run FAKE_READ_BACK="404 new"
expect "reading the test order back fails: exit 1, fix forward" has "Fix forward"
expect "  ...still switched: writes at 100, not frozen, DMS stopped" test \
  "$(writes_at) $(kvs writes-frozen) $(cat "$STATE/dms")" == "100 100 100 false stopped"
expect "  ...and no undo" test "$(grep -c '=0$\|dms resume\|legacy thaw' "$STATE/events")" == 0

echo "5. make rollback"
fresh; rollback
expect "reads only: passes" test "$status" == 0
expect "  ...reads at 0 and not frozen, in one write, with no waiting" test \
  "$(reads_at) $(kvs writes-frozen) $(grep -c '^sleep' "$STATE/events")" == "0 0 0 0 false 0"
expect "  ...and legacy and DMS left alone" test "$(grep -c '^legacy\|^dms' "$STATE/events")" == 0
fresh 100 100 stopped frozen true; rollback
expect "a cutover stopped after DMS: passes" test "$status" == 0
expect "  ...legacy restored and DMS resumed, then write weights to 0, then unfrozen" in_order \
  "legacy thaw" "dms resume" "kvs weight:POST:/api/purchase-orders=0" "kvs writes-frozen=false"
expect "  ...the freeze is lifted only after the write weights at 0 had 90 s" waited_before_unfreeze
expect "  ...afterwards: everything at 0, not frozen, legacy open, DMS running" test \
  "$(reads_at) $(writes_at) $(kvs writes-frozen) $(cat "$STATE/legacy") $(cat "$STATE/dms")" == \
  "0 0 0 0 0 0 0 false open running"
fresh 100 "" running frozen true; rollback
expect "a cutover stopped before its weights: legacy restored, then unfrozen at once" in_order \
  "legacy thaw" "kvs writes-frozen=false"
expect "  ...afterwards: legacy open, not frozen, no waiting" test \
  "$(cat "$STATE/legacy") $(kvs writes-frozen) $(grep -c '^sleep' "$STATE/events")" == "open false 0"
fresh 100 100 stopped frozen; rollback
expect "after the switch: refused" test "$status" == 1
expect "  ...with nothing changed" no_changes
expect "  ...and says to fix forward" has "fix forward"

echo "6. make cutover-load's analysis"
fx="$work/fixtures"
mkdir -p "$fx"
# The cutover froze at T+100, denied legacy from T+101, switched at T+250 (T = 2000000000).
cat > "$fx/cutover" <<'TXT'
RESULT cutover-freeze epoch=2000000100 status=PASS
RESULT cutover-legacy-writes state=frozen at_s=8 from_epoch=2000000101 epoch=2000000108 status=PASS
RESULT cutover-switch at_s=150 epoch=2000000250 status=PASS
RESULT cutover freeze_s=155 target_s=180 order=PO-002100 read_back=PASS status=PASS
TXT
write() { # write <seconds after T> <kind> <status> <side> [id] [number]: one line as k6's console file has it
  printf 'time="x" level=info msg="WRITE ms=%d kind=%s status=%s side=%s id=%s number=%s"\n' \
    "$(( (2000000000 + $1) * 1000 ))" "$2" "$3" "$4" "${5:--}" "${6:--}"
}
{
  write 40 create 201 legacy 2002 PO-002002   # created on legacy; its decision is frozen out: stays Pending
  write 50 create 201 legacy 2001 PO-002001
  write 51 approve 200 legacy 2001 PO-002001
  write 105 create 503 unknown                # the freeze at the nearest edge
  write 110 create 500 legacy                 # an edge without the freeze, after the deny
  write 120 reject 503 unknown 2002 PO-002002
  write 260 create 201 new 2101 PO-002101     # on new after the switch
  write 261 approve 200 new 2101 PO-002101
  write 300 create 503 unknown                # an edge that has not seen the switch yet
} > "$fx/writes"
printf '2001|PO-002001|Approved\n2002|PO-002002|Pending\n2101|PO-002101|Approved\n' > "$fx/rows"
echo '{"metrics":{"checks{phase:measure}":{"values":{"passes":500,"fails":0}}}}' > "$fx/summary"
analyse() { # analyse [writes] [cutover] [rows] [summary]: leaves the RESULT line in $output, the exit status in $status
  status=0
  output="$("$ROOT/scripts/cutover-load.sh" --analyse "${1:-$fx/writes}" "${2:-$fx/cutover}" "${3:-$fx/rows}" \
    "${4:-$fx/summary}" 2>&1)" || status=$?
}
analyse
expect "a clean run passes" test "$status" == 0
expect "  ...with every count" has "freeze_s=155 k6_frozen_s=195 k6_unavailable_s=155 failed_checks=0 writes=9 \
frozen_503=3 refused_legacy=1 out_of_window=0 created=3 in_aurora=3 lost=0 unacknowledged=0 duplicated=0 \
wrong_status=0 cutover=PASS status=PASS"
grep -v 2101 "$fx/rows" > "$fx/rows-lost"; analyse "" "" "$fx/rows-lost"
expect "an acknowledged order missing from Aurora" has "lost=1"
{ cat "$fx/rows"; echo '2102|PO-002102|Pending'; } > "$fx/rows-extra"; analyse "" "" "$fx/rows-extra"
expect "an order in Aurora k6 was not answered for" has "unacknowledged=1"
{ cat "$fx/rows"; echo '2103|PO-002101|Pending'; } > "$fx/rows-dup"; analyse "" "" "$fx/rows-dup"
expect "an order number twice" has "duplicated=1"
sed 's/2002|PO-002002|Pending/2002|PO-002002|Rejected/' "$fx/rows" > "$fx/rows-state"; analyse "" "" "$fx/rows-state"
expect "a decision that was refused but applied" has "wrong_status=1"
{ cat "$fx/writes"; write 262 create 500 legacy; } > "$fx/writes-late500"; analyse "$fx/writes-late500"
expect "legacy refusing a write after the switch" has "out_of_window=1"
{ cat "$fx/writes"; write 400 create 503 unknown; } > "$fx/writes-late503"; analyse "$fx/writes-late503"
expect "a 503 long after the switch" has "out_of_window=1"
{ cat "$fx/writes"; write 90 create 500 legacy; } > "$fx/writes-early500"; analyse "$fx/writes-early500"
expect "legacy refusing a write before the deny" has "out_of_window=1"
echo '{"metrics":{"checks{phase:measure}":{"values":{"passes":498,"fails":2}}}}' > "$fx/summary-failed"
analyse "" "" "" "$fx/summary-failed"
expect "failed checks (a read that failed)" has "failed_checks=2"
grep -v cutover-switch "$fx/cutover" > "$fx/cutover-aborted"; analyse "" "$fx/cutover-aborted"
expect "a cutover that did not switch" has "cutover=did-not-switch"
for name in rows-lost rows-extra rows-dup rows-state; do
  analyse "" "" "$fx/$name"
  expect "  ...$name fails" test "$status $(has 'status=FAIL' && echo FAIL)" == "1 FAIL"
done
for name in writes-late500 writes-late503 writes-early500; do
  analyse "$fx/$name"
  expect "  ...$name fails" test "$status $(has 'status=FAIL' && echo FAIL)" == "1 FAIL"
done

echo "7. make cutover-load's analysis of an aborted cutover"
# Frozen at T+100, legacy denied from T+101, aborted at T+230, legacy restored at T+240, unfrozen at T+330.
cat > "$fx/abort" <<'TXT'
RESULT cutover-freeze epoch=2000000100 status=PASS
RESULT cutover-legacy-writes state=frozen at_s=8 from_epoch=2000000101 epoch=2000000108 status=PASS
RESULT cutover-abort at_s=130 epoch=2000000230 status=PASS
RESULT cutover-undo stage=dms thawed_epoch=2000000240 unfrozen_epoch=2000000330 dms=running status=PASS
RESULT cutover status=ABORTED stage=dms requested=yes
TXT
{
  write 40 create 201 legacy 2002 PO-002002   # its decision is frozen out: stays Pending
  write 50 create 201 legacy 2001 PO-002001
  write 51 approve 200 legacy 2001 PO-002001
  write 105 create 503 unknown
  write 110 create 500 legacy                 # an edge without the freeze, after the deny
  write 120 reject 503 unknown 2002 PO-002002
  write 340 create 201 legacy 2003 PO-002003  # back on legacy after the undo
  write 341 approve 200 legacy 2003 PO-002003
  write 400 create 503 unknown                # an edge that has not seen the freeze lifted yet
} > "$fx/abort-writes"
printf '2001|PO-002001|Approved\n2002|PO-002002|Pending\n2003|PO-002003|Approved\n' > "$fx/abort-rows"
analyse "$fx/abort-writes" "$fx/abort" "$fx/abort-rows"
expect "a clean abort passes" test "$status" == 0
expect "  ...with every count" has "mode=abort freeze_s=230 abort_s=100 k6_frozen_s=295 k6_unavailable_s=235 \
failed_checks=0 writes=9 frozen_503=3 refused_legacy=1 on_new=0 out_of_window=0 created=3 in_sqlserver=3 lost=0 \
unacknowledged=0 duplicated=0 wrong_status=0 cutover=ABORTED status=PASS"
{ cat "$fx/abort-writes"; write 200 approve 200 new 2001 PO-002001; } > "$fx/abort-new"
analyse "$fx/abort-new" "$fx/abort" "$fx/abort-rows"
expect "a write answered by new" test "$status $(has 'on_new=1' && echo new)" == "1 new"
{ cat "$fx/abort-writes"; write 250 create 500 legacy; } > "$fx/abort-late500"
analyse "$fx/abort-late500" "$fx/abort" "$fx/abort-rows"
expect "legacy refusing a write after its writes were restored" test \
  "$status $(has 'out_of_window=1' && echo late)" == "1 late"
{ cat "$fx/abort-writes"; write 430 create 503 unknown; } > "$fx/abort-late503"
analyse "$fx/abort-late503" "$fx/abort" "$fx/abort-rows"
expect "a 503 long after the freeze was lifted" test "$status $(has 'out_of_window=1' && echo late)" == "1 late"
grep -v 2003 "$fx/abort-rows" > "$fx/abort-rows-lost"
analyse "$fx/abort-writes" "$fx/abort" "$fx/abort-rows-lost"
expect "an acknowledged order missing from SQL Server" test "$status $(has 'lost=1' && echo lost)" == "1 lost"
sed '/cutover-undo/ { s/ status=PASS$/ status=FAIL/; s/dms=running/dms=starting/; }' "$fx/abort" \
  > "$fx/abort-undo-failed"
analyse "$fx/abort-writes" "$fx/abort-undo-failed" "$fx/abort-rows"
expect "an undo that did not complete" test "$status $(has 'cutover=FAIL' && echo undo)" == "1 undo"
grep -v requested=yes "$fx/abort" > "$fx/abort-unasked"
analyse "$fx/abort-writes" "$fx/abort-unasked" "$fx/abort-rows"
expect "an abort without the cutover's ABORTED line" test "$status $(has 'cutover=FAIL' && echo unasked)" == "1 unasked"

echo
if (( failures )); then
  echo "Last run's output:"
  while IFS= read -r line; do printf '    | %s\n' "$line"; done <<<"$output"
  echo "RESULT cutover-test failures=$failures status=FAIL"; exit 1
fi
echo "RESULT cutover-test status=PASS"

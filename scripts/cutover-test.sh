#!/usr/bin/env bash
# Test scripts/cutover.sh and scripts/rollback.sh without AWS: fake aws, terraform, curl and sleep commands on the PATH, and a state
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
#    if it was stopped, and the freeze lifted only after the weights at 0 had 90 seconds.
# 4. A failure after the switch is reported and nothing is undone.
# 5. make rollback still moves the reads back on its own; undoes a cutover that stopped before the switch (the
#    freeze lifted only after the write weights at 0 had 90 seconds); and refuses once the switch has happened.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/scripts/sql"
cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/cutover.sh" "$ROOT/scripts/rollback.sh" "$work/repo/scripts/"
cp "$ROOT"/scripts/sql/*.sql "$work/repo/scripts/sql/"
cat > "$work/repo/scripts/verify.sh" <<'SH'
#!/usr/bin/env bash
echo "RESULT verify (stand-in) status=${FAKE_VERIFY:-PASS}"
[[ "${FAKE_VERIFY:-PASS}" == PASS ]]
SH
chmod +x "$work/repo/scripts/"*.sh

# ---------------------------------------------------------------- the fakes
# State, in $STATE: kvs (key<TAB>value lines), dms (task status), legacy (open or frozen), events (what changed, in
# order). Failures on demand: FAKE_NEW_WRITE, FAKE_VERIFY, FAKE_RESET, FAKE_READ_BACK.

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
  "dms start-replication-task") echo running > "$STATE/dms"; event "dms resume" ;;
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
expect "frozen, denied, weights, drained, DMS stopped, reset, unfrozen, then the test order" in_order \
  "kvs writes-frozen=true" "legacy freeze" "kvs weight:POST:/api/purchase-orders=100" "heartbeat" "dms stop" \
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

echo
if (( failures )); then
  echo "Last run's output:"
  while IFS= read -r line; do printf '    | %s\n' "$line"; done <<<"$output"
  echo "RESULT cutover-test failures=$failures status=FAIL"; exit 1
fi
echo "RESULT cutover-test status=PASS"

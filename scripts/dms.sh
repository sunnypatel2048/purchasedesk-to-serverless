#!/usr/bin/env bash
# Start and stop AWS DMS replication from SQL Server to Aurora (ADR-0014).
#
#   scripts/dms.sh start    make up runs it after the migrations: gives both endpoints and Aurora's dms role their
#                           passwords from Parameter Store, tests both connections, starts the task, and waits for
#                           the full load. Safe to rerun: a running task is left alone.
#   scripts/dms.sh stop     make down runs it before the destroy: stops a running task.
#   scripts/dms.sh status   the task and its tables (make status).
#
# Passwords go from Parameter Store to AWS through private temporary files (file://), never on a command line, in
# the output or in Terraform state. Uses the current AWS credentials.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

tmp="$(mktemp -d)"
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

tf_init
TASK_ARN="$(tf_output dms_task_arn)"
SOURCE_ARN="$(tf_output dms_source_endpoint_arn)"
TARGET_ARN="$(tf_output dms_target_endpoint_arn)"
INSTANCE_ARN="$(tf_output dms_replication_instance_arn)"

task_field() { # task_field <JMESPath under the task>
  aws dms describe-replication-tasks --region "$REGION" --filters Name=replication-task-arn,Values="$TASK_ARN" \
    --query "ReplicationTasks[0].$1" --output text
}

# secret_file <parameter> <file>: the parameter's value, alone in a private file, with no newline.
secret_file() {
  aws ssm get-parameter --region "$REGION" --name "$1" --with-decryption --query Parameter.Value --output text \
    | tr -d '\n' > "$2"
  [[ -s "$2" ]] || fail "Parameter $1 is empty. Run: make secrets"
  ! grep -q "'" "$2" || fail "Parameter $1 contains a quote"
}

# test_connection <endpoint arn> <name>: DMS's own test, from the replication instance.
test_connection() {
  local status message deadline error
  # Changing an endpoint's password makes DMS test the connection by itself; if that test is still running, ours is
  # refused, and waiting for its result is just as good.
  if ! error="$(aws dms test-connection --region "$REGION" --replication-instance-arn "$INSTANCE_ARN" \
    --endpoint-arn "$1" 2>&1 >/dev/null)"; then
    [[ "$error" == *"already being tested"* ]] || fail "Could not test the connection to $2: $error"
  fi
  deadline=$(( $(date +%s) + 300 ))
  while true; do
    read -r status message < <(aws dms describe-connections --region "$REGION" \
      --filters Name=endpoint-arn,Values="$1" Name=replication-instance-arn,Values="$INSTANCE_ARN" \
      --query 'Connections[0].[Status, LastFailureMessage]' --output text)
    case "$status" in
      successful) note "connection to $2: successful"; return 0 ;;
      failed)     fail "DMS could not connect to $2: $message" ;;
    esac
    (( $(date +%s) < deadline )) || fail "The connection test to $2 did not finish within 5 minutes (status $status)."
    sleep 5
  done
}

table_stats() {
  aws dms describe-table-statistics --region "$REGION" --replication-task-arn "$TASK_ARN" \
    --query 'TableStatistics[].[TableName, TableState, FullLoadRows, Inserts, Updates, Deletes, ValidationState]' \
    --output text | sort | awk -F'\t' '{ printf "    %-22s %-22s full load %6s   inserts %s updates %s deletes %s   validation: %s\n", $1, $2, $3, $4, $5, $6, $7 }'
}

start() {
  local status deadline progress loaded errored stop_reason
  status="$(task_field Status)"
  if [[ "$status" == "running" ]]; then
    note "the task is already running: left alone"
    table_stats
    echo "RESULT dms task=running status=OK"
    return
  fi

  # Aurora's dms role (database/migrations/0002_dms_role.sql) can log in only once it has its password.
  secret_file "$DMS_AURORA_PASSWORD_PARAMETER" "$tmp/aurora"
  { printf "alter role dms login password '"; cat "$tmp/aurora"; printf "'"; } > "$tmp/alter.sql"
  set_role_password() {
    aws rds-data execute-statement --region "$REGION" --resource-arn "$(tf_output database_cluster_arn)" \
      --secret-arn "$(tf_output database_secret_arn)" --database "$(tf_output database_name)" \
      --sql "file://$tmp/alter.sql"
  }
  # Retried: a paused Aurora answers DatabaseResumingException for about 15 seconds (ADR-0013).
  wait_for 120 "Aurora to accept the dms role's password" set_role_password \
    || fail "Could not set the dms role's password in Aurora through the Data API."
  : > "$tmp/alter.sql"
  note "Aurora role dms: password set, login allowed"

  aws dms modify-endpoint --region "$REGION" --endpoint-arn "$TARGET_ARN" --password "file://$tmp/aurora" >/dev/null
  secret_file "$DMS_PASSWORD_PARAMETER" "$tmp/sqlserver"
  aws dms modify-endpoint --region "$REGION" --endpoint-arn "$SOURCE_ARN" --password "file://$tmp/sqlserver" >/dev/null
  : > "$tmp/aurora"; : > "$tmp/sqlserver"
  note "endpoint passwords set"

  test_connection "$SOURCE_ARN" "SQL Server"
  test_connection "$TARGET_ARN" "Aurora"

  if [[ "$status" == "ready" ]]; then
    aws dms start-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" \
      --start-replication-task-type start-replication >/dev/null
  else
    # Stopped earlier in this session (make down's first step, or by hand): carry on from where it stopped.
    aws dms start-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" \
      --start-replication-task-type resume-processing >/dev/null
  fi
  note "task started (was: $status)"

  # Running with the full load at 100% means every table is loaded and DMS is applying ongoing changes.
  deadline=$(( $(date +%s) + 1200 ))
  stopped_polls=0
  while true; do
    read -r status progress loaded errored stop_reason < <(task_field \
      '[Status, ReplicationTaskStats.FullLoadProgressPercent, ReplicationTaskStats.TablesLoaded, ReplicationTaskStats.TablesErrored, StopReason]')
    case "$status" in
      running) [[ "$progress" == "100" ]] && break ;;
      stopped)
        # Just after the full load DMS can report "stopped" with "Stop Reason NORMAL" for a moment, then "running"
        # (Phase 6.3 session). Only a stop that lasts a minute is real.
        if [[ "$stop_reason" == *NORMAL* ]] && (( ++stopped_polls < 4 )); then sleep 15; continue; fi
        table_stats || true; fail "The task is $status: $stop_reason $(task_field LastFailureMessage)" ;;
      failed) table_stats || true; fail "The task is $status: $stop_reason $(task_field LastFailureMessage)" ;;
    esac
    stopped_polls=0
    (( $(date +%s) < deadline )) || fail "The full load did not finish within 20 minutes (status $status, $progress%)."
    sleep 15
  done
  [[ "$errored" == "0" ]] || { table_stats; fail "$errored table(s) failed to load."; }
  note "full load done: $loaded tables; now applying ongoing changes"
  table_stats
  echo "RESULT dms task=running tables_loaded=$loaded tables_errored=$errored status=OK"
}

stop() {
  local status deadline
  [[ -n "$TASK_ARN" ]] || { note "no DMS task in the Terraform outputs"; return; }
  status="$(task_field Status 2>/dev/null || echo unknown)"
  if [[ "$status" != "running" && "$status" != "starting" && "$status" != "resuming" ]]; then
    note "the task is $status: nothing to stop"
    return
  fi
  aws dms stop-replication-task --region "$REGION" --replication-task-arn "$TASK_ARN" >/dev/null
  deadline=$(( $(date +%s) + 300 ))
  until [[ "$(task_field Status)" == "stopped" ]]; do
    (( $(date +%s) < deadline )) || { note "the task did not stop within 5 minutes; the destroy will stop it"; return; }
    sleep 10
  done
  note "task stopped"
}

status() {
  [[ -n "$TASK_ARN" ]] || { printf '  none\n'; return; }
  local alarm
  printf '  task: %s, full load %s%%\n' "$(task_field Status)" "$(task_field ReplicationTaskStats.FullLoadProgressPercent)"
  table_stats
  alarm="$(tf_output dms_lag_alarm_name)"
  [[ -z "$alarm" ]] || alarm="$(aws cloudwatch describe-alarms --region "$REGION" --alarm-names "$alarm" \
    --query 'MetricAlarms[0].StateValue' --output text)"
  printf '  lag (DMS, latest in 15 minutes, seconds): %s; lag alarm: %s; make lag measures it\n' \
    "$(dms_latency "$TASK_ARN")" "${alarm:-none}"
}

case "${1:-}" in
  start)
    [[ -n "$TASK_ARN" ]] || fail "No DMS task in the Terraform outputs (replication_enabled false?)."
    start ;;
  stop)   stop ;;
  status) status ;;
  *)      fail "Usage: $0 start|stop|status" ;;
esac

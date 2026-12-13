#!/usr/bin/env bash
# Measure how long a change made in SQL Server takes to reach Aurora through AWS DMS.
#
#   make lag              (make up runs it after make verify; SAMPLES=5 by default)
#
# Inserts heartbeat rows into dbo.ReplicationHeartbeat on SQL Server, 2 seconds apart, each stamped with SQL Server's
# clock (sent_at, a datetime: to the nearest 1/300 s). DMS copies them to purchasedesk.replication_heartbeat, where
# Aurora stamps each row's arrival with its own clock (received_at, migration 0003). Both clocks are AWS's
# synchronised time, so received_at - sent_at is the lag itself: the time Systems Manager and the Data API take does
# not count. DMS's own figures, CDCLatencySource and CDCLatencyTarget, are printed alongside. Uses the current AWS
# credentials.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

SAMPLES="${SAMPLES:-5}"
# At most 30: the Systems Manager command must finish within the CLI's wait (about 100 seconds).
if [[ ! "$SAMPLES" =~ ^[1-9][0-9]?$ ]] || (( SAMPLES > 30 )); then fail "SAMPLES must be a number from 1 to 30."; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

tf_init
TASK_ARN="$(tf_output dms_task_arn)"
INSTANCE_ID="$(tf_output legacy_instance_id)"
CLUSTER_ARN="$(tf_output database_cluster_arn)"
SECRET_ARN="$(tf_output database_secret_arn)"
DATABASE="$(tf_output database_name)"
[[ -n "$TASK_ARN" && -n "$INSTANCE_ID" && -n "$CLUSTER_ARN" ]] || fail "Nothing to measure: run make up first."

aurora() { # aurora <sql>: one row per line, columns separated by tabs
  aws rds-data execute-statement --region "$REGION" --resource-arn "$CLUSTER_ARN" --secret-arn "$SECRET_ARN" \
    --database "$DATABASE" --sql "$1" --query 'records[*][*].stringValue' --output text
}

# 1. The heartbeats, each in its own transaction, so each is its own change for DMS.
cat > "$tmp/heartbeats.sql" <<SQL
SET NOCOUNT ON;
DECLARE @i int = 0, @first int, @last int;
WHILE @i < $SAMPLES
BEGIN
    INSERT dbo.ReplicationHeartbeat DEFAULT VALUES;
    SET @last = SCOPE_IDENTITY();
    IF @first IS NULL SET @first = @last;
    SET @i += 1;
    IF @i < $SAMPLES WAITFOR DELAY '00:00:02';
END;
SELECT CONCAT(@first, '|', @last);
SQL
sqlserver_sql "$INSTANCE_ID" "$tmp/heartbeats.sql" "$tmp/ids" || fail "Could not insert the heartbeats on SQL Server."
IFS='|' read -r first last < <(grep '|' "$tmp/ids")
[[ "$first" =~ ^[0-9]+$ && "$last" =~ ^[0-9]+$ ]] || fail "SQL Server did not return the heartbeat ids."
note "SQL Server: heartbeats $first to $last inserted, 2 s apart"

# 2. Wait for all of them in Aurora (up to 2 minutes).
arrived() { [[ "$(aurora "select count(*)::text from purchasedesk.replication_heartbeat where id between $first and $last")" == "$SAMPLES" ]]; }
if ! wait_for 120 "$SAMPLES heartbeats in Aurora" arrived; then
  printf 'RESULT lag samples=%s arrived=%s status=FAIL\n' "$SAMPLES" \
    "$(aurora "select count(*)::text from purchasedesk.replication_heartbeat where id between $first and $last")"
  exit 1
fi

# 3. The lag of each, then the median and the maximum.
lag="extract(epoch from received_at - sent_at)::float8"
aurora "select id::text as heartbeat, to_char(sent_at, 'HH24:MI:SS.MS'), to_char(received_at, 'HH24:MI:SS.MS'),
          to_char($lag, 'FM990.000')
        from purchasedesk.replication_heartbeat where id between $first and $last order by id" \
  | while IFS=$'\t' read -r id sent received seconds; do
      note "heartbeat $id: sent $sent, in Aurora $received (UTC), lag $seconds s"
    done
IFS=$'\t' read -r median max < <(aurora "
  select to_char(percentile_cont(0.5) within group (order by $lag), 'FM990.000'), to_char(max($lag), 'FM990.000')
  from purchasedesk.replication_heartbeat where id between $first and $last")

printf 'RESULT lag samples=%s median=%ss max=%ss dms_%s status=OK\n' "$SAMPLES" "$median" "$max" \
  "$(dms_latency "$TASK_ARN" | sed 's/ / dms_/')"

#!/usr/bin/env bash
# What is running right now, and roughly what it costs.
#
#   make status    (read-only; uses the current AWS credentials)
set -uo pipefail
source "$(dirname "$0")/lib.sh"

# List prices checked 2026-11-21 (docs/measurements.md): Windows t3.medium $0.060/h, two interface endpoints
# $0.020/h, 45 GB of gp3 at $0.08/GB-month (about $0.005/h), the DMS dms.t3.small about $0.04/h. CloudFront and S3
# at demo volume: about nothing.
# Aurora is shown on its own: $0.12 per capacity-unit hour while awake, storage only while paused.
HOURLY_ESTIMATE="0.125"

# Without credentials every call below would fail quietly and look like "not running".
aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."

instances="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Project,Values=$PROJECT" Name=tag:Layer,Values=platform \
            Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].[InstanceId,State.Name,InstanceType,LaunchTime]' --output text 2>/dev/null)"
distributions="$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='$PROJECT front door'].[Id,Status,DomainName]" --output text 2>/dev/null)"
vpcs="$(aws ec2 describe-vpcs --region "$REGION" --filters "Name=tag:Project,Values=$PROJECT" \
  --query 'Vpcs[].VpcId' --output text 2>/dev/null)"

# --output text prints "None" for an empty result.
[[ "$instances" == "None" ]] && instances=""
[[ "$distributions" == "None" ]] && distributions=""
[[ "$vpcs" == "None" ]] && vpcs=""

if [[ -z "$instances" && -z "$distributions" && -z "$vpcs" ]]; then
  echo "Platform: not running, nothing billed per hour. make up to start it."
  echo "Persistent: the Windows image snapshot (about \$1.60/month), the state and artifact buckets, the API key."
  exit 0
fi

tf_init 2>/dev/null

printf 'Legacy server\n'
if [[ -n "$instances" ]]; then
  while read -r id state type launched; do
    ping="$(aws ssm describe-instance-information --region "$REGION" --filters "Key=InstanceIds,Values=$id" \
      --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)"
    boot="$(aws ssm describe-instance-associations-status --region "$REGION" --instance-id "$id" \
      --query "InstanceAssociationStatusInfos[?Name=='$PROJECT-legacy-boot'] | [0].Status" --output text 2>/dev/null)"
    printf '  %s  %s  %s  launched %s\n  Systems Manager: %s   boot script: %s\n' \
      "$id" "$state" "$type" "$launched" "${ping:-unknown}" "${boot:-unknown}"
    started=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "${launched%%+*}" +%s 2>/dev/null \
      || date -u -d "$launched" +%s 2>/dev/null || echo "")
    if [[ -n "$started" ]]; then
      hours=$(awk -v s="$started" -v n="$(date +%s)" 'BEGIN { printf "%.2f", (n - s) / 3600 }')
      cost=$(awk -v h="$hours" -v r="$HOURLY_ESTIMATE" 'BEGIN { printf "%.2f", h * r }')
      printf '  running %s h, about $%s so far at about $%s/h\n' "$hours" "$cost" "$HOURLY_ESTIMATE"
    fi
  done <<<"$instances"
  printf '  release: %s\n' "$(tf_output legacy_release_commit)"
elif legacy_retired; then
  printf '  none: decommissioned (make decommission)\n'
else
  printf '  none (the network may still be there: see make leftovers)\n'
fi

printf '\nFront door\n'
url="$(tf_output front_door_url)"
if [[ -n "$url" ]]; then
  # Both credentials: the legacy app reads the key, the new functions the token (the only one after a decommission).
  # shellcheck disable=SC2016 # expanded by the inner shell, which has API_KEY_HEADER and TOKEN_HEADER
  code="$(with_api_key with_token bash -c 'curl -s -o /dev/null -w "%{http_code}" --max-time 35 -H @"$API_KEY_HEADER" \
    -H @"$TOKEN_HEADER" "$0/api/suppliers"' "$url")"
  printf '  %s   GET /api/suppliers with the key and a token: %s\n' "$url" "${code:-no answer}"
  kvs="$(tf_output front_door_key_value_store_arn)"
  if [[ -n "$kvs" ]]; then
    printf '  KeyValueStore (weight 0 = all legacy, 100 = all new):\n'
    # The override token's value is a secret: only whether it is set is shown.
    aws cloudfront-keyvaluestore list-keys --kvs-arn "$kvs" --query 'Items[].[Key,Value]' --output text 2>/dev/null \
      | awk -F'\t' '$1 == "override-token" { $2 = "(set)" } 1' OFS='\t' \
      | sort | awk -F'\t' '{ printf "    %-45s %s\n", $1, $2 }'
  fi
else
  printf '  none\n'
fi
[[ -n "$distributions" ]] && printf '  distribution: %s\n' "$distributions"

printf '\nNew read path (Lambda behind API Gateway)\n'
api="$(tf_output api_endpoint)"
if [[ -n "$api" ]]; then
  # shellcheck disable=SC2016 # expanded by the inner shell, which has TOKEN_HEADER
  code="$(with_token bash -c 'curl -s -o /dev/null -w "%{http_code}" --max-time 35 -H @"$TOKEN_HEADER" "$0/api/suppliers"' "$api")"
  printf '  %s   GET /api/suppliers with a token: %s\n' "$api" "${code:-no answer}"
  printf '  release: %s\n' "$(tf_output app_release_commit)"
  aws lambda list-functions --region "$REGION" \
    --query "Functions[?starts_with(FunctionName, '$PROJECT-')].[FunctionName,Runtime,MemorySize,LastModified]" \
    --output text 2>/dev/null | awk -F'\t' '{ printf "  function %-28s %s, %s MB, deployed %s\n", $1, $2, $3, $4 }'
else
  printf '  none\n'
fi

printf '\nDatabase (Aurora PostgreSQL Serverless v2)\n'
cluster="$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$PROJECT" \
  --query 'DBClusters[0].[Status,EngineVersion]' --output text 2>/dev/null)"
if [[ -n "$cluster" && "$cluster" != "None" ]]; then
  read -r cluster_status engine_version <<<"$cluster"
  writer="$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$PROJECT-writer" \
    --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null)"
  # The capacity metric, not a query: a query through the Data API would wake a paused database.
  since="$(date -u -v-15M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '15 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"
  capacity="$(aws cloudwatch get-metric-statistics --region "$REGION" --namespace AWS/RDS \
    --metric-name ServerlessDatabaseCapacity --dimensions Name=DBInstanceIdentifier,Value="$PROJECT-writer" \
    --start-time "$since" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --period 60 --statistics Average \
    --query 'sort_by(Datapoints, &Timestamp)[-1].Average' --output text 2>/dev/null)"
  [[ "$capacity" == "None" ]] && capacity=""
  [[ -n "$capacity" ]] && capacity="$(printf '%.1f' "$capacity")"
  printf '  cluster %s: %s, PostgreSQL %s; writer: %s\n' "$PROJECT" "$cluster_status" "$engine_version" "${writer:-unknown}"
  printf '  capacity: %s units (0 = paused, storage only; 0.5 = about %s/h)\n' "${capacity:-no recent data}" "\$0.06"
else
  printf '  none\n'
fi

printf '\nReplication (AWS DMS)\n'
"$ROOT/scripts/dms.sh" status 2>/dev/null || printf '  unknown (scripts/dms.sh status failed)\n'

# Each alarm's state (ADR-0017): an unattended run checks that none is in ALARM. They email the alerts topic too.
printf '\nAlarms\n'
alarms="$(aws cloudwatch describe-alarms --region "$REGION" --alarm-name-prefix "$PROJECT-" \
  --query 'MetricAlarms[].[AlarmName,StateValue]' --output text 2>/dev/null)"
if [[ -n "$alarms" && "$alarms" != "None" ]]; then
  awk -F'\t' '{ printf "  %-36s %s\n", $1, $2 }' <<<"$alarms"
  printf '  in ALARM: %s\n' "$(awk -F'\t' '$2 == "ALARM"' <<<"$alarms" | wc -l | tr -d ' ')"
else
  printf '  none\n'
fi
dashboard="$(tf_output dashboard_name)"
[[ -n "$dashboard" ]] && printf '  dashboard: https://%s.console.aws.amazon.com/cloudwatch/home?region=%s#dashboards/dashboard/%s\n' \
  "$REGION" "$REGION" "$dashboard"

printf '\nTear it all down: make down\n'

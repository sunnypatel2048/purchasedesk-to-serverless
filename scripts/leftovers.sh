#!/usr/bin/env bash
# Forgotten-teardown check: anything this project left running in AWS.
#
#   scripts/leftovers.sh        (or: make leftovers; CI runs it nightly with the read-only plan role)
#
# The rule: every resource is tagged Project=purchasedesk. Only the bootstrap layer (Layer=bootstrap), the Windows
# image (Layer=image: the AMI and its snapshot) and the application secrets (Layer=secrets: Parameter Store, from
# make secrets) may exist between sessions; anything else tagged Project=purchasedesk
# is a leftover, including an instance left by a crashed image build (Layer=image-build). Filtering
# on this project's tag means another project in the same account can never show up here.
# CloudFront functions and KeyValueStores cannot carry tags, so they (and VPC origins) are also found by name, and so
# are IAM roles and instance profiles: IAM is global and the tagging API does not list it. Aurora clusters and
# instances are listed by name too, and so is the master user secret RDS manages for the cluster, and so is
# everything of DMS's, including the task log group DMS may create on its own, and its alarms. So are the other
# alarms and the dashboard (ADR-0017), the functions, their HTTP API and both kinds of log group, the export bucket and
# its schedule (schedules take no tags), and the network interfaces Lambda creates for the functions in the VPC:
# Lambda owns and tags those, not this project, and deletes them up to about 20 minutes after the functions.
#
# Prints one line per check and a RESULT line; exits non-zero if anything is left or a check itself failed.
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
PROJECT="purchasedesk"
export AWS_PAGER=""

total=0

# A failed AWS call must never read as "nothing left": it counts as a leftover and shows the error.
check() { # check <name> <command...>
  local name="$1" out count
  shift
  if ! out="$("$@" 2>&1)"; then
    echo "  $name: ERROR $out"
    total=$((total + 1))
    return
  fi
  # --output text prints "None" for an empty list; grep exits 1 when nothing is left.
  count="$(tr -s '[:space:]' '\n' <<<"$out" | { grep -v -x -e '' -e None || true; } | wc -l | tr -d ' ')"
  echo "  $name: $count"
  [[ "$count" -eq 0 ]] || tr -s '[:space:]' '\n' <<<"$out" | { grep -v -x -e '' -e None || true; } | sed 's/^/    /'
  total=$((total + count))
}

# Tagged resources outside the persistent layers. The tagging API, and EC2's own describe-tags, keep listing deleted
# EC2 resources for an hour or more (11 of them after each of the Phase 4.2 and 4.3 teardowns), so each EC2 or
# CloudFront item it lists is checked with its own describe call and reported only if it still exists. Instances,
# volumes and network interfaces are counted separately below, by state.
tagged_not_bootstrap() {
  local arns arn
  # Captured first, so a failed listing fails the check instead of looking empty.
  arns="$(aws resourcegroupstaggingapi get-resources --region "$REGION" \
    --tag-filters "Key=Project,Values=$PROJECT" \
    --query "ResourceTagMappingList[?length(Tags[?Key=='Layer' && (Value=='bootstrap' || Value=='image' || Value=='secrets')]) == \`0\`].ResourceARN" \
    --output text)" || return 1
  for arn in $arns; do
    [[ "$arn" =~ :(instance|volume|network-interface)/ ]] && continue
    still_exists "$arn" && echo "$arn"
  done
  return 0
}

# still_exists <arn>: false only when AWS says the resource is gone. Any other error, or a type this script does not
# know how to check, counts as still there: a failed check must never read as "nothing left".
still_exists() {
  local arn="$1" service resource type id out
  service="$(cut -d: -f3 <<<"$arn")"
  if [[ "$service" == apigateway ]]; then
    type="apis"                                 # e.g. arn:aws:apigateway:us-east-1::/apis/a1b2c3/stages/$default
    id="$(cut -d/ -f3 <<<"$arn")"
  elif [[ "$service" == s3 ]]; then
    type="bucket"                               # arn:aws:s3:::<bucket>
    id="${arn##*:}"
  elif [[ "$service" == rds || "$service" == secretsmanager || "$service" == dms || "$service" == logs \
       || "$service" == lambda ]]; then
    type="$(cut -d: -f6 <<<"$arn")"   # e.g. arn:aws:rds:us-east-1:<account>:cluster:purchasedesk
    id="$(cut -d: -f7- <<<"$arn")"
  else
    resource="${arn##*:}"            # e.g. subnet/subnet-0abc or distribution/E123
    type="${resource%%/*}"
    id="${resource#*/}"
  fi
  case "$service:$type" in
    ec2:subnet)              out="$(aws ec2 describe-subnets --region "$REGION" --subnet-ids "$id" 2>&1)" ;;
    ec2:security-group)      out="$(aws ec2 describe-security-groups --region "$REGION" --group-ids "$id" 2>&1)" ;;
    ec2:security-group-rule) out="$(aws ec2 describe-security-group-rules --region "$REGION" --security-group-rule-ids "$id" 2>&1)" ;;
    ec2:vpc)                 out="$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$id" 2>&1)" ;;
    ec2:internet-gateway)    out="$(aws ec2 describe-internet-gateways --region "$REGION" --internet-gateway-ids "$id" 2>&1)" ;;
    ec2:route-table)         out="$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$id" 2>&1)" ;;
    ec2:vpc-endpoint)
      out="$(aws ec2 describe-vpc-endpoints --region "$REGION" --vpc-endpoint-ids "$id" \
        --query 'VpcEndpoints[0].State' --output text 2>&1)"
      [[ "$out" =~ ^[Dd]eleted$ ]] && return 1 ;;
    cloudfront:distribution) out="$(aws cloudfront get-distribution --id "$id" 2>&1)" ;;
    lambda:function)         out="$(aws lambda get-function --region "$REGION" --function-name "${id%%:*}" 2>&1)" ;;
    s3:bucket)               out="$(aws s3api get-bucket-location --bucket "$id" 2>&1)" ;;
    apigateway:apis)         out="$(aws apigatewayv2 get-api --region "$REGION" --api-id "$id" 2>&1)" ;;
    cloudfront:vpcorigin)    out="$(aws cloudfront get-vpc-origin --id "$id" 2>&1)" ;;
    rds:cluster)             out="$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$id" 2>&1)" ;;
    rds:db)                  out="$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$id" 2>&1)" ;;
    rds:subgrp)              out="$(aws rds describe-db-subnet-groups --region "$REGION" --db-subnet-group-name "$id" 2>&1)" ;;
    dms:rep)                 out="$(aws dms describe-replication-instances --region "$REGION" --filters Name=replication-instance-arn,Values="$arn" 2>&1)" ;;
    dms:endpoint)            out="$(aws dms describe-endpoints --region "$REGION" --filters Name=endpoint-arn,Values="$arn" 2>&1)" ;;
    dms:task)                out="$(aws dms describe-replication-tasks --region "$REGION" --filters Name=replication-task-arn,Values="$arn" 2>&1)" ;;
    dynamodb:table)          out="$(aws dynamodb describe-table --region "$REGION" --table-name "$id" 2>&1)" ;;
    dms:subgrp)              out="$(aws dms describe-replication-subnet-groups --region "$REGION" --filters Name=replication-subnet-group-id,Values="$id" 2>&1)" ;;
    logs:log-group)
      out="$(aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "${id%:\*}" \
        --query "length(logGroups[?logGroupName=='${id%:\*}'])" --output text 2>&1)"
      [[ "$out" == "0" ]] && return 1 ;;
    secretsmanager:secret)
      # A secret scheduled for deletion is gone for this purpose: it can no longer be read, and it is not billed.
      out="$(aws secretsmanager describe-secret --region "$REGION" --secret-id "$arn" \
        --query 'DeletedDate' --output text 2>&1)"
      [[ "$out" != "None" ]] && ! grep -q -E 'NotFound|NoSuch|Error|error' <<<"$out" && return 1 ;;
    *)                       return 0 ;;
  esac
  ! grep -q -E 'NotFound|NoSuch' <<<"$out"
}

running_instances() {
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Project,Values=$PROJECT" Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

existing_volumes() {
  aws ec2 describe-volumes --region "$REGION" \
    --filters "Name=tag:Project,Values=$PROJECT" \
    --query 'Volumes[].VolumeId' --output text
}

existing_network_interfaces() {
  aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=tag:Project,Values=$PROJECT" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
}

# CloudFront objects named <project>-* (functions and KeyValueStores take no tags). CloudFront is global; its API is
# answered from us-east-1.
cloudfront_functions() {
  aws cloudfront list-functions --region us-east-1 \
    --query "FunctionList.Items[?starts_with(Name, '$PROJECT-')].Name" --output text
}

cloudfront_key_value_stores() {
  aws cloudfront list-key-value-stores --region us-east-1 \
    --query "KeyValueStoreList.Items[?starts_with(Name, '$PROJECT-')].Name" --output text
}

cloudfront_vpc_origins() {
  aws cloudfront list-vpc-origins --region us-east-1 \
    --query "VpcOriginList.Items[?starts_with(Name, '$PROJECT-')].Name" --output text
}

# Aurora by name: the cluster is named after the project, its writer <project>-writer.
aurora_clusters() {
  aws rds describe-db-clusters --region "$REGION" \
    --query "DBClusters[?starts_with(DBClusterIdentifier, '$PROJECT')].DBClusterIdentifier" --output text
}

aurora_instances() {
  aws rds describe-db-instances --region "$REGION" \
    --query "DBInstances[?starts_with(DBInstanceIdentifier, '$PROJECT')].DBInstanceIdentifier" --output text
}

# The master user secret RDS creates for the cluster (named rds!cluster-<id>) and deletes with it. RDS tags it with
# the cluster's ARN. Secrets scheduled for deletion are not listed.
aurora_master_secrets() {
  aws secretsmanager list-secrets --region "$REGION" --filters Key=name,Values='rds!cluster' \
    --query "SecretList[?length(Tags[?Key=='aws:rds:primaryDBClusterArn' && ends_with(Value, ':cluster:$PROJECT')]) > \`0\`].Name" \
    --output text
}

# DMS by name: the replication instance and its subnet group are named after the project, the endpoints and the
# task <project>-*. The task log group is dms-tasks-<instance>; DMS can recreate it after make down's destroy.
dms_replication_instances() {
  aws dms describe-replication-instances --region "$REGION" \
    --query "ReplicationInstances[?starts_with(ReplicationInstanceIdentifier, '$PROJECT')].ReplicationInstanceIdentifier" --output text
}

dms_endpoints() {
  aws dms describe-endpoints --region "$REGION" \
    --query "Endpoints[?starts_with(EndpointIdentifier, '$PROJECT-')].EndpointIdentifier" --output text
}

dms_tasks() {
  aws dms describe-replication-tasks --region "$REGION" --without-settings \
    --query "ReplicationTasks[?starts_with(ReplicationTaskIdentifier, '$PROJECT-')].ReplicationTaskIdentifier" --output text
}

dms_subnet_groups() {
  aws dms describe-replication-subnet-groups --region "$REGION" \
    --query "ReplicationSubnetGroups[?starts_with(ReplicationSubnetGroupIdentifier, '$PROJECT')].ReplicationSubnetGroupIdentifier" --output text
}

dms_log_groups() {
  aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "dms-tasks-$PROJECT" \
    --query 'logGroups[].logGroupName' --output text
}

# Alarms by name (the platform's, the legacy server's and DMS's): CloudWatch alarms and EventBridge rules named
# <project>-*.
cloudwatch_alarms() {
  aws cloudwatch describe-alarms --region "$REGION" --alarm-name-prefix "$PROJECT-" \
    --query '[MetricAlarms[].AlarmName, CompositeAlarms[].AlarmName][]' --output text
}

# The dashboard, named <project>; dashboards take no tags.
cloudwatch_dashboards() {
  aws cloudwatch list-dashboards --region "$REGION" --dashboard-name-prefix "$PROJECT" \
    --query "DashboardEntries[?DashboardName == '$PROJECT' || starts_with(DashboardName, '$PROJECT-')].DashboardName" \
    --output text
}

eventbridge_rules() {
  aws events list-rules --region "$REGION" --name-prefix "$PROJECT-" --query 'Rules[].Name' --output text
}

# The functions, their HTTP API and their log groups, by name.
lambda_functions() {
  aws lambda list-functions --region "$REGION" \
    --query "Functions[?starts_with(FunctionName, '$PROJECT-')].FunctionName" --output text
}

# The export bucket by name (the tagging API can list a deleted bucket for a while), and its schedule, which takes no
# tags.
export_buckets() {
  aws s3api list-buckets --prefix "$PROJECT-exports-" --query 'Buckets[].Name' --output text
}

schedules() {
  aws scheduler list-schedules --region "$REGION" --name-prefix "$PROJECT-" --query 'Schedules[].Name' --output text
}

http_apis() {
  aws apigatewayv2 get-apis --region "$REGION" --query "Items[?starts_with(Name, '$PROJECT-')].Name" --output text
}

app_log_groups() {
  local prefix
  for prefix in "/aws/lambda/$PROJECT-" "/aws/apigateway/$PROJECT-"; do
    aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$prefix" \
      --query 'logGroups[].logGroupName' --output text || return 1
  done
}

# Lambda names its interfaces after the function; it deletes them on its own, after the function is gone.
lambda_network_interfaces() {
  aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=description,Values=AWS Lambda VPC ENI-$PROJECT-*" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
}

# IAM is global: roles and instance profiles named <project>-*, except the bootstrap layer's CI roles.
iam_roles() {
  aws iam list-roles \
    --query "Roles[?starts_with(RoleName, '$PROJECT-') && !starts_with(RoleName, '$PROJECT-ci-')].RoleName" --output text
}

iam_instance_profiles() {
  aws iam list-instance-profiles \
    --query "InstanceProfiles[?starts_with(InstanceProfileName, '$PROJECT-')].InstanceProfileName" --output text
}

echo "Leftovers check for $PROJECT in $REGION (anything tagged Project=$PROJECT outside the bootstrap, image and secrets layers):"
check "tagged resources (not bootstrap, image or secrets)" tagged_not_bootstrap
check "EC2 instances (not terminated)" running_instances
check "EBS volumes" existing_volumes
check "network interfaces" existing_network_interfaces
check "CloudFront functions (by name)" cloudfront_functions
check "CloudFront KeyValueStores (by name)" cloudfront_key_value_stores
check "CloudFront VPC origins (by name)" cloudfront_vpc_origins
check "Aurora clusters (by name)" aurora_clusters
check "Aurora instances (by name)" aurora_instances
check "Aurora master user secrets" aurora_master_secrets
check "DMS replication instances (by name)" dms_replication_instances
check "DMS endpoints (by name)" dms_endpoints
check "DMS tasks (by name)" dms_tasks
check "DMS subnet groups (by name)" dms_subnet_groups
check "DMS task log groups (by name)" dms_log_groups
check "CloudWatch alarms (by name)" cloudwatch_alarms
check "CloudWatch dashboards (by name)" cloudwatch_dashboards
check "EventBridge rules (by name)" eventbridge_rules
check "Lambda functions (by name)" lambda_functions
check "export buckets (by name)" export_buckets
check "EventBridge Scheduler schedules (by name)" schedules
check "Lambda network interfaces (by description)" lambda_network_interfaces
check "HTTP APIs (by name)" http_apis
check "function and API log groups (by name)" app_log_groups
check "IAM roles (by name)" iam_roles
check "IAM instance profiles (by name)" iam_instance_profiles

echo "RESULT leftovers total=$total status=$([[ $total -eq 0 ]] && echo PASS || echo FAIL)"
[[ $total -eq 0 ]]

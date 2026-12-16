# Alarms and the dashboard (ADR-0017). Alarms notify the bootstrap layer's SNS topic on ALARM only: an OK action also
# fires when a new alarm first reaches OK, which would mean an email per alarm on every make up. make status lists
# every alarm's state. Each must stay quiet through a normal cycle (up, shifts, cutover, decommission, down).
# The legacy server's status-check alarm and DMS's lag alarm live in their own modules and go with them.

locals {
  alarm_actions = [var.alerts_topic_arn]
  front_door    = ["DistributionId", var.distribution_id, "Region", "Global"]
}

# ---------------------------------------------------------------- alarms

# More than 30% of the front door's requests answered 5xx for 3 minutes in a row, each minute judged on its own. The
# write freeze answers writes 503 on purpose, and writes are about a quarter of traffic, so even a freeze that refused
# every write stays under 30% (Phase 9.2: 17.4% in its worst minute); an origin that is down fails reads too and reads
# near 100%. A 10-minute average could not tell them apart: freezes run 137 to 190 s, and the average covers only the
# minutes with data. A minute with fewer than 50 requests counts as fine, since one failed script request would read as
# 20% or more. CloudFront's metrics exist only in us-east-1, the platform's region.
resource "aws_cloudwatch_metric_alarm" "front_door_5xx" {
  alarm_name          = "${var.name}-front-door-5xx"
  alarm_description   = "Front door: over 30% of requests 5xx for 3 minutes in a row, at 50 or more a minute (ADR-0017)"
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 30
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  metric_query {
    id = "rate"
    metric {
      namespace   = "AWS/CloudFront"
      metric_name = "5xxErrorRate"
      period      = 60
      stat        = "Average"
      dimensions = {
        DistributionId = var.distribution_id
        Region         = "Global"
      }
    }
  }

  metric_query {
    id = "requests"
    metric {
      namespace   = "AWS/CloudFront"
      metric_name = "Requests"
      period      = 60
      stat        = "Sum"
      dimensions = {
        DistributionId = var.distribution_id
        Region         = "Global"
      }
    }
  }

  metric_query {
    id          = "loaded_rate"
    expression  = "IF(requests >= 50, rate, 0)"
    label       = "5xx rate (%), in a minute of 50 requests or more"
    return_data = true
  }
}

# Five or more 5xx from the new API in 5 minutes. The freeze's 503s come from the router, before API Gateway, so they
# do not count here.
resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name          = "${var.name}-api-5xx"
  alarm_description   = "New API: 5 or more 5xx answers in 5 minutes (ADR-0017)"
  namespace           = "AWS/ApiGateway"
  metric_name         = "5xx"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    ApiId = var.api_id
  }
  alarm_actions = local.alarm_actions
}

# Any throttled invocation, summed over the functions: the account's concurrency quota is far above this load, so a
# throttle is never normal.
resource "aws_cloudwatch_metric_alarm" "throttles" {
  alarm_name          = "${var.name}-function-throttles"
  alarm_description   = "Functions: an invocation was throttled (ADR-0017)"
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  dynamic "metric_query" {
    for_each = var.functions
    content {
      id = "t_${replace(metric_query.key, "-", "_")}"
      metric {
        namespace   = "AWS/Lambda"
        metric_name = "Throttles"
        period      = 300
        stat        = "Sum"
        dimensions = {
          FunctionName = metric_query.value
        }
      }
    }
  }

  metric_query {
    id          = "throttles"
    expression  = "SUM([${join(", ", [for name in keys(var.functions) : "t_${replace(name, "-", "_")}"])}])"
    label       = "Throttles, all functions"
    return_data = true
  }
}

# The nightly export failed (each of Lambda's retries counts).
resource "aws_cloudwatch_metric_alarm" "export_errors" {
  alarm_name          = "${var.name}-export-errors"
  alarm_description   = "Nightly export: the function failed (ADR-0017; rerun with make export-check DAYS=...)"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    FunctionName = var.functions["export"]
  }
  alarm_actions = local.alarm_actions
}

# ---------------------------------------------------------------- the dashboard

locals {
  # One line per function for a Lambda metric.
  per_function = { for metric in ["Invocations", "Errors", "Throttles", "Duration", "ConcurrentExecutions"] :
    metric => [for name, function in var.functions : ["AWS/Lambda", metric, "FunctionName", function, {
      label = contains(["Errors", "Throttles"], metric) ? "${name} ${lower(metric)}" : name
    }]]
  }
  # A time series over one-minute periods.
  series = { type = "metric", view = "timeSeries", period = 60, region = var.region }

  rows = [
    [
      merge(local.series, {
        title = "Front door: requests a minute, legacy and new"
        stat  = "Sum"
        metrics = [
          concat(["AWS/CloudFront", "Requests"], local.front_door, [{ id = "all", label = "all", region = "us-east-1" }]),
          ["AWS/ApiGateway", "Count", "ApiId", var.api_id, { id = "new", label = "new (API Gateway)" }],
          [{ expression = "all - new", id = "legacy", label = "legacy (the rest)" }],
        ]
      }),
      merge(local.series, {
        title = "Front door: error rates (%)"
        stat  = "Average"
        metrics = [
          concat(["AWS/CloudFront", "4xxErrorRate"], local.front_door, [{ region = "us-east-1" }]),
          concat(["AWS/CloudFront", "5xxErrorRate"], local.front_door, [{ region = "us-east-1" }]),
        ]
      }),
      { type = "alarm", title = "Alarms", alarms = local.alarm_arns },
    ],
    [
      merge(local.series, {
        title   = "New API: requests and errors"
        stat    = "Sum"
        metrics = [for metric in ["Count", "4xx", "5xx"] : ["AWS/ApiGateway", metric, "ApiId", var.api_id]]
      }),
      merge(local.series, {
        title = "New API: latency (ms)"
        metrics = [for stat in ["p50", "p95", "p99"] :
        ["AWS/ApiGateway", "Latency", "ApiId", var.api_id, { stat = stat, label = stat }]]
      }),
      merge(local.series, {
        title = "Idempotency keys (DynamoDB capacity units)"
        stat  = "Sum"
        metrics = [for metric in ["ConsumedReadCapacityUnits", "ConsumedWriteCapacityUnits"] :
        ["AWS/DynamoDB", metric, "TableName", var.idempotency_table_name]]
      }),
    ],
    [
      merge(local.series, { title = "Functions: invocations", stat = "Sum", metrics = local.per_function["Invocations"] }),
      merge(local.series, {
        title   = "Functions: errors and throttles"
        stat    = "Sum"
        metrics = concat(local.per_function["Errors"], local.per_function["Throttles"])
      }),
      merge(local.series, { title = "Functions: duration p95 (ms)", stat = "p95", metrics = local.per_function["Duration"] }),
    ],
    [
      merge(local.series, {
        title   = "Functions: concurrent executions"
        stat    = "Maximum"
        metrics = local.per_function["ConcurrentExecutions"]
      }),
      merge(local.series, {
        title = "Aurora: capacity (ACU; 0 = paused)"
        metrics = [for stat in ["Average", "Maximum"] :
        ["AWS/RDS", "ServerlessDatabaseCapacity", "DBClusterIdentifier", var.database_cluster_identifier, { stat = stat, label = stat }]]
      }),
      merge(local.series, {
        title   = "Aurora: connections"
        stat    = "Maximum"
        metrics = [["AWS/RDS", "DatabaseConnections", "DBClusterIdentifier", var.database_cluster_identifier]]
      }),
    ],
    # The legacy side, while it exists.
    concat(
      var.legacy_enabled ? [merge(local.series, {
        title   = "Legacy server: CPU (%)"
        stat    = "Average"
        metrics = [["AWS/EC2", "CPUUtilization", "InstanceId", var.legacy_instance_id]]
      })] : [],
      var.replication_enabled ? [merge(local.series, {
        title = "DMS: replication lag (s)"
        stat  = "Maximum"
        metrics = [for metric in ["CDCLatencySource", "CDCLatencyTarget"] : ["AWS/DMS", metric,
        "ReplicationInstanceIdentifier", var.dms_instance_id, "ReplicationTaskIdentifier", var.dms_task_id]]
      })] : [],
    ),
  ]

  alarm_arns = concat([
    aws_cloudwatch_metric_alarm.front_door_5xx.arn,
    aws_cloudwatch_metric_alarm.api_5xx.arn,
    aws_cloudwatch_metric_alarm.throttles.arn,
    aws_cloudwatch_metric_alarm.export_errors.arn,
  ], var.legacy_alarm_arns)

  # Each row shares the width. A widget's type sits beside its properties; everything else is a property.
  widgets = flatten([for r, row in [for row in local.rows : row if length(row) > 0] : [
    for c, w in row : {
      type       = w.type
      x          = c * floor(24 / length(row))
      y          = r * 6
      width      = floor(24 / length(row))
      height     = 6
      properties = { for k, v in w : k => v if k != "type" }
    }
  ]])
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.name
  dashboard_body = jsonencode({ widgets = local.widgets })
}

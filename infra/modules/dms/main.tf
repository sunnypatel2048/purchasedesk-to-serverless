# AWS DMS (ADR-0014): one replication instance, a SQL Server source, an Aurora PostgreSQL target, and one task that
# does a full load and then follows every change, in one direction, until the write cutover stops it.
#
# No real password is in Terraform: both endpoints are created with a placeholder (Terraform would keep a real one in
# state as plain text) and scripts/dms.sh sets the real ones from Parameter Store before it starts the task. That is
# also why the task is created stopped.

# ---------------------------------------------------------------- network: reachable from nothing, reaches two ports

resource "aws_dms_replication_subnet_group" "this" {
  replication_subnet_group_id          = var.name
  replication_subnet_group_description = "DMS: the private subnets (with the legacy server)"
  subnet_ids                           = var.subnet_ids

  tags = { Name = var.name }
}

# Nothing connects to the replication instance; it opens connections to SQL Server and to Aurora only.
resource "aws_security_group" "dms" {
  name        = "${var.name}-dms"
  description = "DMS replication instance: out to SQL Server 1433 and Aurora 5432 only"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-dms" }
}

resource "aws_vpc_security_group_egress_rule" "to_sql_server" {
  security_group_id            = aws_security_group.dms.id
  description                  = "SQL Server on the legacy server"
  ip_protocol                  = "tcp"
  from_port                    = 1433
  to_port                      = 1433
  referenced_security_group_id = var.legacy_security_group_id
}

resource "aws_vpc_security_group_egress_rule" "to_aurora" {
  security_group_id            = aws_security_group.dms.id
  description                  = "Aurora PostgreSQL"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = var.database_security_group_id
}

resource "aws_vpc_security_group_ingress_rule" "sql_server_from_dms" {
  security_group_id            = var.legacy_security_group_id
  description                  = "SQL Server from the DMS replication instance only"
  ip_protocol                  = "tcp"
  from_port                    = 1433
  to_port                      = 1433
  referenced_security_group_id = aws_security_group.dms.id
}

resource "aws_vpc_security_group_ingress_rule" "aurora_from_dms" {
  security_group_id            = var.database_security_group_id
  description                  = "PostgreSQL from the DMS replication instance only"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.dms.id
}

# ---------------------------------------------------------------- the replication instance

resource "aws_dms_replication_instance" "this" {
  #checkov:skip=CKV_AWS_212:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  #checkov:skip=CKV_AWS_222:Engine versions are pinned in Terraform and upgraded on purpose, not automatically
  replication_instance_id    = var.name
  replication_instance_class = var.instance_class
  engine_version             = var.engine_version
  allocated_storage          = 20 # holds task logs and changes cached during the full load; the data is a few MB

  replication_subnet_group_id = aws_dms_replication_subnet_group.this.id
  vpc_security_group_ids      = [aws_security_group.dms.id]
  publicly_accessible         = false
  multi_az                    = false # made and destroyed every session

  auto_minor_version_upgrade = false
  apply_immediately          = true

  tags = { Name = var.name }
}

# DMS writes task logs to a group named after the replication instance. Created here so it has a retention and
# goes with make down; if DMS ever names it differently, the leftovers check finds the one it made.
resource "aws_cloudwatch_log_group" "tasks" {
  #checkov:skip=CKV_AWS_158:The AWS managed key is enough for task logs in a demo
  #checkov:skip=CKV_AWS_338:Task logs are for debugging a session, kept one day
  name              = "dms-tasks-${var.name}"
  retention_in_days = 1
}

# ---------------------------------------------------------------- endpoints (passwords set by scripts/dms.sh)

# DMS will not create an endpoint without a password, so each starts with this fixed placeholder: it is not a secret,
# and it never works (no login has it). scripts/dms.sh then sets the real password from Parameter Store, and
# ignore_changes keeps Terraform from putting the placeholder back, so no real password is ever in Terraform state.
locals {
  placeholder_password = "set-by-scripts-dms-sh"
}

resource "aws_dms_endpoint" "source" {
  #checkov:skip=CKV_AWS_296:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  endpoint_id   = "${var.name}-sqlserver"
  endpoint_type = "source"
  engine_name   = "sqlserver"

  server_name   = var.source_server_name
  port          = 1433
  database_name = var.source_database_name
  username      = "dms"                      # created at boot, sysadmin (docs/security.md)
  password      = local.placeholder_password # the real one: scripts/dms.sh
  ssl_mode      = "require"

  tags = { Name = "${var.name}-sqlserver" }

  lifecycle {
    ignore_changes = [password]
  }
}

resource "aws_dms_endpoint" "target" {
  #checkov:skip=CKV_AWS_296:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  endpoint_id   = "${var.name}-aurora"
  endpoint_type = "target"
  engine_name   = "aurora-postgresql"

  server_name   = var.target_server_name
  port          = 5432
  database_name = var.target_database_name
  username      = "dms"                      # created by database/migrations/0002_dms_role.sql, least privilege
  password      = local.placeholder_password # the real one: scripts/dms.sh
  ssl_mode      = "require"

  tags = { Name = "${var.name}-aurora" }

  lifecycle {
    ignore_changes = [password]
  }
}

# ---------------------------------------------------------------- the task

locals {
  # Legacy table -> target table, its place in the load (higher loads first: parents before children, so the
  # foreign keys hold without disabling them), and every column's new name. The same map as the column map in
  # docs/sqlserver-to-postgresql.md, plus the lag probe's heartbeat (migration 0003; not application data).
  tables = {
    Suppliers = {
      target = "suppliers", load_order = 4
      columns = {
        Id = "id", Code = "code", Name = "name", Email = "email", IsActive = "is_active", CreatedAt = "created_at"
      }
    }
    PurchaseOrders = {
      target = "purchase_orders", load_order = 3
      columns = {
        Id         = "id", OrderNumber = "order_number", SupplierId = "supplier_id", Status = "status", OrderDate = "order_date",
        RequiredBy = "required_by", Notes = "notes", TotalAmount = "total_amount", CreatedBy = "created_by",
        DecidedBy  = "decided_by", DecidedAt = "decided_at", RowVer = "row_version"
      }
    }
    PurchaseOrderLines = {
      target = "purchase_order_lines", load_order = 2
      columns = {
        Id              = "id", PurchaseOrderId = "purchase_order_id", LineNumber = "line_number", Sku = "sku",
        Description     = "description", Quantity = "quantity", UnitPrice = "unit_price",
        DiscountPercent = "discount_percent", LineAmount = "line_amount"
      }
    }
    AuditLog = {
      target = "audit_log", load_order = 1 # no foreign key
      columns = {
        Id    = "id", OccurredAt = "occurred_at", Action = "action", PurchaseOrderId = "purchase_order_id",
        Actor = "actor", Detail = "detail"
      }
    }
    ReplicationHeartbeat = {
      target  = "replication_heartbeat", load_order = 0 # created by the boot script; received_at is Aurora's own
      columns = { Id = "id", SentAt = "sent_at" }
    }
  }

  # Object locators name the source objects; "value" is the new name.
  mapping_rules = concat(
    [for table, t in local.tables : {
      "rule-type"      = "selection"
      "rule-name"      = "include-${table}"
      "rule-action"    = "include"
      "object-locator" = { "schema-name" = var.source_schema, "table-name" = table }
      "load-order"     = tostring(t.load_order)
    }],
    [{
      "rule-type"      = "transformation"
      "rule-name"      = "schema-${var.source_schema}"
      "rule-action"    = "rename"
      "rule-target"    = "schema"
      "object-locator" = { "schema-name" = var.source_schema }
      "value"          = var.target_schema
    }],
    [for table, t in local.tables : {
      "rule-type"      = "transformation"
      "rule-name"      = "table-${table}"
      "rule-action"    = "rename"
      "rule-target"    = "table"
      "object-locator" = { "schema-name" = var.source_schema, "table-name" = table }
      "value"          = t.target
    }],
    flatten([for table, t in local.tables : [for column, target in t.columns : {
      "rule-type"      = "transformation"
      "rule-name"      = "column-${table}-${column}"
      "rule-action"    = "rename"
      "rule-target"    = "column"
      "object-locator" = { "schema-name" = var.source_schema, "table-name" = table, "column-name" = column }
      "value"          = target
    }]]),
  )

  table_mappings = jsonencode({
    rules = [for i, rule in local.mapping_rules : merge(rule, { "rule-id" = tostring(i + 1) })]
  })

  task_settings = jsonencode({
    FullLoadSettings = {
      TargetTablePrepMode = "DO_NOTHING" # the schema comes from the migrations; DMS only fills it
      MaxFullLoadSubTasks = 1            # one table at a time, in load order (ADR-0014)
    }
    ControlTablesSettings = {
      ControlSchema = "awsdms_control" # DMS's own tables, apart from the application's
    }
    ValidationSettings = {
      EnableValidation = true
    }
    Logging = {
      EnableLogging = true
    }
  })
}

resource "aws_dms_replication_task" "this" {
  replication_task_id      = "${var.name}-full-load-and-cdc"
  migration_type           = "full-load-and-cdc"
  replication_instance_arn = aws_dms_replication_instance.this.replication_instance_arn
  source_endpoint_arn      = aws_dms_endpoint.source.endpoint_arn
  target_endpoint_arn      = aws_dms_endpoint.target.endpoint_arn
  table_mappings           = local.table_mappings

  replication_task_settings = local.task_settings
  start_replication_task    = false # scripts/dms.sh starts it once the passwords are set

  tags = { Name = "${var.name}-full-load-and-cdc" }

  depends_on = [aws_cloudwatch_log_group.tasks]
}

# ---------------------------------------------------------------- alarms, to the bootstrap layer's alerts topic

# A failed task: DMS sends its task events to EventBridge (AWS recommends this over DMS's own SNS subscriptions).
# Not filtered on the task's ARN: this project runs one task, and a filter that never matched would fail silently.
resource "aws_cloudwatch_event_rule" "task_failed" {
  name        = "${var.name}-dms-task-failed"
  description = "An AWS DMS replication task failed (ADR-0014)"
  event_pattern = jsonencode({
    source        = ["aws.dms"]
    "detail-type" = ["DMS Replication Task State Change"]
    detail        = { category = ["Failure"] }
  })
}

resource "aws_cloudwatch_event_target" "task_failed" {
  rule = aws_cloudwatch_event_rule.task_failed.name
  arn  = var.alerts_topic_arn
}

# High lag: changes waiting more than a minute to reach Aurora, for two 5-minute periods running. CDCLatencyTarget
# includes the source side. DMS publishes it only while changes flow, so no data is not a breach. make lag measures
# the lag directly.
resource "aws_cloudwatch_metric_alarm" "lag" {
  alarm_name          = "${var.name}-dms-replication-lag"
  alarm_description   = "AWS DMS: changes took more than 60 seconds to reach Aurora for 10 minutes (ADR-0014; make lag)"
  namespace           = "AWS/DMS"
  metric_name         = "CDCLatencyTarget"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 60
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    ReplicationInstanceIdentifier = aws_dms_replication_instance.this.replication_instance_id
    ReplicationTaskIdentifier     = element(split(":", aws_dms_replication_task.this.replication_task_arn), 6)
  }
  alarm_actions = [var.alerts_topic_arn]
  ok_actions    = [var.alerts_topic_arn]
}

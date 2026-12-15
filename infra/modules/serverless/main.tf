# The new API: the two read functions (Phase 6.3) and the write function (Phase 8.1) behind an API Gateway HTTP API
# (ADR-0006, ADR-0015), and the nightly export (Phase 7.4, export.tf), which no route reaches.
#
#   caller --JWT--> API Gateway (Cognito authorizer, scope purchasedesk/read or /write) --> Lambda in the private
#          subnets --IAM token over TLS--> Aurora, as the function's own database user
#
# API Gateway calls each function's "live" alias, which points at its newest published version. SnapStart (ADR-0006,
# Phase 6.6) works only on published versions, so the switch below changes nothing else.
#
# The API functions need nothing outside the VPC: the database token is signed locally with the role's credentials,
# and their logs go out through Lambda itself. The export also writes to S3, and orders-write keeps its idempotency
# keys in DynamoDB (idempotency.tf), each through its free gateway endpoint. The code comes from
# releases/app/<commit>/ (app-release.yml).

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # Each function: its database user (migrations 0004 to 0006), the routes it serves and the token scope they need,
  # its memory and timeout.
  functions = {
    "suppliers-read" = {
      database_user = "suppliers_read"
      routes        = ["GET /api/suppliers", "GET /api/suppliers/{id}"]
      scope         = "read"
      memory_size   = 1024 # CPU scales with memory; cold starts are measured in Phase 6.6
      timeout       = 30   # API Gateway's limit; an Aurora resume takes about 15 s
    }
    "orders-read" = {
      database_user = "orders_read"
      routes        = ["GET /api/purchase-orders", "GET /api/purchase-orders/{id}"]
      scope         = "read"
      memory_size   = 1024
      timeout       = 30
    }
    "orders-write" = {
      database_user = "orders_write"
      routes = [
        "POST /api/purchase-orders",
        "POST /api/purchase-orders/{id}/approve",
        "POST /api/purchase-orders/{id}/reject",
      ]
      scope       = "write" # a token that may only read cannot create or decide orders
      memory_size = 1024
      timeout     = 30
    }
    "export" = {
      database_user = "export_read"
      routes        = [] # run by EventBridge Scheduler (export.tf), not through the API
      scope         = null
      memory_size   = 512
      timeout       = 120 # the legacy program's command timeout
    }
  }

  # What each function needs in its environment besides the database.
  extra_environment = {
    "orders-write" = {
      Orders__ApprovalLimit  = var.approval_limit # legacy's Web.config ApprovalLimit
      Idempotency__TableName = aws_dynamodb_table.idempotency.name
    }
    "export" = { EXPORT_BUCKET = aws_s3_bucket.exports.id }
  }

  # The functions API Gateway calls, and each route's function.
  api_functions = { for name, f in local.functions : name => f if length(f.routes) > 0 }
  routes        = merge([for function, f in local.api_functions : { for route in f.routes : route => function }]...)
}

# ---------------------------------------------------------------- network: out to Aurora 5432, S3 and DynamoDB, nothing in

resource "aws_security_group" "functions" {
  name        = "${var.name}-functions"
  description = "Functions: out to Aurora 5432, and S3 and DynamoDB 443, only"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-functions" }
}

resource "aws_vpc_security_group_egress_rule" "to_aurora" {
  security_group_id            = aws_security_group.functions.id
  description                  = "Aurora PostgreSQL"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = var.database_security_group_id
}

# S3 through the gateway endpoint, for the export. Only the export's role may write, and only to its bucket.
data "aws_ec2_managed_prefix_list" "s3" {
  name = "com.amazonaws.${var.region}.s3"
}

resource "aws_vpc_security_group_egress_rule" "to_s3" {
  security_group_id = aws_security_group.functions.id
  description       = "S3 through the gateway endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = data.aws_ec2_managed_prefix_list.s3.id
}

resource "aws_vpc_security_group_ingress_rule" "aurora_from_functions" {
  security_group_id            = var.database_security_group_id
  description                  = "PostgreSQL from the functions"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.functions.id
}

# ---------------------------------------------------------------- one role per function

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "function" {
  for_each = local.functions

  name               = "${var.name}-${each.key}"
  description        = "The ${each.key} function: its network interfaces, logs and traces, and sign-in as ${each.value.database_user}"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

# Network interfaces in the VPC and writing its logs (AWS managed).
resource "aws_iam_role_policy_attachment" "vpc_access" {
  for_each = local.functions

  role       = aws_iam_role.function[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# Its X-Ray traces (AWS managed; ADR-0017). Lambda's own daemon sends them.
resource "aws_iam_role_policy_attachment" "xray" {
  for_each = local.functions

  role       = aws_iam_role.function[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

# A database token for its own user, and no other (ADR-0015).
data "aws_iam_policy_document" "database" {
  for_each = local.functions

  statement {
    sid       = "SignInAsItsOwnUser"
    actions   = ["rds-db:connect"]
    resources = ["arn:aws:rds-db:${var.region}:${local.account_id}:dbuser:${var.database_resource_id}/${each.value.database_user}"]
  }
}

resource "aws_iam_role_policy" "database" {
  for_each = local.functions

  name   = "database-sign-in"
  role   = aws_iam_role.function[each.key].id
  policy = data.aws_iam_policy_document.database[each.key].json
}

# ---------------------------------------------------------------- functions

# Created here, not by Lambda on first use, so make down removes them and the retention is set.
resource "aws_cloudwatch_log_group" "function" {
  #checkov:skip=CKV_AWS_158:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  #checkov:skip=CKV_AWS_338:Function logs are for debugging a session, kept a week
  for_each = local.functions

  name              = "/aws/lambda/${var.name}-${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_lambda_function" "this" {
  #checkov:skip=CKV_AWS_115:No reserved concurrency: it would come out of the account's small unreserved pool; API Gateway throttling caps load
  #checkov:skip=CKV_AWS_116:Reads are invoked synchronously by API Gateway; a failed export is retried by Lambda and rerun with a date
  #checkov:skip=CKV_AWS_173:The environment holds no secrets (database host and user name); the AWS managed key encrypts it
  #checkov:skip=CKV_AWS_272:Code integrity comes from the release: immutable keys by commit and SHA-256 checked in CI (ADR-0010)
  for_each = local.functions

  function_name = "${var.name}-${each.key}"
  description   = "PurchaseDesk ${each.key} (release ${substr(var.release_commit, 0, 7)})"
  role          = aws_iam_role.function[each.key].arn
  runtime       = "dotnet10"
  architectures = ["arm64"]
  handler       = var.release_handlers["${each.key}.zip"]
  memory_size   = each.value.memory_size
  timeout       = each.value.timeout
  publish       = true # every change is a new version, which the live alias follows

  # Lambda initialises the version once, runs the warm-up requests (ReadApi.CreateBuilder) and snapshots it; a cold
  # start restores the snapshot instead of starting .NET. Off by default until make coldstart has measured both.
  dynamic "snap_start" {
    for_each = var.snapstart ? [1] : []
    content {
      apply_on = "PublishedVersions"
    }
  }

  s3_bucket = var.artifact_bucket
  s3_key    = "releases/app/${var.release_commit}/${each.key}.zip"

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [aws_security_group.functions.id]
  }

  environment {
    variables = merge({
      # No password: the user has none, and the function signs in with an IAM token (ADR-0015).
      ConnectionStrings__PurchaseDesk = "Host=${var.database_endpoint};Port=${var.database_port};Database=${var.database_name};Username=${each.value.database_user}"
      Database__IamAuthentication     = "true"
    }, lookup(local.extra_environment, each.key, {}))
  }

  # Every invocation traced (ADR-0017): Powertools adds the AWS SDK calls and Aurora queries as subsegments.
  tracing_config {
    mode = "Active"
  }

  logging_config {
    log_format            = "JSON"
    log_group             = aws_cloudwatch_log_group.function[each.key].name
    application_log_level = "INFO"
    system_log_level      = "INFO" # platform.report: init or restore duration, for make coldstart
  }

  depends_on = [
    aws_iam_role_policy_attachment.vpc_access,
    aws_iam_role_policy_attachment.xray,
    aws_iam_role_policy.database,
  ]
}

resource "aws_lambda_alias" "live" {
  for_each = local.functions

  name             = "live"
  description      = "What API Gateway or the schedule calls: the newest published version"
  function_name    = aws_lambda_function.this[each.key].function_name
  function_version = aws_lambda_function.this[each.key].version
}

# ---------------------------------------------------------------- API Gateway HTTP API

resource "aws_apigatewayv2_api" "this" {
  name          = "${var.name}-api"
  description   = "PurchaseDesk new API (behind the CloudFront front door)"
  protocol_type = "HTTP"
}

# Cognito access tokens carry the app client in client_id, which API Gateway checks against the audience.
resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.this.id
  name             = "cognito"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]

  jwt_configuration {
    issuer   = "https://cognito-idp.${var.region}.amazonaws.com/${var.user_pool_id}"
    audience = [var.client_id]
  }
}

resource "aws_apigatewayv2_integration" "function" {
  for_each = local.api_functions

  api_id                 = aws_apigatewayv2_api.this.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_alias.live[each.key].invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 30000
}

resource "aws_apigatewayv2_route" "this" {
  for_each = local.routes

  api_id               = aws_apigatewayv2_api.this.id
  route_key            = each.key
  target               = "integrations/${aws_apigatewayv2_integration.function[each.value].id}"
  authorization_type   = "JWT"
  authorizer_id        = aws_apigatewayv2_authorizer.cognito.id
  authorization_scopes = ["${var.name}/${local.functions[each.value].scope}"]
}

resource "aws_lambda_permission" "api" {
  for_each = local.api_functions

  statement_id  = "AllowApiGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.this[each.key].function_name
  qualifier     = aws_lambda_alias.live[each.key].name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.this.execution_arn}/*/*"
}

resource "aws_cloudwatch_log_group" "access" {
  #checkov:skip=CKV_AWS_158:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  #checkov:skip=CKV_AWS_338:Access logs are for debugging a session, kept a week
  name              = "/aws/apigateway/${var.name}-api"
  retention_in_days = var.log_retention_days
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.this.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit  = var.throttle_rate_limit
    throttling_burst_limit = var.throttle_burst_limit
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.access.arn
    format = jsonencode({
      requestId         = "$context.requestId"
      time              = "$context.requestTime"
      ip                = "$context.identity.sourceIp"
      route             = "$context.routeKey"
      status            = "$context.status"
      latencyMs         = "$context.responseLatency"
      integrationMs     = "$context.integrationLatency"
      integrationStatus = "$context.integrationStatus"
      authorizerError   = "$context.authorizer.error"
      integrationError  = "$context.integrationErrorMessage"
      clientId          = "$context.authorizer.claims.client_id"
      responseLength    = "$context.responseLength"
      userAgent         = "$context.identity.userAgent"
    })
  }
}

# The platform layer: everything `make up` creates and `make down` destroys (ADR-0007). DMS runs behind
# replication_enabled (and needs the legacy server); later phases add the functions.

data "aws_caller_identity" "current" {}

# The bootstrap layer's alerts topic (an email subscription survives make down there).
data "aws_sns_topic" "alerts" {
  name = "${var.project}-alerts"
}

locals {
  # Named by the bootstrap layer; built here so the account ID never appears in the repo.
  artifact_bucket = "${var.project}-artifacts-${data.aws_caller_identity.current.account_id}-${var.region}"
}

module "network" {
  source = "../modules/network"

  name                  = var.project
  region                = var.region
  vpc_cidr              = var.vpc_cidr
  availability_zone_ids = var.availability_zone_ids

  # S3 and DynamoDB for the functions and the legacy server's release. Systems Manager (administration, Parameter
  # Store, the boot association) only while the legacy server exists: make decommission removes them with it. SSM
  # Agent 3.3.40+ needs no ec2messages endpoint (ADR-0011).
  gateway_endpoints   = ["s3", "dynamodb"]
  interface_endpoints = var.legacy_enabled ? ["ssm", "ssmmessages"] : []
}

# ---------------------------------------------------------------- the target database (ADR-0005)

# Not behind a switch: Aurora outlives the legacy server after decommission. Its schema is applied after apply by
# scripts/db-migrate.sh, through the Data API (ADR-0013).
module "database" {
  source = "../modules/database"

  name            = var.project
  vpc_id          = module.network.vpc_id
  subnet_ids      = module.network.database_subnet_ids
  engine_version  = var.database_engine_version
  database_name   = var.database_name
  master_username = "${var.project}_admin"
}

# ---------------------------------------------------------------- the release the legacy server runs (ADR-0010)

# releases/legacy-latest.json names the newest release, unless legacy_release_commit pins one.
data "aws_s3_object" "legacy_latest" {
  count = var.legacy_enabled && var.legacy_release_commit == "" ? 1 : 0

  bucket = local.artifact_bucket
  key    = "releases/legacy-latest.json"
}

locals {
  legacy_release_commit = var.legacy_release_commit != "" ? var.legacy_release_commit : try(jsondecode(data.aws_s3_object.legacy_latest[0].body).commit, "")
}

# Terraform reads the manifest itself and hands the zips' SHA-256 to the boot script, so the plan shows exactly what
# will be deployed and the server checks the downloads against it.
data "aws_s3_object" "legacy_manifest" {
  count = var.legacy_enabled ? 1 : 0

  bucket = local.artifact_bucket
  key    = "releases/${local.legacy_release_commit}/manifest.json"
}

module "legacy" {
  source = "../modules/legacy"
  count  = var.legacy_enabled ? 1 : 0

  name              = var.project
  region            = var.region
  vpc_id            = module.network.vpc_id
  vpc_cidr          = module.network.vpc_cidr
  subnet_id         = module.network.private_subnet_ids[0] # the zone with the interface endpoints
  s3_prefix_list_id = module.network.s3_prefix_list_id

  instance_type     = var.legacy_instance_type
  sql_max_memory_mb = var.legacy_sql_max_memory_mb

  artifact_bucket        = local.artifact_bucket
  release_commit         = local.legacy_release_commit
  release_files          = { for name, file in jsondecode(data.aws_s3_object.legacy_manifest[0].body).files : name => file.sha256 }
  api_key_parameter      = var.legacy_api_key_parameter
  dms_password_parameter = var.legacy_dms_password_parameter
  alerts_topic_arn       = data.aws_sns_topic.alerts.arn

  # The endpoints must exist before the server boots, and on destroy the server goes first.
  depends_on = [module.network]
}

# ---------------------------------------------------------------- the front door (ADR-0004)

# Defined below the new read path, whose API is its second origin. It exists while either side does.
# ---------------------------------------------------------------- new read path (ADR-0006, ADR-0015)

# The release to deploy, as for legacy: the newest unless app_release_commit pins one.
data "aws_s3_object" "app_latest" {
  count = var.app_enabled && var.app_release_commit == "" ? 1 : 0

  bucket = local.artifact_bucket
  key    = "releases/app-latest.json"
}

locals {
  app_release_commit = var.app_release_commit != "" ? var.app_release_commit : try(jsondecode(data.aws_s3_object.app_latest[0].body).commit, "")
}

data "aws_s3_object" "app_manifest" {
  count = var.app_enabled ? 1 : 0

  bucket = local.artifact_bucket
  key    = "releases/app/${local.app_release_commit}/manifest.json"
}

# Not secrets: the pool's ID (bootstrap layer) and the callers' client ID (make secrets). The secret stays in Cognito.
data "aws_ssm_parameter" "auth" {
  for_each = var.app_enabled ? var.auth_parameters : {}

  name = each.value
}

module "serverless" {
  source = "../modules/serverless"
  count  = var.app_enabled ? 1 : 0

  name                       = var.project
  region                     = var.region
  vpc_id                     = module.network.vpc_id
  subnet_ids                 = module.network.private_subnet_ids
  database_security_group_id = module.database.security_group_id
  database_endpoint          = module.database.endpoint
  database_port              = module.database.port
  database_name              = module.database.database_name
  database_resource_id       = module.database.cluster_resource_id

  artifact_bucket  = local.artifact_bucket
  release_commit   = local.app_release_commit
  release_handlers = { for name, file in jsondecode(data.aws_s3_object.app_manifest[0].body).files : name => file.handler }
  snapstart        = var.app_snapstart
  approval_limit   = var.app_approval_limit

  user_pool_id = data.aws_ssm_parameter.auth["user_pool_id"].value
  client_id    = data.aws_ssm_parameter.auth["client_id"].value
}

# The front door outlives the legacy server: make decommission removes only its legacy origin.
module "edge" {
  source = "../modules/edge"
  count  = var.legacy_enabled || var.app_enabled ? 1 : 0

  name                   = var.project
  legacy_origin_enabled  = var.legacy_enabled
  legacy_origin_attached = var.legacy_origin_attached
  legacy_instance_arn    = try(module.legacy[0].instance_arn, "")
  legacy_private_dns     = try(module.legacy[0].private_dns, "")
  new_origin_enabled     = var.app_enabled
  new_origin_domain      = try(module.serverless[0].api_domain, "")
}

# ---------------------------------------------------------------- replication: SQL Server to Aurora (ADR-0014)

# Until the write cutover: decommission (Phase 9) turns replication_enabled off with the legacy server.
module "dms" {
  source = "../modules/dms"
  count  = var.legacy_enabled && var.replication_enabled ? 1 : 0

  name                       = var.project
  vpc_id                     = module.network.vpc_id
  subnet_ids                 = module.network.private_subnet_ids
  legacy_security_group_id   = module.legacy[0].security_group_id
  database_security_group_id = module.database.security_group_id

  source_server_name   = module.legacy[0].private_dns
  target_server_name   = module.database.endpoint
  target_database_name = module.database.database_name
  alerts_topic_arn     = data.aws_sns_topic.alerts.arn
}

# ---------------------------------------------------------------- alarms and the dashboard (ADR-0017)

# With the new side: the alarms watch the front door, the API and the functions. The legacy side's widgets go with it
# at decommission, which changes the dashboard in place.
module "observability" {
  source = "../modules/observability"
  count  = var.app_enabled ? 1 : 0

  name             = var.project
  region           = var.region
  alerts_topic_arn = data.aws_sns_topic.alerts.arn

  distribution_id             = module.edge[0].distribution_id
  api_id                      = module.serverless[0].api_id
  functions                   = module.serverless[0].functions
  database_cluster_identifier = module.database.cluster_identifier
  idempotency_table_name      = module.serverless[0].idempotency_table_name

  legacy_enabled      = var.legacy_enabled
  legacy_instance_id  = try(module.legacy[0].instance_id, "")
  replication_enabled = var.legacy_enabled && var.replication_enabled
  dms_instance_id     = try(module.dms[0].replication_instance_id, "")
  dms_task_id         = try(module.dms[0].task_id, "")
  legacy_alarm_arns   = concat(try([module.legacy[0].status_alarm_arn], []), try([module.dms[0].lag_alarm_arn], []))
}

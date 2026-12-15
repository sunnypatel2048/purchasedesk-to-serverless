output "vpc_id" {
  description = "The platform VPC."
  value       = module.network.vpc_id
}

output "private_subnet_ids" {
  description = "Private subnets, one per zone."
  value       = module.network.private_subnet_ids
}

output "database_subnet_ids" {
  description = "Database subnets, one per zone."
  value       = module.network.database_subnet_ids
}

output "legacy_instance_id" {
  description = "The legacy server (null when legacy_enabled is false)."
  value       = try(module.legacy[0].instance_id, null)
}

output "legacy_release_commit" {
  description = "The release the legacy server runs."
  value       = var.legacy_enabled ? local.legacy_release_commit : null
}

output "legacy_boot_association_id" {
  description = "The boot association, for reading the boot script's output."
  value       = try(module.legacy[0].boot_association_id, null)
}

output "front_door_url" {
  description = "The front door, https://<id>.cloudfront.net: the only way in from the internet."
  value       = try(module.edge[0].url, null)
}

output "front_door_distribution_id" {
  description = "The CloudFront distribution."
  value       = try(module.edge[0].distribution_id, null)
}

output "front_door_key_value_store_arn" {
  description = "The weights and write-freeze store."
  value       = try(module.edge[0].key_value_store_arn, null)
}

output "front_door_function_name" {
  description = "The router function, for aws cloudfront test-function."
  value       = try(module.edge[0].function_name, null)
}

output "database_cluster_arn" {
  description = "The Aurora cluster: the Data API's resource ARN."
  value       = module.database.cluster_arn
}

output "database_secret_arn" {
  description = "The RDS-managed master user secret's ARN (never its value): the Data API's secret ARN."
  value       = module.database.master_user_secret_arn
}

output "database_name" {
  description = "The application database in Aurora."
  value       = module.database.database_name
}

output "database_endpoint" {
  description = "Aurora's writer endpoint, inside the VPC."
  value       = module.database.endpoint
}

output "database_security_group_id" {
  description = "Aurora's security group, for the ingress rules later phases add."
  value       = module.database.security_group_id
}

output "dms_lag_alarm_name" {
  description = "The CloudWatch alarm on replication lag (make status shows its state)."
  value       = try(module.dms[0].lag_alarm_name, null)
}

output "app_release_commit" {
  description = "The app release the functions run."
  value       = var.app_enabled ? local.app_release_commit : null
}

output "api_endpoint" {
  description = "The HTTP API's own URL. Callers use the front door; scripts use this to test the new side alone."
  value       = try(module.serverless[0].api_endpoint, null)
}

output "app_function_names" {
  description = "The read functions."
  value       = try(module.serverless[0].function_names, [])
}

output "write_function_name" {
  description = "The orders-write function (empty when the app is off)."
  value       = try(module.serverless[0].write_function_name, "")
}

output "idempotency_table_name" {
  description = "The DynamoDB table of order creation's idempotency keys (empty when the app is off)."
  value       = try(module.serverless[0].idempotency_table_name, "")
}

output "export_function_name" {
  description = "The export function (Phase 7.4); empty when the app is off."
  value       = try(module.serverless[0].export_function_name, "")
}

output "export_bucket" {
  description = "The export bucket; empty when the app is off."
  value       = try(module.serverless[0].export_bucket, "")
}

output "export_schedule_name" {
  description = "The nightly export schedule; empty when the app is off."
  value       = try(module.serverless[0].export_schedule_name, "")
}

output "dms_task_arn" {
  description = "The DMS full-load-and-CDC task (created stopped; scripts/dms.sh starts it)."
  value       = try(module.dms[0].task_arn, null)
}

output "dms_source_endpoint_arn" {
  description = "The DMS SQL Server endpoint."
  value       = try(module.dms[0].source_endpoint_arn, null)
}

output "dms_target_endpoint_arn" {
  description = "The DMS Aurora endpoint."
  value       = try(module.dms[0].target_endpoint_arn, null)
}

output "dms_replication_instance_arn" {
  description = "The DMS replication instance."
  value       = try(module.dms[0].replication_instance_arn, null)
}

output "dashboard_name" {
  description = "The CloudWatch dashboard (null without the new side)."
  value       = try(module.observability[0].dashboard_name, null)
}

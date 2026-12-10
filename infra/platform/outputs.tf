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

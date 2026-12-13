output "cluster_identifier" {
  description = "The Aurora cluster."
  value       = aws_rds_cluster.this.cluster_identifier
}

output "cluster_arn" {
  description = "The Aurora cluster's ARN: the Data API's resource ARN."
  value       = aws_rds_cluster.this.arn
}

output "cluster_resource_id" {
  description = "The cluster's resource ID (cluster-...): IAM database sign-in grants rds-db:connect on it, per user."
  value       = aws_rds_cluster.this.cluster_resource_id
}

output "endpoint" {
  description = "The writer endpoint, inside the VPC."
  value       = aws_rds_cluster.this.endpoint
}

output "port" {
  description = "PostgreSQL port."
  value       = aws_rds_cluster.this.port
}

output "database_name" {
  description = "The application database."
  value       = aws_rds_cluster.this.database_name
}

output "master_user_secret_arn" {
  description = "The RDS-managed master user secret: the Data API's secret ARN. Only its ARN is here, never its value."
  value       = aws_rds_cluster.this.master_user_secret[0].secret_arn
}

output "security_group_id" {
  description = "The database's security group, for the ingress rules later phases add."
  value       = aws_security_group.database.id
}

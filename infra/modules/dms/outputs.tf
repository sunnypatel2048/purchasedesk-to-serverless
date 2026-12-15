output "replication_instance_arn" {
  description = "The replication instance."
  value       = aws_dms_replication_instance.this.replication_instance_arn
}

output "source_endpoint_arn" {
  description = "The SQL Server source endpoint (password set by scripts/dms.sh)."
  value       = aws_dms_endpoint.source.endpoint_arn
}

output "target_endpoint_arn" {
  description = "The Aurora target endpoint (password set by scripts/dms.sh)."
  value       = aws_dms_endpoint.target.endpoint_arn
}

output "task_arn" {
  description = "The full-load-and-CDC task, created stopped."
  value       = aws_dms_replication_task.this.replication_task_arn
}

output "security_group_id" {
  description = "The replication instance's security group."
  value       = aws_security_group.dms.id
}

output "lag_alarm_name" {
  description = "The CloudWatch alarm on replication lag"
  value       = aws_cloudwatch_metric_alarm.lag.alarm_name
}

output "lag_alarm_arn" {
  description = "The CloudWatch alarm on replication lag, for the dashboard."
  value       = aws_cloudwatch_metric_alarm.lag.arn
}

output "replication_instance_id" {
  description = "The replication instance's identifier (the ReplicationInstanceIdentifier metric dimension)."
  value       = aws_dms_replication_instance.this.replication_instance_id
}

output "task_id" {
  description = "The task's resource identifier (the ReplicationTaskIdentifier metric dimension)."
  value       = element(split(":", aws_dms_replication_task.this.replication_task_arn), 6)
}

variable "name" {
  description = "Name prefix for the alarms and the dashboard."
  type        = string
}

variable "region" {
  description = "The region the platform runs in (CloudFront's metrics are in us-east-1 whatever it is)."
  type        = string
}

variable "alerts_topic_arn" {
  description = "The SNS topic alarms notify (bootstrap layer)."
  type        = string
}

variable "distribution_id" {
  description = "The front door's CloudFront distribution."
  type        = string
}

variable "api_id" {
  description = "The HTTP API."
  type        = string
}

variable "functions" {
  description = "Every function's name, by its short name; export is the nightly export."
  type        = map(string)
}

variable "database_cluster_identifier" {
  description = "The Aurora cluster."
  type        = string
}

variable "idempotency_table_name" {
  description = "The DynamoDB table of idempotency keys."
  type        = string
}

# The legacy side while it exists: its widgets and alarms, gone at decommission. Booleans, so they are known when
# Terraform plans.
variable "legacy_enabled" {
  description = "Whether the legacy server exists."
  type        = bool
}

variable "legacy_instance_id" {
  description = "The legacy server, when legacy_enabled."
  type        = string
  default     = ""
}

variable "legacy_alarm_arns" {
  description = "The legacy side's own alarms (the server's status checks, DMS lag), for the alarm widget."
  type        = list(string)
  default     = []
}

variable "replication_enabled" {
  description = "Whether DMS exists."
  type        = bool
}

variable "dms_instance_id" {
  description = "The DMS replication instance's identifier, when replication_enabled."
  type        = string
  default     = ""
}

variable "dms_task_id" {
  description = "The DMS task's resource identifier, when replication_enabled."
  type        = string
  default     = ""
}

variable "name" {
  description = "Name prefix for every resource."
  type        = string
}

variable "vpc_id" {
  description = "VPC for the replication instance."
  type        = string
}

variable "subnet_ids" {
  description = "Subnets for the replication instance: at least two zones (the private subnets)."
  type        = list(string)
}

variable "legacy_security_group_id" {
  description = "The legacy server's security group: gains SQL Server 1433 from the replication instance."
  type        = string
}

variable "database_security_group_id" {
  description = "Aurora's security group: gains PostgreSQL 5432 from the replication instance."
  type        = string
}

variable "instance_class" {
  description = "Replication instance class."
  type        = string
  default     = "dms.t3.small"
}

variable "engine_version" {
  description = "DMS engine version."
  type        = string
  default     = "3.6.1"
}

variable "source_server_name" {
  description = "SQL Server's host name (the legacy server's private DNS name)."
  type        = string
}

variable "source_database_name" {
  description = "The legacy database."
  type        = string
  default     = "PurchaseDesk"
}

variable "source_schema" {
  description = "The legacy tables' schema."
  type        = string
  default     = "dbo"
}

variable "target_server_name" {
  description = "Aurora's cluster (writer) endpoint."
  type        = string
}

variable "target_database_name" {
  description = "The Aurora database."
  type        = string
}

variable "target_schema" {
  description = "The schema the migrations create (database/migrations)."
  type        = string
  default     = "purchasedesk"
}

variable "alerts_topic_arn" {
  description = "SNS topic for the task-failure and lag alarms (the bootstrap layer's alerts topic)"
  type        = string
}

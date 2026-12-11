variable "name" {
  description = "Name of the cluster, and prefix for its other resources."
  type        = string
}

variable "vpc_id" {
  description = "The VPC, for the security group."
  type        = string
}

variable "subnet_ids" {
  description = "The database subnets (no route to the internet), at least two zones."
  type        = list(string)
}

# Pinned to a minor version, so an automatic upgrade never shows up as drift. Auto-pause needs 16.3+ or 17; the Data
# API needs 17.4+; AWS DMS supports PostgreSQL 17 targets from engine 3.5.4 (ADR-0013).
variable "engine_version" {
  description = "Aurora PostgreSQL version."
  type        = string
}

variable "database_name" {
  description = "The database created with the cluster."
  type        = string
}

variable "master_username" {
  description = "The master user. RDS keeps its password in Secrets Manager; nothing else knows it."
  type        = string
}

variable "max_capacity" {
  description = "Most Aurora capacity units the writer scales to. Minimum is 0: it pauses when idle (ADR-0005)."
  type        = number
  default     = 2
}

variable "seconds_until_auto_pause" {
  description = "Idle time before the writer pauses; 300 is the least Aurora allows."
  type        = number
  default     = 300
}

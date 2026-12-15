variable "region" {
  description = "AWS region for everything in this project."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Name prefix and Project tag for all resources."
  type        = string
  default     = "purchasedesk"
}

variable "vpc_cidr" {
  description = "Address range of the VPC. Distinct from the other project in the account (10.0.0.0/16)."
  type        = string
  default     = "10.60.0.0/16"
}

# use1-az3 is avoided: CloudFront VPC origins are not supported there, and it offers no t3 instances.
variable "availability_zone_ids" {
  description = "The two zones, by zone ID. The interface endpoints go in the first."
  type        = list(string)
  default     = ["use1-az1", "use1-az2"]
}

# ---------------------------------------------------------------- legacy server (ADR-0012)

# Decommissioning (ADR-0007, make decommission) is an apply with this and replication_enabled set to false.
variable "legacy_enabled" {
  description = "Run the legacy Windows server."
  type        = bool
  default     = true
}

# The first apply of make decommission sets this to false: the front door stops using the legacy origin, so the
# second apply (legacy_enabled and replication_enabled false) can delete the VPC origin.
variable "legacy_origin_attached" {
  description = "Whether the front door uses the legacy server as an origin (when legacy_enabled)."
  type        = bool
  default     = true
}

variable "replication_enabled" {
  description = "Run AWS DMS from SQL Server to Aurora (needs legacy_enabled)."
  type        = bool
  default     = true
}

variable "legacy_instance_type" {
  description = "Instance type of the legacy server: t3.medium (4 GB), or t3.large if memory runs short."
  type        = string
  default     = "t3.medium"
}

variable "legacy_sql_max_memory_mb" {
  description = "SQL Server's memory cap on the legacy server; the rest is left to Windows and IIS."
  type        = number
  default     = 1536
}

variable "legacy_release_commit" {
  description = "Pin a release by commit; empty means the newest (releases/legacy-latest.json)."
  type        = string
  default     = ""

  validation {
    condition     = var.legacy_release_commit == "" || can(regex("^[0-9a-f]{40}$", var.legacy_release_commit))
    error_message = "Empty, or a full 40-character commit SHA."
  }
}

variable "legacy_api_key_parameter" {
  description = "SecureString parameter with the legacy API key, created by make secrets."
  type        = string
  default     = "/purchasedesk/secrets/legacy-api-key"
}

variable "legacy_dms_password_parameter" {
  description = "SecureString parameter with the dms SQL login's password (AWS DMS source), created by make secrets."
  type        = string
  default     = "/purchasedesk/secrets/dms-sqlserver-password"
}

# ---------------------------------------------------------------- new read path (ADR-0006, ADR-0015)

variable "app_enabled" {
  description = "Run the new read functions behind API Gateway, and give the front door its \"new\" origin."
  type        = bool
  default     = true
}

variable "app_snapstart" {
  description = "SnapStart for the new read functions (TF_VAR_app_snapstart=true make up); make coldstart measures both."
  type        = bool
  default     = false
}

variable "app_approval_limit" {
  description = "The largest order total the new API may approve: legacy's Web.config ApprovalLimit."
  type        = string
  default     = "25000.00"
}

variable "app_release_commit" {
  description = "Pin an app release by commit; empty means the newest (releases/app-latest.json)."
  type        = string
  default     = ""

  validation {
    condition     = var.app_release_commit == "" || can(regex("^[0-9a-f]{40}$", var.app_release_commit))
    error_message = "Empty, or a full 40-character commit SHA."
  }
}

variable "auth_parameters" {
  description = "Non-secret parameters naming the Cognito user pool (bootstrap layer) and the callers' app client (make secrets)."
  type = object({
    user_pool_id = string
    client_id    = string
  })
  default = {
    user_pool_id = "/purchasedesk/config/user-pool-id"
    client_id    = "/purchasedesk/config/api-client-id"
  }
}

# ---------------------------------------------------------------- target database (ADR-0005, ADR-0013)

variable "database_engine_version" {
  description = "Aurora PostgreSQL version, pinned to a minor version."
  type        = string
  default     = "17.11"
}

variable "database_name" {
  description = "The application database in Aurora."
  type        = string
  default     = "purchasedesk"
}

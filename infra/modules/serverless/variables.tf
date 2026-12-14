variable "name" {
  description = "Name prefix (the project name)."
  type        = string
}

variable "region" {
  description = "AWS region; part of the token issuer and the database user ARNs."
  type        = string
}

variable "vpc_id" {
  description = "The VPC the functions run in."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets for the functions' network interfaces (no route to the internet)."
  type        = list(string)
}

variable "database_security_group_id" {
  description = "Aurora's security group; this module adds the rule that admits the functions."
  type        = string
}

variable "database_endpoint" {
  description = "Aurora's writer endpoint."
  type        = string
}

variable "database_port" {
  description = "Aurora's port."
  type        = number
}

variable "database_name" {
  description = "The application database."
  type        = string
}

variable "database_resource_id" {
  description = "The cluster's resource ID, for rds-db:connect."
  type        = string
}

variable "artifact_bucket" {
  description = "Bucket holding the releases (releases/app/<commit>/)."
  type        = string
}

variable "release_commit" {
  description = "Commit of the app release to deploy."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.release_commit))
    error_message = "A full 40-character commit SHA."
  }
}

variable "release_handlers" {
  description = "Each zip in the release's manifest.json and its handler (the function's assembly name)."
  type        = map(string)
}

variable "user_pool_id" {
  description = "Cognito user pool that issues the callers' tokens (bootstrap layer)."
  type        = string
}

variable "client_id" {
  description = "Cognito app client of the callers (make secrets); the JWT authorizer's audience."
  type        = string
}

variable "log_retention_days" {
  description = "How long function and API access logs are kept."
  type        = number
  default     = 7
}

variable "throttle_rate_limit" {
  description = "Steady requests per second the API accepts before answering 429: a cost cap above any planned load test."
  type        = number
  default     = 200
}

variable "throttle_burst_limit" {
  description = "Requests the API accepts in a burst."
  type        = number
  default     = 100
}

variable "snapstart" {
  description = "Publish each version with a SnapStart snapshot, so a cold start restores it instead of starting .NET."
  type        = bool
  default     = false
}

variable "approval_limit" {
  description = "The largest order total orders-write may approve (legacy Web.config ApprovalLimit), in invariant format."
  type        = string
  default     = "25000.00"

  validation {
    condition     = can(regex("^[0-9]+(\\.[0-9]{1,4})?$", var.approval_limit))
    error_message = "A plain decimal such as 25000.00: digits, an optional point and up to four decimals."
  }
}

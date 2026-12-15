variable "name" {
  description = "Name prefix for the front door's resources."
  type        = string
}

# With this off (make decommission) there is no VPC origin and no legacy origin, and the router sends every request
# to new.
variable "legacy_origin_enabled" {
  description = "Whether the legacy server is an origin."
  type        = bool
  default     = true

  validation {
    condition     = var.legacy_origin_enabled || var.new_origin_enabled
    error_message = "The front door needs at least one origin: legacy, new, or both."
  }
}

# Off: the distribution and the router stop using the legacy origin while the VPC origin still exists. The first
# step of make decommission: CloudFront refuses to delete a VPC origin a distribution uses, and Terraform would
# delete it before updating the distribution, so the distribution lets go of it in an apply of its own first.
variable "legacy_origin_attached" {
  description = "Whether the distribution and the router use the legacy origin (when legacy_origin_enabled)."
  type        = bool
  default     = true

  validation {
    condition     = var.legacy_origin_attached || var.new_origin_enabled
    error_message = "Detaching the legacy origin needs the new origin."
  }
}

variable "legacy_instance_arn" {
  description = "The legacy server: the VPC origin's target, when legacy_origin_enabled."
  type        = string
  default     = ""
}

variable "legacy_private_dns" {
  description = "The legacy server's private DNS name: the legacy origin's domain, when legacy_origin_enabled."
  type        = string
  default     = ""
}

# With this off the router can never pick "new", and the distribution has no such origin.
variable "new_origin_enabled" {
  description = "Whether the router may send requests to the new (API Gateway) origin."
  type        = bool
  default     = false
}

variable "new_origin_domain" {
  description = "The API Gateway HTTP API's host name (<id>.execute-api.<region>.amazonaws.com), when new_origin_enabled."
  type        = string
  default     = ""

  validation {
    condition     = var.new_origin_domain == "" || can(regex("^[a-z0-9]+\\.execute-api\\.[a-z0-9-]+\\.amazonaws\\.com$", var.new_origin_domain))
    error_message = "An API Gateway host name, or empty."
  }
}

variable "name" {
  description = "Name prefix for the front door's resources."
  type        = string
}

variable "legacy_instance_arn" {
  description = "The legacy server: the VPC origin's target."
  type        = string
}

variable "legacy_private_dns" {
  description = "The legacy server's private DNS name: the legacy origin's domain."
  type        = string
}

# Phase 6 adds the API Gateway origin and turns this on. Until then the router can never pick "new".
variable "new_origin_enabled" {
  description = "Whether the router may send requests to the new (API Gateway) origin."
  type        = bool
  default     = false
}

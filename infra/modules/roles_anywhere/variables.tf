variable "name" {
  description = "Name prefix for the trust anchor, role and profile."
  type        = string
}

variable "ca_certificate_pem" {
  description = "PEM of the private CA certificate (public part only) that signs the per-host certificates."
  type        = string
}

variable "audit_bucket_arn" {
  type = string
}

variable "audit_kms_key_arn" {
  type = string
}

variable "heartbeat_bucket_arn" {
  type = string
}

variable "heartbeat_kms_key_arn" {
  description = "Only needed when the heartbeat bucket uses a customer managed key."
  type        = string
  default     = ""
}

variable "prefix" {
  description = "Top-level key prefix of the shippers (must match PREFIX in the scripts)."
  type        = string
  default     = "onprem"
}

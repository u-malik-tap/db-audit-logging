variable "name" {
  description = "Name prefix (also used for the Glue database: dashes become underscores)."
  type        = string
}

variable "audit_bucket_name" {
  type = string
}

variable "audit_bucket_arn" {
  type = string
}

variable "audit_kms_key_arn" {
  type = string
}

variable "prefix" {
  description = "Top-level key prefix used by the shippers."
  type        = string
  default     = "onprem"
}

variable "projection_start" {
  description = "Earliest partition for projection (yyyy/MM/dd/HH)."
  type        = string
  default     = "2026/01/01/00"
}

variable "secops_principal_arns" {
  description = "Principals (SSO roles, users) allowed to assume the read-only SecOps role. Empty = anyone in this account with sts:AssumeRole rights."
  type        = list(string)
  default     = []
}

variable "bytes_scanned_cutoff" {
  description = "Per-query scan limit in bytes (cost guard)."
  type        = number
  default     = 107374182400 # 100 GB
}

variable "force_destroy" {
  type    = bool
  default = false
}

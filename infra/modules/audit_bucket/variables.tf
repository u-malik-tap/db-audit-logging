variable "bucket_name" {
  description = "Name of the central audit bucket."
  type        = string
}

variable "object_lock_mode" {
  description = "GOVERNANCE (sandbox) or COMPLIANCE (production, irreversible)."
  type        = string
  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.object_lock_mode)
    error_message = "object_lock_mode must be GOVERNANCE or COMPLIANCE."
  }
}

variable "retention_days" {
  description = "Default Object Lock retention in days (production: 365)."
  type        = number
  validation {
    condition     = var.retention_days >= 1
    error_message = "retention_days must be >= 1."
  }
}

variable "glacier_after_days" {
  description = "Transition to Glacier after this many days (design target: 90)."
  type        = number
  default     = 90
}

variable "expire_after_days" {
  description = "Expire objects (and noncurrent versions) after this many days. Must be larger than retention_days."
  type        = number
  default     = 2555 # 7 years
}

variable "writer_role_arns" {
  description = "Roles allowed to encrypt (shippers). They get no decrypt permission."
  type        = list(string)
  default     = []
}

variable "reader_role_arns" {
  description = "Roles allowed to decrypt (SecOps / Athena)."
  type        = list(string)
  default     = []
}

variable "break_glass_role_arns" {
  description = "Roles exempt from the destructive-action deny (leave empty to deny everyone)."
  type        = list(string)
  default     = []
}

variable "force_destroy" {
  description = "Allow terraform destroy to empty the bucket (sandbox only)."
  type        = bool
  default     = false
}

variable "deny_destructive_actions" {
  description = "Deny object deletion and retention changes for everyone except break_glass_role_arns. Keep true in production; sandbox sets false so it can be cleaned up."
  type        = bool
  default     = true
}

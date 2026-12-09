variable "region" {
  description = "AWS region of the Log Archive account resources."
  type        = string
  default     = "eu-west-1"
}

variable "environment" {
  description = "sandbox or prod."
  type        = string
  validation {
    condition     = contains(["sandbox", "prod"], var.environment)
    error_message = "environment must be sandbox or prod."
  }
}

variable "name_prefix" {
  type    = string
  default = "tap-db-audit"
}

variable "object_lock_mode" {
  description = "GOVERNANCE for sandbox, COMPLIANCE for prod (irreversible)."
  type        = string
}

variable "retention_days" {
  description = "Sandbox: 1. Prod: 365."
  type        = number
}

variable "glacier_after_days" {
  type    = number
  default = 90
}

variable "break_glass_role_arns" {
  description = "Roles exempt from the delete/retention deny (prod). Keep this list tiny and audited."
  type        = list(string)
  default     = []
}

variable "ca_certificate_pem" {
  description = "PEM of the private CA certificate (public part) used as the Roles Anywhere trust anchor."
  type        = string
}

variable "expected_hosts" {
  description = "Every host that must send heartbeats (CN of its certificate, exactly as HOST/COMPUTERNAME)."
  type        = list(string)
  default     = []
}

variable "alert_emails" {
  type    = list(string)
  default = []
}

variable "silence_minutes" {
  type    = number
  default = 15
}

variable "backlog_bytes_alert" {
  type    = number
  default = 0
}

variable "create_trail" {
  type    = bool
  default = true
}

variable "secops_principal_arns" {
  type    = list(string)
  default = []
}

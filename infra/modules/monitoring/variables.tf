variable "name" {
  description = "Name prefix, e.g. tap-db-audit-sandbox. The heartbeat bucket is \"<name>-heartbeat\"."
  type        = string
}

variable "audit_bucket_name" {
  type = string
}

variable "audit_bucket_arn" {
  type = string
}

variable "expected_hosts" {
  description = "Every host that must send heartbeats (certificate CN / HOST name, exactly as the shippers use it)."
  type        = list(string)
  default     = []
}

variable "alert_emails" {
  description = "Email addresses subscribed to the alerts topic (each must confirm the subscription)."
  type        = list(string)
  default     = []
}

variable "silence_minutes" {
  description = "A host is SILENT when its heartbeat is older than this."
  type        = number
  default     = 15
}

variable "failing_minutes" {
  description = "A host is FAILING when it reports failures and had no success for this long."
  type        = number
  default     = 15
}

variable "backlog_bytes_alert" {
  description = "Alert when a host reports more than this many unshipped bytes (0 = off)."
  type        = number
  default     = 0
}

variable "create_trail" {
  description = "Create a CloudTrail trail with S3 data events for the audit bucket."
  type        = bool
  default     = true
}

variable "force_destroy" {
  description = "Allow terraform destroy to empty the helper buckets (sandbox only)."
  type        = bool
  default     = false
}

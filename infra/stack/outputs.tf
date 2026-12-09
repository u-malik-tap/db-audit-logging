output "audit_bucket" {
  value = module.audit_bucket.bucket_name
}

output "heartbeat_bucket" {
  value = module.monitoring.heartbeat_bucket_name
}

output "trust_anchor_arn" {
  description = "Use in aws_config (credential_process --trust-anchor-arn)."
  value       = module.roles_anywhere.trust_anchor_arn
}

output "profile_arn" {
  description = "Use in aws_config (--profile-arn)."
  value       = module.roles_anywhere.profile_arn
}

output "role_arn" {
  description = "Use in aws_config (--role-arn)."
  value       = module.roles_anywhere.role_arn
}

output "alerts_topic_arn" {
  value = module.monitoring.alerts_topic_arn
}

output "athena_workgroup" {
  value = module.athena.workgroup
}

output "athena_database" {
  value = module.athena.database
}

output "secops_role_arn" {
  value = module.athena.secops_role_arn
}

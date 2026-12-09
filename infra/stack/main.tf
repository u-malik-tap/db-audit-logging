terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # Use a separate state per environment, e.g.
  #   terraform init -backend-config="key=db-audit-logs/sandbox.tfstate" ...
  # Remote state (S3 + DynamoDB lock) is configured per account; local state is fine for the sandbox.
  # backend "s3" {}
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = "db-audit-logs"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

# Guard rails: production must be COMPLIANCE >= 365 days; the sandbox must never be COMPLIANCE.
resource "terraform_data" "guard" {
  lifecycle {
    precondition {
      condition     = var.environment != "prod" || (var.object_lock_mode == "COMPLIANCE" && var.retention_days >= 365)
      error_message = "prod requires object_lock_mode = COMPLIANCE and retention_days >= 365."
    }
    precondition {
      condition     = var.environment != "sandbox" || (var.object_lock_mode == "GOVERNANCE" && var.retention_days <= 7)
      error_message = "sandbox must use GOVERNANCE with retention_days <= 7 (COMPLIANCE data cannot be removed)."
    }
  }
}

locals {
  name = "${var.name_prefix}-${var.environment}"
}

module "audit_bucket" {
  source = "../modules/audit_bucket"

  bucket_name              = "${local.name}-logs"
  object_lock_mode         = var.object_lock_mode
  retention_days           = var.retention_days
  glacier_after_days       = var.glacier_after_days
  break_glass_role_arns    = var.break_glass_role_arns
  deny_destructive_actions = var.environment == "prod"
  force_destroy            = var.environment == "sandbox"
  reader_role_arns         = []
  depends_on               = [terraform_data.guard]
}

module "monitoring" {
  source = "../modules/monitoring"

  name                = local.name
  audit_bucket_name   = module.audit_bucket.bucket_name
  audit_bucket_arn    = module.audit_bucket.bucket_arn
  expected_hosts      = var.expected_hosts
  alert_emails        = var.alert_emails
  silence_minutes     = var.silence_minutes
  backlog_bytes_alert = var.backlog_bytes_alert
  create_trail        = var.create_trail
  force_destroy       = var.environment == "sandbox"
}

module "roles_anywhere" {
  source = "../modules/roles_anywhere"

  name                 = local.name
  ca_certificate_pem   = var.ca_certificate_pem
  audit_bucket_arn     = module.audit_bucket.bucket_arn
  audit_kms_key_arn    = module.audit_bucket.kms_key_arn
  heartbeat_bucket_arn = module.monitoring.heartbeat_bucket_arn
  prefix               = "onprem"
}

module "athena" {
  source = "../modules/athena"

  name                  = local.name
  audit_bucket_name     = module.audit_bucket.bucket_name
  audit_bucket_arn      = module.audit_bucket.bucket_arn
  audit_kms_key_arn     = module.audit_bucket.kms_key_arn
  secops_principal_arns = var.secops_principal_arns
  force_destroy         = var.environment == "sandbox"
}

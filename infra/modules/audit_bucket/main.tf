terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

data "aws_caller_identity" "current" {}

# ------------------------------------------------------------------ encryption key
resource "aws_kms_key" "audit" {
  description             = "Encrypts the central DB audit log bucket (${var.bucket_name})"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid       = "AccountAdministration"
          Effect    = "Allow"
          Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
          Action    = "kms:*"
          Resource  = "*"
        }
      ],
      length(var.writer_role_arns) == 0 ? [] : [
        {
          # shippers can encrypt only; they can never decrypt what they wrote
          Sid       = "ShippersEncryptOnly"
          Effect    = "Allow"
          Principal = { AWS = var.writer_role_arns }
          Action    = ["kms:GenerateDataKey", "kms:Encrypt"]
          Resource  = "*"
        }
      ],
      length(var.reader_role_arns) == 0 ? [] : [
        {
          Sid       = "SecOpsDecrypt"
          Effect    = "Allow"
          Principal = { AWS = var.reader_role_arns }
          Action    = ["kms:Decrypt", "kms:DescribeKey"]
          Resource  = "*"
        }
      ]
    )
  })
}

resource "aws_kms_alias" "audit" {
  name          = "alias/${var.bucket_name}"
  target_key_id = aws_kms_key.audit.key_id
}

# ------------------------------------------------------------------ bucket
resource "aws_s3_bucket" "audit" {
  bucket              = var.bucket_name
  object_lock_enabled = true
  force_destroy       = var.force_destroy # sandbox only; Object Lock still blocks deleting locked versions
}

resource "aws_s3_bucket_versioning" "audit" {
  bucket = aws_s3_bucket.audit.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket                  = aws_s3_bucket.audit.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.audit.arn
    }
    bucket_key_enabled = true
  }
}

# COMPLIANCE is irreversible: nobody (including root) can shorten or remove the retention.
# Use GOVERNANCE + a short retention for sandboxes (see envs/sandbox).
resource "aws_s3_bucket_object_lock_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id
  rule {
    default_retention {
      mode = var.object_lock_mode
      days = var.retention_days
    }
  }
  depends_on = [aws_s3_bucket_versioning.audit]
}

resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    id     = "to-glacier"
    status = "Enabled"
    filter {}

    transition {
      days          = var.glacier_after_days
      storage_class = "GLACIER"
    }
    # keep the retention period honest: expire only after the lock is over (+ buffer)
    expiration {
      days = var.expire_after_days
    }
    noncurrent_version_expiration {
      noncurrent_days = var.expire_after_days
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
  depends_on = [aws_s3_bucket_versioning.audit]
}

# ------------------------------------------------------------------ bucket policy
data "aws_iam_policy_document" "bucket" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DenyWrongEncryption"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.audit.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "StringNotEqualsIfExists"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # Nobody deletes versions or touches retention except the break-glass role(s).
  # Policy/lifecycle/versioning changes are NOT denied (so Terraform keeps working) but are
  # alerted on by the tamper rules in the monitoring module.
  dynamic "statement" {
    for_each = var.deny_destructive_actions ? [1] : []
    content {
      sid    = "DenyDestructiveActions"
      effect = "Deny"
      actions = [
        "s3:DeleteObject",
        "s3:DeleteObjectVersion",
        "s3:BypassGovernanceRetention",
        "s3:PutObjectRetention",
        "s3:PutObjectLegalHold",
        "s3:PutBucketObjectLockConfiguration",
        "s3:DeleteBucket",
      ]
      resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]
      principals {
        type        = "*"
        identifiers = ["*"]
      }
      dynamic "condition" {
        for_each = length(var.break_glass_role_arns) == 0 ? [] : [1]
        content {
          test     = "ArnNotEquals"
          variable = "aws:PrincipalArn"
          values   = var.break_glass_role_arns
        }
      }
    }
  }
}

resource "aws_s3_bucket_policy" "audit" {
  bucket     = aws_s3_bucket.audit.id
  policy     = data.aws_iam_policy_document.bucket.json
  depends_on = [aws_s3_bucket_public_access_block.audit]
}

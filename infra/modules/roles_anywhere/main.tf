terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# Trust anchor = the self-signed private CA created with openssl (see docs/roles-anywhere.md).
resource "aws_rolesanywhere_trust_anchor" "this" {
  name    = "${var.name}-ca"
  enabled = true
  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = var.ca_certificate_pem
    }
  }
}

# One role for all shippers. What a host may write is decided by its certificate CN:
# Roles Anywhere turns the certificate subject into the session tag x509Subject/CN.
resource "aws_iam_role" "shipper" {
  name                 = "${var.name}-shipper"
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "rolesanywhere.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]
      Condition = {
        ArnEquals = { "aws:SourceArn" = aws_rolesanywhere_trust_anchor.this.arn }
        # only certificates that carry a CN can get a session
        StringLike = { "aws:PrincipalTag/x509Subject/CN" = "?*" }
      }
    }]
  })
}

data "aws_iam_policy_document" "shipper" {
  # onprem/<engine>/<host>/...   only for the host named in the certificate CN
  statement {
    sid       = "WriteOwnHostPrefix"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = ["${var.audit_bucket_arn}/${var.prefix}/*/$${aws:PrincipalTag/x509Subject/CN}/*"]
  }

  statement {
    sid       = "WriteOwnHeartbeat"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = ["${var.heartbeat_bucket_arn}/heartbeat/$${aws:PrincipalTag/x509Subject/CN}.json"]
  }

  # encrypt-only; no kms:Decrypt, no read access to the bucket
  statement {
    sid       = "EncryptOnly"
    effect    = "Allow"
    actions   = ["kms:GenerateDataKey", "kms:Encrypt"]
    resources = compact([var.audit_kms_key_arn, var.heartbeat_kms_key_arn])
  }
}

resource "aws_iam_role_policy" "shipper" {
  name   = "write-own-prefix"
  role   = aws_iam_role.shipper.id
  policy = data.aws_iam_policy_document.shipper.json
}

resource "aws_rolesanywhere_profile" "this" {
  name             = "${var.name}-shipper"
  enabled          = true
  role_arns        = [aws_iam_role.shipper.arn]
  duration_seconds = 3600
}

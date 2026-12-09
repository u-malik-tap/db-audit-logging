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
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  heartbeat_bucket = "${var.name}-heartbeat"
}

# ------------------------------------------------------------------ heartbeat bucket
# Heartbeats are overwritten every minute, so this bucket is deliberately NOT Object Locked
# (a locked bucket would keep a locked version per minute per host for the whole retention).
resource "aws_s3_bucket" "heartbeat" {
  bucket        = local.heartbeat_bucket
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_public_access_block" "heartbeat" {
  bucket                  = aws_s3_bucket.heartbeat.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "heartbeat" {
  bucket = aws_s3_bucket.heartbeat.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "heartbeat" {
  bucket = aws_s3_bucket.heartbeat.id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration {
      days = 30
    }
  }
}

data "aws_iam_policy_document" "heartbeat_bucket" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.heartbeat.arn, "${aws_s3_bucket.heartbeat.arn}/*"]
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
}

resource "aws_s3_bucket_policy" "heartbeat" {
  bucket     = aws_s3_bucket.heartbeat.id
  policy     = data.aws_iam_policy_document.heartbeat_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.heartbeat]
}

# ------------------------------------------------------------------ alerts topic
resource "aws_sns_topic" "alerts" {
  name = "${var.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(var.alert_emails)
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = each.value
}

data "aws_iam_policy_document" "topic" {
  statement {
    sid       = "AllowEventBridgePublish"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.topic.json
}

# ------------------------------------------------------------------ silent-host check (Lambda)
data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda/heartbeat_check.py"
  output_path = "${path.module}/.build/heartbeat_check.zip"
}

resource "aws_iam_role" "lambda" {
  name = "${var.name}-heartbeat-check"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "lambda" {
  name = "read-heartbeats-publish-alerts"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = "${aws_s3_bucket.heartbeat.arn}/heartbeat/*" },
      { Effect = "Allow", Action = ["sns:Publish"], Resource = aws_sns_topic.alerts.arn },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.lambda.arn}:*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${var.name}-heartbeat-check"
  retention_in_days = 30
}

resource "aws_lambda_function" "heartbeat_check" {
  function_name    = "${var.name}-heartbeat-check"
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.12"
  handler          = "heartbeat_check.handler"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  timeout          = 60

  environment {
    variables = {
      HEARTBEAT_BUCKET    = aws_s3_bucket.heartbeat.id
      SNS_TOPIC_ARN       = aws_sns_topic.alerts.arn
      EXPECTED_HOSTS      = jsonencode(var.expected_hosts)
      SILENCE_MINUTES     = tostring(var.silence_minutes)
      FAILING_MINUTES     = tostring(var.failing_minutes)
      BACKLOG_BYTES_ALERT = tostring(var.backlog_bytes_alert)
    }
  }
  depends_on = [aws_cloudwatch_log_group.lambda]
}

resource "aws_cloudwatch_event_rule" "heartbeat_schedule" {
  name                = "${var.name}-heartbeat-check"
  schedule_expression = "rate(5 minutes)"
}

resource "aws_cloudwatch_event_target" "heartbeat_schedule" {
  rule = aws_cloudwatch_event_rule.heartbeat_schedule.name
  arn  = aws_lambda_function.heartbeat_check.arn
}

resource "aws_lambda_permission" "events" {
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.heartbeat_check.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.heartbeat_schedule.arn
}

# Lambda crashes (e.g. S3 permission problem) must not go unnoticed either
resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  alarm_name          = "${var.name}-heartbeat-check-errors"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.heartbeat_check.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}

# ------------------------------------------------------------------ tamper alerts
# 1) CloudTrail trail with S3 data events for the audit bucket (delete attempts, including
#    denied ones, show up here). Skip with create_trail = false if an organization trail exists
#    that already records data events for the bucket.
resource "aws_s3_bucket" "trail" {
  count         = var.create_trail ? 1 : 0
  bucket        = "${var.name}-trail"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_public_access_block" "trail" {
  count                   = var.create_trail ? 1 : 0
  bucket                  = aws_s3_bucket.trail[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "trail_bucket" {
  count = var.create_trail ? 1 : 0
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.trail[0].arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.trail[0].arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  count      = var.create_trail ? 1 : 0
  bucket     = aws_s3_bucket.trail[0].id
  policy     = data.aws_iam_policy_document.trail_bucket[0].json
  depends_on = [aws_s3_bucket_public_access_block.trail]
}

resource "aws_cloudtrail" "audit_bucket" {
  count                         = var.create_trail ? 1 : 0
  name                          = "${var.name}-audit-bucket"
  s3_bucket_name                = aws_s3_bucket.trail[0].id
  include_global_service_events = false
  is_multi_region_trail         = false
  enable_log_file_validation    = true

  event_selector {
    read_write_type           = "All"
    include_management_events = true
    data_resource {
      type   = "AWS::S3::Object"
      values = ["${var.audit_bucket_arn}/"]
    }
  }
  depends_on = [aws_s3_bucket_policy.trail]
}

# 2) EventBridge rules -> SNS
resource "aws_cloudwatch_event_rule" "tamper_config" {
  name        = "${var.name}-tamper-config"
  description = "Configuration changes on the audit bucket / key"
  event_pattern = jsonencode({
    source        = ["aws.s3"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["s3.amazonaws.com"]
      eventName = [
        "PutBucketPolicy", "DeleteBucketPolicy", "PutBucketObjectLockConfiguration", "PutBucketVersioning",
        "PutBucketLifecycle", "PutBucketLifecycleConfiguration", "DeleteBucketLifecycle",
        "PutBucketEncryption", "DeleteBucketEncryption", "PutBucketPublicAccessBlock", "DeleteBucketPublicAccessBlock",
        "PutPublicAccessBlock", "DeletePublicAccessBlock", "DeleteBucket", "PutBucketAcl", "PutBucketReplication",
      ]
      requestParameters = { bucketName = [var.audit_bucket_name] }
    }
  })
}

resource "aws_cloudwatch_event_target" "tamper_config" {
  rule = aws_cloudwatch_event_rule.tamper_config.name
  arn  = aws_sns_topic.alerts.arn
}

resource "aws_cloudwatch_event_rule" "tamper_objects" {
  name        = "${var.name}-tamper-objects"
  description = "Delete / retention-change attempts on audit objects (allowed or denied)"
  event_pattern = jsonencode({
    source        = ["aws.s3"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource       = ["s3.amazonaws.com"]
      eventName         = ["DeleteObject", "DeleteObjects", "DeleteObjectVersion", "PutObjectRetention", "PutObjectLegalHold"]
      requestParameters = { bucketName = [var.audit_bucket_name] }
    }
  })
}

resource "aws_cloudwatch_event_target" "tamper_objects" {
  rule = aws_cloudwatch_event_rule.tamper_objects.name
  arn  = aws_sns_topic.alerts.arn
}

resource "aws_cloudwatch_event_rule" "kms_tamper" {
  name        = "${var.name}-kms-tamper"
  description = "Key disable / deletion / policy change"
  event_pattern = jsonencode({
    source        = ["aws.kms"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["kms.amazonaws.com"]
      eventName   = ["DisableKey", "ScheduleKeyDeletion", "PutKeyPolicy", "DisableKeyRotation"]
    }
  })
}

resource "aws_cloudwatch_event_target" "kms_tamper" {
  rule = aws_cloudwatch_event_rule.kms_tamper.name
  arn  = aws_sns_topic.alerts.arn
}

# 3) Roles Anywhere certificate expiry events (the service emits them for CA and host certificates)
resource "aws_cloudwatch_event_rule" "cert_expiry" {
  name        = "${var.name}-rolesanywhere-expiry"
  description = "Roles Anywhere certificate expiry notifications"
  event_pattern = jsonencode({
    source        = ["aws.rolesanywhere"]
    "detail-type" = ["Roles Anywhere Certificate Expiration State Change"]
  })
}

resource "aws_cloudwatch_event_target" "cert_expiry" {
  rule = aws_cloudwatch_event_rule.cert_expiry.name
  arn  = aws_sns_topic.alerts.arn
}

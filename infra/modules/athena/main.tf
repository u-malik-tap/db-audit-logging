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
data "aws_region" "current" {}

locals {
  db_name = replace("${var.name}_logs", "-", "_")
  raw_location = {
    sqlserver = "s3://${var.audit_bucket_name}/${var.prefix}/sqlserver"
    postgres  = "s3://${var.audit_bucket_name}/${var.prefix}/postgresql"
    mongodb   = "s3://${var.audit_bucket_name}/${var.prefix}/mongodb-audit"
  }

  # Partition projection: no MSCK REPAIR / crawlers. Layout: <prefix>/<engine>/<host>/<yyyy>/<MM>/<dd>/<HH>/<file>.gz
  projection = {
    "projection.enabled"          = "true"
    "projection.host.type"        = "injected"
    "projection.dt.type"          = "date"
    "projection.dt.format"        = "yyyy/MM/dd/HH"
    "projection.dt.range"         = "${var.projection_start},NOW"
    "projection.dt.interval"      = "1"
    "projection.dt.interval.unit" = "HOURS"
  }
}

resource "aws_glue_catalog_database" "logs" {
  name        = local.db_name
  description = "Raw on-prem DB audit logs (one table per engine)"
}

# ------------------------------------------------------------------ SQL Server (JSON lines from Export-SqlAuditToS3.ps1)
resource "aws_glue_catalog_table" "sqlserver" {
  name          = "sqlserver_audit"
  database_name = aws_glue_catalog_database.logs.name
  table_type    = "EXTERNAL_TABLE"

  parameters = merge(local.projection, {
    "EXTERNAL"                  = "TRUE"
    "classification"            = "json"
    "compressionType"           = "gzip"
    "storage.location.template" = "${local.raw_location.sqlserver}/$${host}/$${dt}"
  })

  partition_keys {
    name = "host"
    type = "string"
  }
  partition_keys {
    name = "dt"
    type = "string"
  }

  storage_descriptor {
    location      = local.raw_location.sqlserver
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"

    ser_de_info {
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
      parameters = {
        "ignore.malformed.json" = "true"
      }
    }

    dynamic "columns" {
      for_each = [
        ["server", "string"], ["instance", "string"], ["ag_role", "string"],
        ["event_time", "string"], ["sequence_number", "bigint"], ["action_id", "string"], ["action_name", "string"],
        ["succeeded", "boolean"], ["session_id", "int"],
        ["server_principal_name", "string"], ["database_principal_name", "string"], ["target_server_principal_name", "string"],
        ["client_ip", "string"], ["application_name", "string"], ["host_name", "string"],
        ["database_name", "string"], ["schema_name", "string"], ["object_name", "string"],
        ["statement", "string"], ["additional_information", "string"],
        ["file_name", "string"], ["audit_file_offset", "bigint"],
      ]
      content {
        name = columns.value[0]
        type = columns.value[1]
      }
    }
  }
}

# ------------------------------------------------------------------ PostgreSQL (jsonlog, pgaudit lines are in "message")
resource "aws_glue_catalog_table" "postgres" {
  name          = "postgresql_audit"
  database_name = aws_glue_catalog_database.logs.name
  table_type    = "EXTERNAL_TABLE"

  parameters = merge(local.projection, {
    "EXTERNAL"                  = "TRUE"
    "classification"            = "json"
    "compressionType"           = "gzip"
    "storage.location.template" = "${local.raw_location.postgres}/$${host}/$${dt}"
  })

  partition_keys {
    name = "host"
    type = "string"
  }
  partition_keys {
    name = "dt"
    type = "string"
  }

  storage_descriptor {
    location      = local.raw_location.postgres
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"

    ser_de_info {
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
      parameters = {
        "ignore.malformed.json" = "true"
      }
    }

    dynamic "columns" {
      for_each = [
        ["timestamp", "string"], ["user", "string"], ["dbname", "string"], ["pid", "int"],
        ["remote_host", "string"], ["remote_port", "int"], ["session_id", "string"], ["line_num", "bigint"],
        ["ps", "string"], ["session_start", "string"], ["vxid", "string"], ["txid", "bigint"],
        ["error_severity", "string"], ["state_code", "string"], ["message", "string"], ["detail", "string"],
        ["hint", "string"], ["internal_query", "string"], ["context", "string"], ["statement", "string"],
        ["application_name", "string"], ["backend_type", "string"], ["query_id", "bigint"],
      ]
      content {
        name = columns.value[0]
        type = columns.value[1]
      }
    }
  }
}

# ------------------------------------------------------------------ MongoDB audit: one raw JSON line per row
# The audit document has nested objects ($date, users[], param{}), so the table exposes the raw line
# and queries use json_extract_scalar / json_extract (see the named queries).
resource "aws_glue_catalog_table" "mongodb" {
  name          = "mongodb_audit"
  database_name = aws_glue_catalog_database.logs.name
  table_type    = "EXTERNAL_TABLE"

  parameters = merge(local.projection, {
    "EXTERNAL"                  = "TRUE"
    "compressionType"           = "gzip"
    "storage.location.template" = "${local.raw_location.mongodb}/$${host}/$${dt}"
  })

  partition_keys {
    name = "host"
    type = "string"
  }
  partition_keys {
    name = "dt"
    type = "string"
  }

  storage_descriptor {
    location      = local.raw_location.mongodb
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"

    ser_de_info {
      serialization_library = "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"
      parameters = {
        "field.delim" = "\u0001"
      }
    }

    columns {
      name = "line"
      type = "string"
    }
  }
}

# ------------------------------------------------------------------ query results bucket + workgroup
resource "aws_s3_bucket" "results" {
  bucket        = "${var.name}-athena-results"
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_public_access_block" "results" {
  bucket                  = aws_s3_bucket.results.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "results" {
  bucket = aws_s3_bucket.results.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "results" {
  bucket = aws_s3_bucket.results.id
  rule {
    id     = "expire-results"
    status = "Enabled"
    filter {}
    expiration {
      days = 30
    }
  }
}

resource "aws_athena_workgroup" "secops" {
  name          = "${var.name}-secops"
  force_destroy = var.force_destroy

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.bytes_scanned_cutoff

    result_configuration {
      output_location = "s3://${aws_s3_bucket.results.id}/results/"
      encryption_configuration {
        encryption_option = "SSE_S3"
      }
    }
  }
}

# ------------------------------------------------------------------ SecOps read-only role
resource "aws_iam_role" "secops" {
  name = "${var.name}-secops-readonly"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = length(var.secops_principal_arns) == 0 ? ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"] : var.secops_principal_arns }
      Action    = "sts:AssumeRole"
    }]
  })
}

data "aws_iam_policy_document" "secops" {
  statement {
    sid       = "ReadAuditLogs"
    actions   = ["s3:GetObject", "s3:ListBucket", "s3:GetBucketLocation"]
    resources = [var.audit_bucket_arn, "${var.audit_bucket_arn}/*"]
  }
  statement {
    sid       = "DecryptAuditLogs"
    actions   = ["kms:Decrypt", "kms:DescribeKey"]
    resources = [var.audit_kms_key_arn]
  }
  statement {
    sid = "AthenaInWorkgroup"
    actions = [
      "athena:StartQueryExecution", "athena:StopQueryExecution", "athena:GetQueryExecution",
      "athena:GetQueryResults", "athena:GetWorkGroup", "athena:ListQueryExecutions",
      "athena:GetNamedQuery", "athena:BatchGetNamedQuery", "athena:ListNamedQueries",
    ]
    resources = [aws_athena_workgroup.secops.arn]
  }
  statement {
    sid     = "GlueCatalogReadOnly"
    actions = ["glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables", "glue:GetPartition", "glue:GetPartitions", "glue:BatchGetPartition"]
    resources = [
      "arn:aws:glue:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:catalog",
      "arn:aws:glue:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:database/${aws_glue_catalog_database.logs.name}",
      "arn:aws:glue:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:table/${aws_glue_catalog_database.logs.name}/*",
    ]
  }
  statement {
    sid       = "QueryResults"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation", "s3:AbortMultipartUpload"]
    resources = [aws_s3_bucket.results.arn, "${aws_s3_bucket.results.arn}/*"]
  }
}

resource "aws_iam_role_policy" "secops" {
  name   = "athena-readonly"
  role   = aws_iam_role.secops.id
  policy = data.aws_iam_policy_document.secops.json
}

# ------------------------------------------------------------------ sample queries
# Athena requires the partition keys (host + dt) in WHERE. Replace the host and time window.
resource "aws_athena_named_query" "sqlserver_failed_logins" {
  name      = "sqlserver-failed-logins-last-24h"
  workgroup = aws_athena_workgroup.secops.id
  database  = aws_glue_catalog_database.logs.name
  query     = <<-SQL
    SELECT event_time, server_principal_name, client_ip, application_name, additional_information
    FROM sqlserver_audit
    WHERE host = 'REPLACE_HOST'
      AND dt >= date_format(current_timestamp - interval '1' day, '%Y/%m/%d/%H')
      AND action_id = 'LGIF'
    ORDER BY event_time DESC
    LIMIT 1000
  SQL
}

resource "aws_athena_named_query" "sqlserver_privilege_changes" {
  name      = "sqlserver-privilege-and-role-changes-last-7d"
  workgroup = aws_athena_workgroup.secops.id
  database  = aws_glue_catalog_database.logs.name
  query     = <<-SQL
    SELECT event_time, action_name, server_principal_name, target_server_principal_name, database_name, statement
    FROM sqlserver_audit
    WHERE host = 'REPLACE_HOST'
      AND dt >= date_format(current_timestamp - interval '7' day, '%Y/%m/%d/%H')
      AND (action_name LIKE 'GRANT%' OR action_name LIKE 'REVOKE%' OR action_name LIKE 'DENY%'
           OR action_name LIKE '%ROLE%' OR action_name LIKE 'ALTER LOGIN%' OR action_name LIKE 'CREATE LOGIN%')
    ORDER BY event_time DESC
  SQL
}

resource "aws_athena_named_query" "postgres_failed_logins" {
  name      = "postgresql-auth-failures-last-24h"
  workgroup = aws_athena_workgroup.secops.id
  database  = aws_glue_catalog_database.logs.name
  query     = <<-SQL
    SELECT "timestamp", "user", dbname, remote_host, message
    FROM postgresql_audit
    WHERE host = 'REPLACE_HOST'
      AND dt >= date_format(current_timestamp - interval '1' day, '%Y/%m/%d/%H')
      AND (message LIKE 'password authentication failed%' OR state_code = '28P01' OR state_code = '28000')
    ORDER BY "timestamp" DESC
    LIMIT 1000
  SQL
}

resource "aws_athena_named_query" "postgres_pgaudit_ddl_role" {
  name      = "postgresql-pgaudit-ddl-and-role-changes-last-7d"
  workgroup = aws_athena_workgroup.secops.id
  database  = aws_glue_catalog_database.logs.name
  query     = <<-SQL
    SELECT "timestamp", "user", dbname, message
    FROM postgresql_audit
    WHERE host = 'REPLACE_HOST'
      AND dt >= date_format(current_timestamp - interval '7' day, '%Y/%m/%d/%H')
      AND message LIKE 'AUDIT: %'
      AND (message LIKE '%,DDL,%' OR message LIKE '%,ROLE,%')
    ORDER BY "timestamp" DESC
  SQL
}

resource "aws_athena_named_query" "mongodb_failed_auth" {
  name      = "mongodb-failed-authentication-last-24h"
  workgroup = aws_athena_workgroup.secops.id
  database  = aws_glue_catalog_database.logs.name
  query     = <<-SQL
    SELECT json_extract_scalar(line, '$.ts["$date"]') AS ts,
           json_extract(line, '$.users')               AS users,
           json_extract_scalar(line, '$.remote.ip')    AS remote_ip,
           json_extract_scalar(line, '$.result')       AS result
    FROM mongodb_audit
    WHERE host = 'REPLACE_HOST'
      AND dt >= date_format(current_timestamp - interval '1' day, '%Y/%m/%d/%H')
      AND json_extract_scalar(line, '$.atype') = 'authenticate'
      AND json_extract_scalar(line, '$.result') <> '0'
    LIMIT 1000
  SQL
}

output "database" {
  value = aws_glue_catalog_database.logs.name
}

output "workgroup" {
  value = aws_athena_workgroup.secops.name
}

output "secops_role_arn" {
  value = aws_iam_role.secops.arn
}

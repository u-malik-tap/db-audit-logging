output "heartbeat_bucket_name" {
  value = aws_s3_bucket.heartbeat.id
}

output "heartbeat_bucket_arn" {
  value = aws_s3_bucket.heartbeat.arn
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "heartbeat_check_function" {
  value = aws_lambda_function.heartbeat_check.function_name
}

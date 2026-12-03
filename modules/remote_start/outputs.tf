output "function_url" {
  description = "Public Function URL. Callers still need the bearer token."
  value       = aws_lambda_function_url.start.function_url
  sensitive   = true
}

output "function_arn" {
  description = "Lambda function ARN."
  value       = aws_lambda_function.start.arn
}

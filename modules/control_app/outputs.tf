output "function_url" {
  description = "Public Function URL of the control app. Callers still need a session."
  value       = aws_lambda_function_url.control.function_url
  sensitive   = true
}

output "function_arn" {
  description = "Lambda function ARN."
  value       = aws_lambda_function.control.arn
}

output "function_name" {
  description = "Lambda function name."
  value       = aws_lambda_function.control.function_name
}

output "token_param_name" {
  description = "SSM parameter that holds the pairing token."
  value       = local.token_param_name
}

output "session_key_param_name" {
  description = "SSM parameter that holds the cookie signing key."
  value       = local.session_key_param_name
}

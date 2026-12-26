output "state_machine_arn" {
  description = "ARN of the volume parking Step Function."
  value       = aws_sfn_state_machine.parking.arn
}

output "state_machine_name" {
  description = "Name of the volume parking Step Function."
  value       = aws_sfn_state_machine.parking.name
}

output "retention_function_name" {
  description = "Name of the snapshot retention Lambda (#63)."
  value       = aws_lambda_function.retention.function_name
}

output "table_name" {
  description = "DynamoDB table with the lock, the state and the duration history."
  value       = aws_dynamodb_table.parking.name
}

output "table_arn" {
  description = "ARN of the parking DynamoDB table."
  value       = aws_dynamodb_table.parking.arn
}

output "data_state_tag_key" {
  description = "Key of the instance tag that carries the DataState v1 value."
  value       = "DataState"
}

output "interface_version" {
  description = "Version of the execution input/output contract."
  value       = 1
}

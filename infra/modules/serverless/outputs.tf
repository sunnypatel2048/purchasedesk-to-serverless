output "api_endpoint" {
  description = "The HTTP API's own URL (https://<id>.execute-api.<region>.amazonaws.com); callers use the front door."
  value       = aws_apigatewayv2_api.this.api_endpoint
}

output "api_domain" {
  description = "The API's host name: the front door's \"new\" origin."
  value       = replace(aws_apigatewayv2_api.this.api_endpoint, "https://", "")
}

output "function_names" {
  description = "The read functions (behind the API): what make coldstart measures."
  value       = [for name, f in aws_lambda_function.this : f.function_name if local.functions[name].scope == "read"]
}

output "write_function_name" {
  description = "The write function."
  value       = aws_lambda_function.this["orders-write"].function_name
}

output "export_function_name" {
  description = "The export function."
  value       = aws_lambda_function.this["export"].function_name
}

output "export_bucket" {
  description = "Where the export writes approved-orders/approved-orders-yyyyMMdd.csv."
  value       = aws_s3_bucket.exports.id
}

output "export_schedule_name" {
  description = "The nightly schedule that runs the export."
  value       = aws_scheduler_schedule.export.name
}

output "security_group_id" {
  description = "The functions' security group."
  value       = aws_security_group.functions.id
}

output "idempotency_table_name" {
  description = "The DynamoDB table of order creation's idempotency keys."
  value       = aws_dynamodb_table.idempotency.name
}

output "api_id" {
  description = "The HTTP API's id (the ApiId metric dimension)."
  value       = aws_apigatewayv2_api.this.id
}

output "functions" {
  description = "Every function's name, by its short name (suppliers-read, orders-read, orders-write, export)."
  value       = { for name, f in aws_lambda_function.this : name => f.function_name }
}

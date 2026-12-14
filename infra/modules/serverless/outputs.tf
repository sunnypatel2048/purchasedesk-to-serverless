output "api_endpoint" {
  description = "The HTTP API's own URL (https://<id>.execute-api.<region>.amazonaws.com); callers use the front door."
  value       = aws_apigatewayv2_api.this.api_endpoint
}

output "api_domain" {
  description = "The API's host name: the front door's \"new\" origin."
  value       = replace(aws_apigatewayv2_api.this.api_endpoint, "https://", "")
}

output "function_names" {
  description = "The read functions."
  value       = [for f in aws_lambda_function.this : f.function_name]
}

output "security_group_id" {
  description = "The functions' security group."
  value       = aws_security_group.functions.id
}

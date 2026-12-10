output "url" {
  description = "The front door: the only way in from the internet."
  value       = "https://${aws_cloudfront_distribution.this.domain_name}"
}

output "distribution_id" {
  description = "The CloudFront distribution."
  value       = aws_cloudfront_distribution.this.id
}

output "key_value_store_arn" {
  description = "The weights and write-freeze store, for the scripts that change them."
  value       = aws_cloudfront_key_value_store.weights.arn
}

output "function_name" {
  description = "The router function, for aws cloudfront test-function."
  value       = aws_cloudfront_function.router.name
}

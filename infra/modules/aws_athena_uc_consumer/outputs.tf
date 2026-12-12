output "athena_results_bucket" {
  value       = aws_s3_bucket.athena_results.id
  description = "Isolated S3 bucket for Athena query results (separate from Databricks domain storage)."
}

output "athena_workgroup_name" {
  value       = aws_athena_workgroup.analytics.name
  description = "Amazon Athena Engine v3 workgroup for SOURCE_VENDED UC consumption."
}

output "oauth_secret_arn" {
  value       = aws_secretsmanager_secret.databricks_uc_oauth.arn
  description = "Secrets Manager ARN storing Databricks Service Principal OAuth2 credentials."
}

output "glue_uc_federation_role_arn" {
  value       = aws_iam_role.glue_uc_federation.arn
  description = "IAM role ARN used by AWS Glue Catalog Federation (zero S3 permissions)."
}

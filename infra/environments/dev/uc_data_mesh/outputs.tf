output "sales_bucket_name" {
  value       = module.sales_domain.bucket_name
  description = "Account A (Sales domain) S3 bucket."
}

output "analytics_bucket_name" {
  value       = module.analytics_domain.bucket_name
  description = "Account B (Analytics domain) S3 bucket."
}

output "sales_storage_role_arn" {
  value       = module.sales_domain.storage_role_arn
  description = "Account A IAM role ARN backing sales_domain UC Storage Credential."
}

output "analytics_storage_role_arn" {
  value       = module.analytics_domain.storage_role_arn
  description = "Account B IAM role ARN backing analytics_domain UC Storage Credential."
}

output "athena_results_bucket" {
  value       = module.aws_athena_consumer.athena_results_bucket
  description = "Isolated Account B S3 bucket for Athena query outputs."
}

output "athena_workgroup_name" {
  value       = module.aws_athena_consumer.athena_workgroup_name
  description = "Amazon Athena Engine v3 workgroup name."
}

output "oauth_secret_arn" {
  value       = module.aws_athena_consumer.oauth_secret_arn
  description = "Secrets Manager ARN storing Phase 4 Glue Federation OAuth2 credentials."
}

output "glue_uc_federation_role_arn" {
  value       = module.aws_athena_consumer.glue_uc_federation_role_arn
  description = "IAM role ARN assumed by AWS Glue Catalog Federation (zero S3 permissions)."
}

output "analytics_consumer_sp_application_id" {
  value       = databricks_service_principal.analytics_consumer_sp.application_id
  description = "Application ID of the non-admin Analytics consumer Service Principal."
}

output "analytics_consumer_sp_id" {
  value       = databricks_service_principal.analytics_consumer_sp.id
  description = "Numeric SCIM ID of the Analytics consumer Service Principal."
}

output "glue_federation_sp_application_id" {
  value       = databricks_service_principal.glue_federation_sp.application_id
  description = "Application ID of the AWS Glue Catalog Federation Service Principal."
}

output "glue_federation_sp_id" {
  value       = databricks_service_principal.glue_federation_sp.id
  description = "Numeric SCIM ID of the AWS Glue Catalog Federation Service Principal."
}

output "sales_ingest_sp_application_id" {
  value       = databricks_service_principal.sales_ingest_sp.application_id
  description = "Application ID of the Sales DuckDB UC ingest Service Principal."
}

output "sales_ingest_sp_id" {
  value       = databricks_service_principal.sales_ingest_sp.id
  description = "Numeric SCIM ID of the Sales DuckDB UC ingest Service Principal."
}

output "sales_kms_key_arn" {
  value       = module.sales_domain.kms_key_arn
  description = "Account A KMS CMK ARN encrypting Sales S3, ECR, Logs, and Secrets Manager."
}

output "sales_ecs_vpc_id" {
  value       = module.sales_ecs_ingest.vpc_id
  description = "Dedicated Account A private VPC ID for DuckDB ECS Fargate."
}

output "sales_ecs_private_subnet_id" {
  value       = module.sales_ecs_ingest.private_subnet_id
  description = "Account A private subnet ID for ECS Fargate tasks (zero public IP)."
}

output "sales_ecs_security_group_id" {
  value       = module.sales_ecs_ingest.security_group_id
  description = "Security group ID for the Account A DuckDB ECS Fargate task."
}

output "sales_ecs_cluster_name" {
  value       = module.sales_ecs_ingest.ecs_cluster_name
  description = "Account A ECS cluster name."
}

output "sales_ecs_task_definition_arn" {
  value       = module.sales_ecs_ingest.ecs_task_definition_arn
  description = "Account A ECS Fargate task definition ARN."
}

output "sales_ecr_repository_url" {
  value       = module.sales_ecs_ingest.ecr_repository_url
  description = "Account A ECR repository URL for DuckDB ingest images."
}

output "sales_duckdb_oauth_secret_arn" {
  value       = module.sales_ecs_ingest.oauth_secret_arn
  description = "Account A KMS-encrypted Secrets Manager ARN for ECS DuckDB OAuth2 credentials."
}

output "sales_ecs_log_group_name" {
  value       = module.sales_ecs_ingest.log_group_name
  description = "Account A KMS-encrypted CloudWatch log group for ECS Fargate runs."
}

output "account_id" {
  value       = local.account_id
  description = "AWS Account ID owning this Data Mesh domain."
}

output "bucket_name" {
  value       = aws_s3_bucket.domain.id
  description = "Dedicated domain S3 bucket name."
}

output "storage_role_arn" {
  value       = aws_iam_role.uc_storage.arn
  description = "Account-local IAM role ARN backing the domain UC Storage Credential."
}

output "catalog_name" {
  value       = databricks_catalog.domain.name
  description = "Isolated Unity Catalog name for this domain."
}

output "bronze_schema_full_name" {
  value       = databricks_schema.bronze.id
  description = "Full catalog.schema name for the bronze schema."
}

output "silver_schema_full_name" {
  value       = databricks_schema.silver.id
  description = "Full catalog.schema name for the silver schema."
}

output "gold_schema_full_name" {
  value       = databricks_schema.gold.id
  description = "Full catalog.schema name for the gold schema."
}

output "landing_url" {
  value       = databricks_external_location.landing.url
  description = "Read-only S3 landing URL for Auto Loader."
}

output "managed_url" {
  value       = databricks_external_location.managed.url
  description = "UC managed storage root URL for this domain."
}

output "bronze_external_location_name" {
  value       = var.enable_external_bronze ? databricks_external_location.bronze_external[0].name : null
  description = "Writable bronze-external UC External Location name when enabled."
}

output "bronze_external_url" {
  value       = var.enable_external_bronze ? databricks_external_location.bronze_external[0].url : null
  description = "Writable bronze-external S3 URL when enabled."
}

output "kms_key_arn" {
  value       = var.enable_kms ? aws_kms_key.domain[0].arn : null
  description = "Domain KMS CMK ARN when enable_kms is true."
}

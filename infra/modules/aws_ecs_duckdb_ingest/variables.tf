variable "prefix" {
  type        = string
  description = "Resource naming prefix."
}

variable "kms_key_arn" {
  type        = string
  description = "AWS KMS CMK ARN used to encrypt ECR, CloudWatch Logs, and Secrets Manager."
}

variable "databricks_host" {
  type        = string
  description = "Databricks workspace URL for OIDC and UC Open API calls."
}

variable "image_tag" {
  type        = string
  description = "Immutable ECR image tag for the pre-baked DuckDB ingest container."
  default     = "v1"
}

variable "cpu_architecture" {
  type        = string
  description = "ECS Fargate CPU architecture (ARM64 or X86_64)."
  default     = "ARM64"
}

variable "tags" {
  type        = map(string)
  description = "Common tags applied to Account A ECS & VPC resources."
  default     = {}
}

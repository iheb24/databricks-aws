variable "aws_region" {
  type        = string
  description = "AWS region hosting both domain buckets and the Databricks Unity Catalog metastore."
  default     = "eu-west-1"
}

variable "prefix" {
  type        = string
  description = "Short naming prefix for AWS and Unity Catalog resources."
  default     = "mesh"
}

variable "sales_aws_profile" {
  type        = string
  description = "AWS CLI named profile for Account A (Sales domain)."
}

variable "analytics_aws_profile" {
  type        = string
  description = "AWS CLI named profile for Account B (Analytics domain + Athena consumer)."
}

variable "databricks_host" {
  type        = string
  description = "Databricks workspace URL (e.g., https://dbc-xxxxxxxx-xxxx.cloud.databricks.com)."
}

variable "databricks_profile" {
  type        = string
  description = "Optional Databricks CLI OAuth profile from ~/.databrickscfg (leave null for env-var auth)."
  default     = null
}

variable "ecs_image_tag" {
  type        = string
  description = "Immutable ECR image tag for the Account A DuckDB ECS Fargate container."
  default     = "v1"
}

variable "ecs_cpu_architecture" {
  type        = string
  description = "CPU architecture for the Account A ECS Fargate task (ARM64 or X86_64)."
  default     = "ARM64"
}

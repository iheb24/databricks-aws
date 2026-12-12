variable "prefix" {
  type        = string
  description = "Resource naming prefix."
}

variable "domain_name" {
  type        = string
  description = "Short Data Mesh domain identifier (e.g., sales or analytics)."
}

variable "catalog_comment" {
  type        = string
  description = "Human-readable description for the domain Unity Catalog."
}

variable "tags" {
  type        = map(string)
  description = "Common tags applied to domain AWS resources."
  default     = {}
}

variable "enable_external_bronze" {
  type        = bool
  description = "Provision a writable bronze-external UC External Location for external engines (e.g. DuckDB UC credential-vended writes)."
  default     = false
}

variable "enable_kms" {
  type        = bool
  description = "Encrypt domain S3 storage and supporting services with a dedicated AWS KMS CMK (SSE-KMS + Bucket Key)."
  default     = false
}

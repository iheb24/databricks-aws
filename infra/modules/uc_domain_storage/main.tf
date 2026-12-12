data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  account_id        = data.aws_caller_identity.current.account_id
  region            = data.aws_region.current.region
  bucket_name       = "${var.prefix}-${var.domain_name}-domain-${local.account_id}"
  storage_role_name = "${var.prefix}-${var.domain_name}-uc-storage-role"
  storage_role_arn  = "arn:aws:iam::${local.account_id}:role/${local.storage_role_name}"
  catalog_name      = "${var.domain_name}_domain"
  bucket_arn        = aws_s3_bucket.domain.arn
}

resource "aws_s3_bucket" "domain" {
  bucket        = local.bucket_name
  force_destroy = true
  tags          = var.tags
}

resource "aws_s3_bucket_public_access_block" "domain" {
  bucket                  = aws_s3_bucket.domain.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "domain" {
  bucket = aws_s3_bucket.domain.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_kms_key" "domain" {
  count                   = var.enable_kms ? 1 : 0
  description             = "Domain KMS CMK for ${var.prefix}-${var.domain_name} S3, ECR, Logs, and Secrets"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  tags                    = var.tags

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccountPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${local.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchLogsUse"
        Effect = "Allow"
        Principal = {
          Service = "logs.${local.region}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*",
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/ecs/${var.prefix}-${var.domain_name}-*"
          }
        }
      },
    ]
  })
}

resource "aws_kms_alias" "domain" {
  count         = var.enable_kms ? 1 : 0
  name          = "alias/${var.prefix}-${var.domain_name}-domain"
  target_key_id = aws_kms_key.domain[0].key_id
}

# trivy:ignore:AVD-AWS-0132 Domain KMS CMK is enabled via var.enable_kms on Sales; Analytics stays SSE-S3 in PoC.
resource "aws_s3_bucket_server_side_encryption_configuration" "domain" {
  bucket = aws_s3_bucket.domain.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.enable_kms ? "aws:kms" : "AES256"
      kms_master_key_id = var.enable_kms ? aws_kms_key.domain[0].arn : null
    }
    bucket_key_enabled = var.enable_kms
  }
}

data "aws_iam_policy_document" "domain_bucket_policy" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      aws_s3_bucket.domain.arn,
      "${aws_s3_bucket.domain.arn}/*",
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "domain" {
  bucket = aws_s3_bucket.domain.id
  policy = data.aws_iam_policy_document.domain_bucket_policy.json

  depends_on = [aws_s3_bucket_public_access_block.domain]
}

resource "databricks_storage_credential" "domain" {
  name = "${var.prefix}_${var.domain_name}_storage_cred"

  aws_iam_role {
    role_arn = local.storage_role_arn
  }

  skip_validation = true
  comment         = "Isolated Unity Catalog Storage Credential owned by ${var.domain_name} AWS account"
}

data "databricks_aws_unity_catalog_assume_role_policy" "domain" {
  aws_account_id        = local.account_id
  role_name             = local.storage_role_name
  external_id           = databricks_storage_credential.domain.aws_iam_role[0].external_id
  unity_catalog_iam_arn = databricks_storage_credential.domain.aws_iam_role[0].unity_catalog_iam_arn
}

resource "aws_iam_role" "uc_storage" {
  name               = local.storage_role_name
  assume_role_policy = data.databricks_aws_unity_catalog_assume_role_policy.domain.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "uc_storage" {
  name = "${var.prefix}-${var.domain_name}-uc-s3-policy"
  role = aws_iam_role.uc_storage.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:GetObjectVersion",
            "s3:PutObject",
            "s3:DeleteObject",
            "s3:ListBucket",
            "s3:GetBucketLocation",
            "s3:ListBucketMultipartUploads",
            "s3:ListMultipartUploadParts",
            "s3:AbortMultipartUpload",
          ]
          Resource = concat(
            [
              local.bucket_arn,
              "${local.bucket_arn}/landing/*",
              "${local.bucket_arn}/uc-managed/*",
            ],
            var.enable_external_bronze ? ["${local.bucket_arn}/bronze-external/*"] : [],
          )
        },
        {
          Effect   = "Allow"
          Action   = ["sts:AssumeRole"]
          Resource = [local.storage_role_arn]
        },
      ],
      var.enable_kms ? [
        {
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:Encrypt",
            "kms:ReEncrypt*",
            "kms:GenerateDataKey*",
            "kms:DescribeKey",
          ]
          Resource = [aws_kms_key.domain[0].arn]
        },
      ] : [],
    )
  })
}

resource "time_sleep" "wait_iam" {
  depends_on      = [aws_iam_role_policy.uc_storage]
  create_duration = "30s"
  triggers = {
    policy_sha256 = sha256(aws_iam_role_policy.uc_storage.policy)
  }
}

resource "aws_s3_object" "landing_prefix" {
  bucket  = aws_s3_bucket.domain.id
  key     = "landing/.keep"
  content = ""

  depends_on = [aws_s3_bucket_public_access_block.domain, aws_s3_bucket_policy.domain]
}

resource "databricks_external_location" "landing" {
  name            = "${var.prefix}_${var.domain_name}_landing"
  url             = "s3://${aws_s3_bucket.domain.id}/landing"
  credential_name = databricks_storage_credential.domain.name
  read_only       = true
  force_destroy   = true
  comment         = "Read-only Auto Loader landing zone for ${var.domain_name} domain"
  depends_on      = [time_sleep.wait_iam, aws_s3_bucket_policy.domain, aws_s3_object.landing_prefix]
}

resource "databricks_external_location" "managed" {
  name            = "${var.prefix}_${var.domain_name}_managed"
  url             = "s3://${aws_s3_bucket.domain.id}/uc-managed"
  credential_name = databricks_storage_credential.domain.name
  force_destroy   = true
  comment         = "Isolated UC managed storage root for ${local.catalog_name}"
  depends_on      = [time_sleep.wait_iam, aws_s3_bucket_policy.domain]
}

resource "databricks_external_location" "bronze_external" {
  count           = var.enable_external_bronze ? 1 : 0
  name            = "${var.prefix}_${var.domain_name}_bronze_external"
  url             = "s3://${aws_s3_bucket.domain.id}/bronze-external"
  credential_name = databricks_storage_credential.domain.name
  force_destroy   = true
  comment         = "Writable external Delta Bronze location for UC credential-vended engines (e.g. DuckDB)"
  depends_on      = [time_sleep.wait_iam, aws_s3_bucket_policy.domain]
}

resource "databricks_catalog" "domain" {
  name           = local.catalog_name
  storage_root   = databricks_external_location.managed.url
  isolation_mode = "ISOLATED"
  force_destroy  = true
  comment        = var.catalog_comment
}

resource "databricks_schema" "bronze" {
  catalog_name  = databricks_catalog.domain.name
  name          = "bronze"
  force_destroy = true
  comment       = "${var.domain_name} raw Auto Loader ingestion layer"
}

resource "databricks_schema" "silver" {
  catalog_name  = databricks_catalog.domain.name
  name          = "silver"
  force_destroy = true
  comment       = "${var.domain_name} conformed Silver layer"
}

resource "databricks_schema" "gold" {
  catalog_name  = databricks_catalog.domain.name
  name          = "gold"
  force_destroy = true
  comment       = "${var.domain_name} governed Gold data products"
}

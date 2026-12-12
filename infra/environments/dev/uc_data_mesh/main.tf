terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.80.0"
    }
    databricks = {
      source  = "databricks/databricks"
      version = ">= 1.50.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.11.0"
    }
  }

  backend "s3" {
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region  = var.aws_region
  profile = var.analytics_aws_profile
}

provider "aws" {
  alias   = "sales"
  region  = var.aws_region
  profile = var.sales_aws_profile
}

provider "aws" {
  alias   = "analytics"
  region  = var.aws_region
  profile = var.analytics_aws_profile
}

provider "databricks" {
  host    = var.databricks_host
  profile = var.databricks_profile
}

locals {
  common_tags = {
    project     = "databricks-aws-uc-mesh"
    environment = "dev"
    managed_by  = "terraform"
  }
}

module "sales_domain" {
  source = "../../../modules/uc_domain_storage"

  providers = {
    aws        = aws.sales
    databricks = databricks
    time       = time
  }

  prefix                 = var.prefix
  domain_name            = "sales"
  enable_external_bronze = true
  enable_kms             = true
  catalog_comment        = "Account A (Sales Domain) isolated catalog storing curated customers & orders"
  tags                   = local.common_tags
}

module "sales_ecs_ingest" {
  source = "../../../modules/aws_ecs_duckdb_ingest"

  providers = {
    aws = aws.sales
  }

  prefix           = var.prefix
  kms_key_arn      = module.sales_domain.kms_key_arn
  databricks_host  = var.databricks_host
  image_tag        = var.ecs_image_tag
  cpu_architecture = var.ecs_cpu_architecture
  tags             = local.common_tags
}

module "analytics_domain" {
  source = "../../../modules/uc_domain_storage"

  providers = {
    aws        = aws.analytics
    databricks = databricks
    time       = time
  }

  prefix          = var.prefix
  domain_name     = "analytics"
  catalog_comment = "Account B (Analytics Domain) isolated catalog storing Delta+UniForm and Managed Iceberg Gold products"
  tags            = local.common_tags
}

module "aws_athena_consumer" {
  source = "../../../modules/aws_athena_uc_consumer"

  providers = {
    aws = aws.analytics
  }

  prefix = var.prefix
  tags   = local.common_tags
}

resource "databricks_service_principal" "analytics_consumer_sp" {
  display_name          = "${var.prefix}-analytics-consumer-sp"
  workspace_access      = true
  databricks_sql_access = true
}

data "databricks_current_user" "me" {}

resource "databricks_service_principal" "sales_ingest_sp" {
  display_name          = "${var.prefix}-sales-duckdb-ingest-sp"
  workspace_access      = true
  databricks_sql_access = true
}

resource "databricks_service_principal" "glue_federation_sp" {
  display_name          = "${var.prefix}-aws-glue-federation-sp"
  workspace_access      = true
  databricks_sql_access = true
}

# Consumer domain SP can read sales_domain.gold (with UC Mask + Row Filter) but NEVER sales_domain.bronze.
resource "databricks_grants" "sales_catalog_consumer" {
  catalog = module.sales_domain.catalog_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_CATALOG"]
  }

  grant {
    principal  = databricks_service_principal.sales_ingest_sp.application_id
    privileges = ["USE_CATALOG"]
  }
}

resource "databricks_grants" "sales_bronze_ingest" {
  schema = module.sales_domain.bronze_schema_full_name

  grant {
    principal  = databricks_service_principal.sales_ingest_sp.application_id
    privileges = ["USE_SCHEMA", "EXTERNAL_USE_SCHEMA", "CREATE_TABLE", "MODIFY", "SELECT"]
  }

  grant {
    principal  = data.databricks_current_user.me.user_name
    privileges = ["EXTERNAL_USE_SCHEMA"]
  }
}

resource "databricks_grants" "sales_bronze_external_loc" {
  external_location = module.sales_domain.bronze_external_location_name

  grant {
    principal  = databricks_service_principal.sales_ingest_sp.application_id
    privileges = ["EXTERNAL_USE_LOCATION", "READ_FILES", "WRITE_FILES"]
  }
}

resource "databricks_grants" "sales_gold_consumer" {
  schema = module.sales_domain.gold_schema_full_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_SCHEMA", "SELECT", "EXECUTE"]
  }
}

resource "databricks_grants" "analytics_catalog_sp" {
  catalog = module.analytics_domain.catalog_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_CATALOG"]
  }

  grant {
    principal  = databricks_service_principal.glue_federation_sp.application_id
    privileges = ["USE_CATALOG"]
  }
}

resource "databricks_grants" "analytics_bronze_sp" {
  schema = module.analytics_domain.bronze_schema_full_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_SCHEMA", "CREATE_TABLE", "SELECT", "MODIFY"]
  }
}

resource "databricks_grants" "analytics_silver_sp" {
  schema = module.analytics_domain.silver_schema_full_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_SCHEMA", "CREATE_TABLE", "SELECT", "MODIFY"]
  }
}

resource "databricks_grants" "analytics_gold_sp" {
  schema = module.analytics_domain.gold_schema_full_name

  grant {
    principal  = databricks_service_principal.analytics_consumer_sp.application_id
    privileges = ["USE_SCHEMA", "CREATE_TABLE", "SELECT", "MODIFY"]
  }

  grant {
    principal  = databricks_service_principal.glue_federation_sp.application_id
    privileges = ["USE_SCHEMA", "EXTERNAL_USE_SCHEMA", "SELECT"]
  }
}

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd python3

if command -v databricks >/dev/null 2>&1 && [ "${USE_DAB_PIPELINE:-false}" = "true" ]; then
  require_vars DATABRICKS_PROFILE ANALYTICS_BUCKET
  log_info "Validating and running Lakeflow Spark Declarative Pipeline via DABs..."
  databricks bundle validate -t dev --profile "${DATABRICKS_PROFILE}" \
    --var="landing_s3_uri=s3://${ANALYTICS_BUCKET}/landing"
  databricks bundle deploy -t dev --profile "${DATABRICKS_PROFILE}" \
    --var="landing_s3_uri=s3://${ANALYTICS_BUCKET}/landing"
  databricks bundle run lakeflow_mesh_pipeline -t dev --profile "${DATABRICKS_PROFILE}" \
    --var="landing_s3_uri=s3://${ANALYTICS_BUCKET}/landing"
else
  require_cmd curl
  require_vars DATABRICKS_HOST DATABRICKS_WAREHOUSE_ID ANALYTICS_BUCKET
  log_info "Executing Phase 3 Auto Loader + Delta UniForm + Managed Iceberg v2/v3 Gold SQL..."
  exec_databricks_sql_file "${REPO_ROOT}/sql/03_analytics_domain_gold.sql"
fi

log_info "Phase 3 Analytics domain Gold products built."

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd curl databricks python3 terraform
require_vars DATABRICKS_HOST DATABRICKS_PROFILE DATABRICKS_WAREHOUSE_ID

MESH_DIR="${REPO_ROOT}/infra/environments/dev/uc_data_mesh"
SP_CLIENT_ID=$(terraform -chdir="$MESH_DIR" output -raw analytics_consumer_sp_application_id)
SP_ID=$(terraform -chdir="$MESH_DIR" output -raw analytics_consumer_sp_id)

TMP_SECRET_ID=""
TMP_SECRET=""
SP_TOKEN=""

cleanup() {
  delete_sp_oauth_secret "$SP_ID" "$TMP_SECRET_ID"
  unset TMP_SECRET SP_TOKEN
}
trap cleanup EXIT

log_info "Minting ephemeral 1h OAuth2 secret for non-admin consumer SP (${SP_ID})..."
read -r TMP_SECRET_ID TMP_SECRET < <(mint_sp_oauth_secret "$SP_ID" "3600s")

log_info "Exchanging consumer SP client_credentials for OAuth2 access token..."
SP_TOKEN=$(exchange_sp_oauth_token "$SP_CLIENT_ID" "$TMP_SECRET")
unset TMP_SECRET

log_info "1. Negative RBAC test: consumer SP MUST be denied on sales_domain.bronze.customers_raw..."
if bronze_err=$(run_databricks_sql "SELECT count(*) FROM sales_domain.bronze.customers_raw" "$SP_TOKEN" 2>&1); then
  log_error "RBAC FAILURE: consumer SP unexpectedly read sales_domain.bronze.customers_raw!"
  echo "$bronze_err" >&2
  exit 1
fi
log_info "Confirmed PERMISSION_DENIED on sales_domain.bronze.customers_raw."

log_info "2. Positive FGAC test (Column Mask): sampling sales_domain.gold.customers as consumer SP..."
masked_out=$(run_databricks_sql "SELECT customer_id, full_name, email, country FROM sales_domain.gold.customers LIMIT 5" "$SP_TOKEN")
echo "$masked_out"
if ! printf '%s\n' "$masked_out" | grep -q '\*\*\*'; then
  log_error "Expected masked email pattern (***) in sales_domain.gold.customers output."
  exit 1
fi

log_info "3. Positive FGAC test (Row Filter): checking visible countries in sales_domain.gold.customers..."
country_out=$(run_databricks_sql "SELECT count(*) AS visible_customers, concat_ws(',', array_sort(collect_set(country))) AS visible_countries FROM sales_domain.gold.customers" "$SP_TOKEN")
echo "$country_out"
if ! printf '%s\n' "$country_out" | grep -q 'DE,ES,FR,GB,NL'; then
  log_error "Expected EU row-filtered country set DE,ES,FR,GB,NL."
  exit 1
fi

log_info "Phase 2 UC least-privilege domain RBAC + Mask + Row Filter checks passed."

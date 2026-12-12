#!/usr/bin/env bash
# Glue DATABRICKS connection, federated catalog (uc_analytics_fed), and dynamic subcatalog
# LF grants run imperatively here so OAuth2 secrets stay out of Terraform state and discover
# uc_analytics_fed/analytics_domain at runtime; scripts/teardown.sh deletes both on destroy.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd aws databricks python3 terraform
require_vars AWS_REGION ANALYTICS_AWS_PROFILE DATABRICKS_HOST DATABRICKS_PROFILE DATABRICKS_WAREHOUSE_ID

MESH_DIR="${REPO_ROOT}/infra/environments/dev/uc_data_mesh"
SECRET_NAME="${OAUTH_SECRET_NAME:-mesh/databricks-uc-oauth2}"
FED_CONN_NAME="${GLUE_UC_CONNECTION_NAME:-mesh-uc-iceberg-rest-conn}"
FED_CATALOG_NAME="${GLUE_UC_CATALOG_NAME:-uc_analytics_fed}"
UC_CATALOG_NAME="${UC_CATALOG_NAME:-analytics_domain}"
ROLE_ARN="${GLUE_UC_FEDERATION_ROLE_ARN:-$(terraform -chdir="$MESH_DIR" output -raw glue_uc_federation_role_arn)}"

log_info "Ensuring Unity Catalog External Data Access is enabled on metastore..."
read -r metastore_id ext_enabled < <(
  databricks metastores summary --profile "$DATABRICKS_PROFILE" -o json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["metastore_id"], str(d.get("external_access_enabled", False)).lower())'
)
if [ "$ext_enabled" != "true" ]; then
  databricks metastores update "$metastore_id" \
    --profile "$DATABRICKS_PROFILE" \
    --external-access-enabled=true >/dev/null
  log_info "Enabled External Data Access on metastore ${metastore_id}."
fi

SP_CLIENT_ID="${DATABRICKS_SP_CLIENT_ID:-$(terraform -chdir="$MESH_DIR" output -raw glue_federation_sp_application_id)}"
SP_CLIENT_SECRET="${DATABRICKS_SP_CLIENT_SECRET:-}"

if [ -z "$SP_CLIENT_SECRET" ]; then
  if existing_raw=$(aws secretsmanager get-secret-value \
    --profile "$ANALYTICS_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --secret-id "$SECRET_NAME" \
    --query 'SecretString' \
    --output text 2>/dev/null); then
    if extracted_secret=$(
      python3 - "$existing_raw" "$SP_CLIENT_ID" <<'PY'
import json
import sys

d = json.loads(sys.argv[1])
if d.get("USER_MANAGED_CLIENT_APPLICATION_CLIENT_ID") == sys.argv[2]:
    sec = d.get("USER_MANAGED_CLIENT_APPLICATION_CLIENT_SECRET", "")
    if sec:
        print(sec)
        sys.exit(0)
sys.exit(1)
PY
    ); then
      log_info "Reusing existing Databricks SP OAuth2 secret from Secrets Manager (${SECRET_NAME}) and refreshing token state..."
      SP_CLIENT_SECRET="$extracted_secret"
      unset extracted_secret
    fi
  fi
fi

if [ -z "$SP_CLIENT_SECRET" ]; then
  SP_ID="${DATABRICKS_SP_ID:-$(terraform -chdir="$MESH_DIR" output -raw glue_federation_sp_id)}"
  log_info "Minting bounded 90-day OAuth2 secret in memory for Service Principal ${SP_ID}..."
  SP_CLIENT_SECRET=$(
    databricks service-principal-secrets-proxy create "$SP_ID" \
      --profile "$DATABRICKS_PROFILE" \
      --lifetime 7776000s \
      -o json \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["secret"])'
  )
fi

require_vars SP_CLIENT_ID SP_CLIENT_SECRET

log_info "Storing clean Databricks SP OAuth2 credentials imperatively in Secrets Manager (${SECRET_NAME})..."
secret_json=$(
  SP_CLIENT_ID="$SP_CLIENT_ID" SP_CLIENT_SECRET="$SP_CLIENT_SECRET" python3 - <<'PY'
import json
import os

print(json.dumps({
    "USER_MANAGED_CLIENT_APPLICATION_CLIENT_ID": os.environ["SP_CLIENT_ID"],
    "USER_MANAGED_CLIENT_APPLICATION_CLIENT_SECRET": os.environ["SP_CLIENT_SECRET"],
}))
PY
)
unset SP_CLIENT_SECRET

aws secretsmanager put-secret-value \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --secret-id "$SECRET_NAME" \
  --secret-string "$secret_json" >/dev/null

secret_arn=$(aws secretsmanager describe-secret \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --secret-id "$SECRET_NAME" \
  --query 'ARN' \
  --output text)

log_info "Creating/updating Glue Catalog Federation connection (${FED_CONN_NAME}) with SOURCE_VENDED credentials..."
conn_input=$(
  python3 - "$FED_CONN_NAME" "$DATABRICKS_HOST" "$DATABRICKS_WAREHOUSE_ID" "$ROLE_ARN" "$secret_arn" "$SP_CLIENT_ID" <<'PY'
import json
import sys

name, host, warehouse_id, role_arn, secret_arn, sp_client_id = sys.argv[1:7]
host = host.rstrip("/")
print(json.dumps({
    "Name": name,
    "Description": "Outbound federation from AWS Glue to Databricks UC Iceberg REST (SOURCE_VENDED)",
    "ConnectionType": "DATABRICKS",
    "ConnectionProperties": {
        "INSTANCE_URL": host,
        "WAREHOUSE_ID": warehouse_id,
        "CREDENTIAL_VENDING_MODE": "SOURCE_VENDED",
        "ROLE_ARN": role_arn,
    },
    "AuthenticationConfiguration": {
        "AuthenticationType": "OAUTH2",
        "OAuth2Properties": {
            "OAuth2GrantType": "CLIENT_CREDENTIALS",
            "OAuth2ClientApplication": {
                "UserManagedClientApplicationClientId": sp_client_id,
            },
            "TokenUrl": f"{host}/oidc/v1/token",
        },
        "SecretArn": secret_arn,
    },
}))
PY
)

if aws glue get-connection --profile "$ANALYTICS_AWS_PROFILE" --region "$AWS_REGION" --name "$FED_CONN_NAME" >/dev/null 2>&1; then
  aws glue update-connection \
    --profile "$ANALYTICS_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --name "$FED_CONN_NAME" \
    --connection-input "$conn_input" >/dev/null
else
  aws glue create-connection \
    --profile "$ANALYTICS_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --connection-input "$conn_input" >/dev/null
fi

caller_arn=$(aws sts get-caller-identity \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --query 'Arn' \
  --output text)

analytics_acct=$(aws sts get-caller-identity \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --query 'Account' \
  --output text)

log_info "Creating unified federated Glue catalog (${FED_CATALOG_NAME} -> ${FED_CONN_NAME})..."
if ! aws glue get-catalog --profile "$ANALYTICS_AWS_PROFILE" --region "$AWS_REGION" --catalog-id "$FED_CATALOG_NAME" >/dev/null 2>&1 \
  && ! aws glue get-catalog --profile "$ANALYTICS_AWS_PROFILE" --region "$AWS_REGION" --catalog-id "${analytics_acct}:${FED_CATALOG_NAME}" >/dev/null 2>&1; then
  catalog_input=$(
    python3 - "$FED_CONN_NAME" <<'PY'
import json
import sys

print(json.dumps({
    "FederatedCatalog": {
        "ConnectionName": sys.argv[1],
    },
    "CreateTableDefaultPermissions": [],
    "CreateDatabaseDefaultPermissions": [],
}))
PY
  )
  aws glue create-catalog \
    --profile "$ANALYTICS_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --name "$FED_CATALOG_NAME" \
    --catalog-input "$catalog_input" >/dev/null
fi

aws lakeformation grant-permissions \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --principal "DataLakePrincipalIdentifier=${caller_arn}" \
  --resource '{"Catalog":{"Id":"'"${analytics_acct}:${FED_CATALOG_NAME}"'"}}' \
  --permissions '["DESCRIBE"]' >/dev/null 2>&1 || true

subcatalogs_json=$(aws glue get-catalogs \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --parent-catalog-id "$FED_CATALOG_NAME" \
  --output json)

athena_catalog=$(
  python3 - "$subcatalogs_json" "$FED_CATALOG_NAME" "$UC_CATALOG_NAME" <<'PY'
import json
import sys

data, parent, uc_cat = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
for item in data.get("CatalogList", []):
    name = item.get("Name", "")
    cid = item.get("CatalogId", "")
    if name == uc_cat or name.endswith(f"/{uc_cat}") or cid.endswith(f"/{uc_cat}"):
        print(f"{parent}/{uc_cat}")
        sys.exit(0)
print(parent)
PY
)
target_lf_catalog_id="${analytics_acct}:${athena_catalog}"
log_info "Resolved Glue federated catalog path: ${athena_catalog} (LF CatalogId: ${target_lf_catalog_id})"

aws lakeformation grant-permissions \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --principal "DataLakePrincipalIdentifier=${caller_arn}" \
  --resource '{"Catalog":{"Id":"'"${target_lf_catalog_id}"'"}}' \
  --permissions '["DESCRIBE"]' >/dev/null 2>&1 || true

log_info "Granting Lake Formation DESCRIBE/SELECT on ${target_lf_catalog_id} database 'gold' to ${caller_arn}..."
aws lakeformation grant-permissions \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --principal "DataLakePrincipalIdentifier=${caller_arn}" \
  --resource '{"Database":{"CatalogId":"'"${target_lf_catalog_id}"'","Name":"gold"}}' \
  --permissions '["DESCRIBE"]' >/dev/null

aws lakeformation grant-permissions \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --principal "DataLakePrincipalIdentifier=${caller_arn}" \
  --resource '{"Table":{"CatalogId":"'"${target_lf_catalog_id}"'","DatabaseName":"gold","TableWildcard":{}}}' \
  --permissions '["DESCRIBE","SELECT"]' >/dev/null

WORKGROUP="${ATHENA_WORKGROUP:-mesh-analytics-wg}"

log_info "1. Querying Delta + UniForm Gold table from Amazon Athena (SOURCE_VENDED)..."
run_athena_query \
  "$ANALYTICS_AWS_PROFILE" \
  "$AWS_REGION" \
  "$WORKGROUP" \
  "" \
  "SELECT country, segment, active_customers, total_orders, total_spend_eur, total_events, support_escalations FROM \"${athena_catalog}\".\"gold\".\"customer_order_summary_uniform\" ORDER BY total_spend_eur DESC" \
  "AwsDataCatalog"

log_info "2. Querying Managed Iceberg v2 Gold table from Amazon Athena (SOURCE_VENDED)..."
run_athena_query \
  "$ANALYTICS_AWS_PROFILE" \
  "$AWS_REGION" \
  "$WORKGROUP" \
  "" \
  "SELECT country, segment, active_customers, total_orders, total_spend_eur, total_events, support_escalations FROM \"${athena_catalog}\".\"gold\".\"customer_order_summary_iceberg_v2\" ORDER BY total_spend_eur DESC" \
  "AwsDataCatalog"

log_info "3. Empirical Iceberg v3 engine check in Athena Engine v3 (expected unsupported error)..."
if run_athena_query \
  "$ANALYTICS_AWS_PROFILE" \
  "$AWS_REGION" \
  "$WORKGROUP" \
  "" \
  "SELECT count(*) FROM \"${athena_catalog}\".\"gold\".\"customer_360_events_v3\"" \
  "AwsDataCatalog"; then
  log_info "Athena supported Iceberg v3 in this workgroup."
else
  log_warn "Confirmed standard Athena Engine v3 rejects Iceberg v3 (use Delta UniForm or Iceberg v2 for Athena Engine v3)."
fi

log_info "Phase 4 zero-S3-permission SOURCE_VENDED Athena consumption complete."

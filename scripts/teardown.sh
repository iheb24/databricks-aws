#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd aws terraform

AWS_REGION="${AWS_REGION:-eu-west-1}"
ANALYTICS_PROFILE="${ANALYTICS_AWS_PROFILE:-${CONSUMER_AWS_PROFILE:-}}"
FED_CONN_NAME="${GLUE_UC_CONNECTION_NAME:-mesh-uc-iceberg-rest-conn}"
FED_CATALOG_NAME="${GLUE_UC_CATALOG_NAME:-uc_analytics_fed}"

if [ -n "$ANALYTICS_PROFILE" ]; then
  log_info "Removing Phase 4 Glue federated catalog and connection (if present)..."
  aws glue delete-catalog \
    --profile "$ANALYTICS_PROFILE" \
    --region "$AWS_REGION" \
    --catalog-id "$FED_CATALOG_NAME" >/dev/null 2>&1 || true

  aws glue delete-connection \
    --profile "$ANALYTICS_PROFILE" \
    --region "$AWS_REGION" \
    --connection-name "$FED_CONN_NAME" >/dev/null 2>&1 || true
fi

MESH_DIR="${REPO_ROOT}/infra/environments/dev/uc_data_mesh"
if [ -f "${MESH_DIR}/terraform.tfvars" ]; then
  log_info "Destroying UC-native 2-account Data Mesh Terraform stack..."
  terraform -chdir="$MESH_DIR" destroy -auto-approve -no-color
else
  log_warn "Skipping Terraform destroy (no ${MESH_DIR}/terraform.tfvars found)."
fi

log_info "Teardown complete. Remote state bucket s3://${TF_STATE_BUCKET:-mesh-tfstate} was preserved."

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd aws curl databricks python3 terraform
require_vars AWS_REGION SALES_AWS_PROFILE ANALYTICS_AWS_PROFILE SALES_BUCKET ANALYTICS_BUCKET DATABRICKS_HOST DATABRICKS_PROFILE DATABRICKS_WAREHOUSE_ID

INGEST_MODE="${INGEST_MODE:-ecs}"
if [ "$INGEST_MODE" != "ecs" ] && [ "$INGEST_MODE" != "local" ]; then
  log_error "INGEST_MODE must be 'ecs' or 'local' (got: ${INGEST_MODE})."
  exit 1
fi

MESH_DIR="${REPO_ROOT}/infra/environments/dev/uc_data_mesh"
SP_CLIENT_ID=$(terraform -chdir="$MESH_DIR" output -raw sales_ingest_sp_application_id)
SP_ID=$(terraform -chdir="$MESH_DIR" output -raw sales_ingest_sp_id)

TMP_SECRET_ID=""
TMP_SECRET=""
SP_TOKEN=""

cleanup() {
  delete_sp_oauth_secret "$SP_ID" "$TMP_SECRET_ID"
  unset TMP_SECRET SP_TOKEN DATABRICKS_UC_TOKEN
}
trap cleanup EXIT

log_info "Generating synthetic dataset locally (for Account B Auto Loader landing and local parity)..."
run_mesh_poc generate

log_info "Landing Analytics clickstream JSONL batches into Account B S3 bucket s3://${ANALYTICS_BUCKET}/landing/..."
aws s3 sync \
  "${REPO_ROOT}/data/generated/landing/order_events/" \
  "s3://${ANALYTICS_BUCKET}/landing/order_events/" \
  --profile "$ANALYTICS_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --delete

log_info "Initializing TABLE_DELTA_EXTERNAL targets under s3://${SALES_BUCKET}/bronze-external/ (DuckDB-compatible writer features)..."
run_databricks_sql "DROP TABLE IF EXISTS sales_domain.bronze.customers_raw"
run_databricks_sql "DROP TABLE IF EXISTS sales_domain.bronze.orders_raw"
# PoC idempotency reset so repeated runs yield exact 1,200/1,800 rows (production Bronze is append-only).
aws s3 rm "s3://${SALES_BUCKET}/bronze-external/" --recursive --profile "$SALES_AWS_PROFILE" --region "$AWS_REGION" >/dev/null || true
run_databricks_sql "CREATE OR REPLACE TABLE sales_domain.bronze.customers_raw (customer_id BIGINT, full_name STRING, email STRING, phone STRING, segment STRING, country STRING, signup_date DATE, ingested_at TIMESTAMP) USING DELTA LOCATION 's3://${SALES_BUCKET}/bronze-external/customers_raw' TBLPROPERTIES ('delta.enableDeletionVectors' = 'false', 'delta.enableRowTracking' = 'false')"
run_databricks_sql "CREATE OR REPLACE TABLE sales_domain.bronze.orders_raw (order_id BIGINT, customer_id BIGINT, product_line STRING, currency STRING, amount_eur DOUBLE, order_status STRING, order_ts TIMESTAMP, ingested_at TIMESTAMP) USING DELTA LOCATION 's3://${SALES_BUCKET}/bronze-external/orders_raw' TBLPROPERTIES ('delta.enableDeletionVectors' = 'false', 'delta.enableRowTracking' = 'false')"

log_info "Minting ephemeral 1h OAuth2 secret for Sales DuckDB ingest SP (${SP_ID})..."
read -r TMP_SECRET_ID TMP_SECRET < <(mint_sp_oauth_secret "$SP_ID" "3600s")

if [ "$INGEST_MODE" = "local" ]; then
  SP_TOKEN=$(exchange_sp_oauth_token "$SP_CLIENT_ID" "$TMP_SECRET")
  unset TMP_SECRET
  log_info "Ingesting Sales Bronze tables locally via DuckDB unity_catalog + UC vended S3 credentials (0 DBUs)..."
  DATABRICKS_UC_TOKEN="$SP_TOKEN" run_mesh_poc ingest-uc --catalog sales_domain --schema bronze --insert-only
else
  ECS_CLUSTER=$(terraform -chdir="$MESH_DIR" output -raw sales_ecs_cluster_name)
  ECS_TASK_DEF=$(terraform -chdir="$MESH_DIR" output -raw sales_ecs_task_definition_arn)
  ECS_SUBNET=$(terraform -chdir="$MESH_DIR" output -raw sales_ecs_private_subnet_id)
  ECS_SG=$(terraform -chdir="$MESH_DIR" output -raw sales_ecs_security_group_id)
  SECRET_ARN=$(terraform -chdir="$MESH_DIR" output -raw sales_duckdb_oauth_secret_arn)
  LOG_GROUP=$(terraform -chdir="$MESH_DIR" output -raw sales_ecs_log_group_name)

  log_info "Storing ephemeral OAuth2 secret in Account A KMS-encrypted Secrets Manager (${SECRET_ARN})..."
  SECRET_JSON=$(
    CLIENT_ID_ENV="$SP_CLIENT_ID" CLIENT_SECRET_ENV="$TMP_SECRET" python3 - <<'PY'
import json
import os

print(json.dumps({"CLIENT_ID": os.environ["CLIENT_ID_ENV"], "CLIENT_SECRET": os.environ["CLIENT_SECRET_ENV"]}))
PY
  )
  unset TMP_SECRET
  aws secretsmanager put-secret-value \
    --profile "$SALES_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --secret-id "$SECRET_ARN" \
    --secret-string "$SECRET_JSON" >/dev/null
  unset SECRET_JSON

  log_info "Launching Account A private-subnet ECS Fargate DuckDB ingest task (assignPublicIp=DISABLED, zero S3 IAM role perms)..."
  TASK_ARN=$(
    aws ecs run-task \
      --profile "$SALES_AWS_PROFILE" \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --task-definition "$ECS_TASK_DEF" \
      --launch-type FARGATE \
      --network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNET}],securityGroups=[${ECS_SG}],assignPublicIp=DISABLED}" \
      --query 'tasks[0].taskArn' \
      --output text
  )
  if [ -z "$TASK_ARN" ] || [ "$TASK_ARN" = "None" ]; then
    log_error "Failed to launch ECS Fargate task in Account A."
    exit 1
  fi
  TASK_ID="${TASK_ARN##*/}"
  log_info "Waiting for ECS task ${TASK_ID} to complete..."
  aws ecs wait tasks-stopped \
    --profile "$SALES_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --cluster "$ECS_CLUSTER" \
    --tasks "$TASK_ARN"

  # Allow CloudWatch log events a brief flush window after container stop.
  sleep 4
  LOG_STREAM="ecs/duckdb-ingest/${TASK_ID}"
  log_info "CloudWatch logs (${LOG_GROUP} :: ${LOG_STREAM}):"
  aws logs get-log-events \
    --profile "$SALES_AWS_PROFILE" \
    --region "$AWS_REGION" \
    --log-group-name "$LOG_GROUP" \
    --log-stream-name "$LOG_STREAM" \
    --query 'events[].message' \
    --output text || true

  EXIT_CODE=$(
    aws ecs describe-tasks \
      --profile "$SALES_AWS_PROFILE" \
      --region "$AWS_REGION" \
      --cluster "$ECS_CLUSTER" \
      --tasks "$TASK_ARN" \
      --query 'tasks[0].containers[0].exitCode' \
      --output text
  )
  if [ "$EXIT_CODE" != "0" ]; then
    STOP_REASON=$(
      aws ecs describe-tasks \
        --profile "$SALES_AWS_PROFILE" \
        --region "$AWS_REGION" \
        --cluster "$ECS_CLUSTER" \
        --tasks "$TASK_ARN" \
        --query 'tasks[0].stoppedReason' \
        --output text
    )
    log_error "ECS Fargate DuckDB ingest task failed (exitCode=${EXIT_CODE}, stoppedReason=${STOP_REASON})."
    exit 1
  fi
fi

log_info "Publishing sales_domain governed Delta Gold tables (Column Mask + Row Filter)..."
exec_databricks_sql_file "${REPO_ROOT}/sql/01_sales_domain_publish.sql"

log_info "Phase 1 DuckDB (${INGEST_MODE}) -> UC Bronze ingest & Sales Gold publish complete."

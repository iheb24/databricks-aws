#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd aws

ANALYTICS_PROFILE="${ANALYTICS_AWS_PROFILE:-${CONSUMER_AWS_PROFILE:-}}"
ANALYTICS_ACCT="${ANALYTICS_ACCOUNT_ID:-${CONSUMER_ACCOUNT_ID:-}}"
require_vars AWS_REGION ANALYTICS_PROFILE ANALYTICS_ACCT

TF_STATE_BUCKET="${TF_STATE_BUCKET:-mesh-tfstate-${ANALYTICS_ACCT}}"

if aws s3api head-bucket \
  --bucket "$TF_STATE_BUCKET" \
  --profile "$ANALYTICS_PROFILE" >/dev/null 2>&1; then
  log_info "Remote Terraform state bucket s3://${TF_STATE_BUCKET} already exists."
else
  log_info "Creating Terraform state bucket s3://${TF_STATE_BUCKET} in ${AWS_REGION}..."
  if [ "$AWS_REGION" = "us-east-1" ]; then
    aws s3api create-bucket \
      --bucket "$TF_STATE_BUCKET" \
      --profile "$ANALYTICS_PROFILE" \
      --region "$AWS_REGION" >/dev/null
  else
    aws s3api create-bucket \
      --bucket "$TF_STATE_BUCKET" \
      --profile "$ANALYTICS_PROFILE" \
      --region "$AWS_REGION" \
      --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
  fi
fi

log_info "Hardening s3://${TF_STATE_BUCKET} (public access block, versioning, SSE-S3, TLS-only)..."
aws s3api put-public-access-block \
  --bucket "$TF_STATE_BUCKET" \
  --profile "$ANALYTICS_PROFILE" \
  --region "$AWS_REGION" \
  --public-access-block-configuration \
  "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

aws s3api put-bucket-versioning \
  --bucket "$TF_STATE_BUCKET" \
  --profile "$ANALYTICS_PROFILE" \
  --region "$AWS_REGION" \
  --versioning-configuration "Status=Enabled"

aws s3api put-bucket-encryption \
  --bucket "$TF_STATE_BUCKET" \
  --profile "$ANALYTICS_PROFILE" \
  --region "$AWS_REGION" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

tls_policy=$(
  python3 - "$TF_STATE_BUCKET" <<'PY'
import json
import sys

bucket = sys.argv[1]
print(json.dumps({
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "DenyInsecureTransport",
            "Effect": "Deny",
            "Principal": "*",
            "Action": "s3:*",
            "Resource": [f"arn:aws:s3:::{bucket}", f"arn:aws:s3:::{bucket}/*"],
            "Condition": {"Bool": {"aws:SecureTransport": "false"}},
        }
    ],
}))
PY
)

aws s3api put-bucket-policy \
  --bucket "$TF_STATE_BUCKET" \
  --profile "$ANALYTICS_PROFILE" \
  --region "$AWS_REGION" \
  --policy "$tls_policy"

log_info "Terraform remote state bucket ready: s3://${TF_STATE_BUCKET}"

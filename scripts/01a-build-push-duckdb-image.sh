#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

load_env_file
require_cmd aws terraform
require_vars AWS_REGION SALES_AWS_PROFILE

MESH_DIR="${REPO_ROOT}/infra/environments/dev/uc_data_mesh"
ECR_REPO_URL=$(terraform -chdir="$MESH_DIR" output -raw sales_ecr_repository_url)
IMAGE_TAG="${ECS_IMAGE_TAG:-v1}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
ARCH="${ECS_CPU_ARCHITECTURE:-ARM64}"

CONTAINER_BIN=""
if command -v podman >/dev/null 2>&1; then
  CONTAINER_BIN="podman"
elif command -v docker >/dev/null 2>&1; then
  CONTAINER_BIN="docker"
else
  log_error "Either 'podman' or 'docker' is required to build the DuckDB ingest container."
  exit 1
fi

REPO_NAME="${ECR_REPO_URL##*/}"
REGISTRY_HOST="${ECR_REPO_URL%%/*}"

if [ "$FORCE_REBUILD" != "true" ] && aws ecr describe-images \
  --profile "$SALES_AWS_PROFILE" \
  --region "$AWS_REGION" \
  --repository-name "$REPO_NAME" \
  --image-ids imageTag="$IMAGE_TAG" >/dev/null 2>&1; then
  log_info "Immutable ECR image ${ECR_REPO_URL}:${IMAGE_TAG} already exists (set FORCE_REBUILD=true with a new ECS_IMAGE_TAG to rebuild)."
  exit 0
fi

PLATFORM="linux/arm64"
if [ "$ARCH" = "X86_64" ]; then
  PLATFORM="linux/amd64"
fi

log_info "Logging into Account A ECR (${REGISTRY_HOST}) via ${CONTAINER_BIN}..."
aws ecr get-login-password --profile "$SALES_AWS_PROFILE" --region "$AWS_REGION" \
  | "$CONTAINER_BIN" login --username AWS --password-stdin "$REGISTRY_HOST"

log_info "Building ${PLATFORM} DuckDB UC ingest image (${ECR_REPO_URL}:${IMAGE_TAG})..."
"$CONTAINER_BIN" build \
  --platform "$PLATFORM" \
  -f "${REPO_ROOT}/docker/Dockerfile.duckdb-ingest" \
  -t "${ECR_REPO_URL}:${IMAGE_TAG}" \
  "$REPO_ROOT"

log_info "Pushing ${ECR_REPO_URL}:${IMAGE_TAG} to Account A KMS-encrypted ECR..."
"$CONTAINER_BIN" push "${ECR_REPO_URL}:${IMAGE_TAG}"
log_info "Image push complete: ${ECR_REPO_URL}:${IMAGE_TAG}"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

MODE="${1:---local-only}"

case "$MODE" in
  --local-only)
    log_info "Running local-only PoC demonstration (no AWS or Databricks accounts required)..."
    run_mesh_poc run-local
    ;;
  --live)
    log_info "Running full 2-account UC-native live PoC walkthrough (Phases 1 through 4)..."
    if [ "${INGEST_MODE:-ecs}" = "ecs" ]; then
      "${SCRIPT_DIR}/01a-build-push-duckdb-image.sh"
    fi
    "${SCRIPT_DIR}/01-sales-domain-publish.sh"
    "${SCRIPT_DIR}/02-verify-domain-rbac.sh"
    "${SCRIPT_DIR}/03-analytics-domain-gold.sh"
    "${SCRIPT_DIR}/04-aws-athena-source-vended.sh"
    log_info "All 4 live UC-native Data Mesh phases completed."
    ;;
  *)
    log_error "Usage: $0 [--local-only | --live]"
    exit 1
    ;;
esac

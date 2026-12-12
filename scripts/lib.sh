#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

log_info() {
  printf '[INFO] %s\n' "$*"
}

log_warn() {
  printf '[WARN] %s\n' "$*" >&2
}

log_error() {
  printf '[ERROR] %s\n' "$*" >&2
}

load_env_file() {
  if [ -f "${REPO_ROOT}/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/.env"
    set +a
  fi
}

require_vars() {
  local missing=0
  local var_name
  for var_name in "$@"; do
    if [ -z "${!var_name:-}" ]; then
      log_error "Required environment variable '${var_name}' is not set."
      missing=1
    fi
  done
  if [ "$missing" -ne 0 ]; then
    return 1
  fi
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      log_error "Required command '${cmd}' not found in PATH."
      return 1
    fi
  done
}

run_mesh_poc() {
  if [ -x "${REPO_ROOT}/.venv/bin/mesh-poc" ]; then
    "${REPO_ROOT}/.venv/bin/mesh-poc" "$@"
  else
    require_cmd uv
    uv run mesh-poc "$@"
  fi
}

render_sql_template() {
  local template_file="$1"
  python3 - "$template_file" <<'PY'
import os
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
def repl(match: re.Match[str]) -> str:
    key = match.group(1)
    if key not in os.environ:
        raise KeyError(f"Missing template env var: {key}")
    return os.environ[key]

print(re.sub(r"\$\{([A-Z0-9_]+)\}", repl, text))
PY
}

run_athena_query() {
  local aws_profile="$1"
  local aws_region="$2"
  local workgroup="$3"
  local database="$4"
  local query_string="$5"
  local catalog="${6:-AwsDataCatalog}"

  local -a profile_args=()
  if [ -n "$aws_profile" ]; then
    profile_args=(--profile "$aws_profile")
  fi

  local ctx="Catalog=${catalog}"
  if [ -n "$database" ]; then
    ctx="Catalog=${catalog},Database=${database}"
  fi

  local exec_id
  exec_id=$(aws athena start-query-execution \
    ${profile_args[@]+"${profile_args[@]}"} \
    --region "$aws_region" \
    --work-group "$workgroup" \
    --query-execution-context "$ctx" \
    --query-string "$query_string" \
    --query 'QueryExecutionId' \
    --output text)

  local state="QUEUED"
  while [ "$state" = "QUEUED" ] || [ "$state" = "RUNNING" ]; do
    sleep 2
    state=$(aws athena get-query-execution \
      ${profile_args[@]+"${profile_args[@]}"} \
      --region "$aws_region" \
      --query-execution-id "$exec_id" \
      --query 'QueryExecution.Status.State' \
      --output text)
  done

  if [ "$state" != "SUCCEEDED" ]; then
    local reason
    reason=$(aws athena get-query-execution \
      ${profile_args[@]+"${profile_args[@]}"} \
      --region "$aws_region" \
      --query-execution-id "$exec_id" \
      --query 'QueryExecution.Status.StateChangeReason' \
      --output text)
    log_error "Athena execution ${exec_id} failed (${state}): ${reason}"
    return 1
  fi

  aws athena get-query-results \
    ${profile_args[@]+"${profile_args[@]}"} \
    --region "$aws_region" \
    --query-execution-id "$exec_id" \
    --output table
}

run_databricks_sql() {
  local sql_statement="$1"
  local override_token="${2:-}"
  require_vars DATABRICKS_HOST DATABRICKS_WAREHOUSE_ID

  local token="${override_token:-${DATABRICKS_TOKEN:-}}"
  if [ -z "$token" ]; then
    local profile="${DATABRICKS_PROFILE:-}"
    if [ -z "$profile" ]; then
      log_error "Set DATABRICKS_PROFILE (recommended Zero-PAT OAuth2) or DATABRICKS_TOKEN."
      exit 1
    fi
    require_cmd databricks
    token=$(
      databricks auth token --profile "$profile" -o json \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])'
    )
  fi

  local payload
  payload=$(
    python3 - "$DATABRICKS_WAREHOUSE_ID" "$sql_statement" <<'PY'
import json
import sys

print(json.dumps({
    "warehouse_id": sys.argv[1],
    "statement": sys.argv[2],
    "wait_timeout": "50s",
}))
PY
  )

  local resp
  resp=$(curl -sS -X POST "${DATABRICKS_HOST%/}/api/2.0/sql/statements" \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    -d "$payload")

  local state stmt_id
  read -r state stmt_id < <(
    python3 - "$resp" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
print(data.get("status", {}).get("state", "UNKNOWN"), data.get("statement_id", ""))
PY
  )

  local tries=0
  while [ "$state" = "PENDING" ] || [ "$state" = "RUNNING" ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 40 ]; then
      log_error "Databricks SQL timed out waiting for statement ${stmt_id} (last state: ${state})."
      exit 1
    fi
    sleep 3
    resp=$(curl -sS "${DATABRICKS_HOST%/}/api/2.0/sql/statements/${stmt_id}" \
      -H "Authorization: Bearer ${token}")
    read -r state stmt_id < <(
      python3 - "$resp" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
print(data.get("status", {}).get("state", "UNKNOWN"), data.get("statement_id", ""))
PY
    )
  done

  python3 - "$resp" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
status = data.get("status", {})
state = status.get("state")
if state != "SUCCEEDED":
    err = status.get("error", {})
    print(f"Databricks SQL failed ({state}): {err}", file=sys.stderr)
    sys.exit(1)

cols = [c["name"] for c in data.get("manifest", {}).get("schema", {}).get("columns", [])]
rows = data.get("result", {}).get("data_array", [])
if cols:
    print(" | ".join(cols))
    print("-" * max(20, len(" | ".join(cols))))
for row in rows[:25]:
    print(" | ".join("" if v is None else str(v) for v in row))
PY
}

exec_databricks_sql_file() {
  local sql_template="$1"
  local override_token="${2:-}"
  local rendered_sql
  rendered_sql=$(render_sql_template "$sql_template")

  while IFS= read -r -d '' stmt; do
    log_info "Executing Databricks SQL statement..."
    run_databricks_sql "$stmt" "$override_token"
  done < <(
    python3 - "$rendered_sql" <<'PY'
import sys

no_comments = "\n".join(
    line for line in sys.argv[1].splitlines() if not line.strip().startswith("--")
)
for part in no_comments.split(";"):
    cleaned = part.strip()
    if cleaned:
        sys.stdout.write(cleaned + "\0")
PY
  )
}

mint_sp_oauth_secret() {
  local sp_id="$1"
  local lifetime="${2:-3600s}"
  require_cmd databricks python3
  require_vars DATABRICKS_PROFILE

  local payload
  payload=$(
    databricks service-principal-secrets-proxy create "$sp_id" \
      --profile "$DATABRICKS_PROFILE" \
      --lifetime "$lifetime" \
      -o json
  )
  python3 - "$payload" <<'PY'
import json
import sys

d = json.loads(sys.argv[1])
print(d["id"], d["secret"])
PY
}

delete_sp_oauth_secret() {
  local sp_id="$1"
  local secret_id="$2"
  if [ -n "$sp_id" ] && [ -n "$secret_id" ]; then
    databricks service-principal-secrets-proxy delete "$sp_id" "$secret_id" \
      --profile "$DATABRICKS_PROFILE" >/dev/null 2>&1 || true
  fi
}

exchange_sp_oauth_token() {
  local client_id="$1"
  local client_secret="$2"
  require_vars DATABRICKS_HOST
  SP_CLIENT_ID="$client_id" SP_SECRET="$client_secret" python3 - "${DATABRICKS_HOST%/}/oidc/v1/token" <<'PY'
import base64
import json
import os
import sys
import urllib.parse
import urllib.request

token_url = sys.argv[1]
cid = os.environ["SP_CLIENT_ID"]
sec = os.environ["SP_SECRET"]
creds = base64.b64encode(f"{cid}:{sec}".encode()).decode()
body = urllib.parse.urlencode({"grant_type": "client_credentials", "scope": "all-apis"}).encode()
req = urllib.request.Request(
    token_url,
    data=body,
    headers={"Authorization": f"Basic {creds}", "Content-Type": "application/x-www-form-urlencoded"},
)
with urllib.request.urlopen(req) as resp:
    print(json.loads(resp.read().decode())["access_token"])
PY
}

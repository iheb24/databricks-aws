# Setup & Deployment

Deploy the 2-account Databricks Unity Catalog Data Mesh on AWS step by step.

---

## Pinned & Tested Versions

| Component | Version / Constraint | Notes |
|---|---|---|
| Terraform | `1.15.8` (`.terraform-version`) | Verified with `terraform validate` |
| `hashicorp/aws` provider | `>= 5.80.0` (tested with `6.75.0`) | Domain S3, IAM, Secrets Manager, Athena |
| `databricks/databricks` provider | `>= 1.50.0` (tested with `1.147.1`) | UC Storage Creds, Isolated Catalogs, SPs, Grants |
| `hashicorp/time` provider | `>= 0.11.0` (tested with `0.14.2`) | 30s IAM propagation buffer |
| Python & DuckDB | Python `>= 3.12`, `duckdb >= 2.0.0` (tested with `2.0.1`) | Synthetic generator + ECS/local `uc_catalog` & `delta` writes |
| Container Runtime | `podman` or `docker` (`linux/arm64`) | Builds & pushes `docker/Dockerfile.duckdb-ingest` to Account A ECR |
| Databricks Compute | Serverless SQL Warehouse / DBR `16.4 LTS+` | Required for UniForm & Managed Iceberg v2/v3 |
| Amazon Athena | Athena Engine v3 | Reads Delta+UniForm and Iceberg v2 (`SOURCE_VENDED`) |

---

## 1. Prerequisites

1. **Two AWS CLI named profiles** (`mesh-sales` for Account A and `mesh-analytics` for Account B) configured in `~/.aws/credentials` or AWS SSO:

   ```bash
   aws sts get-caller-identity --profile mesh-sales
   aws sts get-caller-identity --profile mesh-analytics
   ```

2. **Databricks on AWS workspace:**
   - Must have **Unity Catalog** enabled and a **Serverless SQL Warehouse** (auto-stops when idle).
   - Zero-PAT OAuth2 via Databricks CLI:

     ```bash
     databricks auth login --host "https://dbc-xxxxxxxx-xxxx.cloud.databricks.com" --profile mesh-consumer-dev
     databricks auth profiles
     ```

3. **Python environment & container runtime:**

   ```bash
   uv sync --extra dev
   # On macOS with Podman: ensure the Linux VM is running before building linux/arm64 images
   podman machine list
   # If not running: podman machine start
   ```

4. **Local environment file:**

   ```bash
   cp .env.example .env
   ```

   Fill in `AWS_REGION`, `SALES_AWS_PROFILE`, `ANALYTICS_AWS_PROFILE`, `SALES_ACCOUNT_ID`, `ANALYTICS_ACCOUNT_ID`, `DATABRICKS_PROFILE`, `DATABRICKS_HOST`, and `DATABRICKS_WAREHOUSE_ID` (SQL Warehouse ID). Keep `INGEST_MODE=ecs` (`ECS_IMAGE_TAG=v1`, `ECS_CPU_ARCHITECTURE=ARM64`) or set `INGEST_MODE=local` for local execution, and leave `DATABRICKS_SP_CLIENT_ID` / `DATABRICKS_SP_CLIENT_SECRET` blank so Phase 4 binds to Terraform's freshly created Service Principal automatically.

---

## 2. Bootstrap Remote State & Deploy `uc_data_mesh`

First, create the hardened S3 remote-state bucket (`use_lockfile = true`, versioning, SSE-S3, TLS-only) in Account B:

```bash
./scripts/00-bootstrap-tfstate.sh
```

Initialize and apply the unified multi-account mesh stack from the repository root (`-chdir` keeps your shell in the repo root for `./scripts/...`):

```bash
cp infra/environments/dev/uc_data_mesh/terraform.tfvars.example \
   infra/environments/dev/uc_data_mesh/terraform.tfvars
# Edit infra/environments/dev/uc_data_mesh/terraform.tfvars with your AWS profiles, Databricks host, and CLI profile.

terraform -chdir=infra/environments/dev/uc_data_mesh init \
  -backend-config="bucket=mesh-tfstate-<analytics-account-id>" \
  -backend-config="key=databricks-aws-mesh/uc_data_mesh/terraform.tfstate" \
  -backend-config="region=eu-west-1" \
  -backend-config="profile=mesh-analytics"

terraform -chdir=infra/environments/dev/uc_data_mesh apply
```

Inspect outputs and record `sales_bucket_name` and `analytics_bucket_name` into `.env` (`SALES_BUCKET` and `ANALYTICS_BUCKET`):

```bash
terraform -chdir=infra/environments/dev/uc_data_mesh output sales_bucket_name
terraform -chdir=infra/environments/dev/uc_data_mesh output analytics_bucket_name
```

This provisions:

- **Account A (`sales_domain`):** Dedicated **KMS CMK (`SSE-KMS` + Bucket Key, key rotation)**, hardened S3 bucket (`landing/.keep`), Account A IAM Storage Credential (`sts:ExternalId` + `unity_catalog_iam_arn` + KMS permissions), `landing`, `uc-managed`, & `bronze-external` External Locations, and `ISOLATED` catalog `sales_domain`. Plus **Tier 2 Private Network & Runner** (`10.20.0.0/16` VPC, private subnet, free S3 Gateway Endpoint, 1-AZ NAT Gateway, KMS-encrypted ECR, CloudWatch Logs, Secrets Manager, and zero-S3-IAM `ARM64` Fargate Task Definition).
- **Account B (`analytics_domain`):** Dedicated S3 bucket, Account B IAM Storage Credential, `landing` & `uc-managed` External Locations, and `ISOLATED` catalog `analytics_domain` (`bronze`, `silver`, `gold`).
- **Least-Privilege Service Principals & Grants:** `mesh-sales-duckdb-ingest-sp` (`USE_SCHEMA`, `EXTERNAL_USE_SCHEMA`, `MODIFY`, `SELECT` on `sales_domain.bronze` plus `EXTERNAL_USE_LOCATION`/`READ_FILES`/`WRITE_FILES` on `mesh_sales_bronze_external`), `mesh-analytics-consumer-sp` (`USE_SCHEMA`, `SELECT`, `EXECUTE` on `sales_domain.gold` only — zero access to `sales_domain.bronze`), and `mesh-aws-glue-federation-sp` (`EXTERNAL_USE_SCHEMA`, `SELECT` on `analytics_domain.gold`).
- **Isolated AWS Athena Consumer Stack:** Dedicated `mesh-athena-results-<id>` bucket, Engine v3 workgroup `mesh-analytics-wg`, empty Secrets Manager container `mesh/databricks-uc-oauth2`, and `mesh-glue-uc-federation-role` (zero S3 permissions).

> **Cost Note (`eu-west-1`):** Keeping the Account A NAT Gateway live costs **~\$0.053/hr (`~\$1.30/day`)** plus `\$1.00/month` for the KMS CMK and `\$0.40/month` per secret. Run `./scripts/teardown.sh` once you finish live testing!

---

## 3. Build Image & Run the 4 Live Data Mesh Phases

```bash
./scripts/demo.sh --live
```

This automatically builds/pushes the `linux/arm64` DuckDB ingest image (`./scripts/01a-build-push-duckdb-image.sh`, skippable with `INGEST_MODE=local`) and runs Phases `01` through `04`. See [docs/usage.md](usage.md) for phase details and [docs/enterprise-graduation.md](enterprise-graduation.md) for graduating to Tier 3 PrivateLink.

---

## 4. Teardown

```bash
./scripts/teardown.sh
```

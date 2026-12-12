# Agent Instructions — databricks-aws

Guidelines for agentic contributors. Reviewers hold human contributors to the same rules.

## 1. Project Intent

- Production-patterned, two-account **Databricks Unity Catalog Data Mesh on AWS** in `eu-west-1` with **domain-isolated AWS accounts (`sales_domain` + `analytics_domain`), S3 buckets, and IAM Storage Credentials (`sts:ExternalId`)**.
- **Unity Catalog is the single multi-account governance plane:** AWS Lake Formation and AWS RAM are intentionally excluded from the producer/mesh layer and used only as a thin downstream AWS consumer proxy (`uc_analytics_fed`) in Account B.
- **Symmetric UC Credential Vending:** Account A **private-subnet `ARM64` ECS Fargate (`0` S3 IAM permissions, `0` DBUs)** runs pre-baked DuckDB (`uc_catalog` + `delta`) to write append-only Sales Bronze batches into KMS-encrypted Account A S3 (`TABLE_DELTA_EXTERNAL`) via UC-vended credentials over an S3 Gateway VPC Endpoint; Databricks Auto Loader + UC Masks/Row Filters govern transformations into Delta+UniForm and Managed Iceberg v2/v3; and Account B Amazon Athena queries Gold outward via `SOURCE_VENDED` with zero standing AWS S3 permissions.
- Follows the public-ready standards of `vllm-gke`, `agent-on-gcp`, and `kagent-substrate` from commit #1. See [docs/enterprise-graduation.md](docs/enterprise-graduation.md) for the Tier 2 -> Tier 3 enterprise PrivateLink graduation path.

## 2. Hard Rules

- `pre-commit run --all-files` must pass before every commit; commit messages follow **Conventional Commits** (`feat|fix|docs|chore|ci|build|refactor|test`).
- Never commit secrets, AWS account IDs, workspace URLs, or real `*.tfvars` / `.env` files. Only `*.tfvars.example` and `.env.example` belong in git.
- Never commit Terraform state (`*.tfstate*`), `.terraform/`, `.venv/`, or generated Parquet/JSONL artifacts (`data/generated/`).
- Zero-PAT authentication: use CLI OAuth2 (`DATABRICKS_PROFILE`), ephemeral 1h Service Principal secrets deleted in `EXIT` traps (`mesh-sales-duckdb-ingest-sp`, `mesh-analytics-consumer-sp`), and imperative AWS Secrets Manager storage via `scripts/04-aws-athena-source-vended.sh` (`mesh-aws-glue-federation-sp`) — never `aws_secretsmanager_secret_version` in Terraform.
- Tracked documentation lives in `README.md`, `docs/{architecture,enterprise-graduation,setup,usage}.md`, `planning/duckdb-aws-vs-uc.md`, and this `agent.md`.

## 3. Repository Map

- `src/mesh_poc/` & `tests/` — Deterministic synthetic dataset generator (`1,225` raw customer CSV rows -> `1,200` cleaned customers, `1,800` orders, `2,000` JSONL events), local DuckDB preview, `mesh-poc ingest-uc`, and `mesh-poc run-ecs-ingest` container entrypoint.
- `docker/Dockerfile.duckdb-ingest` — Hardened non-root `linux/arm64` image pre-baking DuckDB `2.0.1` extensions (`httpfs`, `delta`, `uc_catalog`) for offline/private VPC execution.
- `infra/modules/uc_domain_storage/` — Isolated domain S3 bucket + optional KMS CMK (`enable_kms`) + IAM Storage Credential (S3 + KMS permissions) + `landing`/`uc-managed`/opt-in `bronze-external` External Locations + `ISOLATED` UC catalog & `bronze`/`silver`/`gold` schemas.
- `infra/modules/aws_ecs_duckdb_ingest/` — Account A Tier 2 private VPC (`10.20.0.0/16`), S3 Gateway VPC Endpoint, 1-AZ NAT Gateway, KMS-encrypted ECR/CloudWatch Logs/Secrets Manager, zero-S3-IAM task role, and `ARM64` Fargate Task Definition (`readonlyRootFilesystem = true` + `tmpfs`).
- `infra/modules/aws_athena_uc_consumer/` — Isolated `athena-results` S3 bucket, Athena Engine v3 workgroup (`mesh-analytics-wg`), Secrets Manager container, and zero-S3-permission Glue federation IAM role.
- `infra/environments/dev/uc_data_mesh/` — Unified two-account root Terraform stack connecting Account A (`sales_domain` + ECS Fargate runner), Account B (`analytics_domain` + Athena consumer), three least-privilege Service Principals, and UC grants.
- `databricks.yml`, `resources/`, `src/lakeflow/` — Declarative Automation Bundle (DABs) + Serverless Lakeflow Spark Declarative Pipeline.
- `sql/` — Ordered Databricks SQL (`01_sales_domain_publish.sql`, `03_analytics_domain_gold.sql`) and Athena validation (`04_athena_uc_federated.sql`).
- `scripts/` — Lifecycle automation (`00-bootstrap-tfstate.sh`, `01a-build-push-duckdb-image.sh`, `01` through `04`, `demo.sh`, `teardown.sh`, shared `lib.sh`).

## 4. Verify Live — Do Not Assume

1. **DuckDB UC Direct Write (`Phase 1`):** `mesh-sales-duckdb-ingest-sp` writes `1,200` customers and `1,800` orders into `TABLE_DELTA_EXTERNAL` tables via `/temporary-table-credentials` (`0` DBUs, `0` AWS keys on runner), while Account A's bucket policy grants zero cross-account S3 access.
2. **Non-Admin RBAC + Masks + Row Filters (`Phase 2`):** `mesh-analytics-consumer-sp` gets `PERMISSION_DENIED` on `sales_domain.bronze.customers_raw`, sees masked emails (`s***@...`), and sees only the `1,092` EU customers (`DE,ES,FR,GB,NL`).
3. **Open Formats (`Phase 3`):** `analytics_domain.gold` builds Delta+UniForm (`customer_order_summary_uniform`), Managed Iceberg v2 (`customer_order_summary_iceberg_v2`), and Managed Iceberg v3 (`customer_360_events_v3`).
4. **Outbound `SOURCE_VENDED` (`Phase 4`):** Account B Athena Engine v3 reads `customer_order_summary_uniform` and `customer_order_summary_iceberg_v2` cleanly with zero standing S3 permissions, and confirms `customer_360_events_v3` fails (`Iceberg format version 3 is not supported`; Amazon Athena powered by DuckDB Preview in `eu-west-1` still blocks Lake Formation & federated catalogs).
5. **Clean Teardown:** `force_destroy = true` on domain S3 buckets, External Locations, Catalogs, and Schemas ensures `./scripts/teardown.sh` exits cleanly without soft-deleted UC retention locks.

## 5. Public-Readiness Checklist

- [ ] `gitleaks detect` clean across git history
- [ ] Zero real AWS account IDs, workspace URLs, `.env`, or `*.tfvars` in git
- [ ] `LICENSE` present (Apache-2.0)
- [ ] `pytest -v` and `./scripts/demo.sh --local-only` pass on a clean checkout
- [ ] `pre-commit run --all-files` green across every hook (`gitleaks`, `terraform_*`, `ruff`, `mypy`, `markdownlint-cli2`, `shellcheck`, `shfmt`)

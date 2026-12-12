# Databricks Unity Catalog Multi-Account Data Mesh on AWS

> A production-patterned, two-account **Databricks Unity Catalog Data Mesh on AWS** featuring **domain-isolated AWS accounts and S3 storage**, **Account A Private VPC (`10.20.0.0/16`) + S3 Gateway Endpoint + KMS CMK**, **Symmetric UC Credential Vending** (0-DBU **ARM64 ECS Fargate DuckDB -> UC Bronze writes** + 0-S3-permission **Athena `SOURCE_VENDED` Gold reads**), **least-privilege RBAC with UC Column Masks & Row Filters**, **Delta Lake + UniForm (`iceberg`)**, and **UC Managed Iceberg v2 & v3**.

---

## Executive Architectural Thesis

For a **Databricks-centric Data Mesh on AWS**, **Unity Catalog is the single multi-account governance fabric** — **AWS Lake Formation is deliberately excluded from the producer/mesh plane**:

- **Same-Region Multi-Account Domains (Account A + Account B):** One regional Unity Catalog Metastore spans multiple AWS accounts. Each domain owns its AWS account, dedicated S3 bucket, dedicated IAM Storage Credential (`sts:ExternalId`), and an `ISOLATED` UC catalog — with **zero cross-account S3 bucket policies** and **zero AWS RAM / Resource Link plumbing**.
- **Symmetric UC Credential Vending (Cloud-Native on Both Ends):** Inbound batch ingestion runs on **Account A `ARM64` ECS Fargate** in a private subnet (`assignPublicIp=DISABLED`, free S3 Gateway VPC Endpoint, **zero S3 IAM permissions** on the task role), calling DuckDB (`uc_catalog` + `delta`) to write `1,200` customers and `1,800` orders into KMS-encrypted Account A S3 (`0` DBUs); outbound AWS consumption reads Account B Gold from **Amazon Athena** through **AWS Glue Catalog Federation (`SOURCE_VENDED`)** with **zero standing AWS S3 IAM permissions**.
- **True Least-Privilege Domain Sharing & Streaming:** Streaming clickstream JSONL stays on Lakeflow Auto Loader (`read_files`), while consumer domains read only governed Gold schemas via native Unity Catalog `GRANT` privileges, inheriting UC Column Masks and Row Filters.

```text
ACCOUNT A: Sales Domain (Producer - Tier 2 Private)  ACCOUNT B: Analytics Domain + AWS Consumer
==================================================  ==========================================
[Private VPC 10.20.0.0/16 + S3 Gateway VPCE + KMS]  [Account B S3: mesh-analytics-domain-<acctB>]
[ECS Fargate ARM64: DuckDB uc_catalog+delta (0 S3)]   └─ Storage Cred: mesh-analytics-uc-storage-role
  OAuth2 SP (Secrets Mgr) ──► UC Vended S3 Creds           (Isolated IAM role + dynamic sts:ExternalId)
                       │  (0 DBUs!)                             │
[Account A S3: mesh-sales-domain-<acctA> (SSE-KMS)]             ▼
  └─ bronze-external/ + uc-managed/                 [Unity Catalog: analytics_domain (ISOLATED)]
  └─ Storage Cred: mesh-sales-uc-storage-role         ├─ bronze.order_events (Auto Loader JSONL + VARIANT)
                       │                              └─ gold (cross-domain join with sales_domain.gold):
                       ▼                                  ├─ customer_order_summary_uniform (Delta+UniForm)
[Unity Catalog: sales_domain (ISOLATED)]                  ├─ customer_order_summary_iceberg_v2 (Iceberg v2)
  ├─ bronze.{customers_raw, orders_raw} (DENIED!)         └─ customer_360_events_v3 (Iceberg v3 + VARIANT)
  └─ gold.customers (Column Mask + EU Row Filter)               │
     & gold.orders  (Liquid Clustered)                          │ Outbound Iceberg REST (SOURCE_VENDED)
                       │                                        │ Service Principal OAuth2 (Secrets Manager)
                       └── Native UC GRANT ────────────►        │ ZERO AWS S3 IAM perms for Athena/Glue
                          (No cross-acct S3 policy!)            ▼
                                                   [Account B AWS Glue Federation (uc_analytics_fed)]
                                                     └─ Amazon Athena (mesh-analytics-wg)
                                                          Reads Delta+UniForm & Iceberg v2 cleanly!
```

---

## Executive Security, Identity & Trial Scope Posture

| Control / Scope Area | This PoC (Trial Workspace + Tier 2 AWS) | Enterprise Target (Databricks Enterprise + AWS) |
|---|---|---|
| **Domain Storage Blast Radius** | **2 separate AWS accounts**, 2 dedicated S3 buckets, **2 independent IAM Storage Credentials** with dynamic Databricks `sts:ExternalId`, **Account A KMS CMK (`SSE-KMS` + Bucket Key, rotation enabled)** | Enable `enable_kms = true` on Account B + `athena-results` + **Databricks Managed Services & DBFS CMKs** |
| **Workspace Compute Isolation** | **PoC Trial-Tier Constraint:** Tested in **1 Databricks 14-day trial workspace** housing 2 `ISOLATED` catalogs; proves logical governance, RBAC, and separate AWS account/IAM storage boundaries | Upgrade to **Databricks Enterprise**: deploy **1 Workspace per Domain AWS Account / VPC** attached to the shared regional UC Metastore for full compute, billing, and network isolation |
| **Cross-Region Expansion** | Single region (`eu-west-1` UC Metastore) | One UC Metastore per AWS Region connected via **Databricks-to-Databricks (D2D) Delta Sharing** |
| **Authentication (`Zero-PAT`)** | Named CLI OAuth2 (`DATABRICKS_PROFILE`); Phase 1 DuckDB ECS Fargate SP & Phase 2 RBAC SP use ephemeral 1h M2M secrets deleted in `EXIT` traps; Phase 4 Glue SP uses a bounded 90-day M2M secret in Secrets Manager | Workload Identity Federation / SCIM + **Secrets Manager automated rotation** + IP Access Lists |
| **Network Perimeter (Tier 2 Private)** | **PoC Trial-Tier Constraint:** Dedicated Account A VPC (`10.20.0.0/16`), private subnet `ARM64` Fargate (`assignPublicIp=DISABLED`, zero S3 IAM permissions), free **S3 Gateway VPC Endpoint**, 1-AZ NAT Gateway (`~\$1.30/day`) solely because the trial workspace URL is public HTTPS | **Databricks Enterprise:** Replace NAT Gateway with **AWS PrivateLink** (Databricks FE/BE + Shared-Hub Interface VPC Endpoints across 2+ AZs); engine limits (`< 100 GB` append-only DuckDB, Athena v3 exclusions) remain per [docs/enterprise-graduation.md](docs/enterprise-graduation.md) |
| **Non-Databricks AWS Access** | Dedicated `athena-results` bucket separated from `analytics_domain` S3; Glue `DATABRICKS` connection uses `SOURCE_VENDED` (zero standing S3 permissions) | Enforce via AWS Organizations SCPs prohibiting direct cross-account S3 reads into UC-managed buckets |

---

## Empirically Verified Findings (2026)

Every phase was deployed and verified live across two AWS accounts in `eu-west-1`:

1. **Zero-Laptop, Zero-S3-IAM DuckDB Direct Write via Private ECS Fargate (Phase 1, 0 DBUs):** Running inside an Account A private subnet (`assignPublicIp=DISABLED`, `readonlyRootFilesystem = true`, memory-backed `tmpfs`, zero S3 IAM permissions on `mesh-sales-duckdb-ecs-task-role`), the pre-baked `ARM64` DuckDB `2.0.1` container exchanges an ephemeral OAuth2 secret for `mesh-sales-duckdb-ingest-sp` and writes `1,200` cleaned customers and `1,800` orders to **KMS-encrypted (`SSE-KMS`)** Account A S3 (`s3://mesh-sales-domain-<acctA>/bronze-external/`) via UC-vended STS credentials over the free **S3 Gateway VPC Endpoint**. **Live API nuances:** Databricks `/api/2.1/unity-catalog/delta/v1/.../staging-tables` enforces a strict server-side `User-Agent` allowlist (rejecting DuckDB `CTAS` even with `custom_user_agent` set at startup), and plain managed `TABLE_DELTA` rejects external writes (`EXTERNAL_WRITE_NOT_ALLOWED_FOR_TABLE`), whereas `TABLE_DELTA_EXTERNAL` (with `delta.enableDeletionVectors = false` and `delta.enableRowTracking = false`) works cleanly via `/temporary-table-credentials` `INSERT INTO` — provided the UC Storage Credential IAM role holds `kms:Decrypt`, `kms:Encrypt`, `kms:ReEncrypt*`, `kms:GenerateDataKey*`, `kms:DescribeKey`, and S3 multipart actions.
2. **Non-Admin Least-Privilege RBAC Proof (Phase 2):** Authenticating directly as `mesh-analytics-consumer-sp` via OAuth2 `client_credentials` proved `PERMISSION_DENIED` on `sales_domain.bronze.customers_raw`, masked emails (`s***@nova-ai.fr`) via `sales_domain.gold.mask_email`, and an active EU Row Filter (`1,092` customers across `DE,ES,FR,GB,NL` — excluding `US` rows).
3. **Read-Only External Location Validation Quirk:** In Terraform, a fresh `read_only = true` external location (`s3://<bucket>/landing`) fails S3 `LIST` validation until an object key exists under that prefix (`aws_s3_object.landing_prefix` at `landing/.keep`), and subfolder external location URLs must omit trailing slashes.
4. **Delta Lake + UniForm Interop (Phase 3 -> Phase 4):** Enabling `'delta.universalFormat.enabledFormats' = 'iceberg'` (`enableDeletionVectors = false`, `columnMapping.mode = name`, `MSCK REPAIR TABLE ... SYNC METADATA`) allowed Databricks to write native Delta while Account B Amazon Athena read the exact same S3 data zero-copy (`15` EU country × segment rows, `1,639` orders) via `SOURCE_VENDED`.
5. **UC Managed Iceberg v2 vs. v3 Compatibility:** Standard Trino-based **Athena Engine v3** in `eu-west-1` reads `customer_order_summary_iceberg_v2` cleanly, while rejecting `customer_360_events_v3` with `GENERIC_INTERNAL_ERROR: Iceberg format version 3 is not supported`. Managed Iceberg handles compression automatically and rejects explicit `'write.parquet.compression-codec'`. (**Athena powered by DuckDB** Preview is live in `eu-west-1` as of Dec 1, 2026 and supports Iceberg v3 on native Glue tables, but blocks Lake Formation and federated catalogs.)
6. **AWS Glue `DATABRICKS` Unified Federation Requirements:** Requires `WAREHOUSE_ID`, `OAuth2ClientApplication.UserManagedClientApplicationClientId`, **`secretsmanager:PutSecretValue`** on the Glue connection IAM role (Glue writes minted `ACCESS_TOKEN` state back into Secrets Manager), `workspace_access = true` & `databricks_sql_access = true` on the Databricks SP, empty `Identifier` on `aws glue create-catalog`, and multi-level Athena table paths (`"uc_analytics_fed/analytics_domain"."gold"."..."`).

---

## Try It Locally in 30 Seconds (Zero AWS / Databricks Needed)

The repository includes a deterministic synthetic dataset generator (**5,025 records**: `1,225` raw customer CSV rows -> `1,200` cleaned Hive-partitioned Parquet rows, `1,800` orders, and `2,000` nested JSONL clickstream events) and a local **DuckDB** runner:

```bash
# 1. Install Python environment (uv)
uv sync --extra dev

# 2. Run unit tests
uv run pytest -v

# 3. Generate data, run DuckDB bronze prep, and display the 3-way Gold mesh summary
./scripts/demo.sh --local-only
```

---

## Prerequisites (macOS)

```bash
brew install terraform-linters/tap/tflint aquasecurity/trivy/trivy \
  shellcheck shfmt gitleaks awscli duckdb
```

- **Python 3.12+** and [`uv`](https://github.com/astral-sh/uv)
- **Terraform** (`1.15.8`, matching `.terraform-version`)
- **Node.js** (for `markdownlint-cli2` via `npx` in pre-commit)
- **Databricks CLI** (`brew tap databricks/tap && brew install databricks`) — required for OAuth2 CLI authentication and DABs validation/deployment
- **`podman` or `docker`** (for building and pushing the pre-baked `linux/arm64` DuckDB ECS Fargate container image via `./scripts/01a-build-push-duckdb-image.sh`; set `INGEST_MODE=local` if running without containers)
- **Two AWS Accounts** (e.g., `mesh-sales` and `mesh-analytics` AWS CLI profiles) + **Databricks on AWS** workspace (14-day AWS Marketplace trial with Unity Catalog & Serverless SQL; Free Edition is unsupported)

---

## Repository Layout

```text
├── agent.md                              # Engineering & verification rules for contributors
├── databricks.yml                        # Declarative Automation Bundle (DABs) entrypoint
├── pyproject.toml                        # Python package (mesh-poc CLI) & pytest/mypy config
├── resources/
│   └── lakeflow_mesh.pipeline.yml        # Serverless Lakeflow Spark Declarative Pipeline definition
├── src/
│   ├── lakeflow/
│   │   └── mesh_pipeline.sql             # Streaming Bronze Auto Loader + cross-domain Silver MV
│   └── mesh_poc/                         # Synthetic dataset generator & DuckDB bronze CLI
├── tests/                                # Deterministic unit tests for datagen & DuckDB prep
├── infra/
│   ├── environments/dev/
│   │   └── uc_data_mesh/                 # Unified 2-account UC Storage Creds, Catalogs, SPs, KMS, VPC & ECS
│   └── modules/
│       ├── uc_domain_storage/            # Isolated domain AWS S3 (+ optional KMS CMK) + IAM Cred + UC Catalog
│       ├── aws_ecs_duckdb_ingest/        # Tier 2 private VPC, S3 GW VPCE, NAT, KMS ECR/Logs/Secrets, ARM64 Fargate
│       └── aws_athena_uc_consumer/       # Isolated Athena results S3/WG + Secrets Mgr + zero-S3 Glue role
├── docker/
│   └── Dockerfile.duckdb-ingest          # Non-root image pre-baking DuckDB 2.0.1 extensions offline
├── planning/
│   └── duckdb-aws-vs-uc.md               # ADR: AWS-native DuckDB integrations vs. Symmetric UC Vending
├── sql/                                  # Phase 1, 3 & 4 SQL scripts (Databricks SQL & Athena)
├── scripts/                              # Ordered lifecycle scripts (00-04, 01a image, demo.sh, teardown.sh)
└── docs/
    ├── architecture.md                   # ADR: Enterprise Pattern A, Trial vs Prod, & Brownfield LF Migration
    ├── enterprise-graduation.md          # Step-by-step Tier 2 Private PoC -> Tier 3 Enterprise PrivateLink/KMS
    ├── setup.md                          # Step-by-step 2-account Terraform & Databricks OAuth2 setup
    └── usage.md                          # Guided walkthrough of --local-only and all 4 live phases
```

---

## Documentation

- [docs/architecture.md](docs/architecture.md) — Architectural Decision Record covering the multi-account/multi-region UC blueprint, explicit PoC scope boundaries, why AWS Lake Formation is excluded upstream, and how brownfield Glue estates migrate.
- [docs/enterprise-graduation.md](docs/enterprise-graduation.md) — Concrete upgrade checklist from this Tier 2 Private PoC (VPC + S3 Gateway Endpoint + KMS CMK + NAT Gateway) to Tier 3 Full Enterprise Production (Multi-AZ AWS PrivateLink, multi-domain KMS CMKs, Automated Rotation, SCPs, and GitHub OIDC CI/CD).
- [planning/duckdb-aws-vs-uc.md](planning/duckdb-aws-vs-uc.md) — Comparison of AWS-native DuckDB integrations (`Athena on DuckDB`, `s3_tables`, `GLUE`) vs. Symmetric Unity Catalog Credential Vending (`DuckDB -> UC Bronze` + `UC -> Athena SOURCE_VENDED`).
- [docs/setup.md](docs/setup.md) — Prerequisites, pinned versions, remote S3 state bootstrap, and Terraform deployment.
- [docs/usage.md](docs/usage.md) — Guided walkthrough of `--local-only` and all 4 live phases, expected outputs, and troubleshooting.

---

## License

Licensed under the Apache License, Version 2.0 — see [LICENSE](LICENSE).

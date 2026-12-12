# Architecture Decision Record: UC-Native Multi-Account Data Mesh on AWS

## 1. Decision: Unity Catalog as the Primary Governance Fabric (Excluding AWS Lake Formation Upstream)

When building a **Databricks-centric Data Mesh on AWS**, attempting to govern producer data in **AWS Lake Formation v5 + AWS RAM** *underneath* Databricks introduces a broken governance boundary:

- Databricks Glue Federation uses Lake Formation only as a coarse metadata discovery gate (`glue:GetTables`), while reading S3 directly through a Unity Catalog Storage Credential IAM role.
- Lake Formation row, column, and cell filters (`DataCellsFilter`) do **not** cross into Databricks queries and would create cross-account S3 bucket-policy sprawl.
- **Decision:** Keep all domain storage, IAM Storage Credentials, catalogs, RBAC, column masking, row filters, and lineage inside **Databricks Unity Catalog**. Use **Symmetric UC Credential Vending** across both edges: Account A **private-subnet `ARM64` ECS Fargate running DuckDB (`uc_catalog` + `delta`)** writes append-only Bronze batches straight into KMS-encrypted Account A S3 over a free **S3 Gateway VPC Endpoint** (`TABLE_DELTA_EXTERNAL`, `0` DBUs, zero S3 IAM permissions on the task role), **Auto Loader** ingests streaming JSONL checkpoints into Account B, and **AWS Glue Catalog Federation (`CREDENTIAL_VENDING_MODE = SOURCE_VENDED`)** exposes curated Gold tables outward to Amazon Athena with zero standing AWS S3 permissions. See [planning/duckdb-aws-vs-uc.md](../planning/duckdb-aws-vs-uc.md) for the DuckDB comparison and [docs/enterprise-graduation.md](enterprise-graduation.md) for the Tier 2 -> Tier 3 PrivateLink graduation blueprint.

---

## 2. Target Enterprise Multi-Account & Multi-Region Topology

In production on AWS, a Databricks Data Mesh maps clean domain ownership across **accounts** and **regions**:

```text
REGION: eu-west-1 (1 Regional UC Metastore)                REGION: us-east-1 (1 Regional UC Metastore)
===========================================                ===========================================
[AWS Account 1: Sales Domain]                              [AWS Account 3: US-Ops Domain]
  ├─ VPC + PrivateLink + KMS CMK                             ├─ VPC + PrivateLink + KMS CMK
  ├─ S3: sales-domain                                        ├─ S3: us-ops-domain
  ├─ IAM: sales-uc-storage-role (Account 1 only)             ├─ Workspace: ws-us-ops
  ├─ Workspace: ws-sales                                     └─ UC Catalog: us_ops_domain (ISOLATED)
  └─ UC Catalog: sales_domain (ISOLATED)                            ▲
         │                                                          │
         │ Intra-Region: Native UC GRANT                            │ Cross-Region: D2D Delta Sharing
         │ (read-only binding, zero copy,                           │ (metastore-to-metastore, governed)
         │  column masks + row filters enforced)                    │
         ▼                                                          │
[AWS Account 2: Analytics Domain] ──────────────────────────────────┘
  ├─ S3: analytics-domain (Delta+UniForm & Managed Iceberg)
  ├─ IAM: analytics-uc-storage-role (Account 2 only)
  ├─ Workspace: ws-analytics
  └─ UC Catalog: analytics_domain (ISOLATED)
         │
         │ Outbound Iceberg REST (SOURCE_VENDED)
         │ Zero standing AWS S3 permissions on consumer side
         ▼
[AWS-Native Consumers in Account 2 / Spoke Accounts]
  └─ AWS Glue Federated Catalog (uc_analytics_fed) ──► Lake Formation ──► Amazon Athena / Redshift / EMR
```

### Design Invariants

1. **One UC Metastore per AWS Region:** All workspaces and domain accounts inside a region share one metastore.
2. **One AWS Account + One IAM Role + One S3 Bucket per Domain:** Account 1 never grants Account 2 IAM roles direct S3 bucket access.
3. **One Workspace per Domain Account (`Databricks Enterprise`):** Isolates domain compute billing, VPC networking, Managed Services CMKs, and Front-End/Back-End PrivateLink blast radius. *(PoC Trial-Tier Constraints: housing both `ISOLATED` catalogs in 1 workspace and routing Account A's private ECS Fargate task over 1 NAT Gateway to Databricks' public trial URL are purely artifacts of the 14-day trial tier — both disappear on Databricks Enterprise per [docs/enterprise-graduation.md](enterprise-graduation.md).)*
4. **Intra-Region Sharing via UC Grants; Cross-Region via D2D Delta Sharing:** Avoid reading S3 buckets directly across regions to eliminate cross-region scan latency and egress fees (\$0.02/GB).

---

## 3. Interoperability & Brownfield Migration Playbook

### Outbound Consumption (`Databricks -> AWS`)

- **Delta Lake + UniForm (`iceberg`):** Keep Delta Lake as your primary Databricks write engine (with Photon, Liquid Clustering, and Delta tooling) while exposing standard Iceberg metadata over the same S3 files for Athena/Redshift/EMR. Run `MSCK REPAIR TABLE <table> SYNC METADATA` after batch writes so external engines see updates immediately without waiting for async sync.
- **UC Managed Iceberg v2 vs. v3:** Standard Trino-based **Amazon Athena Engine v3** reads **Iceberg v2** cleanly via `SOURCE_VENDED` and rejects **Iceberg format v3** (`GENERIC_INTERNAL_ERROR: Iceberg format version 3 is not supported`). Note that **Amazon Athena powered by DuckDB** (Preview, Dec 1, 2026) is live in `eu-west-1` and supports Iceberg v3 on native Glue tables, **but** AWS Preview explicitly blocks Lake Formation-registered locations and federated catalogs (`uc_analytics_fed`). Keep dual v2/UniForm exports whenever Athena consumers query UC federated catalogs.

### Migrating Brownfield AWS Glue / Lake Formation Domains into Databricks

Do **not** build AWS Lake Formation + RAM Resource Links in front of Databricks to migrate legacy Glue domains. Follow Databricks' recommended 3-step cutover:

1. Temporarily attach **Glue Federation** directly to the legacy Glue catalog using a short-lived External Location and Service Credential (`GRANT DESCRIBE ON DATABASE default` if legacy Glue has a `default` database under Lake Formation).
2. Materialize data into `ISOLATED` UC domain Managed Delta/Iceberg tables (`CREATE OR REPLACE TABLE ... AS SELECT` or Lakeflow ingestion) and apply UC Column Masks / Row Filters.
3. Decommission legacy Glue/LF tables and revoke the temporary external location once workloads cut over to Unity Catalog.

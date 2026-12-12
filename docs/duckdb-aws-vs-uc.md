# DuckDB on AWS vs. Unity Catalog Credential Vending

A crisp architectural comparison between **AWS-native DuckDB integrations** and the **Symmetric Unity Catalog Credential Vending** pattern implemented in this repository (`DuckDB -> UC Bronze` inbound + `UC -> Athena SOURCE_VENDED` outbound).

---

## 1. Why This Document Exists

When teams combine DuckDB with AWS and Databricks, two different architectures look superficially similar on slides:

1. **AWS-Native DuckDB Path:** Writing from DuckDB to Amazon S3 Tables or AWS Glue Iceberg REST, and querying with Amazon Athena powered by DuckDB.
2. **Databricks Unity Catalog Symmetric Credential Vending (This PoC):** Writing append-only Sales Bronze batches directly from DuckDB (`uc_catalog` + `delta`) into Account A via UC-vended S3 write credentials (0 DBUs), running Lakeflow Auto Loader + cross-account UC governance + Delta/UniForm & Managed Iceberg inside Databricks, and reading Gold outward from Account B Amazon Athena via `SOURCE_VENDED`.

Understanding *why* we chose Path 2 — and where DuckDB breaks in production — prevents teams from forcing either engine into the wrong job.

---

## 2. AWS-Native DuckDB Capabilities (Dec 2026 Reality Check)

| AWS-Native Capability | Status (Dec 2026) | What It Solves Well | Why It Does Not Fit Our UC Data Mesh |
|---|---|---|---|
| **Amazon Athena powered by DuckDB (Preview, Dec 1, 2026)** | Live in `us-east-1`, `us-east-2`, `us-west-2`, **`eu-west-1`**, `ap-northeast-1` | Vectorized single-node Athena queries and native Glue **Iceberg v3** previews | AWS Preview explicitly blocks **Lake Formation-registered locations**, **cross-account catalogs**, **Delta Lake**, and **federated catalogs** (`uc_analytics_fed`) — so it cannot query UC-governed Gold via `SOURCE_VENDED` |
| **DuckDB + Amazon S3 Tables (`ENDPOINT_TYPE 's3_tables'`)** | GA | Pure AWS Iceberg-only tables with automated compaction and snapshot expiry | Bypasses Unity Catalog RBAC, Column Masks, Row Filters, lineage, and Delta/UniForm |
| **DuckDB + AWS Glue Iceberg REST (`ENDPOINT_TYPE 'GLUE'`)** | GA | Zero-Spark reads/writes into AWS Glue Iceberg catalogs inside an AWS-only mesh | Splits governance back into Lake Formation/RAM, losing unified UC cross-account governance |
| **DuckDB on AWS Compute (Lambda / ECS Fargate / Glue Python Shell)** | GA | Cheap serverless micro-batch extraction from APIs, CSV, Excel, or OLTP sources | Just an execution host — works **identically** as the runner for `ATTACH TYPE unity_catalog` |

**Bottom line:** DuckDB + S3 Tables / Glue is the right tool for an **Iceberg-only, AWS-native lakehouse without Databricks**. Inside a **Databricks-centric AWS Data Mesh**, writing DuckDB into Glue and federating back into Databricks recreates the broken two-governance-plane problem we eliminated.

---

## 3. Our Chosen Path: Symmetric UC Credential Vending

Instead of using AWS keys on DuckDB or S3 bucket policies on Athena, **Unity Catalog is the sole credential vendor in both directions**:

```text
INBOUND (0 DBUs, 0 S3 IAM perms on ECS Task Role, Tier 2 Private VPC + KMS CMK)
  Account A ECS Fargate (ARM64)   ──(OAuth2 SP via NAT -> Databricks OIDC)─► Databricks UC Open API
  Private Subnet + S3 GW VPCE     ◄──(Short-lived Account A S3 + KMS creds)─  (/temporary-table-credentials)
                                  ──(Writes Parquet+Delta privately -> S3)──► Account A S3: bronze-external/ (SSE-KMS)

STREAMING & GOVERNANCE (Databricks Serverless + Unity Catalog)
  Auto Loader (read_files)        ──(Checkpointed JSONL ingestion)─────────►  analytics_domain.bronze.order_events
  UC Column Mask + Row Filter     ──(Least-privilege native UC GRANT)──────►  sales_domain.gold -> analytics_domain.gold
  Delta + UniForm / Iceberg v2/v3 ──(Isolated Account B S3 storage)────────►  analytics_domain.gold.*

OUTBOUND (0 standing AWS S3 permissions on consumer side)
  Account B Athena Engine v3      ──(Glue DATABRICKS Connection)───────────►  Databricks Iceberg REST API
                                  ◄──(SOURCE_VENDED temporary S3 creds)────   (mesh-aws-glue-federation-sp OAuth2)
```

### Why This Division of Labor Wins

- **DuckDB kills batch ingestion DBUs:** Cleaning `1,225 -> 1,200` customers and `1,800` orders and writing Delta straight to Account A S3 requires zero SQL Warehouse or Jobs cluster compute.
- **Databricks does what DuckDB cannot:** Auto Loader tracks file-arrival checkpoints for Account B clickstream JSONL batches; UC enforces Column Masks, Row Filters, Liquid Clustering, and `MERGE` semantics.
- **Zero credential sprawl:** Neither the DuckDB batch runner nor the Athena federation role carries static AWS S3 keys or cross-account bucket policies.

---

## 4. Engineering Fine Print & When NOT to Use DuckDB for UC Writes

| Constraint / Trade-Off | DuckDB UC Behavior | Mitigation in Production |
|---|---|---|
| **Append-only mutations** | Supports `INSERT INTO` (and `CTAS` where client allowlisted); **no** `MERGE INTO`, `UPDATE`, `DELETE`, or `ALTER TABLE` | Land append-only Bronze via DuckDB; execute deduplication, SCD2, and `MERGE` in Databricks SQL / Lakeflow |
| **No checkpoint state** | Unlike Auto Loader (`cloudFiles` / `read_files`), DuckDB has no built-in file-arrival watermark or checkpoint store | Keep streaming/drop-zone JSONL (`order_events`) on Auto Loader, or manage idempotency externally |
| **Delta writer features & types** | Rejects `HUGEINT`, unsigned integers, `UUID`, and `TIMESTAMP_NS`; external writes fail if `delta.enableDeletionVectors` or `delta.enableRowTracking` are enabled | Cast explicitly (`BIGINT`, `VARCHAR`, `DOUBLE`, `DATE`, `TIMESTAMPTZ`) and disable DVs/row tracking on external Bronze targets |
| **No concurrent commit retries** | Parallel writers hitting the same Delta table receive HTTP `409` conflicts without built-in retry/backoff | Serialize single-writer batch jobs per Bronze partition or table |
| **Vended credential timeout** | Temporary STS credentials fetched before query execution are not refreshed mid-query on very long loads | Keep individual DuckDB load batches bounded (minutes, not hours) |
| **Scale ceiling** | Single-node execution excels under **`~100 GB`**; hits memory/disk-spill friction above `100 GB–1 TB` | Route `> 100 GB` Bronze feeds directly to Auto Loader / Spark |

---

## 5. Empirical 2026 Integration Gotchas (Verified Live)

Four real-world behaviors verified directly against **DuckDB `2.0.1`** and **Databricks Unity Catalog (`eu-west-1`)** during this PoC:

1. **Managed `/staging-tables` enforces a strict `User-Agent` allowlist:** Databricks `/api/2.1/unity-catalog/delta/v1/.../staging-tables` rejects DuckDB's `CREATE TABLE ... AS SELECT` with HTTP `400` (`The provided User-Agent 'duckdb/v2.0.1(...) ...' is insufficient`), even when `config={"custom_user_agent": "..."}` is passed at `duckdb.connect()` startup (and note `SET custom_user_agent` cannot be changed after startup).
2. **`TABLE_DELTA` rejects external `INSERT INTO`:** Pre-creating a plain managed `USING DELTA` table causes `/api/2.1/unity-catalog/temporary-table-credentials` to fail with `EXTERNAL_WRITE_NOT_ALLOWED_FOR_TABLE: Only 'TABLE_EXTERNAL' and 'TABLE_DELTA_EXTERNAL' table kinds can be written externally`.
3. **`TABLE_DELTA_EXTERNAL` works cleanly today via `/temporary-table-credentials`:** Declaring `sales_domain.bronze.{customers_raw,orders_raw}` as `TABLE_DELTA_EXTERNAL` under a dedicated `bronze-external` External Location (granting `sales_ingest_sp` only `EXTERNAL_USE_LOCATION`, `READ_FILES`, `WRITE_FILES`, `EXTERNAL_USE_SCHEMA`, `MODIFY`, `SELECT`, and disabling `delta.enableDeletionVectors` / `delta.enableRowTracking`) lets DuckDB `INSERT INTO` write straight to Account A S3 with 0 DBUs.
4. **Explicit `SECRET` binding in DuckDB `2.0+`:** `ATTACH '<catalog>' AS uc_sales (TYPE unity_catalog, SECRET uc_secret)` must reference the named secret explicitly so DuckDB resolves the workspace endpoint cleanly.

# Usage — The Guided Walkthrough

Run the PoC completely offline (`--local-only`) or end-to-end across two AWS accounts and Databricks Unity Catalog (`--live`).

---

## Offline Quickstart (`--local-only`)

Test the synthetic data model and DuckDB bronze transformation immediately without AWS or Databricks credentials:

```bash
./scripts/demo.sh --local-only
```

What happens:

1. `mesh-poc generate` deterministically creates (`seed=42`):
   - `data/generated/raw/raw_customers.csv`: **1,225 rows** (`1,200` valid customers across `FR`, `DE`, `NL`, `GB`, `ES`, `US` + `15` null `customer_id` rows + `10` duplicate `customer_id` rows).
   - `data/generated/staging/orders/orders_seed.parquet`: **1,800 orders** weighted by segment.
   - `data/generated/landing/order_events/events_batch_01..04.jsonl`: **2,000 events** (`500` per batch) with nested JSON `metadata`.
2. `mesh-poc prep-duckdb` cleans and partitions customers into `data/generated/hive/customers/country=*/` (`1,200` rows).
3. `mesh-poc preview` prints the 3-way DuckDB Gold summary (`1,800` orders, `2,000` events).

---

## Live 4-Phase Multi-Account Walkthrough (`--live`)

### Phase 1 — Sales Domain Publish (`01a-build-push-duckdb-image.sh` + `01-sales-domain-publish.sh`)

- Builds & pushes (once per immutable tag `v1`) the non-root `linux/arm64` DuckDB ingest image (`docker/Dockerfile.duckdb-ingest`) with pre-baked `httpfs`, `delta`, and `uc_catalog` extensions into Account A KMS-encrypted ECR (`./scripts/01a-build-push-duckdb-image.sh`).
- Syncs only Account B streaming clickstream JSONL batches (`order_events/*.jsonl`) to `s3://mesh-analytics-domain-<acctB>/landing/` for Auto Loader (zero `aws s3 sync` into Account A).
- Clears previous `bronze-external/` objects and initializes DuckDB-compatible `TABLE_DELTA_EXTERNAL` targets (`sales_domain.bronze.customers_raw` and `orders_raw` with `delta.enableDeletionVectors = false` and `delta.enableRowTracking = false`).
- Mints an ephemeral 1-hour OAuth2 secret for `mesh-sales-duckdb-ingest-sp` (deleted in an `EXIT` trap), stores it in Account A KMS-encrypted Secrets Manager, and launches the `ARM64` **ECS Fargate task** (`INGEST_MODE=ecs` default; pass `INGEST_MODE=local` for local execution) inside Account A's **private subnet (`assignPublicIp=DISABLED`, `readonlyRootFilesystem = true` + `tmpfs`, zero S3 IAM permissions on task role)**.
- Inside Fargate, `mesh-poc run-ecs-ingest` exchanges the OAuth2 secret and DuckDB writes `1,200` cleaned customers and `1,800` orders straight to KMS-encrypted Account A S3 over the free **S3 Gateway VPC Endpoint** via `/temporary-table-credentials` (**0 DBUs**), streaming logs to CloudWatch (`/ecs/mesh-sales-duckdb-ingest`).
- Executes [sql/01_sales_domain_publish.sql](../sql/01_sales_domain_publish.sql) using Zero-PAT OAuth2 to publish governed Delta tables `sales_domain.gold.customers` (with UC Column Mask `sales_domain.gold.mask_email` and UC Row Filter `sales_domain.gold.filter_eu_region` for `country IN ('DE','ES','FR','GB','NL')`) and Liquid-Clustered `sales_domain.gold.orders` (`CLUSTER BY (customer_id)`).

### Phase 2 — Least-Privilege Domain RBAC Proof (`02-verify-domain-rbac.sh`)

- Mints an ephemeral 1-hour OAuth2 secret for non-admin Service Principal `mesh-analytics-consumer-sp` (deleted automatically in an `EXIT` trap) and acquires an M2M token via `/oidc/v1/token`.
- Executes live SQL assertions **as the consumer Service Principal**:
  1. `SELECT count(*) FROM sales_domain.bronze.customers_raw` -> **`PERMISSION_DENIED`** (raw bronze isolation verified).
  2. `SELECT customer_id, full_name, email, country FROM sales_domain.gold.customers LIMIT 5` -> returns masked emails (`s***@nova-ai.fr`).
  3. `SELECT count(*), concat_ws(',', array_sort(collect_set(country))) FROM sales_domain.gold.customers` -> returns **`1092 | DE,ES,FR,GB,NL`** (`US` rows hidden by UC Row Filter).

### Phase 3 — Analytics Domain Auto Loader & Open-Format Gold (`03-analytics-domain-gold.sh`)

- Default mode executes [sql/03_analytics_domain_gold.sql](../sql/03_analytics_domain_gold.sql); set `USE_DAB_PIPELINE=true` to run the DABs Serverless Lakeflow pipeline ([mesh_pipeline.sql](../src/lakeflow/mesh_pipeline.sql)).
- Ingests `analytics_domain.bronze.order_events` and joins cross-account governed tables `sales_domain.gold.customers` and `orders` into three open-format Gold products (`15` EU country × segment rows, `1,639` EU orders):
  1. `analytics_domain.gold.customer_order_summary_uniform`: **Delta Lake + UniForm (`iceberg`)** + synchronous `MSCK REPAIR TABLE ... SYNC METADATA`.
  2. `analytics_domain.gold.customer_order_summary_iceberg_v2`: **UC Managed Iceberg v2** (portable across all Athena Engine v3 regions).
  3. `analytics_domain.gold.customer_360_events_v3`: **UC Managed Iceberg v3** with `VARIANT` `latest_event_payload` (`794` ordering EU customers, `636` with event payloads).

### Phase 4 — Zero-S3-Permission AWS Consumption (`04-aws-athena-source-vended.sh`)

- Auto-enables **External Data Access** on the Unity Catalog metastore, mints/reuses a bounded 90-day OAuth2 secret for `mesh-aws-glue-federation-sp` into Secrets Manager (`mesh/databricks-uc-oauth2`), creates Glue `DATABRICKS` connection `mesh-uc-iceberg-rest-conn` (`SOURCE_VENDED`), creates unified catalog `uc_analytics_fed` (empty `Identifier`), and resolves `uc_analytics_fed/analytics_domain`.
- Grants Lake Formation `DESCRIBE`/`SELECT` on `analytics_domain.gold` and executes three Account B **Amazon Athena** queries (`mesh-analytics-wg`, zero S3 IAM permissions on the domain bucket):
  1. Queries `"uc_analytics_fed/analytics_domain"."gold"."customer_order_summary_uniform"` (**Delta+UniForm**) -> **SUCCEEDS** (`15` EU rows).
  2. Queries `"uc_analytics_fed/analytics_domain"."gold"."customer_order_summary_iceberg_v2"` (**Managed Iceberg v2**) -> **SUCCEEDS** (`15` EU rows).
  3. Queries `"uc_analytics_fed/analytics_domain"."gold"."customer_360_events_v3"` (**Managed Iceberg v3**) -> confirms Athena Engine v3 returns `GENERIC_INTERNAL_ERROR: Iceberg format version 3 is not supported`.

---

## Querying Governed Gold Tables in the AWS Console (Athena & Glue GUI via `SOURCE_VENDED`)

Once `./scripts/demo.sh --live` completes, open the **AWS Management Console in Account B (`eu-west-1`)** to browse and query Databricks Unity Catalog tables directly with **zero AWS S3 bucket permissions**:

1. **Verify your Console principal's Lake Formation permission:**
   - `./scripts/04-aws-athena-source-vended.sh` grants Lake Formation `DESCRIBE` + `SELECT` on `uc_analytics_fed/analytics_domain` to your AWS CLI caller ARN (`ANALYTICS_AWS_PROFILE`).
   - If you sign into the AWS Console using a different IAM User or SSO Role, grant that Console ARN access in Account B first:

     ```bash
     CONSOLE_ARN="arn:aws:iam::<analytics-account-id>:user/<your-console-user>"
     ACCT_ID="<analytics-account-id>"

     aws lakeformation grant-permissions --profile mesh-analytics --region eu-west-1 \
       --principal "DataLakePrincipalIdentifier=${CONSOLE_ARN}" \
       --resource "{\"Catalog\":{\"Id\":\"${ACCT_ID}:uc_analytics_fed\"}}" \
       --permissions '["DESCRIBE"]'

     aws lakeformation grant-permissions --profile mesh-analytics --region eu-west-1 \
       --principal "DataLakePrincipalIdentifier=${CONSOLE_ARN}" \
       --resource "{\"Catalog\":{\"Id\":\"${ACCT_ID}:uc_analytics_fed/analytics_domain\"}}" \
       --permissions '["DESCRIBE"]'

     aws lakeformation grant-permissions --profile mesh-analytics --region eu-west-1 \
       --principal "DataLakePrincipalIdentifier=${CONSOLE_ARN}" \
       --resource "{\"Database\":{\"CatalogId\":\"${ACCT_ID}:uc_analytics_fed/analytics_domain\",\"Name\":\"gold\"}}" \
       --permissions '["DESCRIBE"]'

     aws lakeformation grant-permissions --profile mesh-analytics --region eu-west-1 \
       --principal "DataLakePrincipalIdentifier=${CONSOLE_ARN}" \
       --resource "{\"Table\":{\"CatalogId\":\"${ACCT_ID}:uc_analytics_fed/analytics_domain\",\"DatabaseName\":\"gold\",\"TableWildcard\":{}}}" \
       --permissions '["DESCRIBE","SELECT"]'
     ```

2. **Switch Athena to the pre-configured Workgroup:**
   - Open **Amazon Athena** in `eu-west-1` -> **Workgroups** -> select **`mesh-analytics-wg`** -> **Switch workgroup** (or select **`mesh-analytics-wg`** from the Workgroup dropdown inside **Query editor**).
   - This automatically sets **Athena engine version 3** and writes results to your isolated `s3://mesh-athena-results-<analytics-account-id>/results/` bucket.

3. **Browse and query `SOURCE_VENDED` Gold tables in Query editor:**
   - In the left **Data** panel, keep **Data source** = **`AwsDataCatalog`**.
   - Select **Catalog** = **`uc_analytics_fed/analytics_domain`** and **Database** = **`gold`**. You will see all 3 tables (`customer_order_summary_uniform`, `customer_order_summary_iceberg_v2`, `customer_360_events_v3`).
   - Run the Delta + UniForm or Iceberg v2 queries (both read straight from Databricks UC-vended STS credentials):

     ```sql
     -- 1. Delta Lake + UniForm (writes native Delta in Databricks, reads via Iceberg REST in Athena)
     SELECT
       country,
       segment,
       active_customers,
       total_orders,
       total_spend_eur,
       total_events,
       support_escalations
     FROM "uc_analytics_fed/analytics_domain"."gold"."customer_order_summary_uniform"
     ORDER BY total_spend_eur DESC;

     -- 2. Native UC Managed Iceberg v2
     SELECT
       country,
       segment,
       active_customers,
       total_orders,
       total_spend_eur,
       total_events,
       support_escalations
     FROM "uc_analytics_fed/analytics_domain"."gold"."customer_order_summary_iceberg_v2"
     ORDER BY total_spend_eur DESC;
     ```

   - Running `SELECT count(*) FROM "uc_analytics_fed/analytics_domain"."gold"."customer_360_events_v3";` reproduces the expected Engine v3 limit (`GENERIC_INTERNAL_ERROR: Iceberg format version 3 is not supported`).

4. **Verify `SOURCE_VENDED` & Zero-S3-IAM Proof in Glue & IAM Consoles:**
   - **AWS Glue Console (`eu-west-1`) -> Data Catalog -> Connections -> `mesh-uc-iceberg-rest-conn`:** Confirm `ConnectionType = DATABRICKS`, `CREDENTIAL_VENDING_MODE = SOURCE_VENDED`, and OAuth2 Secret ARN `mesh/databricks-uc-oauth2`.
   - **AWS Glue Console -> Data Catalog -> Catalogs -> `uc_analytics_fed`:** Confirm the federated catalog exposes `analytics_domain` live without crawling S3.
   - **IAM Console -> Roles -> `mesh-glue-uc-federation-role`:** Confirm the attached inline policy grants **only** `secretsmanager:{DescribeSecret,GetSecretValue,PutSecretValue}` — zero `s3:*` permissions on Account B's domain bucket.

---

## Troubleshooting

- **`No such file or directory: s3://.../landing` on `read_only` external location:** Handled automatically by `aws_s3_object.landing_prefix` (`landing/.keep`) before `databricks_external_location.landing` validates.
- **Athena Engine v3 fails on `customer_360_events_v3`:** Expected behavior (`Iceberg format version 3 is not supported`). Note that **Amazon Athena powered by DuckDB** (Preview, Dec 2026) IS live in `eu-west-1` and supports Iceberg v3 on native Glue tables, **but** Preview currently blocks Lake Formation and federated catalogs (`uc_analytics_fed`). Use `customer_order_summary_uniform` (Delta+UniForm) or `customer_order_summary_iceberg_v2` for Athena federated consumption.
- **Athena returns `403` from Databricks OIDC/UC:** Verify UC Metastore `external_access_enabled=true`, SP holds `workspace_access`/`databricks_sql_access` entitlements + `EXTERNAL_USE_SCHEMA`, and `mesh-glue-uc-federation-role` holds `secretsmanager:PutSecretValue`.

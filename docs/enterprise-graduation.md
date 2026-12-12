# Enterprise Production Graduation Guide (Tier 2 -> Tier 3)

This repository implements a **Tier 2 Private PoC**: dedicated private VPC (`10.20.0.0/16`), free S3 Gateway VPC Endpoint, `ARM64` ECS Fargate (`assignPublicIp=DISABLED`, zero S3 IAM permissions), KMS Customer-Managed Key (`enable_kms = true`) with automatic rotation on Account A, and a single-AZ NAT Gateway solely because Databricks' **14-day Trial workspace** exposes a public control-plane URL.

Going enterprise on AWS explicitly means **upgrading Databricks from Trial/Standard to Databricks Enterprise** (which unlocks Front-End/Back-End AWS PrivateLink, Managed Services & DBFS KMS CMKs, IP Access Lists, and multi-workspace domain isolation) — **zero architectural rewrites required**.

---

## 1. PoC Trial Baseline vs. Databricks Enterprise Target

| Control Area | This PoC (Tier 2 Private on Trial) | Full Enterprise Production (Tier 3: AWS + Databricks Enterprise) |
|---|---|---|
| **Domain Storage & Encryption** | 2 AWS accounts; KMS CMK (`SSE-KMS` + Bucket Key) on Account A (`enable_kms = true`); SSE-S3 on Account B | `enable_kms = true` on **both** domains + `athena-results` + **Databricks Managed Services & DBFS CMKs** |
| **Account A Network & DuckDB Runner** | Dedicated private VPC (`10.20.0.0/16`), S3 Gateway Endpoint, 1-AZ NAT Gateway, `ARM64` Fargate (`assignPublicIp=DISABLED`, TLS `443` `0.0.0.0/0` SG for Databricks trial URL) | **Multi-AZ PrivateLink**: delete NAT Gateway & `0.0.0.0/0` SG; centralize Interface VPC Endpoints (`ecr.api`, `ecr.dkr`, `logs`, `secretsmanager`, `sts`) + **Databricks Front-End PrivateLink** |
| **Databricks Workspace Topology** | 1 Databricks 14-day trial workspace hosting two `ISOLATED` UC catalogs across 2 AWS accounts | **1 Databricks Enterprise Workspace per Domain AWS Account / VPC**, attached to 1 regional Unity Catalog Metastore + **D2D Delta Sharing** across regions |
| **Outbound AWS Consumption** | Account B AWS Glue Catalog Federation (`SOURCE_VENDED`) over public HTTPS | **VPC-backed Glue Connection** routing over Databricks Front-End PrivateLink (`AWS PrivateLink`) |
| **Identity & Secret Lifecycle** | Zero-PAT OAuth2 M2M; ephemeral 1h SP secrets deleted in `EXIT` traps (`01`, `02`); bounded 90d secret (`04`) | **AWS IAM Identity Center / SCIM**, Workload Identity Federation (OIDC), IP Access Lists, and **AWS Secrets Manager automated rotation** |
| **Container Supply Chain & Scheduling** | Manual `./scripts/01a-build-push-duckdb-image.sh` + `IMMUTABLE` ECR tags + `scan_on_push` | **GitHub Actions OIDC** -> ECR git-SHA push + **Trivy CVE gate** + **EventBridge Scheduler / Step Functions** |
| **Approximate Infra Cost (`eu-west-1`)** | **~\$41/month AWS** (1× NAT Gateway `\$38.69`, 1× KMS CMK `\$1.00`, 2× Secrets `\$0.80`, ECR `< \$0.10`) | **~\$150–\$200/month AWS PrivateLink networking** (or amortized via Shared Networking Hub VPC) + **Databricks Enterprise DBU tier uplift** (~25–40% over Standard, varying by committed spend) |

### What Disappears on Databricks Enterprise vs. What Remains

Graduating to **Databricks Enterprise** eliminates the **PoC trial-tier constraints** automatically, while leaving **engine/protocol boundaries** intact:

- **PoC Trial-Tier Constraints (Disappear on Databricks Enterprise):**
  - Single shared trial workspace housing both domain catalogs (replaced by 1 workspace per domain account/VPC).
  - Account A NAT Gateway and `0.0.0.0/0` TCP `443` egress rule (replaced by Databricks Front-End/Back-End AWS PrivateLink).
  - Public HTTPS path for Glue Catalog Federation and absence of Managed Services CMKs / IP Access Lists.
- **Engine & Protocol Boundaries (Remain Even on Databricks Enterprise):**
  - **DuckDB UC writes stay append-only (`< 100 GB`):** No `MERGE INTO`, `UPDATE`, `DELETE`, auto-retry on HTTP `409`, or Auto Loader checkpointing, and Bronze targets stay `TABLE_DELTA_EXTERNAL` until Databricks allowlists DuckDB's `User-Agent` on `/delta/v1/.../staging-tables`.
  - **Athena vs. Iceberg v3:** Standard Trino-based Athena Engine v3 rejects Iceberg v3, and Athena powered by DuckDB (Dec 2026 Preview) still blocks Lake Formation & federated catalogs (`uc_analytics_fed`), so dual `Delta+UniForm` / `Iceberg v2` Gold exports remain necessary for Athena consumers.

---

## 2. Step-by-Step Upgrade Path

### Step 1: Multi-Workspace Domain Isolation & Cross-Region Mesh

- Provision domains via **AWS Organizations + Control Tower** so every domain owns its AWS account, VPC, KMS CMK, and S3 bucket, reinforced with an Organizations **SCP blocking direct cross-account `s3:*` reads** into UC-managed buckets.
- Deploy **one Databricks Enterprise workspace per domain AWS account**, each bound to the single **regional Unity Catalog Metastore** (`eu-west-1`):
  - `sales_domain` compute runs exclusively inside Account A's VPC (billing isolated to Sales).
  - `analytics_domain` compute runs exclusively inside Account B's VPC (billing isolated to Analytics).
- For multi-region domains (e.g., `us-east-1`), create one regional UC Metastore per AWS region and connect regions using **Databricks-to-Databricks (D2D) Delta Sharing** instead of cross-region S3 reads.

### Step 2: Eliminating NAT & Public Egress via AWS PrivateLink

Once on **Databricks Enterprise**:

1. Deploy **Databricks Back-End PrivateLink** (Workspace <-> Serverless / Compute Plane) and **Front-End PrivateLink** (VPC -> Databricks Control Plane & `/oidc/v1/token` & `/api/2.1/unity-catalog/...`) inside `vpc-sales-ingest`.
2. Add AWS Interface VPC Endpoints (`com.amazonaws.<region>.{ecr.api,ecr.dkr,logs,secretsmanager,sts}`) across 2 Availability Zones inside a **Shared Services Networking Hub VPC** (shared via Transit Gateway / PrivateLink rather than duplicating 5 multi-AZ endpoints in every domain account) alongside each domain's free S3 Gateway Endpoint.
3. Restrict `aws_security_group.ecs_task` egress exclusively to the Interface VPC Endpoint CIDR/SG prefix list (`443` only, zero `0.0.0.0/0` rules) and **delete the NAT Gateway and Internet Gateway**.
4. Create an AWS Glue VPC Connection in Account B so **Glue Catalog Federation (`SOURCE_VENDED`)** reaches Databricks Iceberg REST over PrivateLink without crossing the public internet.

### Step 3: Multi-Domain KMS CMKs & Strict Bucket Encryption Policies

Enable `enable_kms = true` on `analytics_domain` (and encrypt `aws_s3_bucket.athena_results` + `aws_secretsmanager_secret.databricks_uc_oauth` with Account B's KMS CMK), then append a bucket-policy guard refusing unencrypted uploads:

```json
{
  "Sid": "DenyUnencryptedOrWrongKmsUploads",
  "Effect": "Deny",
  "Principal": "*",
  "Action": "s3:PutObject",
  "Resource": "arn:aws:s3:::<domain-bucket>/*",
  "Condition": {
    "StringNotEquals": {
      "s3:x-amz-server-side-encryption": "aws:kms"
    }
  }
}
```

Ensure every UC Storage Credential IAM role holds `kms:Decrypt`, `kms:Encrypt`, `kms:ReEncrypt*`, `kms:GenerateDataKey*`, and `kms:DescribeKey` on its domain CMK so `/temporary-table-credentials` downscoped STS tokens continue to pass S3 SSE-KMS checks for external writers such as DuckDB.

### Step 4: Automated Secret Rotation, Auditing & Table Hygiene

- Replace script-injected SP secrets with a **Secrets Manager rotation Lambda** (or AWS OIDC -> Databricks Workload Identity Federation) on a 30-day cadence.
- Schedule regular `VACUUM` + S3 noncurrent-version lifecycle expiration on `s3://<sales-bucket>/bronze-external/` (because external Delta tables bypass UC Managed table Predictive Optimization).
- Query Unity Catalog system tables (`system.access.audit` and `system.billing.usage`) to verify that DuckDB ingest DBUs remain `0`, verify external credential-vending events, and alert on unexpected table access.

### Step 5: Automated Container Supply Chain & Orchestration

- Replace manual laptop pushes with **GitHub Actions OIDC** authenticating to Account A IAM (`ecr:PutImage`), tagging images by git SHA (`IMMUTABLE`), blocking deploys on Trivy `CRITICAL` image CVEs, and invoking `aws ecs run-task` (or **EventBridge Scheduler** / **AWS Step Functions**) strictly inside Account A private subnets.
- Promote Databricks workflows and Lakeflow pipelines across `dev -> staging -> prod` targets via [databricks.yml](../databricks.yml) (`databricks bundle deploy`).

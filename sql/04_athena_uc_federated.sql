-- Phase 4 (Account B — Athena querying Databricks UC Gold via Glue Catalog Federation)
-- Uses SOURCE_VENDED credentials (zero standing AWS S3 permissions on analytics_domain bucket).

-- 1. Delta Lake + UniForm (Iceberg metadata automatically generated)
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

-- 3. Empirical Iceberg v3 engine boundary test:
-- Fails on standard Trino-based Athena Engine v3 (Iceberg format version 3 is not supported).
-- Amazon Athena powered by DuckDB (Preview, Dec 2026) IS live in eu-west-1 and supports Iceberg v3
-- on native Glue tables, but Preview blocks Lake Formation & federated catalogs (uc_analytics_fed).
-- SELECT count(*) FROM "uc_analytics_fed/analytics_domain"."gold"."customer_360_events_v3";

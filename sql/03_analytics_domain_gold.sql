-- Phase 3: Analytics Domain (Account B) Auto Loader Bronze & Open-Format Gold Data Products
-- Template variables: ${ANALYTICS_BUCKET}

CREATE OR REPLACE TABLE analytics_domain.bronze.order_events
USING DELTA
AS
SELECT
  event_id,
  order_id,
  customer_id,
  event_type,
  channel,
  to_timestamp(event_ts) AS event_ts,
  metadata,
  current_timestamp() AS ingested_at
FROM read_files(
  's3://${ANALYTICS_BUCKET}/landing/order_events/',
  format => 'json',
  schemaHints => 'event_id STRING, order_id BIGINT, customer_id BIGINT, event_type STRING, channel STRING, event_ts TIMESTAMP, metadata VARIANT'
);

-- Gold Product 1: Delta Lake + UniForm (writes native Delta while generating Iceberg metadata for Athena)
CREATE OR REPLACE TABLE analytics_domain.gold.customer_order_summary_uniform (
  country STRING,
  segment STRING,
  active_customers BIGINT,
  total_orders BIGINT,
  total_spend_eur DOUBLE,
  total_events BIGINT,
  support_escalations BIGINT,
  last_order_ts TIMESTAMP
)
USING DELTA
TBLPROPERTIES (
  'delta.enableDeletionVectors' = 'false',
  'delta.columnMapping.mode' = 'name',
  'delta.enableIcebergCompatV2' = 'true',
  'delta.universalFormat.enabledFormats' = 'iceberg'
);

INSERT OVERWRITE TABLE analytics_domain.gold.customer_order_summary_uniform
WITH event_rollup AS (
  SELECT
    order_id,
    count(*) AS event_count,
    count_if(event_type = 'support_ticket_opened') AS support_tickets
  FROM analytics_domain.bronze.order_events
  GROUP BY order_id
)
SELECT
  c.country,
  c.segment,
  count(DISTINCT c.customer_id) AS active_customers,
  count(o.order_id) AS total_orders,
  round(sum(o.amount_eur), 2) AS total_spend_eur,
  coalesce(sum(e.event_count), 0) AS total_events,
  coalesce(sum(e.support_tickets), 0) AS support_escalations,
  max(o.order_ts) AS last_order_ts
FROM sales_domain.gold.customers AS c
JOIN sales_domain.gold.orders AS o
  ON c.customer_id = o.customer_id
LEFT JOIN event_rollup AS e
  ON o.order_id = e.order_id
GROUP BY c.country, c.segment;

MSCK REPAIR TABLE analytics_domain.gold.customer_order_summary_uniform SYNC METADATA;

-- Gold Product 2: UC Managed Iceberg v2 (100% compatible with standard Athena Engine v3)
CREATE TABLE IF NOT EXISTS analytics_domain.gold.customer_order_summary_iceberg_v2 (
  country STRING,
  segment STRING,
  active_customers BIGINT,
  total_orders BIGINT,
  total_spend_eur DOUBLE,
  total_events BIGINT,
  support_escalations BIGINT,
  last_order_ts TIMESTAMP
)
USING ICEBERG
TBLPROPERTIES (
  'format-version' = '2'
);

INSERT OVERWRITE TABLE analytics_domain.gold.customer_order_summary_iceberg_v2
SELECT * FROM analytics_domain.gold.customer_order_summary_uniform;

-- Gold Product 3: UC Managed Iceberg v3 (Data + AI Summit 2026 GA: VARIANT + Deletion Vectors)
CREATE TABLE IF NOT EXISTS analytics_domain.gold.customer_360_events_v3 (
  customer_id BIGINT,
  country STRING,
  segment STRING,
  total_orders BIGINT,
  total_spend_eur DOUBLE,
  latest_event_type STRING,
  latest_event_payload VARIANT
)
USING ICEBERG
TBLPROPERTIES (
  'format-version' = '3'
);

INSERT OVERWRITE TABLE analytics_domain.gold.customer_360_events_v3
WITH order_agg AS (
  SELECT
    customer_id,
    count(order_id) AS total_orders,
    round(sum(amount_eur), 2) AS total_spend_eur
  FROM sales_domain.gold.orders
  GROUP BY customer_id
),
latest_evt AS (
  SELECT
    customer_id,
    max_by(event_type, event_ts) AS latest_event_type,
    max_by(metadata, event_ts) AS latest_event_payload
  FROM analytics_domain.bronze.order_events
  GROUP BY customer_id
)
SELECT
  c.customer_id,
  c.country,
  c.segment,
  oa.total_orders,
  oa.total_spend_eur,
  le.latest_event_type,
  le.latest_event_payload
FROM sales_domain.gold.customers AS c
JOIN order_agg AS oa
  ON c.customer_id = oa.customer_id
LEFT JOIN latest_evt AS le
  ON c.customer_id = le.customer_id;

SELECT
  count(*) AS uniform_segments,
  sum(total_orders) AS uniform_orders,
  round(sum(total_spend_eur), 2) AS uniform_spend_eur
FROM analytics_domain.gold.customer_order_summary_uniform;

SELECT
  count(*) AS iceberg_v2_segments,
  sum(total_orders) AS iceberg_v2_orders,
  round(sum(total_spend_eur), 2) AS iceberg_v2_spend_eur
FROM analytics_domain.gold.customer_order_summary_iceberg_v2;

SELECT
  count(*) AS iceberg_v3_customers,
  count(latest_event_payload) AS customers_with_variant_payload
FROM analytics_domain.gold.customer_360_events_v3;

CREATE OR REFRESH STREAMING TABLE bronze.order_events
COMMENT "Incremental Auto Loader JSONL ingestion from Account B analytics domain landing zone"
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
FROM STREAM read_files(
  '${mesh.landing_s3_uri}/order_events/',
  format => 'json',
  schemaHints => 'event_id STRING, order_id BIGINT, customer_id BIGINT, event_type STRING, channel STRING, event_ts TIMESTAMP, metadata VARIANT'
);

CREATE OR REFRESH MATERIALIZED VIEW silver.enriched_orders
COMMENT "Cross-account 3-way UC mesh join: Account A sales_domain.gold + Account B analytics_domain.bronze"
AS
WITH event_rollup AS (
  SELECT
    order_id,
    count(*) AS event_count,
    count_if(event_type = 'support_ticket_opened') AS support_ticket_count,
    max(event_ts) AS latest_event_ts,
    max_by(metadata, event_ts) AS latest_event_metadata
  FROM bronze.order_events
  GROUP BY order_id
)
SELECT
  o.order_id,
  o.customer_id,
  c.country,
  c.segment,
  o.product_line,
  o.currency,
  o.amount_eur,
  o.order_status,
  o.order_ts,
  coalesce(e.event_count, 0) AS event_count,
  coalesce(e.support_ticket_count, 0) AS support_ticket_count,
  e.latest_event_ts,
  e.latest_event_metadata
FROM ${mesh.sales_catalog}.gold.orders AS o
INNER JOIN ${mesh.sales_catalog}.gold.customers AS c
  ON o.customer_id = c.customer_id
LEFT JOIN event_rollup AS e
  ON o.order_id = e.order_id;

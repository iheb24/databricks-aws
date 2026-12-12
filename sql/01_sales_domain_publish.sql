-- Phase 1: Sales Domain (Account A) Governed Delta Gold Products
-- Note: sales_domain.bronze.{customers_raw, orders_raw} are ingested directly by DuckDB (0 DBUs)
-- via UC vended credentials in scripts/01-sales-domain-publish.sh.

CREATE OR REPLACE FUNCTION sales_domain.gold.mask_email(val STRING)
RETURNS STRING
RETURN CASE
  WHEN is_account_group_member('sales_pii_readers') THEN val
  ELSE regexp_replace(val, '(^.).*(@.*$)', '$1***$2')
END;

CREATE OR REPLACE FUNCTION sales_domain.gold.filter_eu_region(country STRING)
RETURNS BOOLEAN
RETURN (
  is_account_group_member('global_region_readers')
  OR country IN ('DE', 'ES', 'FR', 'GB', 'NL')
);

CREATE OR REPLACE TABLE sales_domain.gold.customers
USING DELTA
AS
SELECT
  customer_id,
  full_name,
  email,
  phone,
  country,
  segment,
  signup_date
FROM sales_domain.bronze.customers_raw;

ALTER TABLE sales_domain.gold.customers
ALTER COLUMN email SET MASK sales_domain.gold.mask_email;

ALTER TABLE sales_domain.gold.customers
SET ROW FILTER sales_domain.gold.filter_eu_region ON (country);

CREATE OR REPLACE TABLE sales_domain.gold.orders
USING DELTA
CLUSTER BY (customer_id)
AS
SELECT
  order_id,
  customer_id,
  product_line,
  currency,
  amount_eur,
  order_status,
  order_ts
FROM sales_domain.bronze.orders_raw;

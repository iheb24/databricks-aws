"""Local DuckDB bronze cleaning and 3-way mesh preview queries."""

from __future__ import annotations

import base64
import json
import shutil
import urllib.parse
import urllib.request
from pathlib import Path

import duckdb

from mesh_poc.config import PrepMetrics


def _sql_literal(value: str) -> str:
    return value.replace("'", "''")


def clean_customers_sql(raw_csv: Path, include_ingested_at: bool = False) -> str:
    """Build DuckDB SQL selecting cleaned, deduplicated customers with Delta-safe types."""
    raw_sql = _sql_literal(str(raw_csv))
    ingested_col = ""
    if include_ingested_at:
        ingested_col = ",\n            CAST(now() AS TIMESTAMPTZ) AS ingested_at"
    return f"""
        SELECT
            CAST(customer_id AS BIGINT) AS customer_id,
            CAST(trim(full_name) AS VARCHAR) AS full_name,
            CAST(lower(trim(email)) AS VARCHAR) AS email,
            CAST(trim(phone) AS VARCHAR) AS phone,
            CAST(upper(trim(segment)) AS VARCHAR) AS segment,
            CAST(upper(trim(country)) AS VARCHAR) AS country,
            CAST(signup_date AS DATE) AS signup_date{ingested_col}
        FROM read_csv_auto('{raw_sql}', nullstr='')
        WHERE customer_id IS NOT NULL
        QUALIFY row_number() OVER (
            PARTITION BY customer_id
            ORDER BY CAST(signup_date AS DATE) ASC
        ) = 1
    """


def clean_orders_sql(orders_parquet: Path) -> str:
    """Build DuckDB SQL reading generated orders Parquet with Delta-safe types."""
    orders_sql = _sql_literal(str(orders_parquet))
    return f"""
        SELECT
            CAST(order_id AS BIGINT) AS order_id,
            CAST(customer_id AS BIGINT) AS customer_id,
            CAST(product_line AS VARCHAR) AS product_line,
            CAST(currency AS VARCHAR) AS currency,
            CAST(amount_eur AS DOUBLE) AS amount_eur,
            CAST(order_status AS VARCHAR) AS order_status,
            CAST(order_ts AS TIMESTAMPTZ) AS order_ts,
            CAST(now() AS TIMESTAMPTZ) AS ingested_at
        FROM read_parquet('{orders_sql}')
    """


def prepare_customers_hive_parquet(
    raw_csv: Path,
    output_hive_dir: Path,
    s3_target_uri: str | None = None,
) -> PrepMetrics:
    """Clean, deduplicate, and Hive-partition raw customer CSV into Parquet via DuckDB."""
    if output_hive_dir.exists():
        shutil.rmtree(output_hive_dir)
    output_hive_dir.mkdir(parents=True, exist_ok=True)

    raw_sql = _sql_literal(str(raw_csv))
    out_sql = _sql_literal(str(output_hive_dir))
    clean_query = clean_customers_sql(raw_csv, include_ingested_at=False)

    conn = duckdb.connect(":memory:")
    try:
        raw_row = conn.execute(
            f"SELECT count(*) FROM read_csv_auto('{raw_sql}', nullstr='')"
        ).fetchone()
        raw_count = int(raw_row[0]) if raw_row is not None else 0

        conn.execute(
            f"""
            COPY ({clean_query})
            TO '{out_sql}'
            (FORMAT PARQUET, PARTITION_BY (country), OVERWRITE_OR_IGNORE)
            """
        )

        if s3_target_uri:
            conn.execute("INSTALL httpfs; LOAD httpfs;")
            conn.execute("CREATE SECRET (TYPE s3, PROVIDER credential_chain);")
            s3_sql = _sql_literal(s3_target_uri.rstrip("/"))
            conn.execute(
                f"""
                COPY ({clean_query})
                TO '{s3_sql}'
                (FORMAT PARQUET, PARTITION_BY (country), OVERWRITE_OR_IGNORE)
                """
            )

        stats_rows = conn.execute(
            f"""
            SELECT country, count(*) AS cnt
            FROM read_parquet('{out_sql}/**/*.parquet', hive_partitioning = true)
            GROUP BY country
            ORDER BY country
            """
        ).fetchall()
    finally:
        conn.close()

    countries = [str(row[0]) for row in stats_rows]
    clean_count = sum(int(row[1]) for row in stats_rows)

    return PrepMetrics(
        raw_rows_read=raw_count,
        clean_rows_written=clean_count,
        dropped_or_deduped_rows=raw_count - clean_count,
        partition_countries=countries,
        output_dir=output_hive_dir,
    )


def preview_local_mesh_join(generated_dir: Path) -> list[dict[str, object]]:
    """Run the 3-way mesh join (customers + orders + events) locally in DuckDB."""
    customers_glob = _sql_literal(str(generated_dir / "hive" / "customers" / "**" / "*.parquet"))
    orders_path = _sql_literal(str(generated_dir / "staging" / "orders" / "orders_seed.parquet"))
    events_glob = _sql_literal(str(generated_dir / "landing" / "order_events" / "*.jsonl"))

    conn = duckdb.connect(":memory:")
    try:
        cursor = conn.execute(
            f"""
            WITH event_agg AS (
                SELECT
                    order_id,
                    count(*) AS event_count,
                    count(*) FILTER (WHERE event_type = 'support_ticket_opened') AS support_tickets
                FROM read_json_auto('{events_glob}')
                GROUP BY order_id
            )
            SELECT
                c.country,
                c.segment,
                count(DISTINCT c.customer_id) AS active_customers,
                count(o.order_id) AS total_orders,
                round(sum(o.amount_eur), 2) AS total_spend_eur,
                coalesce(sum(e.event_count), 0)::BIGINT AS total_events,
                coalesce(sum(e.support_tickets), 0)::BIGINT AS support_escalations
            FROM read_parquet('{customers_glob}', hive_partitioning = true) AS c
            JOIN read_parquet('{orders_path}') AS o
              ON c.customer_id = o.customer_id
            LEFT JOIN event_agg AS e
              ON o.order_id = e.order_id
            GROUP BY c.country, c.segment
            ORDER BY total_spend_eur DESC
            """
        )
        columns = [desc[0] for desc in cursor.description]
        return [dict(zip(columns, row, strict=True)) for row in cursor.fetchall()]
    finally:
        conn.close()


def exchange_databricks_oauth_token(host: str, client_id: str, client_secret: str) -> str:
    """Exchange a Databricks Service Principal OAuth2 secret for a short-lived access token."""
    base_url = host.strip().rstrip("/")
    if not base_url.startswith("https://"):
        raise ValueError("DATABRICKS_HOST must start with 'https://'.")
    token_url = f"{base_url}/oidc/v1/token"
    basic_auth = base64.b64encode(f"{client_id}:{client_secret}".encode()).decode("ascii")
    body = urllib.parse.urlencode(
        {"grant_type": "client_credentials", "scope": "all-apis"}
    ).encode()
    req = urllib.request.Request(
        token_url,
        data=body,
        headers={
            "Authorization": f"Basic {basic_auth}",
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        payload = json.loads(resp.read().decode())
    token = payload.get("access_token")
    if not isinstance(token, str) or not token:
        raise RuntimeError("Databricks OIDC response did not contain an access_token.")
    return token


def ingest_sales_bronze_to_uc(
    generated_dir: Path,
    endpoint: str,
    token: str,
    aws_region: str = "eu-west-1",
    catalog: str = "sales_domain",
    schema: str = "bronze",
    insert_only: bool = False,
    extension_dir: str | None = None,
) -> dict[str, int]:
    """Ingest local Sales Bronze datasets directly into Unity Catalog via vended S3 credentials."""
    raw_csv = generated_dir / "raw" / "raw_customers.csv"
    orders_parquet = generated_dir / "staging" / "orders" / "orders_seed.parquet"

    customers_sql = clean_customers_sql(raw_csv, include_ingested_at=True)
    orders_sql = clean_orders_sql(orders_parquet)

    endpoint_sql = _sql_literal(endpoint.rstrip("/"))
    token_sql = _sql_literal(token)
    region_sql = _sql_literal(aws_region)
    catalog_sql = _sql_literal(catalog)

    connect_config: dict[str, str | bool | int | float | list[str]] = {
        "custom_user_agent": "databricks-aws-mesh-poc/1.0"
    }
    if extension_dir:
        connect_config["extension_directory"] = extension_dir

    conn = duckdb.connect(":memory:", config=connect_config)
    try:
        for ext in ("httpfs", "delta", "uc_catalog"):
            try:
                conn.execute(f"LOAD {ext};")
            except duckdb.IOException:
                conn.execute(f"INSTALL {ext}; LOAD {ext};")

        conn.execute(
            f"""
            CREATE SECRET uc_secret (
                TYPE unity_catalog,
                TOKEN '{token_sql}',
                ENDPOINT '{endpoint_sql}',
                AWS_REGION '{region_sql}'
            );
            """
        )
        conn.execute(f"ATTACH '{catalog_sql}' AS uc_sales (TYPE unity_catalog, SECRET uc_secret);")

        tables = (
            ("customers_raw", customers_sql),
            ("orders_raw", orders_sql),
        )
        counts: dict[str, int] = {}
        for table_name, select_sql in tables:
            fqn = f'uc_sales."{schema}"."{table_name}"'
            if insert_only:
                conn.execute(f"INSERT INTO {fqn} {select_sql};")
            else:
                conn.execute(f"CREATE TABLE {fqn} AS {select_sql};")
            row = conn.execute(f"SELECT count(*) FROM {fqn};").fetchone()
            counts[table_name] = int(row[0]) if row is not None else 0

        return counts
    finally:
        conn.close()

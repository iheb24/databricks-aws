"""Command-line entrypoint for synthetic dataset generation and local DuckDB prep."""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

from mesh_poc.config import DatasetConfig
from mesh_poc.datagen import generate_all
from mesh_poc.duckdb_prep import (
    exchange_databricks_oauth_token,
    ingest_sales_bronze_to_uc,
    prepare_customers_hive_parquet,
    preview_local_mesh_join,
)


def _format_table(rows: list[dict[str, object]]) -> str:
    if not rows:
        return "(no rows)"
    headers = list(rows[0].keys())
    widths = {h: max(len(h), *(len(str(row[h])) for row in rows)) for h in headers}
    sep = "+-" + "-+-".join("-" * widths[h] for h in headers) + "-+"
    header_line = "| " + " | ".join(h.ljust(widths[h]) for h in headers) + " |"
    body_lines = [
        "| " + " | ".join(str(row[h]).ljust(widths[h]) for h in headers) + " |" for row in rows
    ]
    return "\n".join([sep, header_line, sep, *body_lines, sep])


def build_parser() -> argparse.ArgumentParser:
    """Construct the CLI argument parser."""
    parser = argparse.ArgumentParser(
        prog="mesh-poc",
        description="Synthetic dataset & DuckDB bronze prep for the Databricks-AWS mesh PoC.",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=Path("data/generated"),
        help="Target directory for generated datasets (default: data/generated).",
    )
    parser.add_argument("--seed", type=int, default=42, help="Deterministic RNG seed.")

    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("generate", help="Generate raw CSV, orders Parquet, and JSONL events.")

    prep_parser = subparsers.add_parser(
        "prep-duckdb",
        help="Clean and Hive-partition raw customers CSV using DuckDB.",
    )
    prep_parser.add_argument(
        "--s3-target",
        type=str,
        default=None,
        help="Optional S3 URI (e.g., s3://bucket/hive/customers/) to copy directly via httpfs.",
    )

    subparsers.add_parser("preview", help="Run the 3-way mesh join locally in DuckDB.")
    ingest_parser = subparsers.add_parser(
        "ingest-uc",
        help="Write local Sales Bronze tables straight into Unity Catalog via DuckDB vended creds.",
    )
    ingest_parser.add_argument(
        "--catalog",
        type=str,
        default="sales_domain",
        help="Target Unity Catalog name (default: sales_domain).",
    )
    ingest_parser.add_argument(
        "--schema",
        type=str,
        default="bronze",
        help="Target Unity Catalog schema name (default: bronze).",
    )
    ingest_parser.add_argument(
        "--insert-only",
        action="store_true",
        help="Insert into pre-created empty Delta tables instead of CTAS.",
    )
    ecs_parser = subparsers.add_parser(
        "run-ecs-ingest",
        help="Container entrypoint: generate data and ingest Sales Bronze into UC.",
    )
    ecs_parser.add_argument(
        "--catalog",
        type=str,
        default=os.environ.get("UC_CATALOG", "sales_domain"),
        help="Target Unity Catalog name (default: UC_CATALOG or sales_domain).",
    )
    ecs_parser.add_argument(
        "--schema",
        type=str,
        default=os.environ.get("UC_SCHEMA", "bronze"),
        help="Target Unity Catalog schema name (default: UC_SCHEMA or bronze).",
    )
    subparsers.add_parser(
        "run-local",
        help="Generate datasets, run DuckDB bronze prep, and print the Gold mesh preview.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    """Execute the requested CLI subcommand."""
    args = build_parser().parse_args(argv)
    output_dir = args.output_dir
    if args.command == "run-ecs-ingest" and os.environ.get("MESH_OUTPUT_DIR"):
        output_dir = Path(os.environ["MESH_OUTPUT_DIR"])
    cfg = DatasetConfig(seed=args.seed, output_dir=output_dir)

    if args.command in {"generate", "run-local", "run-ecs-ingest"}:
        summary = generate_all(cfg)
        print(
            f"[generate] raw_customers={summary.raw_customer_rows} "
            f"orders={summary.orders_rows} events={summary.events_rows} "
            f"batches={len(summary.event_files)}"
        )

    if args.command in {"prep-duckdb", "run-local"}:
        s3_target = getattr(args, "s3_target", None)
        metrics = prepare_customers_hive_parquet(
            raw_csv=cfg.raw_customers_csv,
            output_hive_dir=cfg.hive_customers_dir,
            s3_target_uri=s3_target,
        )
        print(
            f"[duckdb] read={metrics.raw_rows_read} clean={metrics.clean_rows_written} "
            f"dropped_or_deduped={metrics.dropped_or_deduped_rows} "
            f"partitions={','.join(metrics.partition_countries)}"
        )

    if args.command in {"preview", "run-local"}:
        preview_rows = preview_local_mesh_join(cfg.output_dir)
        print("\n[preview] 3-way Gold mesh join (customers_hive + orders + order_events):")
        print(_format_table(preview_rows))

    if args.command in {"ingest-uc", "run-ecs-ingest"}:
        endpoint = os.environ.get("DATABRICKS_HOST", "").strip()
        region = os.environ.get("AWS_REGION", "eu-west-1").strip() or "eu-west-1"
        ext_dir = os.environ.get("DUCKDB_EXTENSION_DIR", "").strip() or None

        if args.command == "ingest-uc":
            token = os.environ.get("DATABRICKS_UC_TOKEN", "").strip()
            if not token or not endpoint:
                print(
                    "DATABRICKS_UC_TOKEN and DATABRICKS_HOST environment variables are required.",
                    file=sys.stderr,
                )
                return 1
            insert_only = bool(args.insert_only)
        else:
            client_id = os.environ.get("DATABRICKS_SP_CLIENT_ID", "").strip()
            client_secret = os.environ.get("DATABRICKS_SP_CLIENT_SECRET", "").strip()
            if not endpoint or not client_id or not client_secret:
                print(
                    "DATABRICKS_HOST, DATABRICKS_SP_CLIENT_ID, and DATABRICKS_SP_CLIENT_SECRET "
                    "environment variables are required.",
                    file=sys.stderr,
                )
                return 1
            token = exchange_databricks_oauth_token(endpoint, client_id, client_secret)
            insert_only = True

        counts = ingest_sales_bronze_to_uc(
            generated_dir=cfg.output_dir,
            endpoint=endpoint,
            token=token,
            aws_region=region,
            catalog=args.catalog,
            schema=args.schema,
            insert_only=insert_only,
            extension_dir=ext_dir,
        )
        print(
            "[duckdb-uc] vended-write complete: "
            f"{args.catalog}.{args.schema}.customers_raw={counts['customers_raw']} "
            f"{args.catalog}.{args.schema}.orders_raw={counts['orders_raw']}"
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

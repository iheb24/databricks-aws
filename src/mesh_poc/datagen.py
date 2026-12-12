"""Deterministic synthetic dataset generator spanning customers, orders, and events."""

from __future__ import annotations

import csv
import json
import random
import uuid
from datetime import UTC, date, datetime, timedelta
from pathlib import Path

import duckdb

from mesh_poc.config import DatasetConfig, GenerationSummary

_EVENT_NAMESPACE = uuid.UUID("7f3f9f60-8d9e-4c4b-9e87-1234567890ab")

_FIRST_NAMES = (
    "Amina",
    "Lucas",
    "Sofia",
    "Noah",
    "Lina",
    "Matteo",
    "Chloe",
    "Youssef",
    "Emma",
    "Hugo",
    "Nadia",
    "Liam",
    "Ines",
    "Julian",
    "Clara",
    "Karim",
)

_LAST_NAMES = (
    "Martin",
    "Schmidt",
    "De Vries",
    "Bennett",
    "Garcia",
    "Benali",
    "Dubois",
    "Weber",
    "Bakker",
    "Taylor",
    "Fernandez",
    "Moreau",
    "Keller",
    "Haddad",
    "Miller",
    "Lefevre",
)

_COUNTRIES: tuple[tuple[str, float, str], ...] = (
    ("FR", 0.25, "+33"),
    ("DE", 0.22, "+49"),
    ("NL", 0.15, "+31"),
    ("GB", 0.15, "+44"),
    ("ES", 0.13, "+34"),
    ("US", 0.10, "+1"),
)

_SEGMENTS: tuple[tuple[str, float, float], ...] = (
    ("ENTERPRISE", 0.18, 2.8),
    ("MID_MARKET", 0.34, 1.5),
    ("SMB", 0.48, 0.8),
)

_PRODUCT_LINES = ("LAKEHOUSE_CORE", "AI_GATEWAY", "MESH_CONNECT", "STREAM_SYNC")
_CURRENCIES = {"FR": "EUR", "DE": "EUR", "NL": "EUR", "ES": "EUR", "GB": "GBP", "US": "USD"}
_ORDER_STATUSES = ("COMPLETED", "COMPLETED", "COMPLETED", "SHIPPED", "PROCESSING", "REFUNDED")
_EVENT_TYPES = (
    "order_created",
    "payment_authorized",
    "shipment_dispatched",
    "invoice_viewed",
    "support_ticket_opened",
)
_CHANNELS = ("web_portal", "api_sdk", "partner_cli", "mobile_app")
_DOMAINS = ("acme-cloud.io", "nordicdata.eu", "euroretail.de", "meshcorp.co.uk", "nova-ai.fr")
_PROMOS = ("SUMMIT26", "MESH10", "ZERO_ETL", None, None, None)


def _weighted_choice[T](rng: random.Random, options: tuple[T, ...], weights: list[float]) -> T:
    return rng.choices(options, weights=weights, k=1)[0]


def generate_customers_csv(
    cfg: DatasetConfig,
    rng: random.Random,
) -> tuple[int, dict[int, tuple[str, str]]]:
    """Write raw_customers.csv with valid customers plus intentional dirty/duplicate rows."""
    cfg.raw_customers_csv.parent.mkdir(parents=True, exist_ok=True)
    countries = tuple(c[0] for c in _COUNTRIES)
    country_weights = [c[1] for c in _COUNTRIES]
    dial_map = {c[0]: c[2] for c in _COUNTRIES}
    segments = tuple(s[0] for s in _SEGMENTS)
    segment_weights = [s[1] for s in _SEGMENTS]

    base_signup = date(2024, 1, 1)
    customer_meta: dict[int, tuple[str, str]] = {}
    rows: list[list[str]] = []

    for idx in range(cfg.valid_customers):
        cid = 1001 + idx
        first = rng.choice(_FIRST_NAMES)
        last = rng.choice(_LAST_NAMES)
        full_name = f"{first} {last}"
        country = _weighted_choice(rng, countries, country_weights)
        segment = _weighted_choice(rng, segments, segment_weights)
        signup = base_signup + timedelta(days=rng.randint(0, 1020))

        domain = rng.choice(_DOMAINS)
        clean_email = f"{first.lower()}.{last.lower().replace(' ', '')}.{cid}@{domain}"
        raw_email = (
            f"  {clean_email.upper()} "
            if idx % 5 == 0
            else (f" {clean_email.capitalize()}" if idx % 3 == 0 else clean_email)
        )
        raw_phone = f" {dial_map[country]}-6{rng.randint(10000000, 99999999)} "
        customer_meta[cid] = (country, segment)
        rows.append(
            [
                str(cid),
                full_name,
                raw_email,
                raw_phone,
                segment,
                country,
                signup.isoformat(),
            ]
        )

    null_rows = min(15, cfg.dirty_customer_rows)
    dup_rows = max(0, cfg.dirty_customer_rows - null_rows)

    for idx in range(null_rows):
        rows.append(
            [
                "",
                f"Orphan Prospect {idx}",
                f"  invalid.{idx}@example.invalid ",
                " +00-000000000 ",
                "SMB",
                "FR",
                "2026-01-15",
            ]
        )

    for idx in range(dup_rows):
        dup_cid = 1001 + idx * 17
        country, segment = customer_meta[dup_cid]
        rows.append(
            [
                str(dup_cid),
                "Duplicate Sync Record",
                f"  DUPLICATE.{dup_cid}@ACME-CLOUD.IO  ",
                f" {dial_map[country]}-699999999 ",
                segment,
                country,
                "2026-11-15",
            ]
        )

    rng.shuffle(rows)
    with cfg.raw_customers_csv.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(
            ["customer_id", "full_name", "email", "phone", "segment", "country", "signup_date"]
        )
        writer.writerows(rows)

    return len(rows), customer_meta


def generate_orders_parquet(
    cfg: DatasetConfig,
    rng: random.Random,
    customer_meta: dict[int, tuple[str, str]],
) -> list[tuple[int, int, datetime]]:
    """Write deterministic orders_seed.parquet referencing valid customer IDs."""
    cfg.orders_parquet.parent.mkdir(parents=True, exist_ok=True)
    cids = list(customer_meta.keys())
    spend_multiplier = {s[0]: s[2] for s in _SEGMENTS}
    cid_weights = [spend_multiplier[customer_meta[cid][1]] for cid in cids]

    base_ts = datetime(2025, 1, 1, 8, 0, 0, tzinfo=UTC)
    order_records: list[tuple[int, int, str, str, float, str, datetime]] = []
    event_refs: list[tuple[int, int, datetime]] = []

    for idx in range(cfg.orders_count):
        order_id = 50001 + idx
        cid = rng.choices(cids, weights=cid_weights, k=1)[0]
        country, segment = customer_meta[cid]
        product_line = rng.choice(_PRODUCT_LINES)
        currency = _CURRENCIES[country]
        base_amount = rng.uniform(120.0, 2400.0) * spend_multiplier[segment]
        amount_eur = round(base_amount, 2)
        status = rng.choice(_ORDER_STATUSES)
        order_ts = base_ts + timedelta(
            days=rng.randint(0, 680),
            hours=rng.randint(0, 23),
            minutes=rng.randint(0, 59),
        )
        order_records.append((order_id, cid, product_line, currency, amount_eur, status, order_ts))
        event_refs.append((order_id, cid, order_ts))

    conn = duckdb.connect(":memory:")
    try:
        conn.execute(
            """
            CREATE TABLE orders_seed (
                order_id BIGINT,
                customer_id BIGINT,
                product_line VARCHAR,
                currency VARCHAR,
                amount_eur DOUBLE,
                order_status VARCHAR,
                order_ts TIMESTAMP
            )
            """
        )
        conn.executemany(
            "INSERT INTO orders_seed VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                (oid, cid, pl, cur, amt, st, ts.replace(tzinfo=None))
                for oid, cid, pl, cur, amt, st, ts in order_records
            ],
        )
        target_sql = str(cfg.orders_parquet).replace("'", "''")
        conn.execute(f"COPY orders_seed TO '{target_sql}' (FORMAT PARQUET)")
    finally:
        conn.close()

    return event_refs


def generate_order_events_jsonl(
    cfg: DatasetConfig,
    rng: random.Random,
    order_refs: list[tuple[int, int, datetime]],
) -> list[Path]:
    """Write nested JSONL event batches for Auto Loader + Iceberg v3 VARIANT ingestion."""
    cfg.order_events_dir.mkdir(parents=True, exist_ok=True)
    batch_size = cfg.events_count // cfg.event_batches
    remainder = cfg.events_count % cfg.event_batches
    written_files: list[Path] = []
    global_idx = 0

    for batch_num in range(1, cfg.event_batches + 1):
        count_for_batch = batch_size + (1 if batch_num <= remainder else 0)
        batch_path = cfg.order_events_dir / f"events_batch_{batch_num:02d}.jsonl"
        with batch_path.open("w", encoding="utf-8") as handle:
            for _ in range(count_for_batch):
                global_idx += 1
                order_id, customer_id, order_ts = rng.choice(order_refs)
                event_ts = order_ts + timedelta(minutes=rng.randint(1, 720))
                event_type = rng.choice(_EVENT_TYPES)
                payload = {
                    "event_id": str(uuid.uuid5(_EVENT_NAMESPACE, f"evt-{global_idx}")),
                    "order_id": order_id,
                    "customer_id": customer_id,
                    "event_type": event_type,
                    "channel": rng.choice(_CHANNELS),
                    "event_ts": event_ts.strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "metadata": {
                        "ip_region": rng.choice(("eu-west", "eu-central", "uk-south", "us-east")),
                        "latency_ms": rng.randint(14, 380),
                        "sdk_version": rng.choice(("2.1.0", "2.2.0", "2.3.1")),
                        "promo_code": rng.choice(_PROMOS),
                    },
                }
                handle.write(json.dumps(payload) + "\n")
        written_files.append(batch_path)

    return written_files


def generate_all(cfg: DatasetConfig) -> GenerationSummary:
    """Generate the complete deterministic synthetic dataset."""
    rng = random.Random(cfg.seed)
    raw_customer_rows, customer_meta = generate_customers_csv(cfg, rng)
    order_refs = generate_orders_parquet(cfg, rng, customer_meta)
    event_files = generate_order_events_jsonl(cfg, rng, order_refs)

    return GenerationSummary(
        raw_customer_rows=raw_customer_rows,
        valid_customer_ids=len(customer_meta),
        orders_rows=len(order_refs),
        events_rows=cfg.events_count,
        event_files=event_files,
        raw_customers_csv=cfg.raw_customers_csv,
        orders_parquet=cfg.orders_parquet,
    )

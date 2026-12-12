"""Unit tests for synthetic data generation."""

from __future__ import annotations

import csv
import json
from pathlib import Path

import duckdb

from mesh_poc.config import DatasetConfig
from mesh_poc.datagen import generate_all


def test_generate_all_counts_and_determinism(tmp_path: Path) -> None:
    """Verify exact row counts, file structure, foreign keys, and determinism."""
    dir_a = tmp_path / "run_a"
    dir_b = tmp_path / "run_b"

    summary_a = generate_all(DatasetConfig(seed=42, output_dir=dir_a))
    summary_b = generate_all(DatasetConfig(seed=42, output_dir=dir_b))

    assert summary_a.raw_customer_rows == 1225
    assert summary_a.valid_customer_ids == 1200
    assert summary_a.orders_rows == 1800
    assert summary_a.events_rows == 2000
    assert len(summary_a.event_files) == 4

    assert summary_a.raw_customers_csv.read_text(
        encoding="utf-8"
    ) == summary_b.raw_customers_csv.read_text(encoding="utf-8")

    with summary_a.raw_customers_csv.open("r", encoding="utf-8") as handle:
        reader = csv.DictReader(handle)
        raw_rows = list(reader)
    assert len(raw_rows) == 1225
    valid_cids = {int(r["customer_id"]) for r in raw_rows if r["customer_id"].strip()}
    assert len(valid_cids) == 1200

    conn = duckdb.connect(":memory:")
    try:
        orders_rows = conn.execute(
            f"SELECT order_id, customer_id FROM read_parquet('{summary_a.orders_parquet}')"
        ).fetchall()
    finally:
        conn.close()

    assert len(orders_rows) == 1800
    order_ids = {int(row[0]) for row in orders_rows}
    order_cids = {int(row[1]) for row in orders_rows}
    assert order_cids.issubset(valid_cids)

    total_events = 0
    for batch_file in summary_a.event_files:
        lines = batch_file.read_text(encoding="utf-8").splitlines()
        assert len(lines) == 500
        for line in lines:
            event = json.loads(line)
            assert int(event["order_id"]) in order_ids
            assert int(event["customer_id"]) in valid_cids
            assert "latency_ms" in event["metadata"]
            total_events += 1
    assert total_events == 2000

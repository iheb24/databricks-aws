"""Unit tests for DuckDB bronze cleaning and local mesh preview."""

from __future__ import annotations

import base64
import io
import json
import urllib.request
from pathlib import Path

import duckdb
import pytest

from mesh_poc.cli import main as cli_main
from mesh_poc.config import DatasetConfig
from mesh_poc.datagen import generate_all
from mesh_poc.duckdb_prep import (
    clean_customers_sql,
    clean_orders_sql,
    exchange_databricks_oauth_token,
    prepare_customers_hive_parquet,
    preview_local_mesh_join,
)


def test_duckdb_prep_cleans_and_partitions(tmp_path: Path) -> None:
    """Verify DuckDB drops nulls/duplicates, normalizes email/phone, and partitions by country."""
    cfg = DatasetConfig(seed=42, output_dir=tmp_path)
    generate_all(cfg)

    metrics = prepare_customers_hive_parquet(
        raw_csv=cfg.raw_customers_csv,
        output_hive_dir=cfg.hive_customers_dir,
    )

    assert metrics.raw_rows_read == 1225
    assert metrics.clean_rows_written == 1200
    assert metrics.dropped_or_deduped_rows == 25
    assert sorted(metrics.partition_countries) == ["DE", "ES", "FR", "GB", "NL", "US"]

    hive_glob = str(cfg.hive_customers_dir / "**" / "*.parquet")
    conn = duckdb.connect(":memory:")
    try:
        bad_emails = conn.execute(
            f"""
            SELECT count(*)
            FROM read_parquet('{hive_glob}', hive_partitioning = true)
            WHERE email != lower(trim(email)) OR phone != trim(phone)
            """
        ).fetchone()
        assert bad_emails is not None and bad_emails[0] == 0
    finally:
        conn.close()


def test_preview_local_mesh_join_and_cli(tmp_path: Path) -> None:
    """Verify the 3-way DuckDB mesh preview aggregates all 1,800 orders and CLI exits 0."""
    exit_code = cli_main(["--output-dir", str(tmp_path), "run-local"])
    assert exit_code == 0

    rows = preview_local_mesh_join(tmp_path)
    assert len(rows) > 0
    total_orders = sum(int(str(r["total_orders"])) for r in rows)
    total_events = sum(int(str(r["total_events"])) for r in rows)
    assert total_orders == 1800
    assert total_events == 2000


def test_uc_bronze_queries_use_delta_safe_types(tmp_path: Path) -> None:
    """Verify UC ingest projections cast cleanly without HUGEINT or unsigned integer types."""
    cfg = DatasetConfig(seed=42, output_dir=tmp_path)
    generate_all(cfg)

    conn = duckdb.connect(":memory:")
    try:
        for sql in (
            clean_customers_sql(cfg.raw_customers_csv, include_ingested_at=True),
            clean_orders_sql(cfg.orders_parquet),
        ):
            rows = conn.execute(f"DESCRIBE ({sql})").fetchall()
            types = {str(r[1]).upper() for r in rows}
            assert not any("HUGEINT" in t or t.startswith("U") for t in types), types
    finally:
        conn.close()


def test_exchange_databricks_oauth_token_mocked(monkeypatch: pytest.MonkeyPatch) -> None:
    """Verify OAuth2 client_credentials exchange sends Basic auth and extracts access_token."""
    captured: dict[str, object] = {}

    class _FakeResp(io.BytesIO):
        def __enter__(self) -> _FakeResp:
            return self

        def __exit__(self, *args: object) -> None:
            self.close()

    def _fake_urlopen(req: urllib.request.Request, timeout: int = 30) -> _FakeResp:
        captured["url"] = req.full_url
        captured["auth"] = req.get_header("Authorization")
        captured["body"] = req.data
        captured["timeout"] = timeout
        return _FakeResp(json.dumps({"access_token": "tok_test_123"}).encode("utf-8"))

    monkeypatch.setattr(urllib.request, "urlopen", _fake_urlopen)
    tok = exchange_databricks_oauth_token("https://dbc-example.cloud.databricks.com/", "cid", "sec")

    expected_auth = "Basic " + base64.b64encode(b"cid:sec").decode("ascii")
    assert tok == "tok_test_123"
    assert captured["url"] == "https://dbc-example.cloud.databricks.com/oidc/v1/token"
    assert captured["auth"] == expected_auth
    assert captured["body"] == b"grant_type=client_credentials&scope=all-apis"

"""Configuration and typed result models for synthetic data generation and DuckDB prep."""

from pathlib import Path

from pydantic import BaseModel, ConfigDict, Field


class DatasetConfig(BaseModel):
    """Deterministic configuration for synthetic mesh datasets."""

    model_config = ConfigDict(frozen=True)

    seed: int = 42
    valid_customers: int = Field(default=1200, ge=10)
    dirty_customer_rows: int = Field(default=25, ge=0)
    orders_count: int = Field(default=1800, ge=10)
    events_count: int = Field(default=2000, ge=10)
    event_batches: int = Field(default=4, ge=1)
    output_dir: Path = Path("data/generated")

    @property
    def raw_customers_csv(self) -> Path:
        """Return path to raw dirty customer CSV."""
        return self.output_dir / "raw" / "raw_customers.csv"

    @property
    def hive_customers_dir(self) -> Path:
        """Return path to Hive-partitioned customer Parquet output."""
        return self.output_dir / "hive" / "customers"

    @property
    def orders_parquet(self) -> Path:
        """Return path to generated Iceberg-seed orders Parquet file."""
        return self.output_dir / "staging" / "orders" / "orders_seed.parquet"

    @property
    def order_events_dir(self) -> Path:
        """Return path to Auto Loader JSONL landing directory."""
        return self.output_dir / "landing" / "order_events"


class GenerationSummary(BaseModel):
    """Counts and artifact locations produced by synthetic generation."""

    model_config = ConfigDict(frozen=True)

    raw_customer_rows: int
    valid_customer_ids: int
    orders_rows: int
    events_rows: int
    event_files: list[Path]
    raw_customers_csv: Path
    orders_parquet: Path


class PrepMetrics(BaseModel):
    """Metrics from DuckDB bronze cleaning and partitioning."""

    model_config = ConfigDict(frozen=True)

    raw_rows_read: int
    clean_rows_written: int
    dropped_or_deduped_rows: int
    partition_countries: list[str]
    output_dir: Path

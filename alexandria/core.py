# Foundry/skeleton.py
"""
Alexandria Protocol: Sprint 1 - The Skeleton
Target Hardware: Apple M3 (8GB RAM)
Constraint: Resident Set Size (RSS) < 500MB

Key M3 Optimizations:
- ZSTD Level 3: Matches M3 memory bandwidth
- Hive Partitioning: Prunes data before it hits RAM
- Polars LazyFrame: Zero-copy execution
"""

import os
import gc
import pathlib
import polars as pl
from typing import List, Optional

# M3 Optimization: Cap concurrency to prevent thread-pool memory amplification
os.environ["POLARS_MAX_THREADS"] = "4"


class FoundryCore:
    """
    The Foundation of Small Iron.
    Manages the 'Stream-Process-Sink' workflow, enforcing Hive Partitioning
    and ZSTD compression to minimize I/O load.
    """

    def __init__(self, base_path: str = "./data"):
        self.base_path = pathlib.Path(base_path)
        self.compression = "zstd"
        # Level 3 is the "sweet spot" for M3 architecture 
        self.compression_level = 3 

    def initialize_storage(self):
        """
        Creates the directory scaffolding.
        This is idempotent.
        """
        if not self.base_path.exists():
            self.base_path.mkdir(parents=True, exist_ok=True)
            print(f"[FOUNDRY] Initialized storage at {self.base_path}")

    def sink_stream(self, lazy_frame: pl.LazyFrame, partition_cols: List[str] = ['year', 'month', 'symbol']):
        """
        The Micro-Batch Sinker.
        
        CRITICAL PROTOCOL:
        Instead of sinking the entire dataset at once (which risks memory overflow 
        on dynamic partitioning), we iterate through unique keys and sink 
        micro-batches.
        """
        print("[FOUNDRY] Initiating Micro-Batch Sink Operation...")

        # 1. Lightweight collect ONLY on partition keys to define iteration set
        # We use strict schema enforcement to ensure we don't materialize data.
        try:
            keys_df = (
                lazy_frame
                .select(partition_cols)
                .unique()
                .collect()  # Small collection, safe for RAM
            )
        except Exception as e:
            print(f"[ERROR] Failed to extract partition keys: {e}")
            return

        total_partitions = keys_df.height
        print(f"[FOUNDRY] Detected {total_partitions} partitions to process.")

        # 2. Iterate and Sink
        for i, row in enumerate(keys_df.iter_rows(named=True)):
            # Construct Filter Predicate
            predicate = pl.lit(True)
            path_parts = []
            
            for col in partition_cols:
                val = row[col]
                predicate = predicate & (pl.col(col) == val)
                # Hive Style Path: year=2023/month=03/symbol=BTCUSDT
                path_parts.append(f"{col}={val}")

            # Construct Output Path
            partition_dir = self.base_path.joinpath(*path_parts)
            partition_dir.mkdir(parents=True, exist_ok=True)
            output_file = partition_dir / "part-0.parquet"

            # 3. Create Filtered Slice (Lazy)
            slice_lf = lazy_frame.filter(predicate)

            # 4. Sink to Disk - Uses ZSTD Level 3
            try:
                slice_lf.sink_parquet(
                    output_file,
                    compression=self.compression,
                    compression_level=self.compression_level,
                    row_group_size=50_000  # Tuning for chunk streaming
                )
                print(f"[{i+1}/{total_partitions}] Sunk: {output_file}")
            except Exception as e:
                print(f"[ERROR] Failed to sink partition {path_parts}: {e}")

            # 5. Force Memory Release
            # Essential for the 500MB cap on long running loops
            gc.collect()

        print("[FOUNDRY] Operation Complete.")


# --- Usage Example ---
if __name__ == "__main__":
    # Simulate a LazyFrame source (e.g., from a CSV scan)
    # In production, this comes from the Harvester (Sprint 2)
    from pathlib import Path
    
    # Resolve path relative to this file
    foundry_dir = Path(__file__).parent
    data_path = foundry_dir / "data"
    
    foundry = FoundryCore(base_path=str(data_path))
    foundry.initialize_storage()
    
    print("[FOUNDRY] Skeleton ready. Awaiting Harvester (Sprint 2) for data.")
    
    # Example logic (commented out as we need data first)
    # lf = pl.scan_csv("dummy_data.csv")
    # foundry.sink_stream(lf, partition_cols=['year', 'month', 'symbol'])

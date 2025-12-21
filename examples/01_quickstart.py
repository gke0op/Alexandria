"""
Alexandria Quickstart Example
=============================
Load and explore the included BTC sample data.
"""

import polars as pl
from pathlib import Path

# Find data directory
data_dir = Path(__file__).parent.parent / "data"
btc_file = data_dir / "BTCUSDT-1m-2024.parquet"

# Load data
print("Loading BTC 2024 data...")
btc = pl.read_parquet(btc_file)

print(f"""
Alexandria Data Summary
=======================
Rows:      {btc.height:,}
Columns:   {btc.columns}
Date Range: 2024-01-01 to 2024-12-31

Sample Data:
""")
print(btc.head(10))

# Basic statistics
print(f"""
Price Statistics:
-----------------
Min Close:  ${btc['close'].min():,.2f}
Max Close:  ${btc['close'].max():,.2f}
Mean Close: ${btc['close'].mean():,.2f}
""")

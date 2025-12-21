"""
Download More Data Example
==========================
Download BTC data from Binance using Sniper Mode.
"""

import sys
sys.path.insert(0, str(Path(__file__).parent.parent))

from alexandria import SniperDownloader, BytesStreamAdapter, FoundryCore, GapRepair
import polars as pl
from pathlib import Path

# Configuration
SYMBOL = "BTCUSDT"
YEAR = 2023
MONTH = 1
BASE_URL = "https://data.binance.vision/data/spot/monthly/klines"

def download_month(year: int, month: int):
    """Download one month of BTC data."""
    
    sniper = SniperDownloader()
    
    # Construct URL
    filename = f"{SYMBOL}-1m-{year}-{month:02d}.zip"
    url = f"{BASE_URL}/{SYMBOL}/1m/{filename}"
    target_csv = filename.replace(".zip", ".csv")
    
    print(f"Downloading {SYMBOL} {year}-{month:02d}...")
    
    # Sniper acquisition (only downloads what we need)
    offset, size = sniper.fetch_zip_metadata(url, target_csv)
    stream = sniper.stream_target_file(url, offset, size)
    adapter = BytesStreamAdapter(stream)
    
    # Parse CSV
    df = pl.read_csv(
        adapter,
        has_header=False,
        new_columns=["open_time", "open", "high", "low", "close", "volume",
                     "close_time", "quote_vol", "trades", "buy_base", "buy_quote", "ignore"],
        truncate_ragged_lines=True
    )
    
    # Clean up
    df = df.select(["open_time", "open", "high", "low", "close", "volume"])
    df = df.with_columns([
        pl.col("open_time").cast(pl.Int64),
        pl.col("open").cast(pl.Float64),
        pl.col("high").cast(pl.Float64),
        pl.col("low").cast(pl.Float64),
        pl.col("close").cast(pl.Float64),
        pl.col("volume").cast(pl.Float64),
    ])
    
    print(f"Downloaded {df.height:,} candles")
    return df


if __name__ == "__main__":
    df = download_month(2023, 1)
    print(df.head())

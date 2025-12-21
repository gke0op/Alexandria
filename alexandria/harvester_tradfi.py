# Foundry/harvester_tradfi.py
"""
Alexandria Protocol: TradFi Harvester
Target: Stock Indices (NASDAQ 100, S&P 500, DAX, etc.)
Source: HistData.com via `histdata` Python package

Usage:
    from Foundry.harvester_tradfi import TradFiHarvester
    harvester = TradFiHarvester()
    df = harvester.download_month("NSXUSD", 2024, 1)
"""

import os
import gc
import tempfile
import zipfile
import polars as pl
import pandas as pd
from pathlib import Path
from typing import Optional, List, Tuple
from datetime import datetime

# HistData API
from histdata import download_hist_data as dl
from histdata.api import Platform as P, TimeFrame as TF


class TradFiHarvester:
    """
    Harvester for Traditional Finance data (Stock Indices, FX, Commodities).
    Uses HistData.com as the data source.
    """
    
    # Symbol mapping: Common names → HistData pair codes
    SYMBOL_MAP = {
        # Indices
        'US100': 'nsxusd',      # NASDAQ 100
        'NASDAQ': 'nsxusd',
        'NSXUSD': 'nsxusd',
        'SPX': 'spxusd',        # S&P 500
        'SP500': 'spxusd',
        'SPXUSD': 'spxusd',
        'DAX': 'grxeur',        # DAX 30
        'GER40': 'grxeur',
        'GRXEUR': 'grxeur',
        'FTSE': 'ukxgbp',       # FTSE 100
        'UK100': 'ukxgbp',
        'UKXGBP': 'ukxgbp',
        'NIKKEI': 'jpxjpy',     # Nikkei 225
        'NKX': 'jpxjpy',
        'JPXJPY': 'jpxjpy',
        # Commodities
        'WTI': 'wtiusd',        # Crude Oil WTI
        'WTIUSD': 'wtiusd',
        'BRENT': 'bcousd',      # Brent Crude
        'BCOUSD': 'bcousd',
        # Major FX
        'EURUSD': 'eurusd',
        'GBPUSD': 'gbpusd',
        'USDJPY': 'usdjpy',
        'GOLD': 'xauusd',
        'XAUUSD': 'xauusd',
    }
    
    def __init__(self, cache_dir: Optional[str] = None):
        """
        Initialize the TradFi Harvester.
        
        Args:
            cache_dir: Directory to cache downloaded ZIPs. Default: temp dir
        """
        if cache_dir:
            self.cache_dir = Path(cache_dir)
            self.cache_dir.mkdir(parents=True, exist_ok=True)
        else:
            self.cache_dir = Path(tempfile.gettempdir()) / "alexandria_tradfi"
            self.cache_dir.mkdir(parents=True, exist_ok=True)
    
    def _resolve_symbol(self, symbol: str) -> str:
        """Resolve common symbol names to HistData pair codes."""
        key = symbol.upper().replace('/', '').replace('-', '')
        if key in self.SYMBOL_MAP:
            return self.SYMBOL_MAP[key]
        return symbol.lower()
    
    def download_month(self, symbol: str, year: int, month: int) -> Optional[pl.DataFrame]:
        """
        Download 1-minute data for a specific month.
        
        Args:
            symbol: Instrument symbol (e.g., 'US100', 'NSXUSD', 'SPX')
            year: Year (e.g., 2024)
            month: Month (1-12)
            
        Returns:
            Polars DataFrame with OHLCV data, or None if unavailable
        """
        pair = self._resolve_symbol(symbol)
        month_str = f"{month:02d}"
        current_year = datetime.now().year
        
        print(f"[TRADFI] Downloading {pair.upper()} {year}-{month_str}...")
        
        try:
            # HistData API quirk:
            # - Past years: use month=None to get full year, then filter
            # - Current year: use specific month number
            
            if year < current_year:
                # For past years, download full year if not cached
                cache_key = f"{pair}_{year}_full"
                year_cache = self.cache_dir / f"{cache_key}.parquet"
                
                if year_cache.exists():
                    # Load from cache and filter
                    df_full = pl.read_parquet(year_cache)
                else:
                    # Download full year
                    output = dl(
                        year=str(year), 
                        month=None,  # Full year for past years
                        pair=pair,
                        platform=P.GENERIC_ASCII,
                        time_frame=TF.ONE_MINUTE,
                        output_directory=str(self.cache_dir)
                    )
                    
                    if output is None:
                        print(f"[TRADFI] ⚠️ No data for {pair.upper()} {year}")
                        return None
                    
                    df_full = self._parse_zip(Path(output))
                    if df_full is not None:
                        # Cache the full year
                        df_full.write_parquet(year_cache)
                
                if df_full is None:
                    return None
                
                # Filter for requested month
                # open_time is in milliseconds, convert to datetime for filtering
                df_full = df_full.with_columns(
                    pl.from_epoch(pl.col("open_time"), time_unit="ms").alias("_dt")
                )
                df = df_full.filter(
                    (pl.col("_dt").dt.year() == year) & 
                    (pl.col("_dt").dt.month() == month)
                ).drop("_dt")
                
            else:
                # Current year - download specific month
                output = dl(
                    year=str(year), 
                    month=str(month),
                    pair=pair,
                    platform=P.GENERIC_ASCII,
                    time_frame=TF.ONE_MINUTE,
                    output_directory=str(self.cache_dir)
                )
                
                if output is None:
                    print(f"[TRADFI] ⚠️ No data for {pair.upper()} {year}-{month_str}")
                    return None
                
                df = self._parse_zip(Path(output))
            
            if df is not None and df.height > 0:
                print(f"[TRADFI] ✅ Downloaded {df.height:,} rows for {pair.upper()} {year}-{month_str}")
            else:
                print(f"[TRADFI] ⚠️ Empty data for {pair.upper()} {year}-{month_str}")
                return None
            
            return df
            
        except Exception as e:
            print(f"[TRADFI] ❌ Failed to download {pair.upper()} {year}-{month_str}: {e}")
            return None
    
    def _parse_zip(self, zip_path: Path) -> Optional[pl.DataFrame]:
        """
        Parse the downloaded ZIP file into a Polars DataFrame.
        
        HistData CSV format (GENERIC_ASCII):
        DateTime (YYYYMMDD HHMMSS), Open, High, Low, Close, Volume
        """
        try:
            with zipfile.ZipFile(zip_path, 'r') as z:
                # Find the CSV inside
                csv_files = [f for f in z.namelist() if f.endswith('.csv')]
                if not csv_files:
                    print(f"[TRADFI] ⚠️ No CSV found in {zip_path}")
                    return None
                
                # Read CSV
                with z.open(csv_files[0]) as csv_file:
                    # Read into pandas first (easier date parsing)
                    pdf = pd.read_csv(
                        csv_file,
                        header=None,
                        names=['datetime', 'open', 'high', 'low', 'close', 'volume'],
                        sep=';'  # HistData uses semicolon separator
                    )
                    
                    # Parse datetime: format is "20240101 000100" (YYYYMMDD HHMMSS)
                    pdf['datetime'] = pd.to_datetime(pdf['datetime'], format='%Y%m%d %H%M%S')
                    
                    # Convert to milliseconds timestamp (for consistency with crypto data)
                    pdf['open_time'] = (pdf['datetime'].astype('int64') // 10**6)
                    
                    # Convert to Polars
                    df = pl.DataFrame({
                        'open_time': pdf['open_time'].values,
                        'open': pdf['open'].values,
                        'high': pdf['high'].values,
                        'low': pdf['low'].values,
                        'close': pdf['close'].values,
                        'volume': pdf['volume'].values,
                    })
                    
                    return df
                    
        except Exception as e:
            print(f"[TRADFI] ❌ Failed to parse {zip_path}: {e}")
            return None
    
    def download_range(self, symbol: str, start_year: int, start_month: int, 
                       end_year: int, end_month: int) -> List[Tuple[int, int, pl.DataFrame]]:
        """
        Download a range of months.
        
        Returns:
            List of (year, month, dataframe) tuples
        """
        results = []
        
        current_year = start_year
        current_month = start_month
        
        while (current_year < end_year) or (current_year == end_year and current_month <= end_month):
            df = self.download_month(symbol, current_year, current_month)
            if df is not None:
                results.append((current_year, current_month, df))
            
            # Advance to next month
            current_month += 1
            if current_month > 12:
                current_month = 1
                current_year += 1
            
            gc.collect()
        
        return results


# --- Usage Example ---
if __name__ == "__main__":
    harvester = TradFiHarvester()
    
    # Test download of 1 month of NASDAQ 100
    df = harvester.download_month("US100", 2024, 1)
    
    if df is not None:
        print(f"\nSample data:")
        print(df.head(5))
        print(f"\nTotal rows: {df.height:,}")

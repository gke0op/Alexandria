# Foundry/harvester_dukascopy.py
"""
Alexandria Protocol: Dukascopy Harvester
Target: Stock Indices (US30/USA30IDXUSD) with higher accuracy
Source: Dukascopy Bank (Free historical data)

Usage:
    from Foundry.harvester_dukascopy import DukascopyHarvester
    harvester = DukascopyHarvester()
    df = harvester.download_day("USA30IDXUSD", "2024-12-01")
"""

import struct
import lzma
import requests
import polars as pl
import pandas as pd
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional, List
import io
import gc


class DukascopyHarvester:
    """
    Harvester for Dukascopy Bank's free historical data.
    Provides tick and candle data for Forex, CFDs, and Indices.
    """
    
    BASE_URL = "https://datafeed.dukascopy.com/datafeed"
    
    # Symbol mapping
    SYMBOL_MAP = {
        'US30': 'USA30IDXUSD',
        'DOW': 'USA30IDXUSD',
        'DJ30': 'USA30IDXUSD',
        'USA30IDXUSD': 'USA30IDXUSD',
        'US100': 'USATECHIDXUSD',    # NASDAQ 100
        'NASDAQ': 'USATECHIDXUSD',
        'USATECHIDXUSD': 'USATECHIDXUSD',
        'US500': 'USA500IDXUSD',
        'SPX500': 'USA500IDXUSD',
        'USA500IDXUSD': 'USA500IDXUSD',
        'EURUSD': 'EURUSD',
        'GBPUSD': 'GBPUSD',
        'USDJPY': 'USDJPY',
        'BTCUSD': 'BTCUSD',
    }
    
    # Point values for price conversion (Dukascopy uses integer format)
    POINT_VALUES = {
        'USA30IDXUSD': 0.001,  # 3 decimal places (divide by 1000)
        'USA500IDXUSD': 0.001,
        'USATECHIDXUSD': 0.001,  # NASDAQ 100
        'EURUSD': 0.00001,     # 5 decimal places
        'GBPUSD': 0.00001,
        'USDJPY': 0.001,       # 3 decimal places
        'BTCUSD': 0.001,
    }
    
    def __init__(self, cache_dir: Optional[str] = None):
        """Initialize the Dukascopy Harvester."""
        if cache_dir:
            self.cache_dir = Path(cache_dir)
        else:
            self.cache_dir = Path("/tmp/alexandria_dukascopy")
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self.session = requests.Session()
    
    def _resolve_symbol(self, symbol: str) -> str:
        """Resolve symbol to Dukascopy format."""
        key = symbol.upper().replace('/', '').replace('-', '').replace('.', '')
        return self.SYMBOL_MAP.get(key, symbol.upper())
    
    def _get_point_value(self, symbol: str) -> float:
        """Get the point value for price conversion."""
        return self.POINT_VALUES.get(symbol, 0.00001)
    
    def _download_hour_ticks(self, symbol: str, dt: datetime) -> Optional[pd.DataFrame]:
        """
        Download tick data for a specific hour from Dukascopy.
        
        Dukascopy stores data in bi5 format (LZMA compressed binary).
        """
        # Construct URL: /SYMBOL/YYYY/MM/DD/HHh_ticks.bi5
        url = f"{self.BASE_URL}/{symbol}/{dt.year}/{dt.month - 1:02d}/{dt.day:02d}/{dt.hour:02d}h_ticks.bi5"
        
        try:
            response = self.session.get(url, timeout=30)
            if response.status_code != 200:
                return None
            
            if len(response.content) == 0:
                return None
            
            # Decompress LZMA
            try:
                data = lzma.decompress(response.content)
            except Exception:
                return None
            
            if len(data) == 0:
                return None
            
            # Parse binary data (20 bytes per tick)
            # Format: time_ms (4B), ask (4B), bid (4B), ask_vol (4B), bid_vol (4B)
            n_ticks = len(data) // 20
            if n_ticks == 0:
                return None
            
            point_value = self._get_point_value(symbol)
            ticks = []
            
            for i in range(n_ticks):
                offset = i * 20
                time_ms, ask, bid, ask_vol, bid_vol = struct.unpack('>IIIff', data[offset:offset+20])
                
                # Convert to actual timestamp
                tick_ts = dt.replace(minute=0, second=0, microsecond=0)
                tick_ts = tick_ts + timedelta(milliseconds=time_ms)
                
                # Convert prices
                ask_price = ask * point_value
                bid_price = bid * point_value
                
                ticks.append({
                    'timestamp': tick_ts,
                    'ask': ask_price,
                    'bid': bid_price,
                    'ask_volume': ask_vol,
                    'bid_volume': bid_vol
                })
            
            return pd.DataFrame(ticks)
            
        except Exception as e:
            return None
    
    def download_day_ticks(self, symbol: str, date: str) -> Optional[pl.DataFrame]:
        """
        Download all tick data for a day.
        
        Args:
            symbol: Instrument symbol (e.g., 'US30', 'USA30IDXUSD')
            date: Date string 'YYYY-MM-DD'
            
        Returns:
            Polars DataFrame with tick data
        """
        sym = self._resolve_symbol(symbol)
        dt = datetime.strptime(date, '%Y-%m-%d')
        
        print(f"[DUKASCOPY] Downloading {sym} ticks for {date}...")
        
        all_ticks = []
        for hour in range(24):
            hour_dt = dt.replace(hour=hour)
            ticks = self._download_hour_ticks(sym, hour_dt)
            if ticks is not None and len(ticks) > 0:
                all_ticks.append(ticks)
        
        if not all_ticks:
            print(f"[DUKASCOPY] ⚠️ No data for {sym} on {date}")
            return None
        
        # Combine all hours
        df = pd.concat(all_ticks, ignore_index=True)
        
        print(f"[DUKASCOPY] ✅ Downloaded {len(df):,} ticks for {sym} on {date}")
        
        # Convert to Polars
        return pl.DataFrame(df)
    
    def ticks_to_candles(self, ticks: pl.DataFrame, interval: str = '1m') -> pl.DataFrame:
        """
        Aggregate tick data into OHLCV candles.
        
        Args:
            ticks: Tick data DataFrame
            interval: Candle interval ('1m', '5m', '1h', etc.)
            
        Returns:
            OHLCV DataFrame
        """
        # Calculate mid price
        ticks = ticks.with_columns([
            ((pl.col('ask') + pl.col('bid')) / 2).alias('price'),
            (pl.col('ask_volume') + pl.col('bid_volume')).alias('volume')
        ])
        
        # Resample to candles
        interval_map = {
            '1m': '1m',
            '5m': '5m',
            '15m': '15m',
            '1h': '1h',
            '4h': '4h',
        }
        
        # Group by interval
        candles = ticks.group_by_dynamic(
            'timestamp',
            every=interval_map.get(interval, '1m')
        ).agg([
            pl.col('price').first().alias('open'),
            pl.col('price').max().alias('high'),
            pl.col('price').min().alias('low'),
            pl.col('price').last().alias('close'),
            pl.col('volume').sum().alias('volume')
        ])
        
        # Convert timestamp to milliseconds
        candles = candles.with_columns(
            (pl.col('timestamp').dt.epoch(time_unit='ms')).alias('open_time')
        ).select(['open_time', 'open', 'high', 'low', 'close', 'volume'])
        
        return candles
    
    def download_range(self, symbol: str, start_date: str, end_date: str, interval: str = '1m') -> Optional[pl.DataFrame]:
        """
        Download and aggregate data for a date range.
        
        Args:
            symbol: Instrument symbol
            start_date: Start date 'YYYY-MM-DD'
            end_date: End date 'YYYY-MM-DD'
            interval: Candle interval
            
        Returns:
            OHLCV DataFrame for entire range
        """
        start = datetime.strptime(start_date, '%Y-%m-%d')
        end = datetime.strptime(end_date, '%Y-%m-%d')
        
        all_candles = []
        current = start
        
        while current <= end:
            date_str = current.strftime('%Y-%m-%d')
            ticks = self.download_day_ticks(symbol, date_str)
            
            if ticks is not None and ticks.height > 0:
                candles = self.ticks_to_candles(ticks, interval)
                all_candles.append(candles)
            
            current += timedelta(days=1)
            gc.collect()
        
        if not all_candles:
            return None
        
        return pl.concat(all_candles).sort('open_time')


# Test
if __name__ == "__main__":
    harvester = DukascopyHarvester()
    df = harvester.download_day_ticks("US30", "2024-12-10")
    if df is not None:
        print(df.head())
        candles = harvester.ticks_to_candles(df)
        print(f"\nCandles: {candles.height}")
        print(candles.head())

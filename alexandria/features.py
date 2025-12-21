# Foundry/interface.py
"""
Alexandria Protocol: Sprint 4 - The Interface
Target Hardware: Apple M3 (8GB RAM)
Constraint: JIT Calculation & Zero-Copy Memory

The Mission: Replace Storage with Compute.
The Tactic: Store only raw OHLCV. Calculate indicators Just-In-Time (JIT).
The Tool: pandas-ta with Numba JIT - fast indicator calculation on millions of rows.
"""

import polars as pl
import numpy as np
import pandas as pd
from typing import List, Dict, Any, Generator, Tuple, Optional

# pandas-ta with Numba JIT for M3-optimized calculations
try:
    import pandas_ta as ta
except ImportError:
    raise ImportError(
        "pandas-ta not found. Install via:\n"
        "pip install pandas-ta"
    )


class FeatureFoundry:
    """
    Just-In-Time Feature Generator.
    Calculates technical indicators on-the-fly using pandas-ta with Numba JIT,
    saving terabytes of disk space.
    """

    def __init__(self):
        # Map string names to pandas-ta functions
        self.indicator_map = {
            'rsi': lambda s, p: ta.rsi(s, length=p),
            'sma': lambda s, p: ta.sma(s, length=p),
            'ema': lambda s, p: ta.ema(s, length=p),
            'macd': lambda s, p: ta.macd(s, fast=p, slow=p*2, signal=p//2),
            'bbands': lambda s, p: ta.bbands(s, length=p),
        }

    def _get_lookback(self, indicator: str, params: List[Any]) -> int:
        """
        Determines how many previous rows are needed to 'warm up' the indicator.
        """
        if not params:
            return 0
        numeric_params = [p for p in params if isinstance(p, (int, float))]
        if not numeric_params:
            return 0
        return max(numeric_params)

    def compute_indicator(self, series: pl.Series, indicator_name: str, params: List[Any]) -> pl.Series:
        """
        The JIT Kernel.
        1. Convert Polars to Pandas (pandas-ta requirement).
        2. Fast calculation via pandas-ta (Numba JIT).
        3. Convert back to Polars with alignment.
        """
        func = self.indicator_map.get(indicator_name.lower())
        if not func:
            raise ValueError(f"Indicator {indicator_name} not supported.")

        # 1. Convert to Pandas Series
        pd_series = series.cast(pl.Float64).to_pandas()
        
        # Verify enough data exists
        lookback = self._get_lookback(indicator_name, params)
        if len(pd_series) < lookback:
            return pl.Series(name=f"{indicator_name}_{params[0]}", values=[None]*len(pd_series))

        try:
            # 2. Call pandas-ta (Numba JIT optimized)
            result = func(pd_series, params[0])
        except Exception as e:
            print(f"[JIT WARNING] {indicator_name} failed: {e}")
            return pl.Series(name=f"{indicator_name}_{params[0]}", values=[None]*len(pd_series))

        # Handle multi-output indicators (like MACD returns DataFrame)
        if isinstance(result, pd.DataFrame):
            # Take the first column (e.g., MACD line)
            result = result.iloc[:, 0]
        
        if result is None:
            return pl.Series(name=f"{indicator_name}_{params[0]}", values=[None]*len(pd_series))

        # 3. Convert back to Polars
        return pl.Series(name=f"{indicator_name}_{params[0]}", values=result.values)

    def attach_features(self, lazy_frame: pl.LazyFrame, feature_config: List[Dict]) -> pl.LazyFrame:
        """
        Injects JIT steps into the LazyFrame Query Plan using map_batches.
        
        config example: [{'name': 'rsi', 'col': 'close', 'params': [14]}]
        """
        for conf in feature_config:
            name = conf['name']
            target_col = conf['col']
            params = conf['params']
            
            # Define the UDF (capture name/params in closure)
            def jit_udf(s: pl.Series, name=name, params=params) -> pl.Series:
                return self.compute_indicator(s, name, params)
            
            # Apply via map_batches
            lazy_frame = lazy_frame.with_columns(
                pl.col(target_col)
                .map_batches(jit_udf, is_elementwise=False, return_dtype=pl.Float64)
                .alias(f"{name}_{params[0]}")
            )
            
        return lazy_frame

    def stream_with_overlap(self, 
                          file_pattern: str, 
                          feature_config: List[Dict],
                          chunk_size: int = 50_000,
                          lookback_period: int = 100) -> Generator[pl.DataFrame, None, None]:
        """
        Solves the "Cold Start" problem for streaming indicators.
        
        Mechanism:
        1. Keep a 'buffer' of the last N rows from the previous chunk.
        2. Prepend buffer to current chunk.
        3. Calculate features on extended chunk.
        4. Slice off the buffer (warm-up artifacts).
        5. Yield clean data.
        """
        import pyarrow.dataset as ds
        
        dataset = ds.dataset(file_pattern, format="parquet")
        buffer = None
        
        for batch in dataset.to_batches(batch_size=chunk_size):
            current_df = pl.from_arrow(batch)
            
            # 1. Prepend Buffer
            if buffer is not None:
                extended_df = pl.concat([buffer, current_df])
                is_start = False
            else:
                extended_df = current_df
                is_start = True
                
            # 2. Attach Features
            for conf in feature_config:
                name = conf['name']
                target_col = conf['col']
                params = conf['params']
                
                input_series = extended_df.get_column(target_col)
                indicator_series = self.compute_indicator(input_series, name, params)
                extended_df = extended_df.with_columns(indicator_series)

            # 3. Slice off Buffer / Warm-up
            if not is_start:
                clean_df = extended_df.slice(lookback_period, extended_df.height - lookback_period)
            else:
                clean_df = extended_df

            # 4. Update Buffer for NEXT iteration
            buffer = current_df.tail(lookback_period)
            
            yield clean_df


# --- Usage Example ---
if __name__ == "__main__":
    print("[INTERFACE] Testing JIT Feature Foundry...")
    
    # Create dummy price data
    np.random.seed(42)
    prices = 100 + np.cumsum(np.random.randn(1000) * 0.5)  # Random walk
    
    df = pl.DataFrame({"close": prices})
    df.write_parquet("dummy.parquet")
    
    foundry = FeatureFoundry()
    
    # Define features: RSI 14 on 'close'
    config = [{'name': 'rsi', 'col': 'close', 'params': [14]}]
    
    # Stream it
    print("[INTERFACE] Streaming with JIT Features...")
    for chunk in foundry.stream_with_overlap("dummy.parquet", config, chunk_size=200, lookback_period=20):
        print(f"Chunk shape: {chunk.shape}")
        print(chunk.select(['close', 'rsi_14']).head(5))
        break  # Demo one chunk
    
    # Cleanup
    import os
    os.remove("dummy.parquet")
    print("[INTERFACE] JIT Feature Foundry operational!")

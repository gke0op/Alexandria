# Foundry/janitor.py
"""
Alexandria Protocol: Sprint 3 - The Janitor
Target Hardware: Apple M3 (8GB RAM)
Constraint: Vectorized Operations (NEON SIMD) via Numpy

The Mission: Repair missing data gaps without destroying statistical validity.
The Enemy: Linear Interpolation (creates flat-line volatility artifacts).
The Weapon: The Brownian Bridge (fills gaps with statistically valid noise).
"""

import numpy as np
import polars as pl
from typing import List, Tuple, Optional


class GapRepair:
    """
    Implements the Stochastic Brownian Bridge for gap filling.
    Rejects linear interpolation to preserve market volatility structures.
    """

    def __init__(self, time_col: str = 'timestamp', price_col: str = 'close'):
        self.time_col = time_col
        self.price_col = price_col

    def identify_gaps(self, df: pl.DataFrame, threshold_ms: int = 60000) -> pl.DataFrame:
        """
        Scans the DataFrame for time deltas exceeding the threshold.
        Returns a DataFrame of gap start/end indices and values.
        """
        # Sort is mandatory before gap detection
        df = df.sort(self.time_col)
        
        time_series = df.get_column(self.time_col)
        # diff() gives t[i] - t[i-1]
        deltas = time_series.diff()
        
        # Filter where delta > threshold
        gap_mask = deltas > threshold_ms
        
        if not gap_mask.any():
            return None

        # Get indices where gaps occur
        gap_indices = df.filter(gap_mask).select(pl.arg_sort_by(self.time_col)).to_series()
        
        return gap_indices

    def calculate_local_volatility(self, df: pl.DataFrame, idx: int, lookback: int = 100) -> float:
        """
        Calculates the realized volatility (std dev of log returns) 
        of the N ticks immediately preceding the gap.
        """
        start_idx = max(0, idx - lookback)
        slice_df = df.slice(start_idx, lookback)
        
        prices = slice_df.get_column(self.price_col).to_numpy()
        
        # Log returns: ln(p_t / p_{t-1})
        with np.errstate(divide='ignore', invalid='ignore'):
            log_returns = np.diff(np.log(prices))
        
        # Handle cases with no variance
        log_returns = log_returns[~np.isnan(log_returns)]
        
        if len(log_returns) < 2:
            return 0.0
            
        return float(np.std(log_returns))

    def generate_bridge(self, start_val: float, end_val: float, n_steps: int, volatility: float) -> np.ndarray:
        """
        The Vectorized Brownian Bridge Generator.
        Uses M3 NEON instructions via Numpy broadcasting.
        
        Formula: B(t) = Drift + (Vol * Envelope * Noise)
        """
        # 1. Time Vector t (1 to n_steps)
        t = np.arange(1, n_steps + 1, dtype=np.float64)
        T = n_steps + 1  # Total duration including end point
        
        # 2. Linear Drift (The "Mean" Path)
        # a + (t/T) * (b - a)
        drift = start_val + (t / T) * (end_val - start_val)
        
        # 3. Volatility Smile Envelope (Parabolic Variance)
        # sqrt( t * (T-t) / T )
        envelope = np.sqrt((t * (T - t)) / T)
        
        # 4. Stochastic Noise (Standard Normal Z)
        z_scores = np.random.standard_normal(n_steps)
        
        # 5. Composite Bridge
        # B_scaled(t) = Drift + sigma * Envelope * Z
        bridge = drift + (volatility * envelope * z_scores)
        
        return bridge

    def repair_dataframe(self, df: pl.DataFrame, interval_ms: int = 60000) -> pl.DataFrame:
        """
        Main entry point. Materializes the frame, finds gaps, fills them, 
        and returns the repaired frame.
        """
        print("[JANITOR] Scanning for gaps...")
        
        # Ensure sorted
        df = df.sort(self.time_col)
        
        # Gap threshold: slightly larger than 1 interval
        gap_threshold = interval_ms * 1.5 
        
        times = df.get_column(self.time_col)
        deltas = times.diff()
        
        # Indices where a gap *ends* (first row after the gap)
        gap_indices = np.where(deltas.to_numpy() > gap_threshold)[0]
        
        if len(gap_indices) == 0:
            print("[JANITOR] No gaps detected.")
            return df
            
        print(f"[JANITOR] Detected {len(gap_indices)} gaps. Initiating repair...")
        
        new_segments = []
        last_idx = 0
        
        for gap_idx in gap_indices:
            # Append valid data before the gap
            segment_len = gap_idx - last_idx
            new_segments.append(df.slice(last_idx, segment_len))
            
            # --- GAP PARAMETERS ---
            prev_row = df.row(gap_idx - 1, named=True)
            curr_row = df.row(gap_idx, named=True)
            
            start_time = prev_row[self.time_col]
            end_time = curr_row[self.time_col]
            start_price = prev_row[self.price_col]
            end_price = curr_row[self.price_col]
            
            # How many missing steps?
            duration_ms = end_time - start_time
            n_missing = int(duration_ms // interval_ms) - 1
            
            if n_missing > 0:
                # Get Local Volatility
                local_vol = self.calculate_local_volatility(df, gap_idx - 1)
                
                # Generate Prices via Brownian Bridge
                synthetic_prices = self.generate_bridge(start_price, end_price, n_missing, local_vol)
                
                # Generate Timestamps
                synthetic_times = np.arange(1, n_missing + 1) * interval_ms + start_time
                
                # Build synthetic DataFrame
                syn_data = {
                    self.time_col: synthetic_times,
                    self.price_col: synthetic_prices,
                }
                
                # Fill other columns
                for col in df.columns:
                    if col not in syn_data:
                        if col.lower() in ['open', 'high', 'low']:
                            syn_data[col] = synthetic_prices
                        elif col.lower() == 'volume':
                            syn_data[col] = np.zeros(n_missing)
                        else:
                            # Forward fill categorical/other
                            syn_data[col] = [prev_row[col]] * n_missing
                            
                new_segments.append(pl.DataFrame(syn_data, schema=df.schema))
                
            last_idx = gap_idx
            
        # Append remaining data after last gap
        if last_idx < df.height:
            new_segments.append(df.slice(last_idx, df.height - last_idx))
            
        # Concat and Sort
        print("[JANITOR] Reassembling time series...")
        repaired_df = pl.concat(new_segments)
        
        return repaired_df


# --- Usage Example ---
if __name__ == "__main__":
    # Simulate data with a gap
    # Time: 0, 1min, 2min, [GAP: 17 missing minutes], 20min
    
    times = [0, 60000, 120000, 1200000]  # Gap from 2 mins to 20 mins
    closes = [100.0, 101.0, 102.0, 110.0]  # Jump from 102 to 110
    
    df = pl.DataFrame({
        "timestamp": times,
        "open": closes,
        "high": closes,
        "low": closes,
        "close": closes,
        "volume": [100.0] * 4
    })
    
    print("=== BEFORE REPAIR ===")
    print(f"Rows: {df.height}")
    print(df)
    
    janitor = GapRepair(time_col="timestamp", price_col="close")
    clean_df = janitor.repair_dataframe(df, interval_ms=60000)
    
    print("\n=== AFTER REPAIR ===")
    print(f"Rows: {clean_df.height}")
    print(clean_df)

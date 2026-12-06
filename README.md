# Alexandria

Standalone Zig 0.17 binary and library (`alexandria`) for acquiring, repairing, storing, and computing streaming technical indicators on 1-minute financial OHLCV data. Zero runtime dependencies, streaming I/O, and `< 10 MiB` peak RSS.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-f7a41d.svg)](https://ziglang.org/)

## Build & Install

Requires Zig 0.17.1+:

```bash
git clone https://github.com/gke0op/Alexandria.git && cd Alexandria && zig build --release=fast
```

The standalone binary is emitted at `zig-out/bin/alexandria`.

Cross-compile targets:

```bash
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseFast   # Apple Silicon (arm64)
zig build -Dtarget=aarch64-linux -Doptimize=ReleaseFast   # Linux ARM64
zig build -Dtarget=x86_64-linux  -Doptimize=ReleaseFast   # Linux x86_64
```

Run the full test suite (Debug leak-checked and ReleaseSafe):

```bash
zig build test
zig build test --release=safe
```

## CLI Usage

```bash
# 1. Snipe a monthly Binance 1m kline ZIP via HTTP Range + streaming deflate
alexandria fetch binance BTCUSDT --month 2024-01 --out ./data

# 2. Fetch Dukascopy hourly .bi5 LZMA ticks and aggregate to OHLCV in O(1) memory
alexandria fetch dukascopy USA30IDXUSD --from 2024-12-10 --to 2024-12-10 --interval 1m --out ./data

# 3. Fetch HistData.com TradFi 1m semicolon CSV ZIP
alexandria fetch tradfi US100 --year 2024 --month 01 --out ./data

# 4. Repair missing intervals with a seeded Geometric Brownian Bridge
alexandria repair ./data/year=2024/month=12/symbol=USA30IDXUSD/part-0.alx \
  --interval 60000 --seed 42 --out ./us30_clean.alx

# 5. Compute O(1) streaming indicators to CSV or .alx
alexandria indicators ./data/year=2024/month=01/symbol=BTCUSDT/part-0.alx \
  --add rsi:14,ema:20,macd:12:26:9,bbands:20:2 --out ./btc_indicators.csv

# 6. Inspect file metadata, gaps, OHLC invariants, and compression ratio
alexandria inspect ./us30_clean.alx

# 7. Export to CSV or JSONL
alexandria export ./us30_clean.alx --format jsonl --out ./us30_clean.jsonl

# 8. Run throughput benchmark (1,000,000+ candles)
alexandria bench
```

## Benchmarks

Measured single-threaded on x86_64 Linux (`zig build --release=fast`, `alexandria bench` over 1,019,990 candles with 1,999 gaps / 19,990 synthetic bars):

| Kernel | Throughput | Elapsed |
| :--- | ---: | ---: |
| Gap Repair (Geometric Brownian Bridge) | **18.42 M candles/s** | 55.38 ms |
| SMA(20) | **175.93 M candles/s** | 5.80 ms |
| EMA(20) | **401.83 M candles/s** | 2.54 ms |
| RSI(14) Wilder | **138.23 M candles/s** | 7.38 ms |
| MACD(12,26,9) | **92.52 M candles/s** | 11.03 ms |
| Bollinger Bands(20,2) | **239.72 M candles/s** | 4.25 ms |
| All 5 Indicators Combined | **32.91 M candles/s** | 30.99 ms |

Live smoke-test peak RSS (measured via `wait4` `ru_maxrss`):

| Workload | Rows / Ticks | Peak RSS |
| :--- | :--- | ---: |
| `fetch binance BTCUSDT --month 2024-01` | 44,640 1m candles | **8.35 MiB** |
| `fetch dukascopy USA30IDXUSD --from 2024-12-10` | 62,237 ticks -> 1,264 candles | **8.35 MiB** |
| `indicators` (8 columns over 44,640 candles) | 44,640 rows (2.22 ms) | **8.26 MiB** |

## Architecture (`src/`)

| Module | Responsibility |
| :--- | :--- |
| `src/candle.zig` | SoA `CandleSeries`, OHLCV validation, synthetic bitmask (`FLAG_SYNTHETIC`), UTC civil date math |
| `src/store.zig` | Columnar `.alx` format (64-byte header, SoA columns, raw-deflate compression, zero-copy `mmap` view), Hive partitioning (`year=YYYY/month=MM/symbol=SYM/part-0.alx`), CSV/JSONL exporters |
| `src/janitor.zig` | Deterministic `Xoshiro256` correlated Geometric Brownian Bridge in log-price space with valid synthetic OHLCV (`open[t] = close[t-1]`, `low <= open,close <= high`, `volume = 0.0`) |
| `src/indicators.zig` | O(1) stateful streaming `Sma`, `Ema`, Wilder `Rsi`, `Macd`, and numerically shifted `Bbands` over `[]const f64` |
| `src/harvester_binance.zig` | HTTP Range "Double-Tap" ZIP sniper (65 KiB tail EOCD -> Central Directory -> Local Header) + streaming `std.compress.flate` directly into `CandleSeries` |
| `src/harvester_dukascopy.zig` | Pure-Zig `std.compress.lzma` `.bi5` decoder + big-endian 20-byte tick reader + O(1)-memory OHLCV aggregator |
| `src/harvester_tradfi.zig` | Direct HistData.com HTTP fetch + ZIP inflate + zero-alloc `;` CSV parser |
| `src/root.zig` | Public Zig module exports |
| `src/main.zig` | Composable CLI entry point |

## License

MIT License — see [LICENSE](LICENSE).

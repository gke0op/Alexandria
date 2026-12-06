# Alexandria

Standalone Zig 0.17 binary and library (`alexandria`) for live-discovering, acquiring, validating, storing, and computing gap-aware streaming technical indicators on 1-minute financial OHLCV data. Zero hardcoded symbol maps, zero runtime dependencies, streaming I/O, and `< 10 MiB` peak RSS.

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
# 1. Discover symbols & scales live across Binance Vision S3 and Dukascopy (1,400+ instruments)
alexandria discover BTC
alexandria discover USA30

# 2. Auto-discover source, resolve scale, fetch, and mark gap boundaries (zero hardcoded routing)
alexandria fetch auto BTCUSDT --from 2024-01-01 --to 2024-01-07 --out ./data
alexandria fetch auto USA30   --from 2024-12-10 --to 2024-12-10 --out ./data

# 3. Direct source fetches
alexandria fetch binance BTCUSDT --month 2024-01 --out ./data
alexandria fetch dukascopy USA30IDXUSD --from 2024-12-10 --to 2024-12-10 --interval 1m --out ./data
alexandria fetch tradfi NSXUSD --year 2024 --month 01 --out ./data

# 4. Zero-leakage gap handling (default: --mode mask, zero price fabrication)
alexandria repair ./us30.alx --mode mask --interval 60000 --out ./us30_masked.alx
alexandria repair ./us30.alx --mode mask --nan-grid --interval 60000 --out ./us30_grid.alx

# 5. Strictly causal flat carry-forward for short lulls (<= 5 bars); longer gaps stay hard boundaries
alexandria repair ./us30.alx --mode carry --max-gap-bars 5 --interval 60000 --out ./us30_carry.alx

# 6. Patch genuine feed outages using real market bars from a secondary source
alexandria splice ./primary.alx --fallback ./secondary.alx --interval 60000 --out ./spliced.alx

# 7. Compute gap-aware O(1) streaming indicators (default: --on-gap reset across FLAG_GAP_BOUNDARY)
alexandria indicators ./us30_masked.alx \
  --add rsi:14,ema:20,macd:12:26:9,bbands:20:2 --on-gap reset --out ./us30_indicators.csv

# 8. Inspect file metadata, provenance flags, gaps, OHLC invariants, and compression ratio
alexandria inspect ./us30_masked.alx

# 9. Export to CSV or JSONL (includes per-bar provenance `flags` bitmask)
alexandria export ./us30_masked.alx --format jsonl --out ./us30_masked.jsonl

# 10. Run throughput benchmark (1,000,000+ candles)
alexandria bench
```

## Zero-Leakage Gap Handling

Fabricating prices inside a gap with a Brownian Bridge conditions on the post-gap reopen price (look-ahead bias) and creates phantom fills. Alexandria separates gap types explicitly using a per-bar provenance bitmask (`flags: u8`):

| Flag | Bit | Meaning |
| :--- | :--- | :--- |
| `FLAG_REAL` | `0x00` | Authentic exchange/feed candle |
| `FLAG_SYNTHETIC` | `0x01` | Opt-in simulated bar (`--mode bridge`, Monte Carlo / stress tests only) |
| `FLAG_CARRY_FORWARD` | `0x02` | Strictly causal flat carry-forward (`O=H=L=C=prev_close, V=0`) for short lulls `<= --max-gap-bars` |
| `FLAG_GAP_BOUNDARY` | `0x04` | First real bar after an unfilled discontinuity (market close, weekend, outage) |
| `FLAG_SPLICED` | `0x08` | Real market bar patched from a secondary source via `alexandria splice` |
| `FLAG_MISSING` | `0x10` | Explicit `NaN` sentinel row on a dense fixed-stride grid (`--mode mask --nan-grid`) |

By default, `alexandria indicators` runs with `--on-gap reset`, resetting warm-up state cleanly whenever a `FLAG_GAP_BOUNDARY` or `FLAG_MISSING` bar is encountered so overnight/outage jumps never contaminate RSI, EMA, MACD, SMA, or Bollinger Bands.

## Architecture (`src/`)

| Module | Responsibility |
| :--- | :--- |
| `src/discovery.zig` | Live Dukascopy JSONP instrument catalog (1,400+ symbols & exact `pipValue / 10` scales) + Binance Vision S3 XML prefix discovery + live `HEAD` probing |
| `src/candle.zig` | SoA `CandleSeries`, OHLCV validation, provenance bitmask flags, UTC civil date math |
| `src/store.zig` | Columnar `.alx` format (64-byte header, SoA columns, raw-deflate compression, zero-copy `mmap` view), Hive partitioning (`year=YYYY/month=MM/symbol=SYM/part-0.alx`), CSV/JSONL exporters |
| `src/janitor.zig` | Zero-leakage `mask` / causal `carry` gap policies, O(N+M) cross-source `spliceSeries`, and opt-in seeded Geometric Brownian Bridge (`--mode bridge`) |
| `src/indicators.zig` | O(1) stateful streaming `Sma`, `Ema`, Wilder `Rsi`, `Macd`, and anchor-shifted `Bbands` with `OnGap.reset` boundary handling |
| `src/harvester_binance.zig` | HTTP Range "Double-Tap" ZIP sniper (65 KiB tail EOCD -> Central Directory -> Local Header) + streaming `std.compress.flate` directly into `CandleSeries` |
| `src/harvester_dukascopy.zig` | Pure-Zig `std.compress.lzma` `.bi5` decoder + big-endian 20-byte tick reader + O(1)-memory OHLCV aggregator backed by live catalog resolution |
| `src/harvester_tradfi.zig` | Direct HistData.com HTTP fetch + ZIP inflate + zero-alloc `;` CSV parser |
| `src/root.zig` | Public Zig module exports |
| `src/main.zig` | Composable CLI entry point (`discover`, `fetch auto`, `repair`, `splice`, `indicators`, `inspect`, `export`, `bench`) |

## License

MIT License — see [LICENSE](LICENSE).

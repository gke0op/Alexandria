//! Alexandria — Pure Zig 0.17 financial OHLCV acquisition, live catalog discovery,
//! zero-leakage gap handling, columnar storage, and O(1) streaming technical indicators.

pub const candle = @import("candle.zig");
pub const store = @import("store.zig");
pub const janitor = @import("janitor.zig");
pub const indicators = @import("indicators.zig");
pub const discovery = @import("discovery.zig");
pub const harvester_binance = @import("harvester_binance.zig");
pub const harvester_dukascopy = @import("harvester_dukascopy.zig");
pub const harvester_tradfi = @import("harvester_tradfi.zig");

pub const Candle = candle.Candle;
pub const CandleSeries = candle.CandleSeries;

test {
    @import("std").testing.refAllDecls(@This());
}

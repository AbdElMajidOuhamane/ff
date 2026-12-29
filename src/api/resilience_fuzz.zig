const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const resilience = @import("resilience.zig");

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum {
    allow,
    success,
    failure,
    reset,
    advance_time,
    retry_delay,
};

pub fn main(_: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 6);
    comptime assert(6 == @typeInfo(Op).@"enum".field_names.len);

    var cb = resilience.CircuitBreakerState{
        .failure_threshold = rand.intRangeAtMost(u32, 1, 8),
        .success_threshold = rand.intRangeAtMost(u32, 1, 5),
        .reset_timeout_ms = rand.intRangeAtMost(i64, 1, 5_000),
        .half_open_max_calls = rand.intRangeAtMost(u32, 1, 4),
    };
    cb.checkInvariants();

    var now_ms: i64 = 1_000;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .allow => {
                _ = cb.allow(now_ms);
            },
            .success => {
                cb.recordSuccess(now_ms);
            },
            .failure => {
                cb.recordFailure(now_ms);
            },
            .reset => {
                cb.reset();
            },
            .advance_time => {
                now_ms += rand.intRangeAtMost(i64, 0, 2_000);
            },
            .retry_delay => {
                const attempt = rand.intRangeAtMost(u32, 0, 40);
                const base_ms = rand.intRangeAtMost(u64, 0, 1_000);
                const max_ms = rand.intRangeAtMost(u64, 0, 60_000);
                const d = resilience.computeRetryDelayMs(attempt, base_ms, max_ms, rand.boolean(), rand.int(u64));
                assert(d <= max_ms);
            },
        }
        cb.checkInvariants();
        _ = cb.effectiveState(now_ms);
    }
}

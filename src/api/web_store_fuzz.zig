const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const web_store = @import("web_store.zig");

pub const events_smoke: usize = 15_000;
pub const events_default: ?usize = null;

const Op = enum {
    check_hot,
    check_random,
    advance_time,
    reset_state,
};

const hot_keys = [_][]const u8{ "ip1", "ip2", "ip3", "user:a", "user:b", "" };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    var rl = web_store.RateLimiterState{
        .max_requests = rand.intRangeAtMost(u32, 1, 20),
        .window_ms = rand.intRangeAtMost(i64, 10, 5_000),
        .max_keys = rand.intRangeAtMost(usize, 4, 96),
    };
    defer rl.deinit(gpa);

    var key_buf: [64]u8 = undefined;
    var now_ms: i64 = 1_000;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .check_hot => {
                const k = fuzz.pick(rand, []const u8, &hot_keys);
                const r = try rl.checkKey(gpa, k, now_ms);
                assert(r.remaining <= rl.max_requests);
                assert(r.reset_ms >= 0);
            },
            .check_random => {
                const k = fuzz.randomSlice(rand, &key_buf);
                const r = try rl.checkKey(gpa, k, now_ms);
                assert(r.remaining <= rl.max_requests);
                assert(r.reset_ms >= 0);
            },
            .advance_time => {
                now_ms += rand.intRangeAtMost(i64, 0, 2_000);
            },
            .reset_state => {
                if (rl.map.count() > rl.max_keys / 2) {
                    rl.deinit(gpa);
                    rl = .{
                        .max_requests = rand.intRangeAtMost(u32, 1, 20),
                        .window_ms = rand.intRangeAtMost(i64, 10, 5_000),
                        .max_keys = rand.intRangeAtMost(usize, 4, 96),
                    };
                }
            },
        }
        assert(rl.map.count() <= rl.max_keys);
    }
}

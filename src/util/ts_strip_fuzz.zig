const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const ts_strip = @import("ts_strip.zig");

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

pub fn main(_: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var buf: [512]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const s = fuzz.randomSlice(rand, &buf);
        var copy: [512]u8 = undefined;
        @memcpy(copy[0..s.len], s);
        const before_nl = std.mem.count(u8, copy[0..s.len], "\n");
        const before_cr = std.mem.count(u8, copy[0..s.len], "\r");
        ts_strip.stripTypesInPlace(copy[0..s.len]);
        assert(std.mem.count(u8, copy[0..s.len], "\n") == before_nl);
        assert(std.mem.count(u8, copy[0..s.len], "\r") == before_cr);
    }
}

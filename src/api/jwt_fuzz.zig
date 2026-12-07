const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const jwt = @import("jwt.zig");

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

pub fn main(_: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var buf: [256]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const s = fuzz.randomSlice(rand, &buf);
        if (jwt.splitToken(s)) |parts| {
            assert(parts.header_b64.len > 0);
            assert(parts.payload_b64.len > 0);
            assert(parts.sig_b64.len > 0);
            _ = jwt.verifySignature(.hs256, "fuzz-secret", parts.signing_input, parts.sig_b64);
        }
    }
}

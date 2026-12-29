const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const proxy = @import("proxy.zig");

// Deterministic fuzzer for NO_PROXY list parsing and host/port matching.

pub const events_smoke: usize = 15_000;
pub const events_default: ?usize = null;

const raw_dict = [_][]const u8{
    "",
    "*",
    "localhost,127.0.0.1",
    ".example.com,*.internal:8080,[::1]:9090,::1",
    "bad:port,[unclosed,[::1]junk,.,*.,a:99999",
    "foo.bar:443,baz.qux:0,   ,EXAMPLE.ORG",
};

const host_dict = [_][]const u8{
    "",
    "localhost",
    "example.com",
    "sub.example.com",
    "notexample.com",
    "internal",
    "api.internal",
    "::1",
    "[::1]",
    "127.0.0.1",
    "EXAMPLE.ORG",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var raw_buf: [256]u8 = undefined;
    var host_buf: [128]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const raw = if (rand.boolean())
            fuzz.pick(rand, []const u8, &raw_dict)
        else
            fuzz.randomSlice(rand, &raw_buf);
        const np = proxy.parse(gpa, raw) catch continue;
        defer np.deinit(gpa);

        const host = if (rand.boolean())
            fuzz.pick(rand, []const u8, &host_dict)
        else
            fuzz.randomSlice(rand, &host_buf);
        const port = rand.int(u16);
        const bypassed = np.bypasses(host, port);
        if (np.bypass_all) assert(bypassed);
    }
}

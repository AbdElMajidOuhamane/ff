const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const resp2 = @import("resp2.zig");

// Deterministic RESP2 codec + URL parser fuzzer: proves bounded memory,
// zero leaks, and encode->parse round-trip invariants.

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum { frame_structured, frame_random, url_structured, encode_roundtrip };

const frame_parts = [_][]const u8{
    "+OK\r\n",
    "-ERR bad\r\n",
    ":0\r\n",
    ":-9999999999999\r\n",
    "$0\r\n\r\n",
    "$-1\r\n",
    "$5\r\nhello\r\n",
    "*0\r\n",
    "*-1\r\n",
    "*2\r\n",
    "*3\r\n",
    "*99999\r\n",
    "$99999999\r\n",
    "\r\n",
    "?invalid\r\n",
};

const url_parts = [_][]const u8{
    "redis://",
    "rediss://",
    "http://",
    "user:pass@",
    ":pass@",
    "127.0.0.1",
    "[::1]",
    "[::1",
    ":6379",
    ":0",
    ":99999",
    "/0",
    "/15",
    "/16",
    "/abc",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var enc_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer enc_buf.deinit(gpa);

    var buf: [512]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        _ = arena.reset(.retain_capacity);
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .frame_structured => {
                var pos: usize = 0;
                const n = rand.intRangeAtMost(usize, 1, 6);
                for (0..n) |_| {
                    pos = fuzz.appendTrunc(&buf, pos, fuzz.pick(rand, []const u8, &frame_parts));
                }
                if (pos > 0 and rand.float(f64) < 0.35) {
                    // Random truncation to exercise .incomplete paths.
                    pos = rand.intRangeAtMost(usize, 0, pos);
                }
                _ = resp2.parseFrame(buf[0..pos], arena.allocator()) catch {};
            },
            .frame_random => {
                const s = fuzz.randomSlice(rand, &buf);
                _ = resp2.parseFrame(s, arena.allocator()) catch {};
            },
            .url_structured => {
                var pos: usize = 0;
                const n = rand.intRangeAtMost(usize, 1, 5);
                for (0..n) |_| {
                    pos = fuzz.appendTrunc(&buf, pos, fuzz.pick(rand, []const u8, &url_parts));
                }
                if (resp2.parseUrl(buf[0..pos])) |u| {
                    assert(u.host.len > 0);
                    assert(u.host.len <= resp2.MAX_HOST_LEN);
                    assert(u.port >= 1);
                    assert(u.db <= resp2.MAX_DB);
                } else |_| {}
            },
            .encode_roundtrip => {
                enc_buf.clearRetainingCapacity();
                const argc = rand.intRangeAtMost(usize, 1, 6);
                var arg_storage: [6][]const u8 = undefined;
                var used: usize = 0;
                for (0..argc) |i| {
                    const max_len = @min(@as(usize, 48), buf.len - used);
                    const len = rand.intRangeAtMost(usize, 0, max_len);
                    rand.bytes(buf[used..][0..len]);
                    arg_storage[i] = buf[used..][0..len];
                    used += len;
                }
                try resp2.encodeCommand(&enc_buf, gpa, arg_storage[0..argc]);
                const out = try resp2.parseFrame(enc_buf.items, arena.allocator());
                assert(out == .complete);
                assert(out.complete.consumed == enc_buf.items.len);
                assert(out.complete.value.array.len == argc);
                for (0..argc) |i| {
                    assert(std.mem.eql(u8, out.complete.value.array[i].bulk_string, arg_storage[i]));
                }
            },
        }
    }
}

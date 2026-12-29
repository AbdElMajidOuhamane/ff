const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const c = @import("../c.zig").c;
const json_native = @import("json_native.zig");

// Deterministic fuzzer for SIMD JSON parser and serializer.

pub const events_smoke: usize = 2_000;
pub const events_default: ?usize = null;

const Op = enum { parse_arbitrary, string_roundtrip, number_parse };

const json_dict = [_][]const u8{
    "{}",
    "[]",
    "{\"a\":1,\"b\":[true,false,null,\"hello\\nworld\"]}",
    "{\"__proto__\":{\"polluted\":true},\"x\":-42}",
    "\"\\uD83D\\uDE00\\t\\r\\n\\\"\\\\\"",
    "[0,-0,1e-5,-1234567890123,3.14159265]",
    "{\"a\":{\"b\":{\"c\":[1,2,3]}}}",
    "{\"bad\":01}",
    "\"unterminated",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    json_native.setup(ctx);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 3);
    comptime assert(3 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [512]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .parse_arbitrary => {
                const input = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &json_dict)
                else
                    fuzz.randomSlice(rand, &buf);
                const val = json_native.parseSlice(ctx, input);
                if (c.isException(val) != 0) {
                    const exc = c.getException(ctx);
                    c.freeValue(ctx, exc);
                } else {
                    defer c.freeValue(ctx, val);
                    out.clearRetainingCapacity();
                    const outcome = json_native.stringifyInto(ctx, val, &out, gpa) catch |err| switch (err) {
                        error.JsException, error.OutputTooLarge, error.DepthExceeded => {
                            const exc = c.getException(ctx);
                            c.freeValue(ctx, exc);
                            continue;
                        },
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    if (outcome == .written) {
                        const reparsed = json_native.parseSlice(ctx, out.items);
                        assert(c.isException(reparsed) == 0);
                        c.freeValue(ctx, reparsed);
                    }
                }
            },
            .string_roundtrip => {
                const len = rand.uintLessThan(usize, 128);
                var i: usize = 0;
                while (i < len) : (i += 1) {
                    // Valid ASCII / printable + control bytes for escaping roundtrip.
                    buf[i] = rand.intRangeAtMost(u8, 0, 127);
                }
                const js_str = c.newStringLen(ctx, &buf, len);
                defer c.freeValue(ctx, js_str);

                out.clearRetainingCapacity();
                const outcome = try json_native.stringifyInto(ctx, js_str, &out, gpa);
                assert(outcome == .written);

                const parsed = json_native.parseSlice(ctx, out.items);
                assert(c.isException(parsed) == 0);
                defer c.freeValue(ctx, parsed);

                var plen: usize = 0;
                const pcstr = c.toCStringLen(ctx, &plen, parsed).?;
                defer c.freeCString(ctx, pcstr);
                assert(std.mem.eql(u8, buf[0..len], pcstr[0..plen]));
            },
            .number_parse => {
                const n = rand.int(i32);
                const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
                const parsed = json_native.parseSlice(ctx, s);
                assert(c.isException(parsed) == 0);
                defer c.freeValue(ctx, parsed);
                assert(parsed.tag == c.TAG_INT);
                assert(parsed.u.int32 == n);
            },
        }
    }
}

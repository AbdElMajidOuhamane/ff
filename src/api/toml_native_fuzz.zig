const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const c = @import("../c.zig").c;
const toml_native = @import("toml_native.zig");

// Deterministic fuzzer for native TOML parser and serializer.

pub const events_smoke: usize = 2_000;
pub const events_default: ?usize = null;

const Op = enum { parse_arbitrary, dict_roundtrip };

const toml_dict = [_][]const u8{
    "",
    "# comment\n",
    "a = 1\nb = \"hello\\nworld\"\n",
    "a.b.c = true\n",
    "[server]\nhost = '127.0.0.1'\nport = 8080\n",
    "[[items]]\nname = \"x\"\n[[items]]\nname = \"y\"\n",
    "inline = { k = [1, 2, 3], f = 3.14 }\n",
    "__proto__ = { polluted = true }\n",
    "bad = \"unterminated\n",
    "multi = \"\"\"\nline1 \\\n  line2\"\"\"\n",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    toml_native.setup(ctx);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 2);
    comptime assert(2 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [512]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .parse_arbitrary => {
                const input = fuzz.randomSlice(rand, &buf);
                const val = toml_native.parseSlice(ctx, input);
                if (c.isException(val) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    defer c.freeValue(ctx, val);
                    out.clearRetainingCapacity();
                    toml_native.serializeTable(ctx, val, "", &out, gpa, 0) catch {};
                }
            },
            .dict_roundtrip => {
                const input = fuzz.pick(rand, []const u8, &toml_dict);
                const val = toml_native.parseSlice(ctx, input);
                if (c.isException(val) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    defer c.freeValue(ctx, val);
                    out.clearRetainingCapacity();
                    try toml_native.serializeTable(ctx, val, "", &out, gpa, 0);
                }
            },
        }
    }
}

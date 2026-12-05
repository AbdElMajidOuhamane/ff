const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const tu = @import("text_utils.zig");

// Deterministic fuzzer for SIMD escapeHtmlSlice and iterative matchGlob.

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

const Op = enum { escape_html_oracle, glob_arbitrary };

const glob_dict = [_][]const u8{
    "*.zig",
    "src/**/*.zig",
    "a/**/b/**/c",
    "[a-z]?[!0-9]*",
    "***/*/**/*",
    "[unclosed",
    "",
};

fn escapeHtmlOracle(alloc: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    for (input) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(alloc, "&amp;"),
            '<' => try out.appendSlice(alloc, "&lt;"),
            '>' => try out.appendSlice(alloc, "&gt;"),
            '"' => try out.appendSlice(alloc, "&quot;"),
            '\'' => try out.appendSlice(alloc, "&#39;"),
            else => try out.append(alloc, ch),
        }
    }
}

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 2);
    comptime assert(2 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [256]u8 = undefined;
    var path_buf: [256]u8 = undefined;
    var simd_out: std.ArrayList(u8) = .empty;
    defer simd_out.deinit(gpa);
    var oracle_out: std.ArrayList(u8) = .empty;
    defer oracle_out.deinit(gpa);

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .escape_html_oracle => {
                const input = fuzz.randomSlice(rand, &buf);
                simd_out.clearRetainingCapacity();
                oracle_out.clearRetainingCapacity();

                const changed = try tu.escapeHtmlSlice(gpa, &simd_out, input);
                try escapeHtmlOracle(gpa, &oracle_out, input);

                if (!changed) {
                    assert(std.mem.eql(u8, input, oracle_out.items));
                } else {
                    assert(std.mem.eql(u8, simd_out.items, oracle_out.items));
                }
            },
            .glob_arbitrary => {
                const pat = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &glob_dict)
                else
                    fuzz.randomSlice(rand, &buf);
                const path = fuzz.randomSlice(rand, &path_buf);
                _ = tu.matchGlob(pat, path);
            },
        }
    }
}

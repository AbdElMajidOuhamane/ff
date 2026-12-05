const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const comp = @import("compression.zig");

// Deterministic fuzzer for gzip / deflate / deflate-raw / zstd compression.

pub const events_smoke: usize = 1_500;
pub const events_default: ?usize = null;

const Op = enum { roundtrip_gzip, roundtrip_deflate, roundtrip_raw, decompress_arbitrary };

const sample_dict = [_][]const u8{
    "",
    "a",
    "hello fairyfly compression! ",
    "{\"ok\":true,\"items\":[1,2,3,4,5]}",
    "\x00\xff\x1f\x8b\x08\x00\x78\x9c\x28\xb5\x2f\xfd",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [2048]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .roundtrip_gzip, .roundtrip_deflate, .roundtrip_raw => {
                const fmt: comp.Format = switch (op) {
                    .roundtrip_gzip => .gzip,
                    .roundtrip_deflate => .deflate,
                    .roundtrip_raw => .deflate_raw,
                    else => unreachable,
                };
                const input = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &sample_dict)
                else
                    fuzz.randomSlice(rand, &buf);

                const zipped = try comp.compressBytes(gpa, fmt, input);
                defer gpa.free(zipped);
                const unzipped = try comp.decompressBytes(gpa, fmt, zipped);
                defer gpa.free(unzipped);
                assert(std.mem.eql(u8, input, unzipped));
            },
            .decompress_arbitrary => {
                const fmts = [_]comp.Format{ .gzip, .deflate, .deflate_raw, .zstd };
                const fmt = fmts[rand.uintLessThan(usize, fmts.len)];
                const input = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &sample_dict)
                else
                    fuzz.randomSlice(rand, &buf);

                if (comp.decompressBytes(gpa, fmt, input)) |out| {
                    gpa.free(out);
                } else |_| {}
            },
        }
    }
}

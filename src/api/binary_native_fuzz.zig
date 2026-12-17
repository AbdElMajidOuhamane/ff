const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const bin = @import("binary_native.zig");

// Deterministic fuzzer for SIMD indexOfBytesSimd, base64, and hex.

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

const Op = enum { index_of_oracle, base64_roundtrip, hex_roundtrip };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 3);
    comptime assert(3 == @typeInfo(Op).@"enum".field_names.len);

    var hay_buf: [256]u8 = undefined;
    var needle_buf: [32]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .index_of_oracle => {
                const hay = fuzz.randomSlice(rand, &hay_buf);
                const needle = if (hay.len > 0 and rand.boolean()) blk: {
                    const s = rand.uintLessThan(usize, hay.len);
                    const e = s + rand.intRangeAtMost(usize, 0, @min(16, hay.len - s));
                    break :blk hay[s..e];
                } else fuzz.randomSlice(rand, &needle_buf);
                const start = if (hay.len > 0) rand.uintLessThan(usize, hay.len + 1) else 0;

                const got = bin.indexOfBytesSimd(hay, needle, start);
                const expected = if (needle.len == 0)
                    (if (start <= hay.len) start else null)
                else
                    std.mem.indexOfPos(u8, hay, start, needle);
                assert(got == expected);
            },
            .base64_roundtrip => {
                const raw = fuzz.randomSlice(rand, &hay_buf);
                const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
                const enc_buf = try gpa.alloc(u8, enc_len);
                defer gpa.free(enc_buf);
                const encoded = std.base64.standard.Encoder.encode(enc_buf, raw);

                const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
                const dec_buf = try gpa.alloc(u8, dec_len);
                defer gpa.free(dec_buf);
                try std.base64.standard.Decoder.decode(dec_buf, encoded);
                assert(std.mem.eql(u8, raw, dec_buf));
            },
            .hex_roundtrip => {
                const raw = fuzz.randomSlice(rand, &hay_buf);
                const hex_buf = try gpa.alloc(u8, raw.len * 2);
                defer gpa.free(hex_buf);
                const hex_chars = "0123456789abcdef";
                for (raw, 0..) |b, i| {
                    hex_buf[i * 2] = hex_chars[b >> 4];
                    hex_buf[i * 2 + 1] = hex_chars[b & 0x0f];
                }
                const out_buf = try gpa.alloc(u8, raw.len);
                defer gpa.free(out_buf);
                _ = try std.fmt.hexToBytes(out_buf, hex_buf);
                assert(std.mem.eql(u8, raw, out_buf));
            },
        }
    }
}

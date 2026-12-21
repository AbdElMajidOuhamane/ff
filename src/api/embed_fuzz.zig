const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const embed_bundle = @import("embed_bundle.zig");

const EmbedBundle = embed_bundle.EmbedBundle;

// Deterministic parser & path-normalizer fuzzer for EmbedBundle.

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

const Op = enum {
    parse_random,
    normalize_path,
    roundtrip_and_corrupt,
};

const path_dict = [_][]const u8{
    "public/index.html",
    "./public//js/app.js/",
    "/a\\b/c.txt",
    "../secret",
    "a/../b",
    "a/./b",
    "",
    "///",
    "a\x00b",
    "migrations/001.sql",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 3);
    comptime assert(3 == @typeInfo(Op).@"enum".field_names.len);

    var raw_buf: [512]u8 = undefined;
    var norm_buf1: [embed_bundle.MAX_EMBED_PATH_BYTES]u8 = undefined;
    var norm_buf2: [embed_bundle.MAX_EMBED_PATH_BYTES]u8 = undefined;
    var data_buf: [256]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .parse_random => {
                const raw = fuzz.randomSlice(rand, &raw_buf);
                if (EmbedBundle.parseCopy(gpa, raw)) |b_val| {
                    var b = b_val;
                    b.deinit();
                } else |_| {}
            },
            .normalize_path => {
                const p = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &path_dict)
                else
                    fuzz.randomSlice(rand, &raw_buf);
                if (embed_bundle.normalizeAssetPath(p, &norm_buf1)) |n1| {
                    const n2 = try embed_bundle.normalizeAssetPath(n1, &norm_buf2);
                    assert(std.mem.eql(u8, n1, n2));
                } else |_| {}
            },
            .roundtrip_and_corrupt => {
                const n_files = rand.intRangeAtMost(usize, 1, 8);
                var assets_buf: [8]embed_bundle.InputAsset = undefined;
                var p_storage: [8][32]u8 = undefined;
                var d_storage: [8][256]u8 = undefined;
                var d_lens: [8]usize = undefined;

                for (0..n_files) |i| {
                    const p = std.fmt.bufPrint(&p_storage[i], "dir_{d}/file_{d}.txt", .{ i % 3, i }) catch unreachable;
                    const d = fuzz.randomSlice(rand, &d_storage[i]);
                    d_lens[i] = d.len;
                    assets_buf[i] = .{ .path = p, .data = d_storage[i][0..d.len] };
                }

                const encoded = try embed_bundle.encode(gpa, assets_buf[0..n_files]);
                defer gpa.free(encoded);

                var bundle = try EmbedBundle.parseCopy(gpa, encoded);
                defer bundle.deinit();
                assert(bundle.count() == n_files);

                for (assets_buf[0..n_files]) |a| {
                    const got = bundle.get(a.path).?;
                    assert(std.mem.eql(u8, got.data, a.data));
                }

                // Flip a random byte -> must fail CRC/format validation.
                const bad = try gpa.dupe(u8, encoded);
                defer gpa.free(bad);
                const flip_idx = rand.uintLessThan(usize, bad.len);
                bad[flip_idx] ^= 0x5a;
                if (flip_idx >= 20 and flip_idx < 24) {
                    // Bytes 20..24 are reserved header zero-bytes (not covered by CRC); skip.
                } else {
                    assert(EmbedBundle.parseCopy(gpa, bad) == error.CorruptBundle);
                }
                _ = &data_buf;
            },
        }
    }
}

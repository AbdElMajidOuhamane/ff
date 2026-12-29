const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const s3 = @import("s3.zig");

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

const Op = enum {
    sign_headers,
    presign_legacy,
    presign_opts,
    derive_key,
    timestamp,
    sha256,
};

const methods = [_][]const u8{ "GET", "PUT", "HEAD", "DELETE", "POST" };
const endpoints = [_][]const u8{
    "https://s3.us-east-1.amazonaws.com",
    "https://r2.example.com/",
    "http://127.0.0.1:9000/prefix/",
};
const regions = [_][]const u8{ "us-east-1", "eu-west-1", "auto" };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 6);
    comptime assert(6 == @typeInfo(Op).@"enum".field_names.len);

    var key_buf: [1200]u8 = undefined;
    var val_buf: [300]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        const method = fuzz.pick(rand, []const u8, &methods);
        const endpoint = fuzz.pick(rand, []const u8, &endpoints);
        const region = fuzz.pick(rand, []const u8, &regions);
        const unix_sec = rand.intRangeAtMost(i64, 0, 2_500_000_000);

        switch (op) {
            .sign_headers => {
                const payload = fuzz.randomSlice(rand, &val_buf);
                const tok = if (rand.boolean()) "tok/1" else "";
                const res = try s3.signSigV4(
                    gpa,
                    method,
                    "s3.example.com",
                    "/bucket/obj",
                    "",
                    payload,
                    region,
                    "AKID",
                    "SECRET",
                    tok,
                    unix_sec,
                );
                defer gpa.free(res.authorization);
                assert(std.mem.startsWith(u8, res.authorization, "AWS4-HMAC-SHA256 "));
            },
            .presign_legacy => {
                const exp = rand.intRangeAtMost(u32, 1, 86400);
                const url = try s3.presignSigV4(gpa, method, endpoint, "/b/k", region, "AKID", "SECRET", exp, unix_sec);
                defer gpa.free(url);
                assert(std.mem.indexOf(u8, url, "X-Amz-Signature=") != null);
            },
            .presign_opts => {
                const key = fuzz.randomSlice(rand, &key_buf);
                const exp: u32 = switch (rand.intRangeLessThan(u8, 0, 4)) {
                    0 => 0,
                    1 => s3.MAX_PRESIGN_EXPIRES_SEC + 1,
                    else => rand.intRangeAtMost(u32, 1, s3.MAX_PRESIGN_EXPIRES_SEC),
                };
                const res = s3.presignSigV4WithOpts(
                    gpa,
                    method,
                    endpoint,
                    "bucket",
                    key,
                    region,
                    "AKID+1",
                    "SECRET",
                    .{
                        .expires_sec = exp,
                        .session_token = if (rand.boolean()) "ST/1=2" else "",
                        .content_type = if (rand.boolean()) "application/octet-stream" else "",
                        .content_disposition = if (rand.boolean()) "attachment; filename=\"a.bin\"" else "",
                        .cache_control = if (rand.boolean()) "max-age=60" else "",
                        .force_path_style = rand.boolean(),
                    },
                    unix_sec,
                );
                if (exp == 0 or exp > s3.MAX_PRESIGN_EXPIRES_SEC) {
                    assert(res == error.InvalidExpires);
                } else if (key.len > s3.MAX_S3_KEY_BYTES) {
                    assert(res == error.KeyTooLong);
                } else {
                    const url = try res;
                    defer gpa.free(url);
                    assert(std.mem.indexOf(u8, url, "X-Amz-Algorithm=AWS4-HMAC-SHA256") != null);
                    assert(std.mem.indexOf(u8, url, "X-Amz-Signature=") != null);
                }
            },
            .derive_key => {
                const sec = fuzz.randomSlice(rand, &val_buf);
                const k1 = s3.deriveSigningKey(sec, "20261225", region, "s3");
                const k2 = s3.deriveSigningKey(sec, "20261225", region, "s3");
                assert(std.mem.eql(u8, &k1, &k2));
                if (sec.len + 4 > 64) {
                    assert(!std.mem.eql(u8, &k1, &std.mem.zeroes([32]u8)));
                }
            },
            .timestamp => {
                var out: [16]u8 = undefined;
                const ts = s3.formatIsoTimestamp(unix_sec, &out);
                assert(ts.len == 16);
                assert(ts[8] == 'T');
                assert(ts[15] == 'Z');
            },
            .sha256 => {
                const data = fuzz.randomSlice(rand, &val_buf);
                var out: [64]u8 = undefined;
                const hex = s3.sha256Hex(data, &out);
                assert(hex.len == 64);
            },
        }
    }
}

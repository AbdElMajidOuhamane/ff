//! Deterministic fuzzer for WebCrypto pure helpers (base64url, AES-CBC/CTR/GCM/KW,
//! IEEE P1363 -> ECDSA_SIG, SPKI/PKCS8 DER parsers).

const std = @import("std");
const fuzz = @import("../testing/fuzz.zig");
const wc = @import("webcrypto.zig");
const bssl = @import("../boringssl.zig").bssl;

pub const events_smoke: usize = 2000;
pub const events_default: ?usize = null;

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rng = prng.random();
    const max_events = args.events_max orelse 50_000;

    var buf: [256]u8 = undefined;
    var key: [32]u8 = undefined;
    var iv: [16]u8 = undefined;

    var i: usize = 0;
    while (i < max_events) : (i += 1) {
        const op = rng.intRangeLessThan(u8, 0, 7);
        const n = rng.intRangeLessThan(usize, 0, buf.len);
        rng.bytes(buf[0..n]);
        const data = buf[0..n];

        switch (op) {
            0 => {
                // Base64url round-trip + malformed decode
                const enc = wc.base64UrlEncode(gpa, data) catch continue;
                defer gpa.free(enc);
                const dec = wc.base64UrlDecode(gpa, enc) catch unreachable;
                defer gpa.free(dec);
                std.debug.assert(std.mem.eql(u8, data, dec));
                if (wc.base64UrlDecode(gpa, data)) |d| gpa.free(d) else |_| {}
            },
            1 => {
                if (!wc.has_bssl) continue;
                const klen: usize = switch (rng.intRangeLessThan(u8, 0, 3)) {
                    0 => 16,
                    1 => 24,
                    else => 32,
                };
                rng.bytes(key[0..klen]);
                rng.bytes(&iv);
                if (wc.aesCbcEncrypt(gpa, key[0..klen], &iv, data)) |ct| {
                    defer gpa.free(ct);
                    const pt = wc.aesCbcDecrypt(gpa, key[0..klen], &iv, ct) catch unreachable;
                    defer gpa.free(pt);
                    std.debug.assert(std.mem.eql(u8, data, pt));
                } else |_| {}
                if (wc.aesCbcDecrypt(gpa, key[0..klen], &iv, data)) |pt| gpa.free(pt) else |_| {}
            },
            2 => {
                if (!wc.has_bssl) continue;
                const klen: usize = switch (rng.intRangeLessThan(u8, 0, 3)) {
                    0 => 16,
                    1 => 24,
                    else => 32,
                };
                rng.bytes(key[0..klen]);
                rng.bytes(&iv);
                const bits: u32 = if (rng.boolean()) 128 else rng.intRangeAtMost(u32, 1, 127);
                if (wc.aesCtrCrypt(gpa, key[0..klen], &iv, bits, data)) |ct| {
                    defer gpa.free(ct);
                    const pt = wc.aesCtrCrypt(gpa, key[0..klen], &iv, bits, ct) catch unreachable;
                    defer gpa.free(pt);
                    std.debug.assert(std.mem.eql(u8, data, pt));
                } else |_| {}
            },
            3 => {
                if (!wc.has_bssl) continue;
                rng.bytes(key[0..32]);
                const iv_len = rng.intRangeAtMost(usize, 1, 24);
                var iv_buf: [24]u8 = undefined;
                rng.bytes(iv_buf[0..iv_len]);
                const tag_len: usize = rng.intRangeAtMost(usize, 12, 16);
                if (wc.aesGcmEncrypt(gpa, key[0..32], iv_buf[0..iv_len], "aad", tag_len, data)) |ct| {
                    defer gpa.free(ct);
                    const pt = wc.aesGcmDecrypt(gpa, key[0..32], iv_buf[0..iv_len], "aad", tag_len, ct) catch unreachable;
                    defer gpa.free(pt);
                    std.debug.assert(std.mem.eql(u8, data, pt));
                } else |_| {}
                if (wc.aesGcmDecrypt(gpa, key[0..32], iv_buf[0..iv_len], "aad", tag_len, data)) |pt| gpa.free(pt) else |_| {}
            },
            4 => {
                if (!wc.has_bssl) continue;
                const klen: usize = switch (rng.intRangeLessThan(u8, 0, 3)) {
                    0 => 16,
                    1 => 24,
                    else => 32,
                };
                rng.bytes(key[0..klen]);
                const aligned = (n / 8) * 8;
                if (aligned >= 16) {
                    if (wc.aesKwWrap(gpa, key[0..klen], data[0..aligned])) |w| {
                        defer gpa.free(w);
                        const u = wc.aesKwUnwrap(gpa, key[0..klen], w) catch unreachable;
                        defer gpa.free(u);
                        std.debug.assert(std.mem.eql(u8, data[0..aligned], u));
                    } else |_| {}
                }
                if (wc.aesKwUnwrap(gpa, key[0..klen], data)) |u| gpa.free(u) else |_| {}
            },
            5 => {
                if (!wc.has_bssl) continue;
                if (wc.parseSpkiPublicKey(data)) |pk| bssl.EVP_PKEY_free(pk);
                if (wc.parsePkcs8PrivateKey(data)) |pk| bssl.EVP_PKEY_free(pk);
            },
            else => {
                if (!wc.has_bssl) continue;
                const clen: usize = switch (rng.intRangeLessThan(u8, 0, 3)) {
                    0 => 32,
                    1 => 48,
                    else => 66,
                };
                if (wc.p1363ToEcdsaSig(data, clen)) |sig| {
                    defer bssl.ECDSA_SIG_free(sig);
                    const back = wc.ecdsaSigToP1363(gpa, sig, clen) catch continue;
                    defer gpa.free(back);
                    std.debug.assert(back.len == clen * 2);
                }
            },
        }
    }
}

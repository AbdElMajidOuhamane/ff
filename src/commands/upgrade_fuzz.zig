//! Deterministic fuzzer for `upgrade` checksum manifest parsing and
//! Ed25519 signature verification (`upgrade.expectedDigest`, `parseHexKey`,
//! `parseHexSig`, `verifyManifestSignature`).

const std = @import("std");
const fuzz = @import("../testing/fuzz.zig");
const upgrade = @import("upgrade.zig");

pub const events_smoke: usize = 5_000;
pub const events_default: ?usize = null;

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rng = prng.random();
    const limit = args.events_max orelse 200_000;

    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        switch (rng.uintLessThan(u8, 4)) {
            0 => {
                // Fuzz expectedDigest on arbitrary manifest lines
                const len = rng.uintLessThan(usize, buf.len);
                rng.bytes(buf[0..len]);
                _ = upgrade.expectedDigest(buf[0..len], "ff-linux-x86_64");
            },
            1 => {
                // Fuzz parseHexKey on random/near-64-byte inputs
                const len = if (rng.boolean()) 64 else rng.uintLessThan(usize, 80);
                rng.bytes(buf[0..len]);
                _ = upgrade.parseHexKey(buf[0..len]) catch {};
            },
            2 => {
                // Fuzz parseHexSig on random/near-128-byte inputs
                const len = if (rng.boolean()) 128 else rng.uintLessThan(usize, 144);
                rng.bytes(buf[0..len]);
                _ = upgrade.parseHexSig(buf[0..len]) catch {};
            },
            else => {
                // Fuzz Ed25519 verifyManifestSignature with valid and tampered inputs
                var seed_bytes: [32]u8 = undefined;
                rng.bytes(&seed_bytes);
                const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed_bytes) catch continue;
                const pk_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
                const msg_len = rng.uintLessThan(usize, 128);
                rng.bytes(buf[0..msg_len]);
                const sig = kp.sign(buf[0..msg_len], null) catch continue;
                const sig_hex = std.fmt.bytesToHex(sig.toBytes(), .lower);

                upgrade.verifyManifestSignature(buf[0..msg_len], &sig_hex, &pk_hex) catch unreachable;
                if (msg_len > 0) {
                    buf[0] ^= 0xff;
                    if (upgrade.verifyManifestSignature(buf[0..msg_len], &sig_hex, &pk_hex)) |_| {
                        unreachable;
                    } else |_| {}
                }
            },
        }
    }
}

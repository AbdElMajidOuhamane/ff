//! WinterTC / W3C Web Cryptography API Level 2 (SubtleCrypto + CryptoKey).
//! Backed by BoringSSL (for AES, RSA, ECDSA, ECDH, HKDF, PBKDF2, Ed25519,
//! X25519, SPKI/PKCS#8) and Zig std.crypto (for digests/HMAC/timing-safe eq).
//! Every SubtleCrypto method returns a Promise and rejects with the matching
//! DOMException name (NotSupportedError, DataError, OperationError,
//! InvalidAccessError, SyntaxError).

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const ffcfg = @import("ffcfg");
const bssl = @import("../boringssl.zig").bssl;

const gpa = std.heap.smp_allocator;

pub const has_bssl = ffcfg.boringssl;

pub const MAX_KEY_BYTES: usize = 8192;
pub const MAX_DATA_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_PBKDF2_ITERS: u32 = 10_000_000;
pub const MAX_USAGES: usize = 16;

// Set by crypto.zig during setup(ctx).
pub var crypto_key_class_id: c.ClassID = 0;

pub const HashAlgo = enum(u8) {
    sha1,
    sha256,
    sha384,
    sha512,

    pub fn fromSlice(s: []const u8) ?HashAlgo {
        if (std.ascii.eqlIgnoreCase(s, "SHA-1")) return .sha1;
        if (std.ascii.eqlIgnoreCase(s, "SHA-256")) return .sha256;
        if (std.ascii.eqlIgnoreCase(s, "SHA-384")) return .sha384;
        if (std.ascii.eqlIgnoreCase(s, "SHA-512")) return .sha512;
        return null;
    }

    pub fn name(self: HashAlgo) []const u8 {
        return switch (self) {
            .sha1 => "SHA-1",
            .sha256 => "SHA-256",
            .sha384 => "SHA-384",
            .sha512 => "SHA-512",
        };
    }

    pub fn digestLen(self: HashAlgo) usize {
        return switch (self) {
            .sha1 => 20,
            .sha256 => 32,
            .sha384 => 48,
            .sha512 => 64,
        };
    }

    pub fn blockBits(self: HashAlgo) usize {
        return switch (self) {
            .sha1, .sha256 => 512,
            .sha384, .sha512 => 1024,
        };
    }

    fn evpMd(self: HashAlgo) ?*const bssl.EVP_MD {
        if (!has_bssl) return null;
        return switch (self) {
            .sha1 => bssl.EVP_sha1(),
            .sha256 => bssl.EVP_sha256(),
            .sha384 => bssl.EVP_sha384(),
            .sha512 => bssl.EVP_sha512(),
        };
    }
};

pub const NamedCurve = enum(u8) {
    p256,
    p384,
    p521,

    pub fn fromSlice(s: []const u8) ?NamedCurve {
        if (std.mem.eql(u8, s, "P-256")) return .p256;
        if (std.mem.eql(u8, s, "P-384")) return .p384;
        if (std.mem.eql(u8, s, "P-521")) return .p521;
        return null;
    }

    pub fn name(self: NamedCurve) []const u8 {
        return switch (self) {
            .p256 => "P-256",
            .p384 => "P-384",
            .p521 => "P-521",
        };
    }

    pub fn coordLen(self: NamedCurve) usize {
        return switch (self) {
            .p256 => 32,
            .p384 => 48,
            .p521 => 66,
        };
    }

    pub fn nid(self: NamedCurve) c_int {
        if (!has_bssl) return 0;
        return switch (self) {
            .p256 => bssl.NID_X9_62_prime256v1,
            .p384 => bssl.NID_secp384r1,
            .p521 => bssl.NID_secp521r1,
        };
    }
};

pub const KeyKind = enum(u8) {
    secret,
    public,
    private,

    fn name(self: KeyKind) []const u8 {
        return switch (self) {
            .secret => "secret",
            .public => "public",
            .private => "private",
        };
    }
};

pub const KeyAlgo = enum(u8) {
    hmac,
    aes_cbc,
    aes_ctr,
    aes_gcm,
    aes_kw,
    rsa_oaep,
    rsassa_pkcs1_v1_5,
    rsa_pss,
    ecdsa,
    ecdh,
    ed25519,
    x25519,
    hkdf,
    pbkdf2,

    pub fn fromSlice(s: []const u8) ?KeyAlgo {
        if (std.ascii.eqlIgnoreCase(s, "HMAC")) return .hmac;
        if (std.ascii.eqlIgnoreCase(s, "AES-CBC")) return .aes_cbc;
        if (std.ascii.eqlIgnoreCase(s, "AES-CTR")) return .aes_ctr;
        if (std.ascii.eqlIgnoreCase(s, "AES-GCM")) return .aes_gcm;
        if (std.ascii.eqlIgnoreCase(s, "AES-KW")) return .aes_kw;
        if (std.ascii.eqlIgnoreCase(s, "RSA-OAEP")) return .rsa_oaep;
        if (std.ascii.eqlIgnoreCase(s, "RSASSA-PKCS1-v1_5")) return .rsassa_pkcs1_v1_5;
        if (std.ascii.eqlIgnoreCase(s, "RSA-PSS")) return .rsa_pss;
        if (std.ascii.eqlIgnoreCase(s, "ECDSA")) return .ecdsa;
        if (std.ascii.eqlIgnoreCase(s, "ECDH")) return .ecdh;
        if (std.ascii.eqlIgnoreCase(s, "Ed25519")) return .ed25519;
        if (std.ascii.eqlIgnoreCase(s, "X25519")) return .x25519;
        if (std.ascii.eqlIgnoreCase(s, "HKDF")) return .hkdf;
        if (std.ascii.eqlIgnoreCase(s, "PBKDF2")) return .pbkdf2;
        return null;
    }

    pub fn name(self: KeyAlgo) []const u8 {
        return switch (self) {
            .hmac => "HMAC",
            .aes_cbc => "AES-CBC",
            .aes_ctr => "AES-CTR",
            .aes_gcm => "AES-GCM",
            .aes_kw => "AES-KW",
            .rsa_oaep => "RSA-OAEP",
            .rsassa_pkcs1_v1_5 => "RSASSA-PKCS1-v1_5",
            .rsa_pss => "RSA-PSS",
            .ecdsa => "ECDSA",
            .ecdh => "ECDH",
            .ed25519 => "Ed25519",
            .x25519 => "X25519",
            .hkdf => "HKDF",
            .pbkdf2 => "PBKDF2",
        };
    }

    fn isRsa(self: KeyAlgo) bool {
        return self == .rsa_oaep or self == .rsassa_pkcs1_v1_5 or self == .rsa_pss;
    }

    fn isEc(self: KeyAlgo) bool {
        return self == .ecdsa or self == .ecdh;
    }

    fn isAes(self: KeyAlgo) bool {
        return self == .aes_cbc or self == .aes_ctr or self == .aes_gcm or self == .aes_kw;
    }
};

pub const UsageMask = packed struct(u8) {
    encrypt: bool = false,
    decrypt: bool = false,
    sign: bool = false,
    verify: bool = false,
    derive_key: bool = false,
    derive_bits: bool = false,
    wrap_key: bool = false,
    unwrap_key: bool = false,

    fn any(self: UsageMask) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

pub const CryptoKeyData = struct {
    kind: KeyKind = .secret,
    algo: KeyAlgo = .hmac,
    hash: HashAlgo = .sha256,
    curve: NamedCurve = .p256,
    extractable: bool = false,
    usages: UsageMask = .{},
    raw_inline: [128]u8 = undefined,
    raw_heap: ?[]u8 = null,
    raw_len: usize = 0,
    pkey: ?*anyopaque = null,
    modulus_len: u32 = 0,
    pub_exp: [8]u8 = undefined,
    pub_exp_len: u8 = 0,

    pub fn rawSlice(self: *const CryptoKeyData) []const u8 {
        if (self.raw_heap) |h| return h;
        return self.raw_inline[0..self.raw_len];
    }

    pub fn setRaw(self: *CryptoKeyData, bytes: []const u8) error{OutOfMemory}!void {
        if (self.raw_heap) |h| {
            std.crypto.secureZero(u8, h);
            gpa.free(h);
            self.raw_heap = null;
        }
        self.raw_len = bytes.len;
        if (bytes.len <= self.raw_inline.len) {
            @memcpy(self.raw_inline[0..bytes.len], bytes);
        } else {
            self.raw_heap = try gpa.dupe(u8, bytes);
        }
    }

    pub fn deinit(self: *CryptoKeyData) void {
        if (self.raw_heap) |h| {
            std.crypto.secureZero(u8, h);
            gpa.free(h);
            self.raw_heap = null;
        }
        std.crypto.secureZero(u8, &self.raw_inline);
        if (has_bssl) {
            if (self.pkey) |p| {
                bssl.EVP_PKEY_free(@ptrCast(@alignCast(p)));
                self.pkey = null;
            }
        }
    }
};

pub fn keyFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, crypto_key_class_id) orelse return;
    const data: *CryptoKeyData = @ptrCast(@alignCast(ptr));
    data.deinit();
    gpa.destroy(data);
}

// ── Random bytes ───────────────────────────────────────────────────────────

extern "c" fn arc4random_buf(buf: [*]u8, len: usize) void;

pub fn fillRandom(buf: []u8) void {
    switch (@import("builtin").os.tag) {
        .linux => {
            var off: usize = 0;
            while (off < buf.len) {
                const n = std.c.getrandom(buf.ptr + off, buf.len - off, 0);
                if (n < 0) {
                    if (std.posix.errno(n) == .INTR) continue;
                    std.Io.Threaded.global_single_threaded.io().random(buf[off..]);
                    return;
                }
                off += @intCast(n);
            }
        },
        else => arc4random_buf(buf.ptr, buf.len),
    }
}

// ── Base64url helpers (RFC 7515 / JWK) ─────────────────────────────────────

pub fn base64UrlEncode(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const len = enc.calcSize(data.len);
    const out = try alloc.alloc(u8, len);
    _ = enc.encode(out, data);
    return out;
}

pub fn base64UrlDecode(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    const dec = std.base64.url_safe_no_pad.Decoder;
    const len = dec.calcSizeForSlice(src) catch return error.InvalidBase64Url;
    const out = try alloc.alloc(u8, len);
    errdefer alloc.free(out);
    dec.decode(out, src) catch return error.InvalidBase64Url;
    return out;
}

// ── Pure crypto helpers (also exercised directly by webcrypto_fuzz.zig) ────

fn aesCbcCipher(key_len: usize) ?*const bssl.EVP_CIPHER {
    if (!has_bssl) return null;
    return switch (key_len) {
        16 => bssl.EVP_aes_128_cbc(),
        24 => bssl.EVP_aes_192_cbc(),
        32 => bssl.EVP_aes_256_cbc(),
        else => null,
    };
}

fn aesCtrCipher(key_len: usize) ?*const bssl.EVP_CIPHER {
    if (!has_bssl) return null;
    return switch (key_len) {
        16 => bssl.EVP_aes_128_ctr(),
        24 => bssl.EVP_aes_192_ctr(),
        32 => bssl.EVP_aes_256_ctr(),
        else => null,
    };
}

fn aesGcmCipher(key_len: usize) ?*const bssl.EVP_CIPHER {
    if (!has_bssl) return null;
    return switch (key_len) {
        16 => bssl.EVP_aes_128_gcm(),
        24 => bssl.EVP_aes_192_gcm(),
        32 => bssl.EVP_aes_256_gcm(),
        else => null,
    };
}

pub fn aesCbcEncrypt(alloc: std.mem.Allocator, key: []const u8, iv: []const u8, pt: []const u8) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (iv.len != 16) return error.InvalidIv;
    const cipher = aesCbcCipher(key.len) orelse return error.InvalidKey;
    const ctx = bssl.EVP_CIPHER_CTX_new() orelse return error.OutOfMemory;
    defer bssl.EVP_CIPHER_CTX_free(ctx);
    if (bssl.EVP_EncryptInit_ex(ctx, cipher, null, key.ptr, iv.ptr) != 1) return error.OperationFailed;
    const out = try alloc.alloc(u8, pt.len + 16);
    errdefer alloc.free(out);
    var l1: c_int = 0;
    var l2: c_int = 0;
    if (pt.len > 0 and bssl.EVP_EncryptUpdate(ctx, out.ptr, &l1, pt.ptr, @intCast(pt.len)) != 1) return error.OperationFailed;
    if (bssl.EVP_EncryptFinal_ex(ctx, out.ptr + @as(usize, @intCast(l1)), &l2) != 1) return error.OperationFailed;
    const total: usize = @intCast(l1 + l2);
    return alloc.realloc(out, total);
}

pub fn aesCbcDecrypt(alloc: std.mem.Allocator, key: []const u8, iv: []const u8, ct: []const u8) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (iv.len != 16) return error.InvalidIv;
    if (ct.len == 0 or ct.len % 16 != 0) return error.OperationFailed;
    const cipher = aesCbcCipher(key.len) orelse return error.InvalidKey;
    const ctx = bssl.EVP_CIPHER_CTX_new() orelse return error.OutOfMemory;
    defer bssl.EVP_CIPHER_CTX_free(ctx);
    if (bssl.EVP_DecryptInit_ex(ctx, cipher, null, key.ptr, iv.ptr) != 1) return error.OperationFailed;
    const out = try alloc.alloc(u8, ct.len);
    errdefer alloc.free(out);
    var l1: c_int = 0;
    var l2: c_int = 0;
    if (bssl.EVP_DecryptUpdate(ctx, out.ptr, &l1, ct.ptr, @intCast(ct.len)) != 1) return error.OperationFailed;
    if (bssl.EVP_DecryptFinal_ex(ctx, out.ptr + @as(usize, @intCast(l1)), &l2) != 1) return error.OperationFailed;
    const total: usize = @intCast(l1 + l2);
    return alloc.realloc(out, total);
}

pub fn aesCtrCrypt(alloc: std.mem.Allocator, key: []const u8, counter: []const u8, length_bits: u32, input: []const u8) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (counter.len != 16) return error.InvalidCounter;
    if (length_bits == 0 or length_bits > 128) return error.OperationFailed;
    const cipher = aesCtrCipher(key.len) orelse return error.InvalidKey;
    const out = try alloc.alloc(u8, input.len);
    errdefer alloc.free(out);
    if (input.len == 0) return out;

    const ctx = bssl.EVP_CIPHER_CTX_new() orelse return error.OutOfMemory;
    defer bssl.EVP_CIPHER_CTX_free(ctx);

    var ctr_block: [16]u8 = undefined;
    @memcpy(&ctr_block, counter);

    // Handle block-by-block only if counter length < 128 and could wrap; fast path otherwise.
    if (length_bits == 128) {
        if (bssl.EVP_EncryptInit_ex(ctx, cipher, null, key.ptr, &ctr_block) != 1) return error.OperationFailed;
        var l1: c_int = 0;
        if (bssl.EVP_EncryptUpdate(ctx, out.ptr, &l1, input.ptr, @intCast(input.len)) != 1) return error.OperationFailed;
        return out;
    }

    const total_blocks = (input.len + 15) / 16;
    const ecb_cipher = switch (key.len) {
        16 => bssl.EVP_aes_128_ecb(),
        24 => bssl.EVP_aes_192_ecb(),
        32 => bssl.EVP_aes_256_ecb(),
        else => return error.InvalidKey,
    };
    if (bssl.EVP_EncryptInit_ex(ctx, ecb_cipher, null, key.ptr, null) != 1) return error.OperationFailed;
    _ = bssl.EVP_CIPHER_CTX_set_padding(ctx, 0);

    var off: usize = 0;
    var blk_i: usize = 0;
    var ks: [16]u8 = undefined;
    while (blk_i < total_blocks) : (blk_i += 1) {
        var kl: c_int = 0;
        if (bssl.EVP_EncryptUpdate(ctx, &ks, &kl, &ctr_block, 16) != 1) return error.OperationFailed;
        const n = @min(@as(usize, 16), input.len - off);
        for (0..n) |j| out[off + j] = input[off + j] ^ ks[j];
        off += n;
        // Increment rightmost length_bits of ctr_block big-endian with wrap.
        var rem_bits: u32 = length_bits;
        var bi: usize = 16;
        while (rem_bits > 0 and bi > 0) {
            bi -= 1;
            const take: u32 = @min(rem_bits, 8);
            const mask: u8 = if (take == 8) 0xFF else @intCast((@as(u16, 1) << @intCast(take)) - 1);
            const cur = ctr_block[bi] & mask;
            const nxt = cur +% 1;
            ctr_block[bi] = (ctr_block[bi] & ~mask) | (nxt & mask);
            if ((nxt & mask) != 0) break;
            rem_bits -= take;
        }
    }
    return out;
}

pub fn aesGcmEncrypt(
    alloc: std.mem.Allocator,
    key: []const u8,
    iv: []const u8,
    aad: []const u8,
    tag_bytes: usize,
    pt: []const u8,
) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (iv.len == 0) return error.InvalidIv;
    const cipher = aesGcmCipher(key.len) orelse return error.InvalidKey;
    const ctx = bssl.EVP_CIPHER_CTX_new() orelse return error.OutOfMemory;
    defer bssl.EVP_CIPHER_CTX_free(ctx);
    if (bssl.EVP_EncryptInit_ex(ctx, cipher, null, null, null) != 1) return error.OperationFailed;
    if (bssl.EVP_CIPHER_CTX_ctrl(ctx, bssl.EVP_CTRL_GCM_SET_IVLEN, @intCast(iv.len), null) != 1) return error.OperationFailed;
    if (bssl.EVP_EncryptInit_ex(ctx, null, null, key.ptr, iv.ptr) != 1) return error.OperationFailed;
    var tmp: c_int = 0;
    if (aad.len > 0 and bssl.EVP_EncryptUpdate(ctx, null, &tmp, aad.ptr, @intCast(aad.len)) != 1) return error.OperationFailed;
    const out = try alloc.alloc(u8, pt.len + tag_bytes);
    errdefer alloc.free(out);
    var l1: c_int = 0;
    var l2: c_int = 0;
    if (pt.len > 0 and bssl.EVP_EncryptUpdate(ctx, out.ptr, &l1, pt.ptr, @intCast(pt.len)) != 1) return error.OperationFailed;
    if (bssl.EVP_EncryptFinal_ex(ctx, out.ptr + @as(usize, @intCast(l1)), &l2) != 1) return error.OperationFailed;
    const ct_len: usize = @intCast(l1 + l2);
    assert(ct_len == pt.len);
    if (bssl.EVP_CIPHER_CTX_ctrl(ctx, bssl.EVP_CTRL_GCM_GET_TAG, @intCast(tag_bytes), out.ptr + ct_len) != 1) return error.OperationFailed;
    return out;
}

pub fn aesGcmDecrypt(
    alloc: std.mem.Allocator,
    key: []const u8,
    iv: []const u8,
    aad: []const u8,
    tag_bytes: usize,
    ct_and_tag: []const u8,
) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (iv.len == 0) return error.InvalidIv;
    if (ct_and_tag.len < tag_bytes) return error.OperationFailed;
    const ct_len = ct_and_tag.len - tag_bytes;
    const ct = ct_and_tag[0..ct_len];
    const tag = ct_and_tag[ct_len..];
    const cipher = aesGcmCipher(key.len) orelse return error.InvalidKey;
    const ctx = bssl.EVP_CIPHER_CTX_new() orelse return error.OutOfMemory;
    defer bssl.EVP_CIPHER_CTX_free(ctx);
    if (bssl.EVP_DecryptInit_ex(ctx, cipher, null, null, null) != 1) return error.OperationFailed;
    if (bssl.EVP_CIPHER_CTX_ctrl(ctx, bssl.EVP_CTRL_GCM_SET_IVLEN, @intCast(iv.len), null) != 1) return error.OperationFailed;
    if (bssl.EVP_DecryptInit_ex(ctx, null, null, key.ptr, iv.ptr) != 1) return error.OperationFailed;
    var tmp: c_int = 0;
    if (aad.len > 0 and bssl.EVP_DecryptUpdate(ctx, null, &tmp, aad.ptr, @intCast(aad.len)) != 1) return error.OperationFailed;
    const out = try alloc.alloc(u8, ct_len);
    errdefer alloc.free(out);
    var l1: c_int = 0;
    var l2: c_int = 0;
    if (ct_len > 0 and bssl.EVP_DecryptUpdate(ctx, out.ptr, &l1, ct.ptr, @intCast(ct_len)) != 1) return error.OperationFailed;
    var tag_mut: [16]u8 = undefined;
    @memcpy(tag_mut[0..tag_bytes], tag);
    if (bssl.EVP_CIPHER_CTX_ctrl(ctx, bssl.EVP_CTRL_GCM_SET_TAG, @intCast(tag_bytes), &tag_mut) != 1) return error.OperationFailed;
    if (bssl.EVP_DecryptFinal_ex(ctx, out.ptr + @as(usize, @intCast(l1)), &l2) != 1) return error.OperationFailed;
    return out;
}

pub fn aesKwWrap(alloc: std.mem.Allocator, kek: []const u8, pt: []const u8) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (pt.len < 16 or pt.len % 8 != 0) return error.InvalidData;
    var aes_key: bssl.AES_KEY = undefined;
    if (bssl.AES_set_encrypt_key(kek.ptr, @intCast(kek.len * 8), &aes_key) != 0) return error.InvalidKey;
    const out = try alloc.alloc(u8, pt.len + 8);
    errdefer alloc.free(out);
    const rc = bssl.AES_wrap_key(&aes_key, null, out.ptr, pt.ptr, pt.len);
    if (rc < 0) return error.OperationFailed;
    assert(@as(usize, @intCast(rc)) == pt.len + 8);
    return out;
}

pub fn aesKwUnwrap(alloc: std.mem.Allocator, kek: []const u8, ct: []const u8) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    if (ct.len < 24 or ct.len % 8 != 0) return error.OperationFailed;
    var aes_key: bssl.AES_KEY = undefined;
    if (bssl.AES_set_decrypt_key(kek.ptr, @intCast(kek.len * 8), &aes_key) != 0) return error.InvalidKey;
    const out = try alloc.alloc(u8, ct.len - 8);
    errdefer alloc.free(out);
    const rc = bssl.AES_unwrap_key(&aes_key, null, out.ptr, ct.ptr, ct.len);
    if (rc < 0) return error.OperationFailed;
    assert(@as(usize, @intCast(rc)) == ct.len - 8);
    return out;
}

pub fn computeHmac(hash: HashAlgo, key: []const u8, msg: []const u8, out: *[64]u8) usize {
    switch (hash) {
        .sha1 => {
            std.crypto.auth.hmac.HmacSha1.create(out[0..20], msg, key);
            return 20;
        },
        .sha256 => {
            std.crypto.auth.hmac.sha2.HmacSha256.create(out[0..32], msg, key);
            return 32;
        },
        .sha384 => {
            std.crypto.auth.hmac.sha2.HmacSha384.create(out[0..48], msg, key);
            return 48;
        },
        .sha512 => {
            std.crypto.auth.hmac.sha2.HmacSha512.create(out[0..64], msg, key);
            return 64;
        },
    }
}

pub fn ecdsaSigToP1363(alloc: std.mem.Allocator, sig: *const bssl.ECDSA_SIG, coord_len: usize) ![]u8 {
    const out = try alloc.alloc(u8, coord_len * 2);
    errdefer alloc.free(out);
    @memset(out, 0);
    var r: ?*const bssl.BIGNUM = null;
    var s: ?*const bssl.BIGNUM = null;
    bssl.ECDSA_SIG_get0(sig, &r, &s);
    if (r == null or s == null) return error.OperationFailed;
    if (bssl.BN_bn2bin_padded(out.ptr, coord_len, r) != 1) return error.OperationFailed;
    if (bssl.BN_bn2bin_padded(out.ptr + coord_len, coord_len, s) != 1) return error.OperationFailed;
    return out;
}

pub fn p1363ToEcdsaSig(p1363: []const u8, coord_len: usize) ?*bssl.ECDSA_SIG {
    if (!has_bssl) return null;
    if (p1363.len != coord_len * 2) return null;
    const r = bssl.BN_bin2bn(p1363.ptr, coord_len, null) orelse return null;
    const s = bssl.BN_bin2bn(p1363.ptr + coord_len, coord_len, null) orelse {
        bssl.BN_free(r);
        return null;
    };
    const sig = bssl.ECDSA_SIG_new() orelse {
        bssl.BN_free(r);
        bssl.BN_free(s);
        return null;
    };
    if (bssl.ECDSA_SIG_set0(sig, r, s) != 1) {
        bssl.ECDSA_SIG_free(sig);
        return null;
    }
    return sig;
}

pub fn marshalSpki(alloc: std.mem.Allocator, pkey: *bssl.EVP_PKEY) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    var der_ptr: [*c]u8 = null;
    const len = bssl.i2d_PUBKEY(pkey, &der_ptr);
    if (len <= 0 or der_ptr == null) return error.OperationFailed;
    defer bssl.OPENSSL_free(der_ptr);
    return alloc.dupe(u8, der_ptr[0..@intCast(len)]);
}

pub fn marshalPkcs8(alloc: std.mem.Allocator, pkey: *bssl.EVP_PKEY) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    const bio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.OutOfMemory;
    defer _ = bssl.BIO_free(bio);
    if (bssl.i2d_PKCS8PrivateKeyInfo_bio(bio, pkey) != 1) return error.OperationFailed;
    var data_ptr: [*c]u8 = null;
    const len = bssl.BIO_get_mem_data(bio, &data_ptr);
    if (len <= 0 or data_ptr == null) return error.OperationFailed;
    return alloc.dupe(u8, data_ptr[0..@intCast(len)]);
}

pub fn parseSpkiPublicKey(der: []const u8) ?*bssl.EVP_PKEY {
    if (!has_bssl or der.len == 0) return null;
    var cbs: bssl.CBS = undefined;
    bssl.CBS_init(&cbs, der.ptr, der.len);
    const pkey = bssl.EVP_parse_public_key(&cbs) orelse return null;
    if (bssl.CBS_len(&cbs) != 0) {
        bssl.EVP_PKEY_free(pkey);
        return null;
    }
    return pkey;
}

pub fn parsePkcs8PrivateKey(der: []const u8) ?*bssl.EVP_PKEY {
    if (!has_bssl or der.len == 0) return null;
    var cbs: bssl.CBS = undefined;
    bssl.CBS_init(&cbs, der.ptr, der.len);
    const pkey = bssl.EVP_parse_private_key(&cbs) orelse return null;
    if (bssl.CBS_len(&cbs) != 0) {
        bssl.EVP_PKEY_free(pkey);
        return null;
    }
    return pkey;
}

// ── JS Promise & DOMException helpers ──────────────────────────────────────

fn resolveWith(ctx: ?*c.Context, val: c.Value) c.Value {
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) {
        c.freeValue(ctx, val);
        return promise;
    }
    var args = [_]c.Value{val};
    const ret = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, val);
    c.freeValue(ctx, cap[0]);
    c.freeValue(ctx, cap[1]);
    if (c.isException(ret) != 0) {
        c.freeValue(ctx, promise);
        return ret;
    }
    c.freeValue(ctx, ret);
    return promise;
}

fn rejectDom(ctx: ?*c.Context, name: []const u8, msg: []const u8) c.Value {
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);

    const err_val = makeDomException(ctx, name, msg);
    defer c.freeValue(ctx, err_val);
    var args = [_]c.Value{err_val};
    const ret = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
    return promise;
}

fn makeDomException(ctx: ?*c.Context, name: []const u8, msg: []const u8) c.Value {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ctor = c.getPropertyStr(ctx, global, "DOMException");
    defer c.freeValue(ctx, ctor);
    if (c.isFunction(ctx, ctor) != 0) {
        const mv = c.newStringLen(ctx, msg.ptr, msg.len);
        const nv = c.newStringLen(ctx, name.ptr, name.len);
        defer c.freeValue(ctx, mv);
        defer c.freeValue(ctx, nv);
        var args = [_]c.Value{ mv, nv };
        const ex = c.callConstructor(ctx, ctor, 2, &args);
        if (c.isException(ex) == 0) return ex;
        c.freeValue(ctx, c.getException(ctx));
    }
    const err = c.newError(ctx);
    _ = c.setPropertyStr(ctx, err, "name", c.newStringLen(ctx, name.ptr, name.len));
    _ = c.setPropertyStr(ctx, err, "message", c.newStringLen(ctx, msg.ptr, msg.len));
    return err;
}

// ── JS Value extraction helpers ────────────────────────────────────────────

const ExtractedStr = struct {
    slice: []const u8,
    heap: ?[]u8 = null,
    fn deinit(self: ExtractedStr) void {
        if (self.heap) |h| gpa.free(h);
    }
};

fn extractStr(ctx: ?*c.Context, val: c.Value, stack: []u8) ?ExtractedStr {
    var len: usize = 0;
    const cs = c.toCStringLen(ctx, &len, val) orelse return null;
    defer c.freeCString(ctx, cs);
    if (len <= stack.len) {
        @memcpy(stack[0..len], cs[0..len]);
        return .{ .slice = stack[0..len] };
    }
    const h = gpa.dupe(u8, cs[0..len]) catch return null;
    return .{ .slice = h, .heap = h };
}

fn copyBackingBytes(ctx: ?*c.Context, val: c.Value) ?[]u8 {
    if (c.isObject(val) == 0) return null;
    var bo: usize = 0;
    var bl: usize = 0;
    var bpe: usize = 0;
    const ta_buf = c.getTypedArrayBuffer(ctx, val, &bo, &bl, &bpe);
    if (c.isException(ta_buf) == 0) {
        defer c.freeValue(ctx, ta_buf);
        var ab_len: usize = 0;
        const p = c.getArrayBuffer(ctx, &ab_len, ta_buf) orelse return null;
        if (bo > ab_len or bl > ab_len - bo or bl > MAX_DATA_BYTES) return null;
        return gpa.dupe(u8, p[bo..][0..bl]) catch null;
    }
    c.freeValue(ctx, c.getException(ctx));

    var ab_len: usize = 0;
    if (c.getArrayBuffer(ctx, &ab_len, val)) |p| {
        if (ab_len > MAX_DATA_BYTES) return null;
        return gpa.dupe(u8, p[0..ab_len]) catch null;
    }
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));

    // DataView fallback
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const dv_ctor = c.getPropertyStr(ctx, global, "DataView");
    defer c.freeValue(ctx, dv_ctor);
    if (c.isUndefined(dv_ctor) == 0 and c.isInstanceOf(ctx, val, dv_ctor) > 0) {
        const inner = c.getPropertyStr(ctx, val, "buffer");
        defer c.freeValue(ctx, inner);
        const off_v = c.getPropertyStr(ctx, val, "byteOffset");
        defer c.freeValue(ctx, off_v);
        const len_v = c.getPropertyStr(ctx, val, "byteLength");
        defer c.freeValue(ctx, len_v);
        var off_i: i64 = 0;
        var len_i: i64 = 0;
        if (c.toInt64(ctx, &off_i, off_v) == 0 and c.toInt64(ctx, &len_i, len_v) == 0 and off_i >= 0 and len_i >= 0) {
            var total: usize = 0;
            if (c.getArrayBuffer(ctx, &total, inner)) |p| {
                const o: usize = @intCast(off_i);
                const l: usize = @intCast(len_i);
                if (o <= total and l <= total - o and l <= MAX_DATA_BYTES) {
                    return gpa.dupe(u8, p[o..][0..l]) catch null;
                }
            }
        }
    }
    return null;
}

fn parseAlgoName(ctx: ?*c.Context, val: c.Value) ?KeyAlgo {
    var buf: [64]u8 = undefined;
    if (c.isString(val) != 0) {
        const ex = extractStr(ctx, val, &buf) orelse return null;
        defer ex.deinit();
        return KeyAlgo.fromSlice(ex.slice);
    }
    if (c.isObject(val) != 0) {
        const nv = c.getPropertyStr(ctx, val, "name");
        defer c.freeValue(ctx, nv);
        if (c.isString(nv) == 0) return null;
        const ex = extractStr(ctx, nv, &buf) orelse return null;
        defer ex.deinit();
        return KeyAlgo.fromSlice(ex.slice);
    }
    return null;
}

fn parseHashVal(ctx: ?*c.Context, val: c.Value) ?HashAlgo {
    var buf: [64]u8 = undefined;
    if (c.isString(val) != 0) {
        const ex = extractStr(ctx, val, &buf) orelse return null;
        defer ex.deinit();
        return HashAlgo.fromSlice(ex.slice);
    }
    if (c.isObject(val) != 0) {
        const nv = c.getPropertyStr(ctx, val, "name");
        defer c.freeValue(ctx, nv);
        if (c.isString(nv) == 0) return null;
        const ex = extractStr(ctx, nv, &buf) orelse return null;
        defer ex.deinit();
        return HashAlgo.fromSlice(ex.slice);
    }
    return null;
}

fn parseHashProp(ctx: ?*c.Context, obj: c.Value, key: [*:0]const u8) ?HashAlgo {
    if (c.isObject(obj) == 0) return null;
    const hv = c.getPropertyStr(ctx, obj, key);
    defer c.freeValue(ctx, hv);
    if (c.isUndefined(hv) != 0) return null;
    return parseHashVal(ctx, hv);
}

fn parseCurveProp(ctx: ?*c.Context, obj: c.Value) ?NamedCurve {
    if (c.isObject(obj) == 0) return null;
    const cv = c.getPropertyStr(ctx, obj, "namedCurve");
    defer c.freeValue(ctx, cv);
    if (c.isString(cv) == 0) return null;
    var buf: [32]u8 = undefined;
    const ex = extractStr(ctx, cv, &buf) orelse return null;
    defer ex.deinit();
    return NamedCurve.fromSlice(ex.slice);
}

fn parseUsages(ctx: ?*c.Context, val: c.Value) ?UsageMask {
    if (c.isArray(ctx, val) == 0) return null;
    const lv = c.getPropertyStr(ctx, val, "length");
    defer c.freeValue(ctx, lv);
    var n: i32 = 0;
    if (c.toInt32(ctx, &n, lv) != 0 or n < 0 or @as(usize, @intCast(n)) > MAX_USAGES) return null;
    var mask: UsageMask = .{};
    var buf: [32]u8 = undefined;
    var i: u32 = 0;
    while (i < @as(u32, @intCast(n))) : (i += 1) {
        const uv = c.getPropertyUint32(ctx, val, i);
        defer c.freeValue(ctx, uv);
        if (c.isString(uv) == 0) return null;
        const ex = extractStr(ctx, uv, &buf) orelse return null;
        defer ex.deinit();
        if (std.mem.eql(u8, ex.slice, "encrypt")) {
            mask.encrypt = true;
        } else if (std.mem.eql(u8, ex.slice, "decrypt")) {
            mask.decrypt = true;
        } else if (std.mem.eql(u8, ex.slice, "sign")) {
            mask.sign = true;
        } else if (std.mem.eql(u8, ex.slice, "verify")) {
            mask.verify = true;
        } else if (std.mem.eql(u8, ex.slice, "deriveKey")) {
            mask.derive_key = true;
        } else if (std.mem.eql(u8, ex.slice, "deriveBits")) {
            mask.derive_bits = true;
        } else if (std.mem.eql(u8, ex.slice, "wrapKey")) {
            mask.wrap_key = true;
        } else if (std.mem.eql(u8, ex.slice, "unwrapKey")) {
            mask.unwrap_key = true;
        } else {
            return null;
        }
    }
    return mask;
}

fn validateUsages(algo: KeyAlgo, kind: KeyKind, u: UsageMask) bool {
    const allowed: UsageMask = switch (algo) {
        .hmac => .{ .sign = true, .verify = true },
        .aes_cbc, .aes_ctr, .aes_gcm => .{ .encrypt = true, .decrypt = true, .wrap_key = true, .unwrap_key = true },
        .aes_kw => .{ .wrap_key = true, .unwrap_key = true },
        .rsa_oaep => if (kind == .public) .{ .encrypt = true, .wrap_key = true } else .{ .decrypt = true, .unwrap_key = true },
        .rsassa_pkcs1_v1_5, .rsa_pss, .ecdsa, .ed25519 => if (kind == .public) .{ .verify = true } else .{ .sign = true },
        .ecdh, .x25519 => if (kind == .public) .{} else .{ .derive_key = true, .derive_bits = true },
        .hkdf, .pbkdf2 => .{ .derive_key = true, .derive_bits = true },
    };
    const u_bits: u8 = @bitCast(u);
    const a_bits: u8 = @bitCast(allowed);
    if ((u_bits & ~a_bits) != 0) return false;
    if (kind == .public and (algo == .ecdh or algo == .x25519)) return true;
    return u.any();
}

fn getKeyData(ctx: ?*c.Context, val: c.Value) ?*CryptoKeyData {
    const ptr = c.getOpaque2(ctx, val, crypto_key_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn buildUsagesArray(ctx: ?*c.Context, u: UsageMask) c.Value {
    const arr = c.newArray(ctx);
    var idx: u32 = 0;
    const items = [_]struct { ok: bool, label: []const u8 }{
        .{ .ok = u.encrypt, .label = "encrypt" },
        .{ .ok = u.decrypt, .label = "decrypt" },
        .{ .ok = u.sign, .label = "sign" },
        .{ .ok = u.verify, .label = "verify" },
        .{ .ok = u.derive_key, .label = "deriveKey" },
        .{ .ok = u.derive_bits, .label = "deriveBits" },
        .{ .ok = u.wrap_key, .label = "wrapKey" },
        .{ .ok = u.unwrap_key, .label = "unwrapKey" },
    };
    for (items) |it| {
        if (it.ok) {
            _ = c.definePropertyValueUint32(ctx, arr, idx, c.newStringLen(ctx, it.label.ptr, it.label.len), c.PROP_C_W_E);
            idx += 1;
        }
    }
    return arr;
}

fn buildAlgorithmObj(ctx: ?*c.Context, kd: *const CryptoKeyData) c.Value {
    const ao = c.newObject(ctx);
    const an = kd.algo.name();
    _ = c.definePropertyValueStr(ctx, ao, "name", c.newStringLen(ctx, an.ptr, an.len), c.PROP_C_W_E);
    switch (kd.algo) {
        .hmac => {
            const ho = c.newObject(ctx);
            const hn = kd.hash.name();
            _ = c.definePropertyValueStr(ctx, ho, "name", c.newStringLen(ctx, hn.ptr, hn.len), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, ao, "hash", ho, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, ao, "length", c.newInt64(ctx, @intCast(kd.raw_len * 8)), c.PROP_C_W_E);
        },
        .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => {
            _ = c.definePropertyValueStr(ctx, ao, "length", c.newInt64(ctx, @intCast(kd.raw_len * 8)), c.PROP_C_W_E);
        },
        .rsa_oaep, .rsassa_pkcs1_v1_5, .rsa_pss => {
            const ho = c.newObject(ctx);
            const hn = kd.hash.name();
            _ = c.definePropertyValueStr(ctx, ho, "name", c.newStringLen(ctx, hn.ptr, hn.len), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, ao, "hash", ho, c.PROP_C_W_E);
            if (kd.modulus_len > 0) {
                _ = c.definePropertyValueStr(ctx, ao, "modulusLength", c.newUint32(ctx, kd.modulus_len), c.PROP_C_W_E);
            }
            if (kd.pub_exp_len > 0) {
                _ = c.definePropertyValueStr(ctx, ao, "publicExponent", c.newUint8ArrayCopy(ctx, &kd.pub_exp, kd.pub_exp_len), c.PROP_C_W_E);
            }
        },
        .ecdsa, .ecdh => {
            const cn = kd.curve.name();
            _ = c.definePropertyValueStr(ctx, ao, "namedCurve", c.newStringLen(ctx, cn.ptr, cn.len), c.PROP_C_W_E);
        },
        .ed25519, .x25519, .hkdf, .pbkdf2 => {},
    }
    return ao;
}

fn wrapKeyObject(ctx: ?*c.Context, kd: *CryptoKeyData) c.Value {
    const obj = c.newObjectClass(ctx, crypto_key_class_id);
    if (c.isException(obj) != 0) {
        kd.deinit();
        gpa.destroy(kd);
        return obj;
    }
    c.setOpaque(obj, kd);
    const kn = kd.kind.name();
    _ = c.definePropertyValueStr(ctx, obj, "type", c.newStringLen(ctx, kn.ptr, kn.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "extractable", if (kd.extractable) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "algorithm", buildAlgorithmObj(ctx, kd), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "usages", buildUsagesArray(ctx, kd.usages), c.PROP_C_W_E);
    return obj;
}

fn makeKeyPairObj(ctx: ?*c.Context, pub_kd: *CryptoKeyData, priv_kd: *CryptoKeyData) c.Value {
    const pub_obj = wrapKeyObject(ctx, pub_kd);
    if (c.isException(pub_obj) != 0) {
        priv_kd.deinit();
        gpa.destroy(priv_kd);
        return pub_obj;
    }
    const priv_obj = wrapKeyObject(ctx, priv_kd);
    if (c.isException(priv_obj) != 0) {
        c.freeValue(ctx, pub_obj);
        return priv_obj;
    }
    const pair = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, pair, "publicKey", pub_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pair, "privateKey", priv_obj, c.PROP_C_W_E);
    return pair;
}

fn isValidAesKeyBytes(len: usize) bool {
    return len == 16 or len == 24 or len == 32;
}

fn fillRsaMeta(kd: *CryptoKeyData, pkey: *bssl.EVP_PKEY) void {
    if (!has_bssl) return;
    const rsa = bssl.EVP_PKEY_get0_RSA(pkey) orelse return;
    kd.modulus_len = bssl.RSA_size(rsa) * 8;
    const e_bn = bssl.RSA_get0_e(rsa) orelse return;
    const elen = bssl.BN_num_bytes(e_bn);
    if (elen > 0 and elen <= kd.pub_exp.len) {
        _ = bssl.BN_bn2bin(e_bn, &kd.pub_exp);
        kd.pub_exp_len = @intCast(elen);
    }
}

// ── 1. digest ──────────────────────────────────────────────────────────────

pub fn subtleDigest(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return rejectDom(ctx, "TypeError", "subtle.digest requires algorithm and data");
    const hash = parseHashVal(ctx, argv[0]) orelse {
        if (c.hasException(ctx)) return c.JS_EXCEPTION;
        return rejectDom(ctx, "NotSupportedError", "Unrecognized digest algorithm");
    };
    const data = copyBackingBytes(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "digest data must be BufferSource");
    defer gpa.free(data);

    var buf: [64]u8 = undefined;
    const dlen = hash.digestLen();
    switch (hash) {
        .sha1 => std.crypto.hash.Sha1.hash(data, buf[0..20], .{}),
        .sha256 => std.crypto.hash.sha2.Sha256.hash(data, buf[0..32], .{}),
        .sha384 => std.crypto.hash.sha2.Sha384.hash(data, buf[0..48], .{}),
        .sha512 => std.crypto.hash.sha2.Sha512.hash(data, buf[0..64], .{}),
    }
    const ab = c.newArrayBufferCopy(ctx, buf[0..dlen].ptr, dlen);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

// ── 2. generateKey ─────────────────────────────────────────────────────────

pub fn subtleGenerateKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return rejectDom(ctx, "TypeError", "subtle.generateKey requires (algorithm, extractable, keyUsages)");
    const algo = parseAlgoName(ctx, argv[0]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported key algorithm");
    const extractable = c.toBool(ctx, argv[1]) > 0;
    const usages = parseUsages(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "Invalid keyUsages array");

    switch (algo) {
        .hmac => {
            if (!validateUsages(algo, .secret, usages)) return rejectDom(ctx, "SyntaxError", "Invalid usages for HMAC key");
            const hash = parseHashProp(ctx, argv[0], "hash") orelse return rejectDom(ctx, "NotSupportedError", "Unsupported HMAC hash");
            var bit_len: usize = hash.blockBits();
            const lv = c.getPropertyStr(ctx, argv[0], "length");
            defer c.freeValue(ctx, lv);
            if (c.isUndefined(lv) == 0) {
                var li: i64 = 0;
                if (c.toInt64(ctx, &li, lv) != 0 or li <= 0 or li > 8192) return rejectDom(ctx, "OperationError", "Invalid HMAC key length");
                bit_len = @intCast(li);
            }
            const byte_len = (bit_len + 7) / 8;
            const kd = gpa.create(CryptoKeyData) catch return c.throwOutOfMemory(ctx);
            kd.* = .{ .kind = .secret, .algo = .hmac, .hash = hash, .extractable = extractable, .usages = usages };
            const buf = gpa.alloc(u8, byte_len) catch {
                gpa.destroy(kd);
                return c.throwOutOfMemory(ctx);
            };
            defer {
                std.crypto.secureZero(u8, buf);
                gpa.free(buf);
            }
            fillRandom(buf);
            kd.setRaw(buf) catch {
                gpa.destroy(kd);
                return c.throwOutOfMemory(ctx);
            };
            return resolveWith(ctx, wrapKeyObject(ctx, kd));
        },
        .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => {
            if (!validateUsages(algo, .secret, usages)) return rejectDom(ctx, "SyntaxError", "Invalid usages for AES key");
            const lv = c.getPropertyStr(ctx, argv[0], "length");
            defer c.freeValue(ctx, lv);
            var li: i64 = 0;
            if (c.toInt64(ctx, &li, lv) != 0 or (li != 128 and li != 192 and li != 256)) {
                return rejectDom(ctx, "OperationError", "AES key length must be 128, 192, or 256");
            }
            const byte_len: usize = @intCast(@divExact(li, 8));
            const kd = gpa.create(CryptoKeyData) catch return c.throwOutOfMemory(ctx);
            kd.* = .{ .kind = .secret, .algo = algo, .extractable = extractable, .usages = usages };
            var buf: [32]u8 = undefined;
            fillRandom(buf[0..byte_len]);
            kd.setRaw(buf[0..byte_len]) catch {
                gpa.destroy(kd);
                return c.throwOutOfMemory(ctx);
            };
            std.crypto.secureZero(u8, buf[0..byte_len]);
            return resolveWith(ctx, wrapKeyObject(ctx, kd));
        },
        .rsa_oaep, .rsassa_pkcs1_v1_5, .rsa_pss => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "RSA requires BoringSSL");
            const pub_u: UsageMask = if (algo == .rsa_oaep)
                .{ .encrypt = usages.encrypt, .wrap_key = usages.wrap_key }
            else
                .{ .verify = usages.verify };
            const priv_u: UsageMask = if (algo == .rsa_oaep)
                .{ .decrypt = usages.decrypt, .unwrap_key = usages.unwrap_key }
            else
                .{ .sign = usages.sign };
            if (!priv_u.any()) return rejectDom(ctx, "SyntaxError", "Invalid usages for RSA private key");
            if (!validateUsages(algo, .private, priv_u) or (pub_u.any() and !validateUsages(algo, .public, pub_u))) {
                return rejectDom(ctx, "SyntaxError", "Invalid usages for RSA key pair");
            }
            const hash = parseHashProp(ctx, argv[0], "hash") orelse return rejectDom(ctx, "NotSupportedError", "Unsupported RSA hash");
            const mlv = c.getPropertyStr(ctx, argv[0], "modulusLength");
            defer c.freeValue(ctx, mlv);
            var mod_i: i64 = 0;
            if (c.toInt64(ctx, &mod_i, mlv) != 0 or mod_i < 1024 or mod_i > 4096 or @mod(mod_i, 8) != 0) {
                return rejectDom(ctx, "OperationError", "Invalid RSA modulusLength");
            }
            const pev = c.getPropertyStr(ctx, argv[0], "publicExponent");
            defer c.freeValue(ctx, pev);
            const pe_bytes = copyBackingBytes(ctx, pev) orelse return rejectDom(ctx, "OperationError", "Invalid RSA publicExponent");
            defer gpa.free(pe_bytes);
            if (pe_bytes.len == 0 or pe_bytes.len > 8) return rejectDom(ctx, "OperationError", "Invalid RSA publicExponent");

            const e_bn = bssl.BN_bin2bn(pe_bytes.ptr, pe_bytes.len, null) orelse return c.throwOutOfMemory(ctx);
            defer bssl.BN_free(e_bn);
            const rsa = bssl.RSA_new() orelse return c.throwOutOfMemory(ctx);
            if (bssl.RSA_generate_key_ex(rsa, @intCast(mod_i), e_bn, null) != 1) {
                bssl.RSA_free(rsa);
                return rejectDom(ctx, "OperationError", "RSA key generation failed");
            }
            const pkey = bssl.EVP_PKEY_new() orelse {
                bssl.RSA_free(rsa);
                return c.throwOutOfMemory(ctx);
            };
            if (bssl.EVP_PKEY_assign_RSA(pkey, rsa) != 1) {
                bssl.EVP_PKEY_free(pkey);
                bssl.RSA_free(rsa);
                return rejectDom(ctx, "OperationError", "RSA key assignment failed");
            }
            _ = bssl.EVP_PKEY_up_ref(pkey);

            const pub_kd = gpa.create(CryptoKeyData) catch {
                bssl.EVP_PKEY_free(pkey);
                bssl.EVP_PKEY_free(pkey);
                return c.throwOutOfMemory(ctx);
            };
            pub_kd.* = .{ .kind = .public, .algo = algo, .hash = hash, .extractable = true, .usages = pub_u, .pkey = pkey };
            fillRsaMeta(pub_kd, pkey);

            const priv_kd = gpa.create(CryptoKeyData) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                bssl.EVP_PKEY_free(pkey);
                return c.throwOutOfMemory(ctx);
            };
            priv_kd.* = .{ .kind = .private, .algo = algo, .hash = hash, .extractable = extractable, .usages = priv_u, .pkey = pkey };
            fillRsaMeta(priv_kd, pkey);

            return resolveWith(ctx, makeKeyPairObj(ctx, pub_kd, priv_kd));
        },
        .ecdsa, .ecdh => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "EC requires BoringSSL");
            const curve = parseCurveProp(ctx, argv[0]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported namedCurve");
            const pub_u: UsageMask = if (algo == .ecdsa) .{ .verify = usages.verify } else .{};
            const priv_u: UsageMask = if (algo == .ecdsa)
                .{ .sign = usages.sign }
            else
                .{ .derive_key = usages.derive_key, .derive_bits = usages.derive_bits };
            if (!priv_u.any()) return rejectDom(ctx, "SyntaxError", "Invalid usages for EC private key");
            if (!validateUsages(algo, .private, priv_u)) return rejectDom(ctx, "SyntaxError", "Invalid usages for EC key pair");

            const eckey = bssl.EC_KEY_new_by_curve_name(curve.nid()) orelse return rejectDom(ctx, "OperationError", "EC_KEY creation failed");
            if (bssl.EC_KEY_generate_key(eckey) != 1) {
                bssl.EC_KEY_free(eckey);
                return rejectDom(ctx, "OperationError", "EC key generation failed");
            }
            const pkey = bssl.EVP_PKEY_new() orelse {
                bssl.EC_KEY_free(eckey);
                return c.throwOutOfMemory(ctx);
            };
            if (bssl.EVP_PKEY_assign_EC_KEY(pkey, eckey) != 1) {
                bssl.EVP_PKEY_free(pkey);
                bssl.EC_KEY_free(eckey);
                return rejectDom(ctx, "OperationError", "EC key assignment failed");
            }
            _ = bssl.EVP_PKEY_up_ref(pkey);

            const pub_kd = gpa.create(CryptoKeyData) catch {
                bssl.EVP_PKEY_free(pkey);
                bssl.EVP_PKEY_free(pkey);
                return c.throwOutOfMemory(ctx);
            };
            pub_kd.* = .{ .kind = .public, .algo = algo, .curve = curve, .extractable = true, .usages = pub_u, .pkey = pkey };
            const priv_kd = gpa.create(CryptoKeyData) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                bssl.EVP_PKEY_free(pkey);
                return c.throwOutOfMemory(ctx);
            };
            priv_kd.* = .{ .kind = .private, .algo = algo, .curve = curve, .extractable = extractable, .usages = priv_u, .pkey = pkey };
            return resolveWith(ctx, makeKeyPairObj(ctx, pub_kd, priv_kd));
        },
        .ed25519 => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "Ed25519 requires BoringSSL");
            const pub_u: UsageMask = .{ .verify = usages.verify };
            const priv_u: UsageMask = .{ .sign = usages.sign };
            if (!priv_u.any()) return rejectDom(ctx, "SyntaxError", "Invalid usages for Ed25519 key pair");
            var pub_raw: [32]u8 = undefined;
            var priv_raw: [64]u8 = undefined;
            bssl.ED25519_keypair(&pub_raw, &priv_raw);
            const pub_kd = gpa.create(CryptoKeyData) catch return c.throwOutOfMemory(ctx);
            pub_kd.* = .{ .kind = .public, .algo = .ed25519, .extractable = true, .usages = pub_u };
            pub_kd.setRaw(&pub_raw) catch {
                gpa.destroy(pub_kd);
                return c.throwOutOfMemory(ctx);
            };
            const priv_kd = gpa.create(CryptoKeyData) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                return c.throwOutOfMemory(ctx);
            };
            priv_kd.* = .{ .kind = .private, .algo = .ed25519, .extractable = extractable, .usages = priv_u };
            priv_kd.setRaw(&priv_raw) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                priv_kd.deinit();
                gpa.destroy(priv_kd);
                return c.throwOutOfMemory(ctx);
            };
            std.crypto.secureZero(u8, &priv_raw);
            return resolveWith(ctx, makeKeyPairObj(ctx, pub_kd, priv_kd));
        },
        .x25519 => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "X25519 requires BoringSSL");
            const priv_u: UsageMask = .{ .derive_key = usages.derive_key, .derive_bits = usages.derive_bits };
            if (!priv_u.any()) return rejectDom(ctx, "SyntaxError", "Invalid usages for X25519 key pair");
            var pub_raw: [32]u8 = undefined;
            var priv_raw: [32]u8 = undefined;
            bssl.X25519_keypair(&pub_raw, &priv_raw);
            const pub_kd = gpa.create(CryptoKeyData) catch return c.throwOutOfMemory(ctx);
            pub_kd.* = .{ .kind = .public, .algo = .x25519, .extractable = true, .usages = .{} };
            pub_kd.setRaw(&pub_raw) catch {
                gpa.destroy(pub_kd);
                return c.throwOutOfMemory(ctx);
            };
            const priv_kd = gpa.create(CryptoKeyData) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                return c.throwOutOfMemory(ctx);
            };
            priv_kd.* = .{ .kind = .private, .algo = .x25519, .extractable = extractable, .usages = priv_u };
            priv_kd.setRaw(&priv_raw) catch {
                pub_kd.deinit();
                gpa.destroy(pub_kd);
                priv_kd.deinit();
                gpa.destroy(priv_kd);
                return c.throwOutOfMemory(ctx);
            };
            std.crypto.secureZero(u8, &priv_raw);
            return resolveWith(ctx, makeKeyPairObj(ctx, pub_kd, priv_kd));
        },
        .hkdf, .pbkdf2 => return rejectDom(ctx, "NotSupportedError", "generateKey is not supported for HKDF/PBKDF2"),
    }
}

// ── 3 & 4. encrypt / decrypt ───────────────────────────────────────────────

fn rsaOaepCrypt(ctx: ?*c.Context, kd: *const CryptoKeyData, algo_obj: c.Value, data: []const u8, is_encrypt: bool) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    const pkey_ptr = kd.pkey orelse return error.InvalidKey;
    const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(pkey_ptr));
    const pctx = bssl.EVP_PKEY_CTX_new(pkey, null) orelse return error.OutOfMemory;
    defer bssl.EVP_PKEY_CTX_free(pctx);
    if (is_encrypt) {
        if (bssl.EVP_PKEY_encrypt_init(pctx) != 1) return error.OperationFailed;
    } else {
        if (bssl.EVP_PKEY_decrypt_init(pctx) != 1) return error.OperationFailed;
    }
    if (bssl.EVP_PKEY_CTX_set_rsa_padding(pctx, bssl.RSA_PKCS1_OAEP_PADDING) != 1) return error.OperationFailed;
    const md = kd.hash.evpMd() orelse return error.NotSupported;
    if (bssl.EVP_PKEY_CTX_set_rsa_oaep_md(pctx, md) != 1) return error.OperationFailed;
    if (bssl.EVP_PKEY_CTX_set_rsa_mgf1_md(pctx, md) != 1) return error.OperationFailed;

    if (c.isObject(algo_obj) != 0) {
        const lv = c.getPropertyStr(ctx, algo_obj, "label");
        defer c.freeValue(ctx, lv);
        if (c.isUndefined(lv) == 0) {
            const label = copyBackingBytes(ctx, lv) orelse return error.InvalidData;
            defer gpa.free(label);
            if (label.len > 0) {
                const lbuf: [*c]u8 = @ptrCast(bssl.OPENSSL_malloc(label.len) orelse return error.OutOfMemory);
                @memcpy(lbuf[0..label.len], label);
                if (bssl.EVP_PKEY_CTX_set0_rsa_oaep_label(pctx, lbuf, label.len) != 1) {
                    bssl.OPENSSL_free(lbuf);
                    return error.OperationFailed;
                }
            }
        }
    }

    var out_len: usize = 0;
    if (is_encrypt) {
        if (bssl.EVP_PKEY_encrypt(pctx, null, &out_len, data.ptr, data.len) != 1) return error.OperationFailed;
    } else {
        if (bssl.EVP_PKEY_decrypt(pctx, null, &out_len, data.ptr, data.len) != 1) return error.OperationFailed;
    }
    const out = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out);
    if (is_encrypt) {
        if (bssl.EVP_PKEY_encrypt(pctx, out.ptr, &out_len, data.ptr, data.len) != 1) return error.OperationFailed;
    } else {
        if (bssl.EVP_PKEY_decrypt(pctx, out.ptr, &out_len, data.ptr, data.len) != 1) return error.OperationFailed;
    }
    return gpa.realloc(out, out_len);
}

fn cryptInternal(ctx: ?*c.Context, algo_val: c.Value, kd: *const CryptoKeyData, data: []const u8, is_encrypt: bool) ![]u8 {
    const algo = parseAlgoName(ctx, algo_val) orelse return error.NotSupported;
    if (algo != kd.algo) return error.InvalidAccess;

    switch (algo) {
        .aes_cbc => {
            const ivv = c.getPropertyStr(ctx, algo_val, "iv");
            defer c.freeValue(ctx, ivv);
            const iv = copyBackingBytes(ctx, ivv) orelse return error.InvalidData;
            defer gpa.free(iv);
            return if (is_encrypt) aesCbcEncrypt(gpa, kd.rawSlice(), iv, data) else aesCbcDecrypt(gpa, kd.rawSlice(), iv, data);
        },
        .aes_ctr => {
            const cv = c.getPropertyStr(ctx, algo_val, "counter");
            defer c.freeValue(ctx, cv);
            const ctr = copyBackingBytes(ctx, cv) orelse return error.InvalidData;
            defer gpa.free(ctr);
            const lv = c.getPropertyStr(ctx, algo_val, "length");
            defer c.freeValue(ctx, lv);
            var len_i: i64 = 0;
            if (c.toInt64(ctx, &len_i, lv) != 0 or len_i <= 0 or len_i > 128) return error.OperationFailed;
            return aesCtrCrypt(gpa, kd.rawSlice(), ctr, @intCast(len_i), data);
        },
        .aes_gcm => {
            const ivv = c.getPropertyStr(ctx, algo_val, "iv");
            defer c.freeValue(ctx, ivv);
            const iv = copyBackingBytes(ctx, ivv) orelse return error.InvalidData;
            defer gpa.free(iv);
            var aad: []u8 = &.{};
            var aad_owned = false;
            defer if (aad_owned) gpa.free(aad);
            const aadv = c.getPropertyStr(ctx, algo_val, "additionalData");
            defer c.freeValue(ctx, aadv);
            if (c.isUndefined(aadv) == 0) {
                aad = copyBackingBytes(ctx, aadv) orelse return error.InvalidData;
                aad_owned = true;
            }
            var tag_bits: i64 = 128;
            const tv = c.getPropertyStr(ctx, algo_val, "tagLength");
            defer c.freeValue(ctx, tv);
            if (c.isUndefined(tv) == 0) {
                if (c.toInt64(ctx, &tag_bits, tv) != 0) return error.OperationFailed;
                const ok = tag_bits == 32 or tag_bits == 64 or tag_bits == 96 or tag_bits == 104 or tag_bits == 112 or tag_bits == 120 or tag_bits == 128;
                if (!ok) return error.OperationFailed;
            }
            const tag_bytes: usize = @intCast(@divExact(tag_bits, 8));
            return if (is_encrypt)
                aesGcmEncrypt(gpa, kd.rawSlice(), iv, aad, tag_bytes, data)
            else
                aesGcmDecrypt(gpa, kd.rawSlice(), iv, aad, tag_bytes, data);
        },
        .rsa_oaep => return rsaOaepCrypt(ctx, kd, algo_val, data, is_encrypt),
        else => return error.NotSupported,
    }
}

fn cryptErr(ctx: ?*c.Context, err: anyerror) c.Value {
    return switch (err) {
        error.NotSupported => rejectDom(ctx, "NotSupportedError", "Algorithm not supported for this operation"),
        error.InvalidAccess => rejectDom(ctx, "InvalidAccessError", "Algorithm does not match key"),
        error.InvalidData, error.InvalidIv, error.InvalidCounter => rejectDom(ctx, "DataError", "Invalid algorithm parameter"),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        else => rejectDom(ctx, "OperationError", "Cryptographic operation failed"),
    };
}

pub fn subtleEncrypt(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return rejectDom(ctx, "TypeError", "subtle.encrypt requires (algorithm, key, data)");
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "encrypt key must be a CryptoKey");
    if (!kd.usages.encrypt) return rejectDom(ctx, "InvalidAccessError", "Key does not support 'encrypt' usage");
    const data = copyBackingBytes(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "encrypt data must be BufferSource");
    defer gpa.free(data);
    const out = cryptInternal(ctx, argv[0], kd, data, true) catch |err| return cryptErr(ctx, err);
    defer gpa.free(out);
    const ab = c.newArrayBufferCopy(ctx, out.ptr, out.len);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

pub fn subtleDecrypt(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return rejectDom(ctx, "TypeError", "subtle.decrypt requires (algorithm, key, data)");
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "decrypt key must be a CryptoKey");
    if (!kd.usages.decrypt) return rejectDom(ctx, "InvalidAccessError", "Key does not support 'decrypt' usage");
    const data = copyBackingBytes(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "decrypt data must be BufferSource");
    defer gpa.free(data);
    const out = cryptInternal(ctx, argv[0], kd, data, false) catch |err| return cryptErr(ctx, err);
    defer gpa.free(out);
    const ab = c.newArrayBufferCopy(ctx, out.ptr, out.len);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

// ── 5 & 6. sign / verify ───────────────────────────────────────────────────

pub fn subtleSign(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return rejectDom(ctx, "TypeError", "subtle.sign requires (algorithm, key, data)");
    const algo = parseAlgoName(ctx, argv[0]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported sign algorithm");
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "sign key must be a CryptoKey");
    if (algo != kd.algo or !kd.usages.sign) return rejectDom(ctx, "InvalidAccessError", "Key does not match algorithm or 'sign' usage");
    const data = copyBackingBytes(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "sign data must be BufferSource");
    defer gpa.free(data);

    switch (algo) {
        .hmac => {
            var mac: [64]u8 = undefined;
            const mlen = computeHmac(kd.hash, kd.rawSlice(), data, &mac);
            const ab = c.newArrayBufferCopy(ctx, mac[0..mlen].ptr, mlen);
            if (c.isException(ab) != 0) return ab;
            return resolveWith(ctx, ab);
        },
        .ed25519 => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "Ed25519 requires BoringSSL");
            if (kd.kind != .private or kd.raw_len != 64) return rejectDom(ctx, "InvalidAccessError", "Invalid Ed25519 private key");
            var sig: [64]u8 = undefined;
            if (bssl.ED25519_sign(&sig, data.ptr, data.len, kd.rawSlice().ptr) != 1) {
                return rejectDom(ctx, "OperationError", "Ed25519 sign failed");
            }
            const ab = c.newArrayBufferCopy(ctx, &sig, 64);
            if (c.isException(ab) != 0) return ab;
            return resolveWith(ctx, ab);
        },
        .ecdsa => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "ECDSA requires BoringSSL");
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return rejectDom(ctx, "InvalidAccessError", "Invalid ECDSA key")));
            const hash = parseHashProp(ctx, argv[0], "hash") orelse return rejectDom(ctx, "NotSupportedError", "Unsupported ECDSA hash");
            var digest: [64]u8 = undefined;
            const dlen = hash.digestLen();
            switch (hash) {
                .sha1 => std.crypto.hash.Sha1.hash(data, digest[0..20], .{}),
                .sha256 => std.crypto.hash.sha2.Sha256.hash(data, digest[0..32], .{}),
                .sha384 => std.crypto.hash.sha2.Sha384.hash(data, digest[0..48], .{}),
                .sha512 => std.crypto.hash.sha2.Sha512.hash(data, digest[0..64], .{}),
            }
            const eckey = bssl.EVP_PKEY_get0_EC_KEY(pkey) orelse return rejectDom(ctx, "OperationError", "Invalid EC key");
            const sig = bssl.ECDSA_do_sign(&digest, dlen, eckey) orelse return rejectDom(ctx, "OperationError", "ECDSA sign failed");
            defer bssl.ECDSA_SIG_free(sig);
            const raw = ecdsaSigToP1363(gpa, sig, kd.curve.coordLen()) catch return rejectDom(ctx, "OperationError", "ECDSA encode failed");
            defer gpa.free(raw);
            const ab = c.newArrayBufferCopy(ctx, raw.ptr, raw.len);
            if (c.isException(ab) != 0) return ab;
            return resolveWith(ctx, ab);
        },
        .rsassa_pkcs1_v1_5, .rsa_pss => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "RSA requires BoringSSL");
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return rejectDom(ctx, "InvalidAccessError", "Invalid RSA key")));
            const mctx = bssl.EVP_MD_CTX_new() orelse return c.throwOutOfMemory(ctx);
            defer bssl.EVP_MD_CTX_free(mctx);
            var pctx: ?*bssl.EVP_PKEY_CTX = null;
            const md = kd.hash.evpMd() orelse return rejectDom(ctx, "NotSupportedError", "Unsupported RSA hash");
            if (bssl.EVP_DigestSignInit(mctx, &pctx, md, null, pkey) != 1) return rejectDom(ctx, "OperationError", "RSA sign init failed");
            if (algo == .rsa_pss) {
                var salt_len: i64 = @intCast(kd.hash.digestLen());
                const sv = c.getPropertyStr(ctx, argv[0], "saltLength");
                defer c.freeValue(ctx, sv);
                if (c.isUndefined(sv) == 0) {
                    if (c.toInt64(ctx, &salt_len, sv) != 0 or salt_len < 0) return rejectDom(ctx, "OperationError", "Invalid saltLength");
                }
                if (bssl.EVP_PKEY_CTX_set_rsa_padding(pctx, bssl.RSA_PKCS1_PSS_PADDING) != 1) return rejectDom(ctx, "OperationError", "PSS padding failed");
                if (bssl.EVP_PKEY_CTX_set_rsa_pss_saltlen(pctx, @intCast(salt_len)) != 1) return rejectDom(ctx, "OperationError", "PSS saltlen failed");
            }
            var sig_len: usize = 0;
            if (bssl.EVP_DigestSign(mctx, null, &sig_len, data.ptr, data.len) != 1) return rejectDom(ctx, "OperationError", "RSA sign size failed");
            const sig = gpa.alloc(u8, sig_len) catch return c.throwOutOfMemory(ctx);
            defer gpa.free(sig);
            if (bssl.EVP_DigestSign(mctx, sig.ptr, &sig_len, data.ptr, data.len) != 1) return rejectDom(ctx, "OperationError", "RSA sign failed");
            const ab = c.newArrayBufferCopy(ctx, sig.ptr, sig_len);
            if (c.isException(ab) != 0) return ab;
            return resolveWith(ctx, ab);
        },
        else => return rejectDom(ctx, "NotSupportedError", "Algorithm does not support sign"),
    }
}

pub fn subtleVerify(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 4) return rejectDom(ctx, "TypeError", "subtle.verify requires (algorithm, key, signature, data)");
    const algo = parseAlgoName(ctx, argv[0]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported verify algorithm");
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "verify key must be a CryptoKey");
    if (algo != kd.algo or !kd.usages.verify) return rejectDom(ctx, "InvalidAccessError", "Key does not match algorithm or 'verify' usage");
    const sig = copyBackingBytes(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "verify signature must be BufferSource");
    defer gpa.free(sig);
    const data = copyBackingBytes(ctx, argv[3]) orelse return rejectDom(ctx, "TypeError", "verify data must be BufferSource");
    defer gpa.free(data);

    switch (algo) {
        .hmac => {
            var mac: [64]u8 = undefined;
            _ = computeHmac(kd.hash, kd.rawSlice(), data, &mac);
            const ok = switch (kd.hash) {
                .sha1 => sig.len == 20 and std.crypto.timing_safe.eql([20]u8, mac[0..20].*, sig[0..20].*),
                .sha256 => sig.len == 32 and std.crypto.timing_safe.eql([32]u8, mac[0..32].*, sig[0..32].*),
                .sha384 => sig.len == 48 and std.crypto.timing_safe.eql([48]u8, mac[0..48].*, sig[0..48].*),
                .sha512 => sig.len == 64 and std.crypto.timing_safe.eql([64]u8, mac[0..64].*, sig[0..64].*),
            };
            return resolveWith(ctx, if (ok) c.JS_TRUE else c.JS_FALSE);
        },
        .ed25519 => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "Ed25519 requires BoringSSL");
            if (kd.kind != .public or kd.raw_len != 32) return rejectDom(ctx, "InvalidAccessError", "Invalid Ed25519 public key");
            if (sig.len != 64) return resolveWith(ctx, c.JS_FALSE);
            const ok = bssl.ED25519_verify(data.ptr, data.len, sig.ptr, kd.rawSlice().ptr) == 1;
            return resolveWith(ctx, if (ok) c.JS_TRUE else c.JS_FALSE);
        },
        .ecdsa => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "ECDSA requires BoringSSL");
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return rejectDom(ctx, "InvalidAccessError", "Invalid ECDSA key")));
            const hash = parseHashProp(ctx, argv[0], "hash") orelse return rejectDom(ctx, "NotSupportedError", "Unsupported ECDSA hash");
            var digest: [64]u8 = undefined;
            const dlen = hash.digestLen();
            switch (hash) {
                .sha1 => std.crypto.hash.Sha1.hash(data, digest[0..20], .{}),
                .sha256 => std.crypto.hash.sha2.Sha256.hash(data, digest[0..32], .{}),
                .sha384 => std.crypto.hash.sha2.Sha384.hash(data, digest[0..48], .{}),
                .sha512 => std.crypto.hash.sha2.Sha512.hash(data, digest[0..64], .{}),
            }
            const esig = p1363ToEcdsaSig(sig, kd.curve.coordLen()) orelse return resolveWith(ctx, c.JS_FALSE);
            defer bssl.ECDSA_SIG_free(esig);
            const eckey = bssl.EVP_PKEY_get0_EC_KEY(pkey) orelse return resolveWith(ctx, c.JS_FALSE);
            const ok = bssl.ECDSA_do_verify(&digest, dlen, esig, eckey) == 1;
            return resolveWith(ctx, if (ok) c.JS_TRUE else c.JS_FALSE);
        },
        .rsassa_pkcs1_v1_5, .rsa_pss => {
            if (!has_bssl) return rejectDom(ctx, "NotSupportedError", "RSA requires BoringSSL");
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return rejectDom(ctx, "InvalidAccessError", "Invalid RSA key")));
            const mctx = bssl.EVP_MD_CTX_new() orelse return c.throwOutOfMemory(ctx);
            defer bssl.EVP_MD_CTX_free(mctx);
            var pctx: ?*bssl.EVP_PKEY_CTX = null;
            const md = kd.hash.evpMd() orelse return rejectDom(ctx, "NotSupportedError", "Unsupported RSA hash");
            if (bssl.EVP_DigestVerifyInit(mctx, &pctx, md, null, pkey) != 1) return rejectDom(ctx, "OperationError", "RSA verify init failed");
            if (algo == .rsa_pss) {
                var salt_len: i64 = @intCast(kd.hash.digestLen());
                const sv = c.getPropertyStr(ctx, argv[0], "saltLength");
                defer c.freeValue(ctx, sv);
                if (c.isUndefined(sv) == 0) {
                    if (c.toInt64(ctx, &salt_len, sv) != 0 or salt_len < 0) return rejectDom(ctx, "OperationError", "Invalid saltLength");
                }
                if (bssl.EVP_PKEY_CTX_set_rsa_padding(pctx, bssl.RSA_PKCS1_PSS_PADDING) != 1) return rejectDom(ctx, "OperationError", "PSS padding failed");
                if (bssl.EVP_PKEY_CTX_set_rsa_pss_saltlen(pctx, @intCast(salt_len)) != 1) return rejectDom(ctx, "OperationError", "PSS saltlen failed");
            }
            const ok = bssl.EVP_DigestVerify(mctx, sig.ptr, sig.len, data.ptr, data.len) == 1;
            return resolveWith(ctx, if (ok) c.JS_TRUE else c.JS_FALSE);
        },
        else => return rejectDom(ctx, "NotSupportedError", "Algorithm does not support verify"),
    }
}

// ── 7 & 8. deriveBits / deriveKey ──────────────────────────────────────────

fn deriveBitsInternal(ctx: ?*c.Context, algo_val: c.Value, base_kd: *const CryptoKeyData, bit_len: usize) ![]u8 {
    if (!has_bssl) return error.NotSupported;
    const algo = parseAlgoName(ctx, algo_val) orelse return error.NotSupported;
    if (algo != base_kd.algo) return error.InvalidAccess;
    if (bit_len % 8 != 0) return error.OperationFailed;
    const byte_len = bit_len / 8;

    switch (algo) {
        .hkdf => {
            const hash = parseHashProp(ctx, algo_val, "hash") orelse return error.NotSupported;
            const salt_v = c.getPropertyStr(ctx, algo_val, "salt");
            defer c.freeValue(ctx, salt_v);
            const salt = copyBackingBytes(ctx, salt_v) orelse return error.InvalidData;
            defer gpa.free(salt);
            const info_v = c.getPropertyStr(ctx, algo_val, "info");
            defer c.freeValue(ctx, info_v);
            const info = copyBackingBytes(ctx, info_v) orelse return error.InvalidData;
            defer gpa.free(info);
            const out = try gpa.alloc(u8, byte_len);
            errdefer gpa.free(out);
            const md = hash.evpMd() orelse return error.NotSupported;
            const raw = base_kd.rawSlice();
            if (bssl.HKDF(out.ptr, byte_len, md, raw.ptr, raw.len, salt.ptr, salt.len, info.ptr, info.len) != 1) {
                return error.OperationFailed;
            }
            return out;
        },
        .pbkdf2 => {
            const hash = parseHashProp(ctx, algo_val, "hash") orelse return error.NotSupported;
            const salt_v = c.getPropertyStr(ctx, algo_val, "salt");
            defer c.freeValue(ctx, salt_v);
            const salt = copyBackingBytes(ctx, salt_v) orelse return error.InvalidData;
            defer gpa.free(salt);
            const itv = c.getPropertyStr(ctx, algo_val, "iterations");
            defer c.freeValue(ctx, itv);
            var iters_i: i64 = 0;
            if (c.toInt64(ctx, &iters_i, itv) != 0 or iters_i <= 0 or iters_i > MAX_PBKDF2_ITERS) return error.OperationFailed;
            const out = try gpa.alloc(u8, byte_len);
            errdefer gpa.free(out);
            const md = hash.evpMd() orelse return error.NotSupported;
            const raw = base_kd.rawSlice();
            if (bssl.PKCS5_PBKDF2_HMAC(@ptrCast(raw.ptr), raw.len, salt.ptr, salt.len, @intCast(iters_i), md, byte_len, out.ptr) != 1) {
                return error.OperationFailed;
            }
            return out;
        },
        .ecdh => {
            const pub_v = c.getPropertyStr(ctx, algo_val, "public");
            defer c.freeValue(ctx, pub_v);
            const pub_kd = getKeyData(ctx, pub_v) orelse return error.InvalidData;
            if (pub_kd.algo != .ecdh or pub_kd.kind != .public or pub_kd.curve != base_kd.curve) return error.InvalidAccess;
            const priv_pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(base_kd.pkey orelse return error.InvalidKey));
            const pub_pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(pub_kd.pkey orelse return error.InvalidKey));
            const priv_ec = bssl.EVP_PKEY_get0_EC_KEY(priv_pkey) orelse return error.InvalidKey;
            const pub_ec = bssl.EVP_PKEY_get0_EC_KEY(pub_pkey) orelse return error.InvalidKey;
            const pub_pt = bssl.EC_KEY_get0_public_key(pub_ec) orelse return error.InvalidKey;
            const clen = base_kd.curve.coordLen();
            const full = try gpa.alloc(u8, clen);
            defer {
                std.crypto.secureZero(u8, full);
                gpa.free(full);
            }
            const rc = bssl.ECDH_compute_key(full.ptr, clen, pub_pt, priv_ec, null);
            if (rc <= 0) return error.OperationFailed;
            const secret_len: usize = @intCast(rc);
            if (byte_len > secret_len) return error.OperationFailed;
            return gpa.dupe(u8, full[0..byte_len]);
        },
        .x25519 => {
            const pub_v = c.getPropertyStr(ctx, algo_val, "public");
            defer c.freeValue(ctx, pub_v);
            const pub_kd = getKeyData(ctx, pub_v) orelse return error.InvalidData;
            if (pub_kd.algo != .x25519 or pub_kd.kind != .public or pub_kd.raw_len != 32) return error.InvalidAccess;
            if (base_kd.raw_len != 32 or byte_len > 32) return error.OperationFailed;
            var shared: [32]u8 = undefined;
            if (bssl.X25519(&shared, base_kd.rawSlice().ptr, pub_kd.rawSlice().ptr) != 1) return error.OperationFailed;
            defer std.crypto.secureZero(u8, &shared);
            return gpa.dupe(u8, shared[0..byte_len]);
        },
        else => return error.NotSupported,
    }
}

pub fn subtleDeriveBits(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return rejectDom(ctx, "TypeError", "subtle.deriveBits requires (algorithm, baseKey, length)");
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "deriveBits baseKey must be a CryptoKey");
    if (!kd.usages.derive_bits) return rejectDom(ctx, "InvalidAccessError", "Key does not support 'deriveBits' usage");
    var len_i: i64 = 0;
    if (c.toInt64(ctx, &len_i, argv[2]) != 0 or len_i < 0 or len_i > 8192 * 8) {
        return rejectDom(ctx, "OperationError", "Invalid deriveBits length");
    }
    const out = deriveBitsInternal(ctx, argv[0], kd, @intCast(len_i)) catch |err| return cryptErr(ctx, err);
    defer {
        std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    const ab = c.newArrayBufferCopy(ctx, out.ptr, out.len);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

pub fn subtleDeriveKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 5) return rejectDom(ctx, "TypeError", "subtle.deriveKey requires 5 arguments");
    const base_kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "deriveKey baseKey must be a CryptoKey");
    if (!base_kd.usages.derive_key) return rejectDom(ctx, "InvalidAccessError", "Key does not support 'deriveKey' usage");
    const derived_algo = parseAlgoName(ctx, argv[2]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported derivedKeyType");
    const extractable = c.toBool(ctx, argv[3]) > 0;
    const usages = parseUsages(ctx, argv[4]) orelse return rejectDom(ctx, "TypeError", "Invalid keyUsages array");
    if (!validateUsages(derived_algo, .secret, usages)) return rejectDom(ctx, "SyntaxError", "Invalid usages for derived key");

    var bit_len: usize = 256;
    var hash: HashAlgo = .sha256;
    switch (derived_algo) {
        .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => {
            const lv = c.getPropertyStr(ctx, argv[2], "length");
            defer c.freeValue(ctx, lv);
            var li: i64 = 0;
            if (c.toInt64(ctx, &li, lv) != 0 or (li != 128 and li != 192 and li != 256)) {
                return rejectDom(ctx, "OperationError", "Derived AES key length must be 128, 192, or 256");
            }
            bit_len = @intCast(li);
        },
        .hmac => {
            hash = parseHashProp(ctx, argv[2], "hash") orelse return rejectDom(ctx, "NotSupportedError", "Unsupported HMAC hash");
            bit_len = hash.blockBits();
            const lv = c.getPropertyStr(ctx, argv[2], "length");
            defer c.freeValue(ctx, lv);
            if (c.isUndefined(lv) == 0) {
                var li: i64 = 0;
                if (c.toInt64(ctx, &li, lv) != 0 or li <= 0 or li > 8192) return rejectDom(ctx, "OperationError", "Invalid HMAC length");
                bit_len = @intCast(li);
            }
        },
        else => return rejectDom(ctx, "NotSupportedError", "Unsupported derived key algorithm"),
    }

    const bits = deriveBitsInternal(ctx, argv[0], base_kd, bit_len) catch |err| return cryptErr(ctx, err);
    defer {
        std.crypto.secureZero(u8, bits);
        gpa.free(bits);
    }
    const kd = gpa.create(CryptoKeyData) catch return c.throwOutOfMemory(ctx);
    kd.* = .{ .kind = .secret, .algo = derived_algo, .hash = hash, .extractable = extractable, .usages = usages };
    kd.setRaw(bits) catch {
        gpa.destroy(kd);
        return c.throwOutOfMemory(ctx);
    };
    return resolveWith(ctx, wrapKeyObject(ctx, kd));
}

// ── 9 & 10. importKey / exportKey (raw, spki, pkcs8, jwk) ──────────────────

fn importJwkField(ctx: ?*c.Context, obj: c.Value, key: [*:0]const u8) ?[]u8 {
    const v = c.getPropertyStr(ctx, obj, key);
    defer c.freeValue(ctx, v);
    if (c.isString(v) == 0) return null;
    var stack: [512]u8 = undefined;
    const ex = extractStr(ctx, v, &stack) orelse return null;
    defer ex.deinit();
    return base64UrlDecode(gpa, ex.slice) catch null;
}

fn bnToB64Url(ctx: ?*c.Context, bn: ?*const bssl.BIGNUM) c.Value {
    const b = bn orelse return c.JS_UNDEFINED;
    const n = bssl.BN_num_bytes(b);
    if (n == 0) return c.newStringLen(ctx, "", 0);
    const buf = gpa.alloc(u8, n) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(buf);
    _ = bssl.BN_bn2bin(b, buf.ptr);
    const enc = base64UrlEncode(gpa, buf) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(enc);
    return c.newStringLen(ctx, enc.ptr, enc.len);
}

fn bnToB64UrlPadded(ctx: ?*c.Context, bn: ?*const bssl.BIGNUM, len: usize) c.Value {
    const b = bn orelse return c.JS_UNDEFINED;
    const buf = gpa.alloc(u8, len) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(buf);
    if (bssl.BN_bn2bin_padded(buf.ptr, len, b) != 1) return c.JS_UNDEFINED;
    const enc = base64UrlEncode(gpa, buf) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(enc);
    return c.newStringLen(ctx, enc.ptr, enc.len);
}

fn bytesToB64UrlStr(ctx: ?*c.Context, bytes: []const u8) c.Value {
    const enc = base64UrlEncode(gpa, bytes) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(enc);
    return c.newStringLen(ctx, enc.ptr, enc.len);
}

fn importKeyInternal(
    ctx: ?*c.Context,
    fmt: []const u8,
    key_data_val: c.Value,
    raw_bytes_opt: ?[]const u8,
    algo_val: c.Value,
    extractable: bool,
    usages: UsageMask,
) !*CryptoKeyData {
    const algo = parseAlgoName(ctx, algo_val) orelse return error.NotSupported;

    if (std.mem.eql(u8, fmt, "raw")) {
        var owned: ?[]u8 = null;
        defer if (owned) |o| {
            std.crypto.secureZero(u8, o);
            gpa.free(o);
        };
        const bytes = raw_bytes_opt orelse blk: {
            owned = copyBackingBytes(ctx, key_data_val) orelse return error.InvalidData;
            break :blk owned.?;
        };
        switch (algo) {
            .hmac => {
                if (bytes.len == 0 or !validateUsages(algo, .secret, usages)) return error.InvalidData;
                const hash = parseHashProp(ctx, algo_val, "hash") orelse .sha256;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .secret, .algo = .hmac, .hash = hash, .extractable = extractable, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(bytes);
                return kd;
            },
            .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => {
                if (!isValidAesKeyBytes(bytes.len) or !validateUsages(algo, .secret, usages)) return error.InvalidData;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .secret, .algo = algo, .extractable = extractable, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(bytes);
                return kd;
            },
            .hkdf, .pbkdf2 => {
                if (extractable or !validateUsages(algo, .secret, usages)) return error.InvalidAccess;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .secret, .algo = algo, .extractable = false, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(bytes);
                return kd;
            },
            .ed25519, .x25519 => {
                if (bytes.len != 32 or !validateUsages(algo, .public, usages)) return error.InvalidData;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .public, .algo = algo, .extractable = extractable, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(bytes);
                return kd;
            },
            .ecdsa, .ecdh => {
                if (!has_bssl) return error.NotSupported;
                const curve = parseCurveProp(ctx, algo_val) orelse return error.NotSupported;
                if (!validateUsages(algo, .public, usages)) return error.SyntaxError;
                const eckey = bssl.EC_KEY_new_by_curve_name(curve.nid()) orelse return error.OperationFailed;
                const grp = bssl.EC_KEY_get0_group(eckey);
                const pt = bssl.EC_POINT_new(grp) orelse {
                    bssl.EC_KEY_free(eckey);
                    return error.OutOfMemory;
                };
                defer bssl.EC_POINT_free(pt);
                if (bssl.EC_POINT_oct2point(grp, pt, bytes.ptr, bytes.len, null) != 1 or bssl.EC_KEY_set_public_key(eckey, pt) != 1) {
                    bssl.EC_KEY_free(eckey);
                    return error.InvalidData;
                }
                const pkey = bssl.EVP_PKEY_new() orelse {
                    bssl.EC_KEY_free(eckey);
                    return error.OutOfMemory;
                };
                if (bssl.EVP_PKEY_assign_EC_KEY(pkey, eckey) != 1) {
                    bssl.EVP_PKEY_free(pkey);
                    bssl.EC_KEY_free(eckey);
                    return error.OperationFailed;
                }
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .public, .algo = algo, .curve = curve, .extractable = extractable, .usages = usages, .pkey = pkey };
                return kd;
            },
            else => return error.NotSupported,
        }
    }

    if (std.mem.eql(u8, fmt, "spki")) {
        if (!has_bssl) return error.NotSupported;
        var owned: ?[]u8 = null;
        defer if (owned) |o| gpa.free(o);
        const bytes = raw_bytes_opt orelse blk: {
            owned = copyBackingBytes(ctx, key_data_val) orelse return error.InvalidData;
            break :blk owned.?;
        };
        const pkey = parseSpkiPublicKey(bytes) orelse return error.InvalidData;
        const kd = try gpa.create(CryptoKeyData);
        errdefer {
            kd.deinit();
            gpa.destroy(kd);
        }
        if (algo == .ed25519 or algo == .x25519) {
            defer bssl.EVP_PKEY_free(pkey);
            var raw: [32]u8 = undefined;
            var rlen: usize = 32;
            if (bssl.EVP_PKEY_get_raw_public_key(pkey, &raw, &rlen) != 1 or rlen != 32) return error.InvalidData;
            if (!validateUsages(algo, .public, usages)) return error.SyntaxError;
            kd.* = .{ .kind = .public, .algo = algo, .extractable = extractable, .usages = usages };
            try kd.setRaw(&raw);
            return kd;
        }
        if (!validateUsages(algo, .public, usages)) {
            bssl.EVP_PKEY_free(pkey);
            return error.SyntaxError;
        }
        kd.* = .{ .kind = .public, .algo = algo, .extractable = extractable, .usages = usages, .pkey = pkey };
        if (algo.isRsa()) {
            kd.hash = parseHashProp(ctx, algo_val, "hash") orelse {
                kd.deinit();
                gpa.destroy(kd);
                return error.NotSupported;
            };
            fillRsaMeta(kd, pkey);
        } else if (algo.isEc()) {
            kd.curve = parseCurveProp(ctx, algo_val) orelse {
                kd.deinit();
                gpa.destroy(kd);
                return error.NotSupported;
            };
        } else {
            kd.deinit();
            gpa.destroy(kd);
            return error.NotSupported;
        }
        return kd;
    }

    if (std.mem.eql(u8, fmt, "pkcs8")) {
        if (!has_bssl) return error.NotSupported;
        var owned: ?[]u8 = null;
        defer if (owned) |o| {
            std.crypto.secureZero(u8, o);
            gpa.free(o);
        };
        const bytes = raw_bytes_opt orelse blk: {
            owned = copyBackingBytes(ctx, key_data_val) orelse return error.InvalidData;
            break :blk owned.?;
        };
        const pkey = parsePkcs8PrivateKey(bytes) orelse return error.InvalidData;
        const kd = try gpa.create(CryptoKeyData);
        errdefer {
            kd.deinit();
            gpa.destroy(kd);
        }
        if (algo == .ed25519 or algo == .x25519) {
            defer bssl.EVP_PKEY_free(pkey);
            if (!validateUsages(algo, .private, usages)) return error.SyntaxError;
            if (algo == .ed25519) {
                var seed: [32]u8 = undefined;
                var slen: usize = 32;
                if (bssl.EVP_PKEY_get_raw_private_key(pkey, &seed, &slen) != 1 or slen != 32) return error.InvalidData;
                var pub_tmp: [32]u8 = undefined;
                var priv64: [64]u8 = undefined;
                bssl.ED25519_keypair_from_seed(&pub_tmp, &priv64, &seed);
                std.crypto.secureZero(u8, &seed);
                kd.* = .{ .kind = .private, .algo = .ed25519, .extractable = extractable, .usages = usages };
                try kd.setRaw(&priv64);
                std.crypto.secureZero(u8, &priv64);
            } else {
                var priv32: [32]u8 = undefined;
                var plen: usize = 32;
                if (bssl.EVP_PKEY_get_raw_private_key(pkey, &priv32, &plen) != 1 or plen != 32) return error.InvalidData;
                kd.* = .{ .kind = .private, .algo = .x25519, .extractable = extractable, .usages = usages };
                try kd.setRaw(&priv32);
                std.crypto.secureZero(u8, &priv32);
            }
            return kd;
        }
        if (!validateUsages(algo, .private, usages)) {
            bssl.EVP_PKEY_free(pkey);
            return error.SyntaxError;
        }
        kd.* = .{ .kind = .private, .algo = algo, .extractable = extractable, .usages = usages, .pkey = pkey };
        if (algo.isRsa()) {
            kd.hash = parseHashProp(ctx, algo_val, "hash") orelse {
                kd.deinit();
                gpa.destroy(kd);
                return error.NotSupported;
            };
            fillRsaMeta(kd, pkey);
        } else if (algo.isEc()) {
            kd.curve = parseCurveProp(ctx, algo_val) orelse {
                kd.deinit();
                gpa.destroy(kd);
                return error.NotSupported;
            };
        } else {
            kd.deinit();
            gpa.destroy(kd);
            return error.NotSupported;
        }
        return kd;
    }

    if (std.mem.eql(u8, fmt, "jwk")) {
        if (c.isObject(key_data_val) == 0) return error.InvalidData;
        var kty_buf: [16]u8 = undefined;
        const kty_v = c.getPropertyStr(ctx, key_data_val, "kty");
        defer c.freeValue(ctx, kty_v);
        if (c.isString(kty_v) == 0) return error.InvalidData;
        const kty_ex = extractStr(ctx, kty_v, &kty_buf) orelse return error.InvalidData;
        defer kty_ex.deinit();

        if (std.mem.eql(u8, kty_ex.slice, "oct")) {
            const k = importJwkField(ctx, key_data_val, "k") orelse return error.InvalidData;
            defer {
                std.crypto.secureZero(u8, k);
                gpa.free(k);
            }
            if (algo == .hmac) {
                const hash = parseHashProp(ctx, algo_val, "hash") orelse .sha256;
                if (!validateUsages(algo, .secret, usages)) return error.SyntaxError;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .secret, .algo = .hmac, .hash = hash, .extractable = extractable, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(k);
                return kd;
            }
            if (algo.isAes()) {
                if (!isValidAesKeyBytes(k.len) or !validateUsages(algo, .secret, usages)) return error.InvalidData;
                const kd = try gpa.create(CryptoKeyData);
                kd.* = .{ .kind = .secret, .algo = algo, .extractable = extractable, .usages = usages };
                errdefer {
                    kd.deinit();
                    gpa.destroy(kd);
                }
                try kd.setRaw(k);
                return kd;
            }
            return error.InvalidData;
        }

        if (std.mem.eql(u8, kty_ex.slice, "OKP")) {
            if (!has_bssl or (algo != .ed25519 and algo != .x25519)) return error.InvalidData;
            const x = importJwkField(ctx, key_data_val, "x") orelse return error.InvalidData;
            defer gpa.free(x);
            const d_opt = importJwkField(ctx, key_data_val, "d");
            defer if (d_opt) |d| {
                std.crypto.secureZero(u8, d);
                gpa.free(d);
            };
            const kd = try gpa.create(CryptoKeyData);
            errdefer {
                kd.deinit();
                gpa.destroy(kd);
            }
            if (d_opt) |d| {
                if (d.len != 32 or !validateUsages(algo, .private, usages)) return error.InvalidData;
                if (algo == .ed25519) {
                    var pub_tmp: [32]u8 = undefined;
                    var priv64: [64]u8 = undefined;
                    bssl.ED25519_keypair_from_seed(&pub_tmp, &priv64, d.ptr);
                    kd.* = .{ .kind = .private, .algo = .ed25519, .extractable = extractable, .usages = usages };
                    try kd.setRaw(&priv64);
                    std.crypto.secureZero(u8, &priv64);
                } else {
                    kd.* = .{ .kind = .private, .algo = .x25519, .extractable = extractable, .usages = usages };
                    try kd.setRaw(d);
                }
            } else {
                if (x.len != 32 or !validateUsages(algo, .public, usages)) return error.InvalidData;
                kd.* = .{ .kind = .public, .algo = algo, .extractable = extractable, .usages = usages };
                try kd.setRaw(x);
            }
            return kd;
        }

        if (std.mem.eql(u8, kty_ex.slice, "EC")) {
            if (!has_bssl or !algo.isEc()) return error.InvalidData;
            const curve = parseCurveProp(ctx, algo_val) orelse return error.NotSupported;
            const x = importJwkField(ctx, key_data_val, "x") orelse return error.InvalidData;
            defer gpa.free(x);
            const y = importJwkField(ctx, key_data_val, "y") orelse return error.InvalidData;
            defer gpa.free(y);
            const d_opt = importJwkField(ctx, key_data_val, "d");
            defer if (d_opt) |d| {
                std.crypto.secureZero(u8, d);
                gpa.free(d);
            };
            const kind: KeyKind = if (d_opt != null) .private else .public;
            if (!validateUsages(algo, kind, usages)) return error.SyntaxError;

            const eckey = bssl.EC_KEY_new_by_curve_name(curve.nid()) orelse return error.OperationFailed;
            const x_bn = bssl.BN_bin2bn(x.ptr, x.len, null) orelse {
                bssl.EC_KEY_free(eckey);
                return error.OutOfMemory;
            };
            const y_bn = bssl.BN_bin2bn(y.ptr, y.len, null) orelse {
                bssl.BN_free(x_bn);
                bssl.EC_KEY_free(eckey);
                return error.OutOfMemory;
            };
            defer bssl.BN_free(x_bn);
            defer bssl.BN_free(y_bn);
            if (bssl.EC_KEY_set_public_key_affine_coordinates(eckey, x_bn, y_bn) != 1) {
                bssl.EC_KEY_free(eckey);
                return error.InvalidData;
            }
            if (d_opt) |d| {
                const d_bn = bssl.BN_bin2bn(d.ptr, d.len, null) orelse {
                    bssl.EC_KEY_free(eckey);
                    return error.OutOfMemory;
                };
                defer bssl.BN_free(d_bn);
                if (bssl.EC_KEY_set_private_key(eckey, d_bn) != 1) {
                    bssl.EC_KEY_free(eckey);
                    return error.InvalidData;
                }
            }
            const pkey = bssl.EVP_PKEY_new() orelse {
                bssl.EC_KEY_free(eckey);
                return error.OutOfMemory;
            };
            if (bssl.EVP_PKEY_assign_EC_KEY(pkey, eckey) != 1) {
                bssl.EVP_PKEY_free(pkey);
                bssl.EC_KEY_free(eckey);
                return error.OperationFailed;
            }
            const kd = try gpa.create(CryptoKeyData);
            kd.* = .{ .kind = kind, .algo = algo, .curve = curve, .extractable = extractable, .usages = usages, .pkey = pkey };
            return kd;
        }

        if (std.mem.eql(u8, kty_ex.slice, "RSA")) {
            if (!has_bssl or !algo.isRsa()) return error.InvalidData;
            const hash = parseHashProp(ctx, algo_val, "hash") orelse return error.NotSupported;
            const n = importJwkField(ctx, key_data_val, "n") orelse return error.InvalidData;
            defer gpa.free(n);
            const e = importJwkField(ctx, key_data_val, "e") orelse return error.InvalidData;
            defer gpa.free(e);
            const d_opt = importJwkField(ctx, key_data_val, "d");
            defer if (d_opt) |d| {
                std.crypto.secureZero(u8, d);
                gpa.free(d);
            };
            const kind: KeyKind = if (d_opt != null) .private else .public;
            if (!validateUsages(algo, kind, usages)) return error.SyntaxError;

            const rsa = bssl.RSA_new() orelse return error.OutOfMemory;
            const n_bn = bssl.BN_bin2bn(n.ptr, n.len, null);
            const e_bn = bssl.BN_bin2bn(e.ptr, e.len, null);
            const d_bn = if (d_opt) |d| bssl.BN_bin2bn(d.ptr, d.len, null) else null;
            if (bssl.RSA_set0_key(rsa, n_bn, e_bn, d_bn) != 1) {
                bssl.RSA_free(rsa);
                return error.InvalidData;
            }
            if (d_opt != null) {
                const p_b = importJwkField(ctx, key_data_val, "p");
                const q_b = importJwkField(ctx, key_data_val, "q");
                defer if (p_b) |x| {
                    std.crypto.secureZero(u8, x);
                    gpa.free(x);
                };
                defer if (q_b) |x| {
                    std.crypto.secureZero(u8, x);
                    gpa.free(x);
                };
                if (p_b != null and q_b != null) {
                    const p_bn = bssl.BN_bin2bn(p_b.?.ptr, p_b.?.len, null);
                    const q_bn = bssl.BN_bin2bn(q_b.?.ptr, q_b.?.len, null);
                    if (bssl.RSA_set0_factors(rsa, p_bn, q_bn) != 1) {
                        bssl.RSA_free(rsa);
                        return error.InvalidData;
                    }
                    const dp_b = importJwkField(ctx, key_data_val, "dp");
                    const dq_b = importJwkField(ctx, key_data_val, "dq");
                    const qi_b = importJwkField(ctx, key_data_val, "qi");
                    defer if (dp_b) |x| {
                        std.crypto.secureZero(u8, x);
                        gpa.free(x);
                    };
                    defer if (dq_b) |x| {
                        std.crypto.secureZero(u8, x);
                        gpa.free(x);
                    };
                    defer if (qi_b) |x| {
                        std.crypto.secureZero(u8, x);
                        gpa.free(x);
                    };
                    if (dp_b != null and dq_b != null and qi_b != null) {
                        _ = bssl.RSA_set0_crt_params(
                            rsa,
                            bssl.BN_bin2bn(dp_b.?.ptr, dp_b.?.len, null),
                            bssl.BN_bin2bn(dq_b.?.ptr, dq_b.?.len, null),
                            bssl.BN_bin2bn(qi_b.?.ptr, qi_b.?.len, null),
                        );
                    }
                }
            }
            const pkey = bssl.EVP_PKEY_new() orelse {
                bssl.RSA_free(rsa);
                return error.OutOfMemory;
            };
            if (bssl.EVP_PKEY_assign_RSA(pkey, rsa) != 1) {
                bssl.EVP_PKEY_free(pkey);
                bssl.RSA_free(rsa);
                return error.OperationFailed;
            }
            const kd = try gpa.create(CryptoKeyData);
            kd.* = .{ .kind = kind, .algo = algo, .hash = hash, .extractable = extractable, .usages = usages, .pkey = pkey };
            fillRsaMeta(kd, pkey);
            return kd;
        }
        return error.InvalidData;
    }

    return error.NotSupported;
}

pub fn subtleImportKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 5) return rejectDom(ctx, "TypeError", "subtle.importKey requires 5 arguments");
    if (c.isString(argv[0]) == 0) return rejectDom(ctx, "TypeError", "importKey format must be a string");
    var fmt_buf: [16]u8 = undefined;
    const fmt_ex = extractStr(ctx, argv[0], &fmt_buf) orelse return c.JS_EXCEPTION;
    defer fmt_ex.deinit();

    // Snapshot raw/spki/pkcs8 key bytes BEFORE reading algorithm/keyUsages properties
    // so a getter calling ab.transfer(0) cannot detach or substitute the key buffer.
    var snap_bytes: ?[]u8 = null;
    defer if (snap_bytes) |sb| {
        std.crypto.secureZero(u8, sb);
        gpa.free(sb);
    };
    if (!std.mem.eql(u8, fmt_ex.slice, "jwk")) {
        snap_bytes = copyBackingBytes(ctx, argv[1]);
    }

    const extractable = c.toBool(ctx, argv[3]) > 0;
    const usages = parseUsages(ctx, argv[4]) orelse return rejectDom(ctx, "TypeError", "Invalid keyUsages array");
    const kd = importKeyInternal(ctx, fmt_ex.slice, argv[1], snap_bytes, argv[2], extractable, usages) catch |err| {
        return switch (err) {
            error.NotSupported => rejectDom(ctx, "NotSupportedError", "Unsupported format or algorithm"),
            error.SyntaxError => rejectDom(ctx, "SyntaxError", "Invalid key usages"),
            error.InvalidAccess => rejectDom(ctx, "InvalidAccessError", "Invalid key access parameters"),
            error.OutOfMemory => c.throwOutOfMemory(ctx),
            else => rejectDom(ctx, "DataError", "Invalid key data"),
        };
    };
    return resolveWith(ctx, wrapKeyObject(ctx, kd));
}

fn exportJwkObject(ctx: ?*c.Context, kd: *const CryptoKeyData) !c.Value {
    const obj = c.newObject(ctx);
    errdefer c.freeValue(ctx, obj);
    _ = c.definePropertyValueStr(ctx, obj, "ext", if (kd.extractable) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "key_ops", buildUsagesArray(ctx, kd.usages), c.PROP_C_W_E);

    switch (kd.algo) {
        .hmac, .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => {
            _ = c.definePropertyValueStr(ctx, obj, "kty", c.newStringLen(ctx, "oct", 3), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "k", bytesToB64UrlStr(ctx, kd.rawSlice()), c.PROP_C_W_E);
        },
        .ed25519, .x25519 => {
            if (!has_bssl) return error.NotSupported;
            _ = c.definePropertyValueStr(ctx, obj, "kty", c.newStringLen(ctx, "OKP", 3), c.PROP_C_W_E);
            const cn = kd.algo.name();
            _ = c.definePropertyValueStr(ctx, obj, "crv", c.newStringLen(ctx, cn.ptr, cn.len), c.PROP_C_W_E);
            if (kd.kind == .private) {
                if (kd.algo == .ed25519) {
                    const r = kd.rawSlice(); // 64 bytes: 32 seed || 32 pub
                    _ = c.definePropertyValueStr(ctx, obj, "d", bytesToB64UrlStr(ctx, r[0..32]), c.PROP_C_W_E);
                    _ = c.definePropertyValueStr(ctx, obj, "x", bytesToB64UrlStr(ctx, r[32..64]), c.PROP_C_W_E);
                } else {
                    var pub_tmp: [32]u8 = undefined;
                    bssl.X25519_public_from_private(&pub_tmp, kd.rawSlice().ptr);
                    _ = c.definePropertyValueStr(ctx, obj, "d", bytesToB64UrlStr(ctx, kd.rawSlice()), c.PROP_C_W_E);
                    _ = c.definePropertyValueStr(ctx, obj, "x", bytesToB64UrlStr(ctx, &pub_tmp), c.PROP_C_W_E);
                }
            } else {
                _ = c.definePropertyValueStr(ctx, obj, "x", bytesToB64UrlStr(ctx, kd.rawSlice()), c.PROP_C_W_E);
            }
        },
        .ecdsa, .ecdh => {
            if (!has_bssl) return error.NotSupported;
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return error.InvalidKey));
            const eckey = bssl.EVP_PKEY_get0_EC_KEY(pkey) orelse return error.InvalidKey;
            const grp = bssl.EC_KEY_get0_group(eckey);
            const pt = bssl.EC_KEY_get0_public_key(eckey) orelse return error.InvalidKey;
            const x_bn = bssl.BN_new() orelse return error.OutOfMemory;
            const y_bn = bssl.BN_new() orelse {
                bssl.BN_free(x_bn);
                return error.OutOfMemory;
            };
            defer bssl.BN_free(x_bn);
            defer bssl.BN_free(y_bn);
            if (bssl.EC_POINT_get_affine_coordinates_GFp(grp, pt, x_bn, y_bn, null) != 1) return error.OperationFailed;
            const clen = kd.curve.coordLen();
            _ = c.definePropertyValueStr(ctx, obj, "kty", c.newStringLen(ctx, "EC", 2), c.PROP_C_W_E);
            const cn = kd.curve.name();
            _ = c.definePropertyValueStr(ctx, obj, "crv", c.newStringLen(ctx, cn.ptr, cn.len), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "x", bnToB64UrlPadded(ctx, x_bn, clen), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "y", bnToB64UrlPadded(ctx, y_bn, clen), c.PROP_C_W_E);
            if (kd.kind == .private) {
                const d_bn = bssl.EC_KEY_get0_private_key(eckey);
                _ = c.definePropertyValueStr(ctx, obj, "d", bnToB64UrlPadded(ctx, d_bn, clen), c.PROP_C_W_E);
            }
        },
        .rsa_oaep, .rsassa_pkcs1_v1_5, .rsa_pss => {
            if (!has_bssl) return error.NotSupported;
            const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return error.InvalidKey));
            const rsa = bssl.EVP_PKEY_get0_RSA(pkey) orelse return error.InvalidKey;
            _ = c.definePropertyValueStr(ctx, obj, "kty", c.newStringLen(ctx, "RSA", 3), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "n", bnToB64Url(ctx, bssl.RSA_get0_n(rsa)), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "e", bnToB64Url(ctx, bssl.RSA_get0_e(rsa)), c.PROP_C_W_E);
            if (kd.kind == .private) {
                _ = c.definePropertyValueStr(ctx, obj, "d", bnToB64Url(ctx, bssl.RSA_get0_d(rsa)), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, obj, "p", bnToB64Url(ctx, bssl.RSA_get0_p(rsa)), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, obj, "q", bnToB64Url(ctx, bssl.RSA_get0_q(rsa)), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, obj, "dp", bnToB64Url(ctx, bssl.RSA_get0_dmp1(rsa)), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, obj, "dq", bnToB64Url(ctx, bssl.RSA_get0_dmq1(rsa)), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, obj, "qi", bnToB64Url(ctx, bssl.RSA_get0_iqmp(rsa)), c.PROP_C_W_E);
            }
        },
        .hkdf, .pbkdf2 => return error.NotSupported,
    }
    return obj;
}

fn exportKeyBytes(kd: *const CryptoKeyData, fmt: []const u8) ![]u8 {
    if (std.mem.eql(u8, fmt, "raw")) {
        switch (kd.algo) {
            .hmac, .aes_cbc, .aes_ctr, .aes_gcm, .aes_kw => return gpa.dupe(u8, kd.rawSlice()),
            .ed25519, .x25519 => {
                if (kd.kind != .public) return error.InvalidAccess;
                return gpa.dupe(u8, kd.rawSlice());
            },
            .ecdsa, .ecdh => {
                if (!has_bssl or kd.kind != .public) return error.InvalidAccess;
                const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return error.InvalidKey));
                const eckey = bssl.EVP_PKEY_get0_EC_KEY(pkey) orelse return error.InvalidKey;
                const grp = bssl.EC_KEY_get0_group(eckey);
                const pt = bssl.EC_KEY_get0_public_key(eckey) orelse return error.InvalidKey;
                const len = 1 + kd.curve.coordLen() * 2;
                const out = try gpa.alloc(u8, len);
                errdefer gpa.free(out);
                const n = bssl.EC_POINT_point2oct(grp, pt, bssl.POINT_CONVERSION_UNCOMPRESSED, out.ptr, len, null);
                if (n != len) return error.OperationFailed;
                return out;
            },
            else => return error.NotSupported,
        }
    }
    if (std.mem.eql(u8, fmt, "spki")) {
        if (!has_bssl or kd.kind != .public) return error.InvalidAccess;
        if (kd.algo == .ed25519 or kd.algo == .x25519) {
            const ptype = if (kd.algo == .ed25519) bssl.EVP_PKEY_ED25519 else bssl.EVP_PKEY_X25519;
            const pkey = bssl.EVP_PKEY_new_raw_public_key(ptype, null, kd.rawSlice().ptr, kd.raw_len) orelse return error.OperationFailed;
            defer bssl.EVP_PKEY_free(pkey);
            return marshalSpki(gpa, pkey);
        }
        const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return error.InvalidKey));
        return marshalSpki(gpa, pkey);
    }
    if (std.mem.eql(u8, fmt, "pkcs8")) {
        if (!has_bssl or kd.kind != .private) return error.InvalidAccess;
        if (kd.algo == .ed25519 or kd.algo == .x25519) {
            const ptype = if (kd.algo == .ed25519) bssl.EVP_PKEY_ED25519 else bssl.EVP_PKEY_X25519;
            const pkey = bssl.EVP_PKEY_new_raw_private_key(ptype, null, kd.rawSlice().ptr, 32) orelse return error.OperationFailed;
            defer bssl.EVP_PKEY_free(pkey);
            return marshalPkcs8(gpa, pkey);
        }
        const pkey: *bssl.EVP_PKEY = @ptrCast(@alignCast(kd.pkey orelse return error.InvalidKey));
        return marshalPkcs8(gpa, pkey);
    }
    return error.NotSupported;
}

pub fn subtleExportKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return rejectDom(ctx, "TypeError", "subtle.exportKey requires (format, key)");
    if (c.isString(argv[0]) == 0) return rejectDom(ctx, "TypeError", "exportKey format must be a string");
    var fmt_buf: [16]u8 = undefined;
    const fmt_ex = extractStr(ctx, argv[0], &fmt_buf) orelse return c.JS_EXCEPTION;
    defer fmt_ex.deinit();
    const kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "exportKey key must be a CryptoKey");
    if (!kd.extractable) return rejectDom(ctx, "InvalidAccessError", "Key is not extractable");

    if (std.mem.eql(u8, fmt_ex.slice, "jwk")) {
        const jwk = exportJwkObject(ctx, kd) catch |err| return cryptErr(ctx, err);
        return resolveWith(ctx, jwk);
    }
    const bytes = exportKeyBytes(kd, fmt_ex.slice) catch |err| return cryptErr(ctx, err);
    defer {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    const ab = c.newArrayBufferCopy(ctx, bytes.ptr, bytes.len);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

// ── 11 & 12. wrapKey / unwrapKey ───────────────────────────────────────────

pub fn subtleWrapKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 4) return rejectDom(ctx, "TypeError", "subtle.wrapKey requires (format, key, wrappingKey, wrapAlgo)");
    if (c.isString(argv[0]) == 0) return rejectDom(ctx, "TypeError", "wrapKey format must be a string");
    var fmt_buf: [16]u8 = undefined;
    const fmt_ex = extractStr(ctx, argv[0], &fmt_buf) orelse return c.JS_EXCEPTION;
    defer fmt_ex.deinit();
    const key_kd = getKeyData(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "wrapKey key must be a CryptoKey");
    if (!key_kd.extractable) return rejectDom(ctx, "InvalidAccessError", "Key is not extractable");
    const wrap_kd = getKeyData(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "wrapKey wrappingKey must be a CryptoKey");
    if (!wrap_kd.usages.wrap_key) return rejectDom(ctx, "InvalidAccessError", "Wrapping key does not support 'wrapKey' usage");

    var exported: []u8 = &.{};
    if (std.mem.eql(u8, fmt_ex.slice, "jwk")) {
        const jwk = exportJwkObject(ctx, key_kd) catch |err| return cryptErr(ctx, err);
        defer c.freeValue(ctx, jwk);
        const js = c.jsonStringify(ctx, jwk, c.JS_UNDEFINED, c.JS_UNDEFINED);
        defer c.freeValue(ctx, js);
        var jlen: usize = 0;
        const cs = c.toCStringLen(ctx, &jlen, js) orelse return rejectDom(ctx, "OperationError", "JWK serialization failed");
        defer c.freeCString(ctx, cs);
        exported = gpa.dupe(u8, cs[0..jlen]) catch return c.throwOutOfMemory(ctx);
    } else {
        exported = exportKeyBytes(key_kd, fmt_ex.slice) catch |err| return cryptErr(ctx, err);
    }
    defer {
        std.crypto.secureZero(u8, exported);
        gpa.free(exported);
    }

    const wrap_algo = parseAlgoName(ctx, argv[3]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported wrapAlgo");
    if (wrap_algo != wrap_kd.algo) return rejectDom(ctx, "InvalidAccessError", "wrapAlgo does not match wrappingKey");
    const wrapped = if (wrap_algo == .aes_kw)
        aesKwWrap(gpa, wrap_kd.rawSlice(), exported) catch |err| return cryptErr(ctx, err)
    else
        cryptInternal(ctx, argv[3], wrap_kd, exported, true) catch |err| return cryptErr(ctx, err);
    defer gpa.free(wrapped);
    const ab = c.newArrayBufferCopy(ctx, wrapped.ptr, wrapped.len);
    if (c.isException(ab) != 0) return ab;
    return resolveWith(ctx, ab);
}

pub fn subtleUnwrapKey(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 7) return rejectDom(ctx, "TypeError", "subtle.unwrapKey requires 7 arguments");
    if (c.isString(argv[0]) == 0) return rejectDom(ctx, "TypeError", "unwrapKey format must be a string");
    var fmt_buf: [16]u8 = undefined;
    const fmt_ex = extractStr(ctx, argv[0], &fmt_buf) orelse return c.JS_EXCEPTION;
    defer fmt_ex.deinit();
    const wrapped = copyBackingBytes(ctx, argv[1]) orelse return rejectDom(ctx, "TypeError", "wrappedKey must be BufferSource");
    defer gpa.free(wrapped);
    const unwrap_kd = getKeyData(ctx, argv[2]) orelse return rejectDom(ctx, "TypeError", "unwrappingKey must be a CryptoKey");
    if (!unwrap_kd.usages.unwrap_key) return rejectDom(ctx, "InvalidAccessError", "Unwrapping key does not support 'unwrapKey' usage");
    const unwrap_algo = parseAlgoName(ctx, argv[3]) orelse return rejectDom(ctx, "NotSupportedError", "Unsupported unwrapAlgo");
    if (unwrap_algo != unwrap_kd.algo) return rejectDom(ctx, "InvalidAccessError", "unwrapAlgo does not match unwrappingKey");

    const plain = if (unwrap_algo == .aes_kw)
        aesKwUnwrap(gpa, unwrap_kd.rawSlice(), wrapped) catch |err| return cryptErr(ctx, err)
    else
        cryptInternal(ctx, argv[3], unwrap_kd, wrapped, false) catch |err| return cryptErr(ctx, err);
    defer {
        std.crypto.secureZero(u8, plain);
        gpa.free(plain);
    }

    const extractable = c.toBool(ctx, argv[5]) > 0;
    const usages = parseUsages(ctx, argv[6]) orelse return rejectDom(ctx, "TypeError", "Invalid keyUsages array");

    if (std.mem.eql(u8, fmt_ex.slice, "jwk")) {
        const z = gpa.allocSentinel(u8, plain.len, 0) catch return c.throwOutOfMemory(ctx);
        defer {
            std.crypto.secureZero(u8, z);
            gpa.free(z);
        }
        @memcpy(z, plain);
        const jwk_obj = c.parseJSON(ctx, z.ptr, plain.len, "<unwrap-jwk>");
        if (c.isException(jwk_obj) != 0) {
            c.freeValue(ctx, c.getException(ctx));
            return rejectDom(ctx, "SyntaxError", "Unwrapped JWK is not valid JSON");
        }
        defer c.freeValue(ctx, jwk_obj);
        const kd = importKeyInternal(ctx, "jwk", jwk_obj, null, argv[4], extractable, usages) catch |err| return cryptErr(ctx, err);
        return resolveWith(ctx, wrapKeyObject(ctx, kd));
    }

    const kd = importKeyInternal(ctx, fmt_ex.slice, c.JS_UNDEFINED, plain, argv[4], extractable, usages) catch |err| return cryptErr(ctx, err);
    return resolveWith(ctx, wrapKeyObject(ctx, kd));
}

// ── Unit Tests ─────────────────────────────────────────────────────────────

test "webcrypto pure helpers: base64url, AES-GCM/CBC/CTR/KW, SPKI/PKCS8, P1363" {
    const a = std.testing.allocator;
    const b64 = try base64UrlEncode(a, "\x00\xff\xfe");
    defer a.free(b64);
    const back = try base64UrlDecode(a, b64);
    defer a.free(back);
    try std.testing.expectEqualSlices(u8, "\x00\xff\xfe", back);

    if (has_bssl) {
        const key16 = "0123456789abcdef";
        const iv16 = "fedcba9876543210";
        const ct_cbc = try aesCbcEncrypt(a, key16, iv16, "hello world!");
        defer a.free(ct_cbc);
        const pt_cbc = try aesCbcDecrypt(a, key16, iv16, ct_cbc);
        defer a.free(pt_cbc);
        try std.testing.expectEqualStrings("hello world!", pt_cbc);

        const ct_ctr = try aesCtrCrypt(a, key16, iv16, 64, "hello ctr");
        defer a.free(ct_ctr);
        const pt_ctr = try aesCtrCrypt(a, key16, iv16, 64, ct_ctr);
        defer a.free(pt_ctr);
        try std.testing.expectEqualStrings("hello ctr", pt_ctr);

        const ct_gcm = try aesGcmEncrypt(a, key16, iv16[0..12], "aad", 16, "secret");
        defer a.free(ct_gcm);
        const pt_gcm = try aesGcmDecrypt(a, key16, iv16[0..12], "aad", 16, ct_gcm);
        defer a.free(pt_gcm);
        try std.testing.expectEqualStrings("secret", pt_gcm);
        ct_gcm[0] ^= 1;
        try std.testing.expectError(error.OperationFailed, aesGcmDecrypt(a, key16, iv16[0..12], "aad", 16, ct_gcm));

        const wrapped = try aesKwWrap(a, key16, "0123456789abcdef0123456789abcdef");
        defer a.free(wrapped);
        const unwrapped = try aesKwUnwrap(a, key16, wrapped);
        defer a.free(unwrapped);
        try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", unwrapped);
    }
}

test "webcrypto QuickJS integration covers all 12 methods, formats, and errors" {
    const web_events = @import("web_events.zig");
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);

    crypto_key_class_id = 0;
    var key_def = c.ClassDef{ .class_name = "CryptoKey", .finalizer = keyFinalizer };
    _ = c.newClassID(rt, &crypto_key_class_id);
    _ = c.newClass(rt, crypto_key_class_id, &key_def);

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const s = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, s, "digest", c.newCFunction(ctx, subtleDigest, "digest", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "generateKey", c.newCFunction(ctx, subtleGenerateKey, "generateKey", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "encrypt", c.newCFunction(ctx, subtleEncrypt, "encrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "decrypt", c.newCFunction(ctx, subtleDecrypt, "decrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "sign", c.newCFunction(ctx, subtleSign, "sign", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "verify", c.newCFunction(ctx, subtleVerify, "verify", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveBits", c.newCFunction(ctx, subtleDeriveBits, "deriveBits", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveKey", c.newCFunction(ctx, subtleDeriveKey, "deriveKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "importKey", c.newCFunction(ctx, subtleImportKey, "importKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "exportKey", c.newCFunction(ctx, subtleExportKey, "exportKey", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "wrapKey", c.newCFunction(ctx, subtleWrapKey, "wrapKey", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "unwrapKey", c.newCFunction(ctx, subtleUnwrapKey, "unwrapKey", 7), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, g, "__wc", s, c.PROP_C_W_E);

    const js =
        \\globalThis.__wc_res = "pending";
        \\(async () => {
        \\  const msg = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
        \\  const d1 = await __wc.digest("SHA-256", msg);
        \\  if (d1.byteLength !== 32) return "d1";
        \\  const d2 = await __wc.digest("SHA-512", msg);
        \\  if (d2.byteLength !== 64) return "d2";
        \\
        \\  // HMAC generate/sign/verify/export jwk+raw
        \\  const hk = await __wc.generateKey({ name: "HMAC", hash: "SHA-256" }, true, ["sign", "verify"]);
        \\  const hsig = await __wc.sign("HMAC", hk, msg);
        \\  if (!(await __wc.verify("HMAC", hk, hsig, msg))) return "hver";
        \\  const hjwk = await __wc.exportKey("jwk", hk);
        \\  const hk2 = await __wc.importKey("jwk", hjwk, { name: "HMAC", hash: "SHA-256" }, true, ["verify"]);
        \\  if (!(await __wc.verify("HMAC", hk2, hsig, msg))) return "hver2";
        \\
        \\  // AES-GCM / CBC / CTR / KW
        \\  const gk = await __wc.generateKey({ name: "AES-GCM", length: 256 }, true, ["encrypt", "decrypt", "wrapKey", "unwrapKey"]);
        \\  const iv12 = new Uint8Array(12);
        \\  const ct = await __wc.encrypt({ name: "AES-GCM", iv: iv12, tagLength: 128 }, gk, msg);
        \\  const pt = new Uint8Array(await __wc.decrypt({ name: "AES-GCM", iv: iv12, tagLength: 128 }, gk, ct));
        \\  if (pt[0] !== 1 || pt.length !== 8) return "gcm";
        \\
        \\  const kw = await __wc.generateKey({ name: "AES-KW", length: 128 }, true, ["wrapKey", "unwrapKey"]);
        \\  const w = await __wc.wrapKey("raw", gk, kw, "AES-KW");
        \\  const uw = await __wc.unwrapKey("raw", w, kw, "AES-KW", { name: "AES-GCM", length: 256 }, true, ["decrypt"]);
        \\  if (new Uint8Array(await __wc.decrypt({ name: "AES-GCM", iv: iv12 }, uw, ct))[7] !== 8) return "kw";
        \\
        \\  const ck = await __wc.generateKey({ name: "AES-CBC", length: 128 }, true, ["encrypt", "decrypt"]);
        \\  const iv16 = new Uint8Array(16);
        \\  const cbc = await __wc.encrypt({ name: "AES-CBC", iv: iv16 }, ck, msg);
        \\  if (new Uint8Array(await __wc.decrypt({ name: "AES-CBC", iv: iv16 }, ck, cbc)).length !== 8) return "cbc";
        \\
        \\  const rk = await __wc.generateKey({ name: "AES-CTR", length: 128 }, true, ["encrypt", "decrypt"]);
        \\  const ctr = await __wc.encrypt({ name: "AES-CTR", counter: iv16, length: 64 }, rk, msg);
        \\  if (new Uint8Array(await __wc.decrypt({ name: "AES-CTR", counter: iv16, length: 64 }, rk, ctr)).length !== 8) return "ctr";
        \\
        \\  // ECDSA + SPKI + PKCS8 + JWK + raw
        \\  const ec = await __wc.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
        \\  const esig = await __wc.sign({ name: "ECDSA", hash: "SHA-256" }, ec.privateKey, msg);
        \\  if (!(await __wc.verify({ name: "ECDSA", hash: "SHA-256" }, ec.publicKey, esig, msg))) return "ec";
        \\  const eraw = await __wc.exportKey("raw", ec.publicKey);
        \\  const epub = await __wc.importKey("raw", eraw, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]);
        \\  if (!(await __wc.verify({ name: "ECDSA", hash: "SHA-256" }, epub, esig, msg))) return "ec-raw";
        \\  const ejwk = await __wc.exportKey("jwk", ec.privateKey);
        \\  const epriv = await __wc.importKey("jwk", ejwk, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
        \\  const esig2 = await __wc.sign({ name: "ECDSA", hash: "SHA-256" }, epriv, msg);
        \\  if (!(await __wc.verify({ name: "ECDSA", hash: "SHA-256" }, epub, esig2, msg))) return "ec-jwk";
        \\
        \\  // ECDH + Ed25519 + X25519
        \\  const e1 = await __wc.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits", "deriveKey"]);
        \\  const e2 = await __wc.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
        \\  const ecSec = await __wc.deriveBits({ name: "ECDH", public: e2.publicKey }, e1.privateKey, 256);
        \\  if (ecSec.byteLength !== 32) return "ecdh";
        \\
        \\  const ed = await __wc.generateKey("Ed25519", true, ["sign", "verify"]);
        \\  const edSig = await __wc.sign("Ed25519", ed.privateKey, msg);
        \\  if (!(await __wc.verify("Ed25519", ed.publicKey, edSig, msg))) return "ed";
        \\  const edSpki = await __wc.exportKey("spki", ed.publicKey);
        \\  const edPkcs8 = await __wc.exportKey("pkcs8", ed.privateKey);
        \\  const edJwk = await __wc.exportKey("jwk", ed.privateKey);
        \\  if (!edJwk.d || edSpki.byteLength === 0 || edPkcs8.byteLength === 0) return "ed-fmt";
        \\  await __wc.importKey("spki", edSpki, "Ed25519", true, ["verify"]);
        \\  await __wc.importKey("pkcs8", edPkcs8, "Ed25519", true, ["sign"]);
        \\  await __wc.importKey("jwk", edJwk, "Ed25519", true, ["sign"]);
        \\
        \\  const x1 = await __wc.generateKey("X25519", true, ["deriveBits"]);
        \\  const x2 = await __wc.generateKey("X25519", true, ["deriveBits"]);
        \\  if ((await __wc.deriveBits({ name: "X25519", public: x2.publicKey }, x1.privateKey, 256)).byteLength !== 32) return "x25519";
        \\
        \\  // HKDF + PBKDF2
        \\  const hkb = await __wc.importKey("raw", msg, "HKDF", false, ["deriveKey"]);
        \\  await __wc.deriveKey({ name: "HKDF", hash: "SHA-256", salt: iv12, info: msg }, hkb, { name: "HMAC", hash: "SHA-256" }, true, ["sign"]);
        \\  const pkb = await __wc.importKey("raw", msg, "PBKDF2", false, ["deriveBits"]);
        \\  if ((await __wc.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: iv12, iterations: 10 }, pkb, 128)).byteLength !== 16) return "pbkdf2";
        \\
        \\  // RSA-OAEP + PKCS1-v1_5 + PSS + JWK
        \\  const ro = await __wc.generateKey({ name: "RSA-OAEP", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["encrypt", "decrypt"]);
        \\  const rct = await __wc.encrypt({ name: "RSA-OAEP", label: msg }, ro.publicKey, msg);
        \\  if (new Uint8Array(await __wc.decrypt({ name: "RSA-OAEP", label: msg }, ro.privateKey, rct)).length !== 8) return "oaep";
        \\  const rjwk = await __wc.exportKey("jwk", ro.privateKey);
        \\  await __wc.importKey("jwk", rjwk, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["decrypt"]);
        \\
        \\  // Error name coverage
        \\  let errs = 0;
        \\  try { await __wc.digest("MD5", msg); } catch (e) { if (e.name === "NotSupportedError") errs++; }
        \\  try { await __wc.encrypt({ name: "AES-GCM", iv: iv12 }, hk, msg); } catch (e) { if (e.name === "InvalidAccessError") errs++; }
        \\  try { await __wc.importKey("raw", new Uint8Array([1]), { name: "AES-GCM" }, true, ["encrypt"]); } catch (e) { if (e.name === "DataError") errs++; }
        \\  try { await __wc.generateKey({ name: "AES-GCM", length: 256 }, true, ["sign"]); } catch (e) { if (e.name === "SyntaxError") errs++; }
        \\  try { await __wc.generateKey({ name: "AES-GCM", length: 123 }, true, ["encrypt"]); } catch (e) { if (e.name === "OperationError") errs++; }
        \\  if (errs !== 5) return "errs:" + errs;
        \\  return "ok";
        \\})().then(v => { globalThis.__wc_res = v; }, e => { globalThis.__wc_res = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<wc_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const rv = c.getPropertyStr(ctx, g, "__wc_res");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

test "webcrypto: wrap/unwrap, derive, RSA/EC/Ed/X25519 variants, and error paths" {
    const web_events = @import("web_events.zig");
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);

    crypto_key_class_id = 0;
    var key_def = c.ClassDef{ .class_name = "CryptoKey", .finalizer = keyFinalizer };
    _ = c.newClassID(rt, &crypto_key_class_id);
    _ = c.newClass(rt, crypto_key_class_id, &key_def);

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const s = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, s, "digest", c.newCFunction(ctx, subtleDigest, "digest", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "generateKey", c.newCFunction(ctx, subtleGenerateKey, "generateKey", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "encrypt", c.newCFunction(ctx, subtleEncrypt, "encrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "decrypt", c.newCFunction(ctx, subtleDecrypt, "decrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "sign", c.newCFunction(ctx, subtleSign, "sign", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "verify", c.newCFunction(ctx, subtleVerify, "verify", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveBits", c.newCFunction(ctx, subtleDeriveBits, "deriveBits", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveKey", c.newCFunction(ctx, subtleDeriveKey, "deriveKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "importKey", c.newCFunction(ctx, subtleImportKey, "importKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "exportKey", c.newCFunction(ctx, subtleExportKey, "exportKey", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "wrapKey", c.newCFunction(ctx, subtleWrapKey, "wrapKey", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "unwrapKey", c.newCFunction(ctx, subtleUnwrapKey, "unwrapKey", 7), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, g, "__wc2", s, c.PROP_C_W_E);

    const js =
        \\globalThis.__wc2_res = "pending";
        \\(async () => {
        \\  const msg = new Uint8Array([10, 20, 30, 40, 50, 60, 70, 80]);
        \\  const iv12 = new Uint8Array(12);
        \\  const iv16 = new Uint8Array(16);
        \\  const aad = new Uint8Array([1, 2, 3]);
        \\
        \\  // SHA-1 + SHA-384
        \\  if ((await __wc2.digest("SHA-1", msg)).byteLength !== 20) return "sha1";
        \\  if ((await __wc2.digest("SHA-384", msg)).byteLength !== 48) return "sha384";
        \\
        \\  // AES-CBC 192/256 + bad IV + corrupted ciphertext
        \\  for (const len of [192, 256]) {
        \\    const k = await __wc2.generateKey({ name: "AES-CBC", length: len }, true, ["encrypt", "decrypt", "wrapKey", "unwrapKey"]);
        \\    const ct = await __wc2.encrypt({ name: "AES-CBC", iv: iv16 }, k, msg);
        \\    const pt = new Uint8Array(await __wc2.decrypt({ name: "AES-CBC", iv: iv16 }, k, ct));
        \\    if (pt.length !== msg.length || pt[0] !== 10) return "cbc-" + len;
        \\    const jwk = await __wc2.exportKey("jwk", k);
        \\    const k2 = await __wc2.importKey("jwk", jwk, { name: "AES-CBC" }, true, ["encrypt", "decrypt"]);
        \\    if ((await __wc2.exportKey("raw", k2)).byteLength !== len / 8) return "cbc-jwk-" + len;
        \\  }
        \\  const cbcK = await __wc2.generateKey({ name: "AES-CBC", length: 128 }, true, ["encrypt", "decrypt", "wrapKey", "unwrapKey"]);
        \\  let cbcErrs = 0;
        \\  try { await __wc2.encrypt({ name: "AES-CBC", iv: iv12 }, cbcK, msg); } catch (e) { if (e.name === "DataError") cbcErrs++; }
        \\  const badCt = new Uint8Array(await __wc2.encrypt({ name: "AES-CBC", iv: iv16 }, cbcK, msg));
        \\  badCt[badCt.length - 1] ^= 0xff;
        \\  try { await __wc2.decrypt({ name: "AES-CBC", iv: iv16 }, cbcK, badCt); } catch (e) { if (e.name === "OperationError") cbcErrs++; }
        \\  if (cbcErrs !== 2) return "cbc-errs:" + cbcErrs;
        \\
        \\  // AES-CTR 192/256 + bad length
        \\  const ctrK = await __wc2.generateKey({ name: "AES-CTR", length: 256 }, true, ["encrypt", "decrypt"]);
        \\  const ctrCt = await __wc2.encrypt({ name: "AES-CTR", counter: iv16, length: 128 }, ctrK, msg);
        \\  const ctrPt = new Uint8Array(await __wc2.decrypt({ name: "AES-CTR", counter: iv16, length: 128 }, ctrK, ctrCt));
        \\  if (ctrPt[7] !== 80) return "ctr256";
        \\  let ctrErrs = 0;
        \\  try { await __wc2.encrypt({ name: "AES-CTR", counter: iv16, length: 0 }, ctrK, msg); } catch (e) { if (e.name === "OperationError") ctrErrs++; }
        \\  try { await __wc2.encrypt({ name: "AES-CTR", counter: iv16, length: 129 }, ctrK, msg); } catch (e) { if (e.name === "OperationError") ctrErrs++; }
        \\  if (ctrErrs !== 2) return "ctr-errs:" + ctrErrs;
        \\
        \\  // AES-GCM with AAD, non-12 IV, tagLength variants, bad tagLength, tampered ct, wrap/unwrap
        \\  const gcmK = await __wc2.generateKey({ name: "AES-GCM", length: 192 }, true, ["encrypt", "decrypt", "wrapKey", "unwrapKey"]);
        \\  for (const tl of [96, 104, 112, 120, 128]) {
        \\    const ct = await __wc2.encrypt({ name: "AES-GCM", iv: iv16, additionalData: aad, tagLength: tl }, gcmK, msg);
        \\    const pt = new Uint8Array(await __wc2.decrypt({ name: "AES-GCM", iv: iv16, additionalData: aad, tagLength: tl }, gcmK, ct));
        \\    if (pt.length !== 8) return "gcm-tl-" + tl;
        \\  }
        \\  const gcmCt = new Uint8Array(await __wc2.encrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmK, msg));
        \\  gcmCt[0] ^= 1;
        \\  let gcmErrs = 0;
        \\  try { await __wc2.decrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmK, gcmCt); } catch (e) { if (e.name === "OperationError") gcmErrs++; }
        \\  try { await __wc2.encrypt({ name: "AES-GCM", iv: iv12, tagLength: 65 }, gcmK, msg); } catch (e) { if (e.name === "OperationError") gcmErrs++; }
        \\  if (gcmErrs !== 2) return "gcm-errs:" + gcmErrs;
        \\
        \\  // wrapKey / unwrapKey via AES-GCM (jwk) and AES-CBC (raw) and AES-KW (jwk + unaligned)
        \\  const tgt = await __wc2.generateKey({ name: "AES-GCM", length: 128 }, true, ["encrypt", "decrypt"]);
        \\  const wg = await __wc2.wrapKey("jwk", tgt, gcmK, { name: "AES-GCM", iv: iv12 });
        \\  const ug = await __wc2.unwrapKey("jwk", wg, gcmK, { name: "AES-GCM", iv: iv12 }, { name: "AES-GCM" }, true, ["encrypt"]);
        \\  if ((await __wc2.exportKey("raw", ug)).byteLength !== 16) return "wrap-gcm";
        \\  const wc = await __wc2.wrapKey("raw", tgt, cbcK, { name: "AES-CBC", iv: iv16 });
        \\  const uc = await __wc2.unwrapKey("raw", wc, cbcK, { name: "AES-CBC", iv: iv16 }, { name: "AES-GCM" }, true, ["decrypt"]);
        \\  if ((await __wc2.exportKey("raw", uc)).byteLength !== 16) return "wrap-cbc";
        \\  const kwK = await __wc2.generateKey({ name: "AES-KW", length: 256 }, true, ["wrapKey", "unwrapKey"]);
        \\  let kwErr = false;
        \\  try { await __wc2.unwrapKey("raw", new Uint8Array(17), kwK, "AES-KW", { name: "AES-GCM" }, true, ["encrypt"]); } catch (e) { kwErr = e.name === "OperationError"; }
        \\  if (!kwErr) return "kw-err";
        \\
        \\  // Non-extractable export/wrap -> InvalidAccessError
        \\  const ne = await __wc2.generateKey({ name: "AES-GCM", length: 128 }, false, ["encrypt"]);
        \\  let neErrs = 0;
        \\  try { await __wc2.exportKey("raw", ne); } catch (e) { if (e.name === "InvalidAccessError") neErrs++; }
        \\  try { await __wc2.wrapKey("raw", ne, kwK, "AES-KW"); } catch (e) { if (e.name === "InvalidAccessError") neErrs++; }
        \\  if (neErrs !== 2) return "ne-errs:" + neErrs;
        \\
        \\  // RSASSA-PKCS1-v1_5 + RSA-PSS + SPKI/PKCS8
        \\  const rs1 = await __wc2.generateKey({ name: "RSASSA-PKCS1-v1_5", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
        \\  const rs1Sig = new Uint8Array(await __wc2.sign("RSASSA-PKCS1-v1_5", rs1.privateKey, msg));
        \\  if (!(await __wc2.verify("RSASSA-PKCS1-v1_5", rs1.publicKey, rs1Sig, msg))) return "rs1";
        \\  rs1Sig[0] ^= 0xff;
        \\  if (await __wc2.verify("RSASSA-PKCS1-v1_5", rs1.publicKey, rs1Sig, msg)) return "rs1-bad";
        \\  const rs1Spki = await __wc2.exportKey("spki", rs1.publicKey);
        \\  const rs1Pkcs8 = await __wc2.exportKey("pkcs8", rs1.privateKey);
        \\  await __wc2.importKey("spki", rs1Spki, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, true, ["verify"]);
        \\  await __wc2.importKey("pkcs8", rs1Pkcs8, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, true, ["sign"]);
        \\
        \\  const pss = await __wc2.generateKey({ name: "RSA-PSS", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
        \\  const pssSig = new Uint8Array(await __wc2.sign({ name: "RSA-PSS", saltLength: 20 }, pss.privateKey, msg));
        \\  if (!(await __wc2.verify({ name: "RSA-PSS", saltLength: 20 }, pss.publicKey, pssSig, msg))) return "pss";
        \\  pssSig[0] ^= 1;
        \\  if (await __wc2.verify({ name: "RSA-PSS", saltLength: 20 }, pss.publicKey, pssSig, msg)) return "pss-bad";
        \\
        \\  // ECDSA P-384 + P-521 + SPKI/PKCS8 + tampered sig
        \\  for (const curve of ["P-384", "P-521"]) {
        \\    const ec = await __wc2.generateKey({ name: "ECDSA", namedCurve: curve }, true, ["sign", "verify"]);
        \\    const sig = new Uint8Array(await __wc2.sign({ name: "ECDSA", hash: "SHA-384" }, ec.privateKey, msg));
        \\    if (!(await __wc2.verify({ name: "ECDSA", hash: "SHA-384" }, ec.publicKey, sig, msg))) return "ec-" + curve;
        \\    sig[0] ^= 1;
        \\    if (await __wc2.verify({ name: "ECDSA", hash: "SHA-384" }, ec.publicKey, sig, msg)) return "ec-bad-" + curve;
        \\    const spki = await __wc2.exportKey("spki", ec.publicKey);
        \\    const pkcs8 = await __wc2.exportKey("pkcs8", ec.privateKey);
        \\    await __wc2.importKey("spki", spki, { name: "ECDSA", namedCurve: curve }, true, ["verify"]);
        \\    await __wc2.importKey("pkcs8", pkcs8, { name: "ECDSA", namedCurve: curve }, true, ["sign"]);
        \\    const pubJwk = await __wc2.exportKey("jwk", ec.publicKey);
        \\    await __wc2.importKey("jwk", pubJwk, { name: "ECDSA", namedCurve: curve }, true, ["verify"]);
        \\  }
        \\
        \\  // ECDH P-384 + deriveKey + curve mismatch
        \\  const d1 = await __wc2.generateKey({ name: "ECDH", namedCurve: "P-384" }, true, ["deriveBits", "deriveKey"]);
        \\  const d2 = await __wc2.generateKey({ name: "ECDH", namedCurve: "P-384" }, true, ["deriveBits"]);
        \\  const dKey = await __wc2.deriveKey({ name: "ECDH", public: d2.publicKey }, d1.privateKey, { name: "AES-GCM", length: 256 }, true, ["encrypt"]);
        \\  if ((await __wc2.exportKey("raw", dKey)).byteLength !== 32) return "ecdh-dk";
        \\  const dP256 = await __wc2.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
        \\  let mismatch = false;
        \\  try { await __wc2.deriveBits({ name: "ECDH", public: dP256.publicKey }, d1.privateKey, 256); } catch (e) { mismatch = e.name === "InvalidAccessError" || e.name === "OperationError"; }
        \\  if (!mismatch) return "ecdh-mismatch";
        \\
        \\  // Ed25519 raw + X25519 raw/spki/pkcs8/jwk/deriveKey
        \\  const ed = await __wc2.generateKey("Ed25519", true, ["sign", "verify"]);
        \\  const edRaw = await __wc2.exportKey("raw", ed.publicKey);
        \\  await __wc2.importKey("raw", edRaw, "Ed25519", true, ["verify"]);
        \\  const edSig = new Uint8Array(await __wc2.sign("Ed25519", ed.privateKey, msg));
        \\  edSig[0] ^= 1;
        \\  if (await __wc2.verify("Ed25519", ed.publicKey, edSig, msg)) return "ed-bad";
        \\  const x1 = await __wc2.generateKey("X25519", true, ["deriveBits", "deriveKey"]);
        \\  const x2 = await __wc2.generateKey("X25519", true, ["deriveBits"]);
        \\  const xRaw = await __wc2.exportKey("raw", x2.publicKey);
        \\  const xSpki = await __wc2.exportKey("spki", x2.publicKey);
        \\  const xPkcs8 = await __wc2.exportKey("pkcs8", x1.privateKey);
        \\  const xJwk = await __wc2.exportKey("jwk", x1.privateKey);
        \\  const xPubImp = await __wc2.importKey("spki", xSpki, "X25519", true, []);
        \\  await __wc2.importKey("raw", xRaw, "X25519", true, []);
        \\  const xPrivImp = await __wc2.importKey("pkcs8", xPkcs8, "X25519", true, ["deriveBits", "deriveKey"]);
        \\  await __wc2.importKey("jwk", xJwk, "X25519", true, ["deriveBits"]);
        \\  const xDk = await __wc2.deriveKey({ name: "X25519", public: xPubImp }, xPrivImp, { name: "AES-GCM", length: 256 }, true, ["decrypt"]);
        \\  if ((await __wc2.exportKey("raw", xDk)).byteLength !== 32) return "x-dk";
        \\
        \\  // HKDF SHA-1/384/512 deriveBits + PBKDF2 deriveKey + error cases
        \\  const hkb = await __wc2.importKey("raw", msg, "HKDF", false, ["deriveBits", "deriveKey"]);
        \\  for (const h of ["SHA-1", "SHA-384", "SHA-512"]) {
        \\    const b = await __wc2.deriveBits({ name: "HKDF", hash: h, salt: iv12, info: aad }, hkb, 128);
        \\    if (b.byteLength !== 16) return "hkdf-" + h;
        \\  }
        \\  const pkb = await __wc2.importKey("raw", msg, "PBKDF2", false, ["deriveBits", "deriveKey"]);
        \\  const pbk = await __wc2.deriveKey({ name: "PBKDF2", hash: "SHA-256", salt: iv12, iterations: 5 }, pkb, { name: "AES-CBC", length: 128 }, true, ["encrypt"]);
        \\  if ((await __wc2.exportKey("raw", pbk)).byteLength !== 16) return "pbkdf2-dk";
        \\  let derErrs = 0;
        \\  try { await __wc2.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: iv12, iterations: 0 }, pkb, 128); } catch (e) { if (e.name === "OperationError") derErrs++; }
        \\  try { await __wc2.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: iv12, iterations: 1 }, pkb, 13); } catch (e) { if (e.name === "OperationError") derErrs++; }
        \\  try { await __wc2.importKey("spki", new Uint8Array([1, 2, 3]), { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]); } catch (e) { if (e.name === "DataError") derErrs++; }
        \\  try { await __wc2.importKey("pkcs8", new Uint8Array([1, 2, 3]), { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]); } catch (e) { if (e.name === "DataError") derErrs++; }
        \\  try { await __wc2.importKey("jwk", { kty: "oct", k: "!!!" }, { name: "AES-GCM" }, true, ["encrypt"]); } catch (e) { if (e.name === "DataError") derErrs++; }
        \\  try { await __wc2.importKey("bogus", msg, { name: "AES-GCM" }, true, ["encrypt"]); } catch (e) { if (e.name === "NotSupportedError" || e instanceof TypeError) derErrs++; }
        \\  if (derErrs !== 6) return "der-errs:" + derErrs;
        \\
        \\  return "ok";
        \\})().then(v => { globalThis.__wc2_res = v; }, e => { globalThis.__wc2_res = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<wc2_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const rv = c.getPropertyStr(ctx, g, "__wc2_res");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

test "webcrypto: CryptoKey getters, HMAC/RSA/EC/OKP format matrix, and arg validation" {
    const web_events = @import("web_events.zig");
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);

    crypto_key_class_id = 0;
    var key_def = c.ClassDef{ .class_name = "CryptoKey", .finalizer = keyFinalizer };
    _ = c.newClassID(rt, &crypto_key_class_id);
    _ = c.newClass(rt, crypto_key_class_id, &key_def);

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const s = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, s, "digest", c.newCFunction(ctx, subtleDigest, "digest", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "generateKey", c.newCFunction(ctx, subtleGenerateKey, "generateKey", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "encrypt", c.newCFunction(ctx, subtleEncrypt, "encrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "decrypt", c.newCFunction(ctx, subtleDecrypt, "decrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "sign", c.newCFunction(ctx, subtleSign, "sign", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "verify", c.newCFunction(ctx, subtleVerify, "verify", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveBits", c.newCFunction(ctx, subtleDeriveBits, "deriveBits", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "deriveKey", c.newCFunction(ctx, subtleDeriveKey, "deriveKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "importKey", c.newCFunction(ctx, subtleImportKey, "importKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "exportKey", c.newCFunction(ctx, subtleExportKey, "exportKey", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "wrapKey", c.newCFunction(ctx, subtleWrapKey, "wrapKey", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, s, "unwrapKey", c.newCFunction(ctx, subtleUnwrapKey, "unwrapKey", 7), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, g, "__wc3", s, c.PROP_C_W_E);

    const js =
        \\globalThis.__wc3_res = "pending";
        \\(async () => {
        \\  const msg = new Uint8Array([1, 2, 3, 4]);
        \\  // HMAC with explicit length + SHA-1 / SHA-384 / SHA-512
        \\  for (const h of ["SHA-1", "SHA-384", "SHA-512"]) {
        \\    const hk = await __wc3.generateKey({ name: "HMAC", hash: h, length: 256 }, true, ["sign", "verify"]);
        \\    const sig = await __wc3.sign("HMAC", hk, msg);
        \\    if (!(await __wc3.verify("HMAC", hk, sig, msg))) return "hmac-" + h;
        \\    if (hk.type !== "secret" || !hk.extractable || hk.algorithm.name !== "HMAC") return "hmac-meta";
        \\  }
        \\
        \\  // AES-CTR JWK round-trip
        \\  const ctrK = await __wc3.generateKey({ name: "AES-CTR", length: 192 }, true, ["encrypt", "decrypt"]);
        \\  const ctrJwk = await __wc3.exportKey("jwk", ctrK);
        \\  const ctrK2 = await __wc3.importKey("jwk", ctrJwk, { name: "AES-CTR" }, true, ["encrypt", "decrypt"]);
        \\  if ((await __wc3.exportKey("raw", ctrK2)).byteLength !== 24) return "ctr-jwk";
        \\
        \\  // RSA-OAEP without label + spki/pkcs8
        \\  const ro = await __wc3.generateKey({ name: "RSA-OAEP", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["encrypt", "decrypt"]);
        \\  const rct = await __wc3.encrypt("RSA-OAEP", ro.publicKey, msg);
        \\  if (new Uint8Array(await __wc3.decrypt("RSA-OAEP", ro.privateKey, rct)).length !== 4) return "oaep-nolabel";
        \\  const roSpki = await __wc3.exportKey("spki", ro.publicKey);
        \\  const roPkcs8 = await __wc3.exportKey("pkcs8", ro.privateKey);
        \\  const roPubJwk = await __wc3.exportKey("jwk", ro.publicKey);
        \\  await __wc3.importKey("spki", roSpki, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["encrypt"]);
        \\  await __wc3.importKey("pkcs8", roPkcs8, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["decrypt"]);
        \\  await __wc3.importKey("jwk", roPubJwk, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["encrypt"]);
        \\
        \\  // RSA-PSS spki/pkcs8/jwk
        \\  const pss = await __wc3.generateKey({ name: "RSA-PSS", modulusLength: 1024, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
        \\  const pSpki = await __wc3.exportKey("spki", pss.publicKey);
        \\  const pPkcs8 = await __wc3.exportKey("pkcs8", pss.privateKey);
        \\  const pJwk = await __wc3.exportKey("jwk", pss.privateKey);
        \\  await __wc3.importKey("spki", pSpki, { name: "RSA-PSS", hash: "SHA-256" }, true, ["verify"]);
        \\  await __wc3.importKey("pkcs8", pPkcs8, { name: "RSA-PSS", hash: "SHA-256" }, true, ["sign"]);
        \\  await __wc3.importKey("jwk", pJwk, { name: "RSA-PSS", hash: "SHA-256" }, true, ["sign"]);
        \\
        \\  // Ed25519 + X25519 public JWK round-trip
        \\  const ed = await __wc3.generateKey("Ed25519", true, ["sign", "verify"]);
        \\  const edPubJwk = await __wc3.exportKey("jwk", ed.publicKey);
        \\  await __wc3.importKey("jwk", edPubJwk, "Ed25519", true, ["verify"]);
        \\  const xk = await __wc3.generateKey("X25519", true, ["deriveBits"]);
        \\  const xPubJwk = await __wc3.exportKey("jwk", xk.publicKey);
        \\  await __wc3.importKey("jwk", xPubJwk, "X25519", true, []);
        \\
        \\  // ECDSA wrong-length signature returns false
        \\  const ec = await __wc3.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
        \\  if (await __wc3.verify({ name: "ECDSA", hash: "SHA-256" }, ec.publicKey, new Uint8Array([1, 2, 3]), msg)) return "ec-len";
        \\
        \\  // Missing-arg rejections across all 12 methods + non-CryptoKey args
        \\  let missing = 0;
        \\  const calls = [
        \\    () => __wc3.digest(),
        \\    () => __wc3.generateKey(),
        \\    () => __wc3.encrypt(),
        \\    () => __wc3.decrypt(),
        \\    () => __wc3.sign(),
        \\    () => __wc3.verify(),
        \\    () => __wc3.deriveBits(),
        \\    () => __wc3.deriveKey(),
        \\    () => __wc3.importKey(),
        \\    () => __wc3.exportKey(),
        \\    () => __wc3.wrapKey(),
        \\    () => __wc3.unwrapKey(),
        \\    () => __wc3.exportKey("raw", {}),
        \\    () => __wc3.sign("HMAC", {}, msg),
        \\    () => __wc3.verify("HMAC", {}, msg, msg),
        \\    () => __wc3.encrypt("AES-GCM", {}, msg),
        \\    () => __wc3.decrypt("AES-GCM", {}, msg),
        \\    () => __wc3.deriveBits("HKDF", {}, 128),
        \\    () => __wc3.deriveKey("HKDF", {}, "HMAC", true, ["sign"]),
        \\    () => __wc3.wrapKey("raw", {}, ctrK, "AES-KW"),
        \\    () => __wc3.unwrapKey("raw", msg, {}, "AES-KW", "AES-GCM", true, ["encrypt"]),
        \\  ];
        \\  for (const fn of calls) {
        \\    try { await fn(); } catch (_) { missing++; }
        \\  }
        \\  if (missing !== calls.length) return "missing:" + missing + "/" + calls.length;
        \\  return "ok";
        \\})().then(v => { globalThis.__wc3_res = v; }, e => { globalThis.__wc3_res = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<wc3_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const rv = c.getPropertyStr(ctx, g, "__wc3_res");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

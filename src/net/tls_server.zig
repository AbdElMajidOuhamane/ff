const std = @import("std");
const boringssl = @import("../boringssl.zig");
const bssl = boringssl.bssl;
const shim = boringssl.shim;
const tls_engine = @import("tls_engine.zig");

pub const available: bool = tls_engine.available;

// Lazy-safe decls: these compile even with -Dboringssl=false because the
// bssl.* references below are only analyzed when `available` is true.
pub const Ctx = tls_engine.Engine;
pub const IOBUF_LEN: usize = tls_engine.IOBUF_LEN;

// Engine state bits (bitmask) — mutually exclusive or combined flags.
pub const ST_CLOSED: c_uint = tls_engine.ST_CLOSED;
pub const ST_SENDREC: c_uint = tls_engine.ST_SENDREC;
pub const ST_RECVREC: c_uint = tls_engine.ST_RECVREC;
pub const ST_SENDAPP: c_uint = tls_engine.ST_SENDAPP;
pub const ST_RECVAPP: c_uint = tls_engine.ST_RECVAPP;

pub const MAX_CERTS: usize = 4;
const CERT_POOL_CAP: usize = 32 * 1024;
const KEY_DER_CAP: usize = 8 * 1024;

// ── Static server configuration (init-time only, zero hot-path allocations) ──
var g_server_ctx: if (available) ?*bssl.SSL_CTX else void = if (available) null else {};
var g_ready: bool = false;

// Wire-format ALPN list: h2 first (server preference), http/1.1 fallback.
const ALPN_PROTOS = "\x02h2\x08http/1.1";

fn alpnSelectCb(
    _: ?*bssl.SSL,
    out: [*c][*c]const u8,
    outlen: [*c]u8,
    in: [*c]const u8,
    inlen: c_uint,
    _: ?*anyopaque,
) callconv(.c) c_int {
    if (!available) return 3; // SSL_TLSEXT_ERR_NOACK
    var sel: [*c]u8 = null;
    var slen: u8 = 0;
    const rc = bssl.SSL_select_next_proto(
        &sel,
        &slen,
        ALPN_PROTOS.ptr,
        ALPN_PROTOS.len,
        in,
        inlen,
    );
    if (rc == bssl.OPENSSL_NPN_NEGOTIATED) {
        out.* = sel;
        outlen.* = slen;
        return bssl.SSL_TLSEXT_ERR_OK;
    }
    return bssl.SSL_TLSEXT_ERR_NOACK;
}

// ── PEM plumbing (pure Zig) ─────────────────────────────────────────

/// Extract the next `label` PEM block starting at *cursor; returns decoded DER.
pub fn pemNextBlock(pem: []const u8, label: []const u8, cursor: *usize, out: []u8) ?[]u8 {
    const begin_head = "-----BEGIN ";
    const end_head = "-----END ";
    var i = cursor.*;
    var iters: usize = 0;
    const max_iters = pem.len + 1;
    while (iters < max_iters) : (iters += 1) {
        const prev_i = i;
        const b = std.mem.indexOfPos(u8, pem, i, begin_head) orelse return null;
        i = b + begin_head.len;
        const lbl_end = std.mem.indexOfScalarPos(u8, pem, i, '-') orelse return null;
        const lbl = pem[i..lbl_end];
        const line_end = std.mem.indexOfScalarPos(u8, pem, lbl_end, '\n') orelse return null;
        const e_marker = std.mem.indexOfPos(u8, pem, line_end, end_head) orelse return null;
        const e_lbl_end = std.mem.indexOfScalarPos(u8, pem, e_marker + end_head.len, '-') orelse return null;
        const e_lbl = pem[e_marker + end_head.len .. e_lbl_end];
        const body_start = line_end + 1;
        if (std.mem.eql(u8, lbl, label) and std.mem.eql(u8, e_lbl, label)) {
            const body = pem[body_start..e_marker];
            const der = base64Der(body, out) orelse return null;
            const nl = std.mem.indexOfScalarPos(u8, pem, e_lbl_end, '\n') orelse pem.len;
            cursor.* = nl + 1;
            return der;
        }
        i = e_marker;
        std.debug.assert(i > prev_i);
    }
    return null;
}

pub fn base64Der(body: []const u8, out: []u8) ?[]u8 {
    var o: usize = 0;
    var group: [4]u8 = undefined;
    var gi: usize = 0;
    for (body) |ch| {
        switch (ch) {
            '\n', '\r', ' ', '\t' => continue,
            '=' => break,
            else => {},
        }
        group[gi] = ch;
        gi += 1;
        if (gi == 4) {
            if (o + 3 > out.len) return null;
            var dec: [3]u8 = undefined;
            std.base64.standard.Decoder.decode(&dec, &group) catch return null;
            @memcpy(out[o..][0..3], &dec);
            o += 3;
            gi = 0;
        }
    }
    // Padded final group: "xx==" carries 1 byte, "xxx=" carries 2.
    // Decode with zero-bit filler chars ('A') and keep only the real bytes.
    if (gi != 0) {
        if (gi == 1) return null; // invalid base64
        var full: [4]u8 = .{ group[0], group[1], 0, 0 };
        var dec: [3]u8 = undefined;
        if (gi == 2) {
            full[2] = 'A';
            full[3] = 'A';
            std.base64.standard.Decoder.decode(&dec, &full) catch return null;
            if (o + 1 > out.len) return null;
            out[o] = dec[0];
            o += 1;
        } else { // gi == 3
            full[2] = group[2];
            full[3] = 'A';
            std.base64.standard.Decoder.decode(&dec, &full) catch return null;
            if (o + 2 > out.len) return null;
            out[o] = dec[0];
            out[o + 1] = dec[1];
            o += 2;
        }
    }
    return out[0..o];
}

pub const InitError = error{
    BadPem,
    CertTooBig,
    TooManyCerts,
    BadKey,
    UnsupportedKey,
    NoTls,
};

pub fn initServer(cert_pem: []const u8, key_pem: []const u8) InitError!void {
    if (!available) return error.NoTls;

    // 1) Certificate chain (1..MAX_CERTS "CERTIFICATE" PEM blocks, <= 32 KB DER total).
    var cert_pool: [CERT_POOL_CAP]u8 = undefined;
    var cert_slices: [MAX_CERTS][]const u8 = undefined;
    var pool_off: usize = 0;
    var cursor: usize = 0;
    var nchains: usize = 0;
    while (nchains < MAX_CERTS) {
        if (pemNextBlock(cert_pem, "CERTIFICATE", &cursor, cert_pool[pool_off..])) |der| {
            cert_slices[nchains] = der;
            pool_off += der.len;
            nchains += 1;
        } else {
            if (pemBlockExceedsCap(cert_pem, "CERTIFICATE", cursor, cert_pool.len - pool_off)) {
                return error.CertTooBig;
            }
            break;
        }
    }
    if (nchains == 0) return error.BadPem;
    if (pool_off >= cert_pool.len) return error.CertTooBig;
    if (nchains == MAX_CERTS) {
        var probe: [4096]u8 = undefined;
        if (pemNextBlock(cert_pem, "CERTIFICATE", &cursor, &probe) != null) {
            return error.TooManyCerts;
        }
    }

    // 2) Private key (PKCS#8 "PRIVATE KEY", or SEC1/RSA traditional).
    var key_cursor: usize = 0;
    var key_der_buf: [KEY_DER_CAP]u8 = undefined;
    const kder = pemNextBlock(key_pem, "PRIVATE KEY", &key_cursor, &key_der_buf) orelse
        blk: {
            key_cursor = 0;
            break :blk pemNextBlock(key_pem, "EC PRIVATE KEY", &key_cursor, &key_der_buf);
        } orelse
        blk: {
            key_cursor = 0;
            break :blk pemNextBlock(key_pem, "RSA PRIVATE KEY", &key_cursor, &key_der_buf);
        } orelse
        return error.BadPem;

    // 3) Build BoringSSL SSL_CTX (TLS 1.2 - TLS 1.3, partial-write mode, ALPN).
    const ctx = bssl.SSL_CTX_new(bssl.TLS_server_method()) orelse return error.BadKey;
    errdefer {
        bssl.SSL_CTX_free(ctx);
        bssl.ERR_clear_error();
    }

    _ = shim.ff_ssl_ctx_set_min_proto_version(ctx, bssl.TLS1_2_VERSION);
    _ = shim.ff_ssl_ctx_set_max_proto_version(ctx, bssl.TLS1_3_VERSION);
    _ = shim.ff_ssl_ctx_set_mode(
        ctx,
        bssl.SSL_MODE_ENABLE_PARTIAL_WRITE | bssl.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER,
    );
    bssl.SSL_CTX_set_alpn_select_cb(ctx, &alpnSelectCb, null);

    // Leaf certificate
    {
        var p: [*c]const u8 = cert_slices[0].ptr;
        const leaf = bssl.d2i_X509(null, &p, @intCast(cert_slices[0].len)) orelse return error.BadPem;
        defer bssl.X509_free(leaf);
        if (bssl.SSL_CTX_use_certificate(ctx, leaf) != 1) return error.BadPem;
    }

    // Extra chain certificates (SSL_CTX_add_extra_chain_cert takes ownership on success)
    for (cert_slices[1..nchains]) |der| {
        var p: [*c]const u8 = der.ptr;
        const extra = bssl.d2i_X509(null, &p, @intCast(der.len)) orelse return error.BadPem;
        if (bssl.SSL_CTX_add_extra_chain_cert(ctx, extra) != 1) {
            bssl.X509_free(extra);
            return error.BadPem;
        }
    }

    // Private key
    {
        var kp: [*c]const u8 = kder.ptr;
        const pkey = bssl.d2i_AutoPrivateKey(null, &kp, @intCast(kder.len)) orelse return error.BadKey;
        defer bssl.EVP_PKEY_free(pkey);
        if (bssl.SSL_CTX_use_PrivateKey(ctx, pkey) != 1) return error.BadKey;
    }

    if (bssl.SSL_CTX_check_private_key(ctx) != 1) return error.BadKey;
    bssl.ERR_clear_error();

    if (g_server_ctx) |old| bssl.SSL_CTX_free(old);
    g_server_ctx = ctx;
    g_ready = true;
}

/// Release the process-wide server SSL_CTX (used in tests).
pub fn deinitServer() void {
    if (!available) return;
    if (g_server_ctx) |old| {
        bssl.SSL_CTX_free(old);
        g_server_ctx = null;
    }
    g_ready = false;
}

/// True once initServer() parsed a cert chain + key successfully.
pub fn ready() bool {
    return g_ready;
}

/// One-time-per-accepted-connection setup.
pub fn slotInit(ctx: *Ctx, iobuf: []u8) bool {
    if (!available or !g_ready) return false;
    const ssl_ctx = g_server_ctx orelse return false;
    if (ctx.ssl != null) tls_engine.deinit(ctx);
    const ssl = bssl.SSL_new(ssl_ctx) orelse return false;
    bssl.SSL_set_accept_state(ssl);
    return tls_engine.init(ctx, ssl, iobuf);
}

/// Release per-connection BoringSSL state when returning a slot to the pool.
pub fn slotDeinit(ctx: *Ctx) void {
    tls_engine.deinit(ctx);
}

// ── Pump surface (delegated to tls_engine) ──────────────────────────

pub fn curState(ctx: *const Ctx) c_uint {
    return tls_engine.curState(ctx);
}

pub fn recvRecSpace(ctx: *Ctx) []u8 {
    return tls_engine.recvRecSpace(ctx);
}

pub fn recvRecAck(ctx: *Ctx, len: usize) void {
    tls_engine.recvRecAck(ctx, len);
}

pub fn sendRecReady(ctx: *const Ctx) []const u8 {
    return tls_engine.sendRecReady(ctx);
}

pub fn sendRecAck(ctx: *Ctx, len: usize) void {
    tls_engine.sendRecAck(ctx, len);
}

pub fn recvAppReady(ctx: *const Ctx) []const u8 {
    return tls_engine.recvAppReady(ctx);
}

pub fn recvAppAck(ctx: *Ctx, len: usize) void {
    tls_engine.recvAppAck(ctx, len);
}

pub fn sendAppFeed(ctx: *Ctx, src: []const u8) usize {
    return tls_engine.sendAppFeed(ctx, src);
}

pub fn flush(ctx: *Ctx) void {
    tls_engine.flush(ctx);
}

pub fn shutdown(ctx: *Ctx) void {
    tls_engine.shutdown(ctx);
}

pub fn lastError(ctx: *const Ctx) c_int {
    return tls_engine.lastError(ctx);
}

pub fn selectedAlpn(ctx: *const Ctx) ?[]const u8 {
    return tls_engine.selectedAlpn(ctx);
}

// ── Tests ────────────────────────────────────────────────────────────

test "pemNextBlock and base64Der basic validation" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?[]u8, null), base64Der("A", &out)); // gi == 1 invalid
    try std.testing.expectEqualSlices(u8, "f", base64Der("Zg==", &out).?);
    try std.testing.expectEqualSlices(u8, "fo", base64Der("Zm8=", &out).?);
    try std.testing.expectEqualSlices(u8, "foo", base64Der("Zm9v", &out).?);
    try std.testing.expectEqual(@as(?[]u8, null), base64Der("Zm9v", out[0..2])); // output too small

    var cur: usize = 0;
    const mismatched =
        "-----BEGIN CERTIFICATE-----\nZm9v\n-----END PRIVATE KEY-----\n";
    try std.testing.expectEqual(@as(?[]u8, null), pemNextBlock(mismatched, "CERTIFICATE", &cur, &out));
}

test "initServer rejects bad PEM and mismatched keys" {
    if (!available) return;
    defer deinitServer();

    try std.testing.expectError(error.BadPem, initServer("garbage", "garbage"));

    // Valid self-signed EC P-256 cert with invalid key PEM
    const cert =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBVTCB+6ADAgECAhR7OgC0kfUWO9nb3gU5IoMYVYZCkjAKBggqhkjOPQQDAjAS
        \\MRAwDgYDVQQDDAdmZi10ZXN0MB4XDTI2MTEwMTE1Mjc0MloXDTM2MTAyOTE1Mjc0
        \\MlowEjEQMA4GA1UEAwwHZmYtdGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
        \\BLPQPkK1qE1u7t3uVeOYzDbV3pncaiM5pEzAt0kaypbrvOkdydkAcj8rVO5Ya5p5
        \\i3eXGnfd6sX6OYOw5aYpHaqjLzAtMB0GA1UdDgQWBBTRpuCqlAro7M1lcSRTV0tR
        \\rzAQQzAMBgNVHRMBAf8EAjAAMAoGCCqGSM49BAMCA0kAMEYCIQCo7QflZqNbt9JD
        \\gzMISYGuLpBOeIFr9idh1IXmVoroiAIhAM/7VvRhL/LzZqb3NJaWQVqZmfy8Rdcc
        \\aTygJas8+pUN
        \\-----END CERTIFICATE-----
    ;
    try std.testing.expectError(error.BadPem, initServer(cert, "not a key"));
    try std.testing.expectError(
        error.BadKey,
        initServer(cert, "-----BEGIN PRIVATE KEY-----\nAQID\n-----END PRIVATE KEY-----\n"),
    );

    // Too many certs (> MAX_CERTS)
    const five_certs = cert ++ "\n" ++ cert ++ "\n" ++ cert ++ "\n" ++ cert ++ "\n" ++ cert;
    try std.testing.expectError(
        error.TooManyCerts,
        initServer(five_certs, "-----BEGIN PRIVATE KEY-----\nAQID\n-----END PRIVATE KEY-----\n"),
    );

    // Single cert exceeding 32 KB DER pool cap -> CertTooBig
    const alloc = std.testing.allocator;
    const huge_b64 = try alloc.alloc(u8, 44 * 1024);
    defer alloc.free(huge_b64);
    @memset(huge_b64, 'A');
    const huge_cert = try std.fmt.allocPrint(
        alloc,
        "-----BEGIN CERTIFICATE-----\n{s}\n-----END CERTIFICATE-----\n",
        .{huge_b64},
    );
    defer alloc.free(huge_cert);
    try std.testing.expectError(
        error.CertTooBig,
        initServer(huge_cert, "-----BEGIN PRIVATE KEY-----\nAQID\n-----END PRIVATE KEY-----\n"),
    );
}

fn pemBlockExceedsCap(pem: []const u8, label: []const u8, start: usize, cap: usize) bool {
    const begin_head = "-----BEGIN ";
    const end_head = "-----END ";
    var i = start;
    var iters: usize = 0;
    const max_iters = pem.len + 1;
    while (iters < max_iters) : (iters += 1) {
        const prev_i = i;
        const b = std.mem.indexOfPos(u8, pem, i, begin_head) orelse return false;
        i = b + begin_head.len;
        const lbl_end = std.mem.indexOfScalarPos(u8, pem, i, '-') orelse return false;
        const lbl = pem[i..lbl_end];
        const line_end = std.mem.indexOfScalarPos(u8, pem, lbl_end, '\n') orelse return false;
        const e_marker = std.mem.indexOfPos(u8, pem, line_end, end_head) orelse return false;
        const e_lbl_end = std.mem.indexOfScalarPos(u8, pem, e_marker + end_head.len, '-') orelse return false;
        const e_lbl = pem[e_marker + end_head.len .. e_lbl_end];
        if (std.mem.eql(u8, lbl, label) and std.mem.eql(u8, e_lbl, label)) {
            const body = pem[line_end + 1 .. e_marker];
            var nchars: usize = 0;
            for (body) |ch| {
                switch (ch) {
                    '\n', '\r', ' ', '\t' => continue,
                    '=' => break,
                    else => nchars += 1,
                }
            }
            const decoded_len = (nchars / 4) * 3 + switch (nchars % 4) {
                2 => @as(usize, 1),
                3 => @as(usize, 2),
                else => @as(usize, 0),
            };
            return decoded_len > cap;
        }
        i = e_marker;
        std.debug.assert(i > prev_i);
    }
    return false;
}

test "pemBlockExceedsCap skips non-matching PEM blocks" {
    const pem = "-----BEGIN COMMENT-----\nAQID\n-----END COMMENT-----\n" ++
        "-----BEGIN CERTIFICATE-----\nAQIDBAUG\n-----END CERTIFICATE-----\n";
    try std.testing.expect(pemBlockExceedsCap(pem, "CERTIFICATE", 0, 2));
    try std.testing.expect(!pemBlockExceedsCap(pem, "CERTIFICATE", 0, 64));
    try std.testing.expect(!pemBlockExceedsCap(pem, "MISSING", 0, 1));
    var ctx: Ctx = .{};
    flush(&ctx);
}

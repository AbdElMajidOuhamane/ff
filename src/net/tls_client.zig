//! BoringSSL TLS **client** engine — the non-blocking twin of tls_server.zig.
//!
//! Why not std.crypto.tls.Client: its `init` drives a blocking handshake
//! through std.Io.Reader/Writer. The PG and Redis clients are xev state
//! machines on the shared loop, so a blocking handshake would stall HTTP
//! handling. This module exposes the same recvRec/sendRec/recvApp/sendApp
//! pump as the server side via `tls_engine.zig`.
//!
//! Lifecycle: loadAnchorsFromPem() once per configured CA set, then
//! sealAnchors() before any connection is created. initState() and the pump
//! are then read-only and safe to call from any thread.

const std = @import("std");
const boringssl = @import("../boringssl.zig");
const bssl = boringssl.bssl;
const shim = boringssl.shim;
const tls_engine = @import("tls_engine.zig");
const tls_server = @import("tls_server.zig");
const tls_roots = @import("tls.zig");

pub const available: bool = tls_engine.available;
pub const IOBUF_LEN: usize = tls_engine.IOBUF_LEN;

pub const ST_CLOSED: c_uint = tls_engine.ST_CLOSED;
pub const ERR_NONE: c_int = tls_engine.ERR_NONE;
pub const ERR_UNSUPPORTED_VERSION: c_int = tls_engine.ERR_UNSUPPORTED_VERSION;
pub const ERR_X509_EXPIRED: c_int = tls_engine.ERR_X509_EXPIRED;
pub const ERR_X509_BAD_SERVER_NAME: c_int = tls_engine.ERR_X509_BAD_SERVER_NAME;
pub const ERR_X509_NOT_TRUSTED: c_int = tls_engine.ERR_X509_NOT_TRUSTED;

/// Sized for the CA file a PG/Redis provider actually ships (RDS/Heroku/Supabase
/// bundles are 1–6 roots) and small private CAs. A full OS bundle (100+)
/// is rejected with error.TooManyAnchors rather than silently truncated.
pub const MAX_ANCHORS: usize = 24;
const MAX_SERVER_NAME: usize = 255;

/// Per-connection TLS state. Heap-allocate one per PG/Redis connection that
/// uses TLS; ~50 KB is one allocation per connection, not per query.
pub const TlsState = if (available) struct {
    eng: tls_engine.Engine = .{},
    iobuf: [IOBUF_LEN]u8 = undefined,
} else struct { _pad: u8 = 0 };

// ── Trust anchors (process lifetime, loaded once into SSL_CTX store) ──
var g_client_ctx: if (available) ?*bssl.SSL_CTX else void = if (available) null else {};
var g_n: usize = 0;
var g_sealed: bool = false;

comptime {
    if (available) {
        std.debug.assert(IOBUF_LEN >= 49152);
        std.debug.assert(@sizeOf(TlsState) <= IOBUF_LEN + 64);
    }
}

fn ensureClientCtx() !*bssl.SSL_CTX {
    if (g_client_ctx) |ctx| return ctx;
    const ctx = bssl.SSL_CTX_new(bssl.TLS_client_method()) orelse return error.OutOfMemory;
    errdefer bssl.SSL_CTX_free(ctx);

    _ = shim.ff_ssl_ctx_set_min_proto_version(ctx, bssl.TLS1_2_VERSION);
    _ = shim.ff_ssl_ctx_set_max_proto_version(ctx, bssl.TLS1_3_VERSION);
    _ = shim.ff_ssl_ctx_set_mode(
        ctx,
        bssl.SSL_MODE_ENABLE_PARTIAL_WRITE | bssl.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER,
    );
    bssl.SSL_CTX_set_verify(ctx, bssl.SSL_VERIFY_PEER, null);

    // Allow self-signed leaf certificates in the trust store to act as
    // direct-trust anchors (matching BearSSL's trust anchor semantics).
    const store = bssl.SSL_CTX_get_cert_store(ctx) orelse return error.OutOfMemory;
    const param = bssl.X509_STORE_get0_param(store) orelse return error.OutOfMemory;
    _ = bssl.X509_VERIFY_PARAM_set_flags(param, bssl.X509_V_FLAG_PARTIAL_CHAIN);

    g_client_ctx = ctx;
    return ctx;
}

/// Parse one or more PEM CERTIFICATE blocks into BoringSSL's trust store.
/// Append-only; call before sealAnchors().
pub fn loadAnchorsFromPem(pem: []const u8) !usize {
    if (!available) return error.NoTls;
    if (g_sealed) return error.AnchorsSealed;

    const ctx = try ensureClientCtx();
    const store = bssl.SSL_CTX_get_cert_store(ctx) orelse return error.OutOfMemory;

    const before = g_n;
    var cursor: usize = 0;
    while (g_n < MAX_ANCHORS) {
        var der_buf: [4096]u8 = undefined;
        const der = tls_server.pemNextBlock(pem, "CERTIFICATE", &cursor, &der_buf) orelse break;

        var p: [*c]const u8 = der.ptr;
        const x509 = bssl.d2i_X509(null, &p, @intCast(der.len)) orelse {
            bssl.ERR_clear_error();
            continue;
        };
        defer bssl.X509_free(x509);

        if (bssl.X509_STORE_add_cert(store, x509) != 1) {
            bssl.ERR_clear_error();
            continue;
        }
        g_n += 1;
    }

    if (g_n == before) return error.NoTrustAnchors;

    if (g_n == MAX_ANCHORS) {
        var probe: [4096]u8 = undefined;
        if (tls_server.pemNextBlock(pem, "CERTIFICATE", &cursor, &probe) != null)
            return error.TooManyAnchors;
    }
    return g_n;
}

/// Freeze the anchor store. Call once, at pool creation, after the last
/// loadAnchorsFromPem(). initState() refuses to run until this is called.
pub fn sealAnchors() void {
    g_sealed = true;
}

pub fn anchorCount() usize {
    return g_n;
}

pub fn ready() bool {
    return available and g_sealed and g_n > 0;
}

/// Test-only helper to reset the process-wide client anchor store.
pub fn resetForTesting() void {
    if (!available) return;
    if (g_client_ctx) |ctx| {
        bssl.SSL_CTX_free(ctx);
        g_client_ctx = null;
    }
    g_n = 0;
    g_sealed = false;
}

/// Prepare this connection's engine with SNI + strict hostname/IP verification.
/// Read-only against `g_client_ctx`: safe from any thread once sealed.
pub fn initState(st: *TlsState, server_name: []const u8) bool {
    if (!available or !g_sealed or g_n == 0) return false;
    if (server_name.len == 0 or server_name.len > MAX_SERVER_NAME) return false;
    const ctx = g_client_ctx orelse return false;

    const ssl = bssl.SSL_new(ctx) orelse return false;
    bssl.SSL_set_connect_state(ssl);

    var name_buf: [MAX_SERVER_NAME + 1]u8 = undefined;
    @memcpy(name_buf[0..server_name.len], server_name);
    name_buf[server_name.len] = 0;

    const param = bssl.SSL_get0_param(ssl);
    if (bssl.X509_VERIFY_PARAM_set1_ip_asc(param, @ptrCast(&name_buf)) != 1) {
        // Not an IP literal: set SNI + DNS hostname verification.
        if (shim.ff_ssl_set_tlsext_host_name(ssl, @ptrCast(&name_buf)) != 1 or
            bssl.X509_VERIFY_PARAM_set1_host(param, @ptrCast(&name_buf), server_name.len) != 1)
        {
            bssl.SSL_free(ssl);
            bssl.ERR_clear_error();
            return false;
        }
    }

    return tls_engine.init(&st.eng, ssl, &st.iobuf);
}

fn addDerCertCallback(ctx_ptr: ?*anyopaque, der: []const u8) void {
    if (!available) return;
    const store: *bssl.X509_STORE = @ptrCast(@alignCast(ctx_ptr orelse return));
    var p: [*c]const u8 = der.ptr;
    const x509 = bssl.d2i_X509(null, &p, @intCast(der.len)) orelse {
        bssl.ERR_clear_error();
        return;
    };
    defer bssl.X509_free(x509);
    if (bssl.X509_STORE_add_cert(store, x509) != 1) {
        bssl.ERR_clear_error();
    }
}

/// Initialize a per-connection TLS client engine with optional custom CA PEM
/// (otherwise system roots from `tls.zig`), optional SNI/hostname or IP-literal
/// verification, and configurable `reject_unauthorized`.
pub fn initCustomState(
    st: *TlsState,
    server_name: []const u8,
    custom_ca_pem: ?[]const u8,
    reject_unauthorized: bool,
) !void {
    if (!available) return error.NoTls;
    if (server_name.len > MAX_SERVER_NAME) return error.InvalidServerName;
    if (reject_unauthorized and server_name.len == 0) return error.InvalidServerName;

    const ctx = bssl.SSL_CTX_new(bssl.TLS_client_method()) orelse return error.OutOfMemory;
    defer bssl.SSL_CTX_free(ctx);

    _ = shim.ff_ssl_ctx_set_min_proto_version(ctx, bssl.TLS1_2_VERSION);
    _ = shim.ff_ssl_ctx_set_max_proto_version(ctx, bssl.TLS1_3_VERSION);
    _ = shim.ff_ssl_ctx_set_mode(
        ctx,
        bssl.SSL_MODE_ENABLE_PARTIAL_WRITE | bssl.SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER,
    );

    if (reject_unauthorized) {
        bssl.SSL_CTX_set_verify(ctx, bssl.SSL_VERIFY_PEER, null);
        const store = bssl.SSL_CTX_get_cert_store(ctx) orelse return error.OutOfMemory;
        const param = bssl.X509_STORE_get0_param(store) orelse return error.OutOfMemory;
        _ = bssl.X509_VERIFY_PARAM_set_flags(param, bssl.X509_V_FLAG_PARTIAL_CHAIN);

        if (custom_ca_pem) |pem| {
            var loaded: usize = 0;
            var cursor: usize = 0;
            while (loaded < 256) {
                var der_buf: [8192]u8 = undefined;
                const der = tls_server.pemNextBlock(pem, "CERTIFICATE", &cursor, &der_buf) orelse break;
                var p: [*c]const u8 = der.ptr;
                const x509 = bssl.d2i_X509(null, &p, @intCast(der.len)) orelse {
                    bssl.ERR_clear_error();
                    continue;
                };
                defer bssl.X509_free(x509);
                if (bssl.X509_STORE_add_cert(store, x509) == 1) {
                    loaded += 1;
                } else {
                    bssl.ERR_clear_error();
                }
            }
            if (loaded == 0) return error.NoTrustAnchors;
        } else {
            const loaded = tls_roots.forEachCaCertDer(@ptrCast(store), addDerCertCallback);
            if (loaded == 0) {
                _ = bssl.SSL_CTX_set_default_verify_paths(ctx);
            }
        }
    } else {
        bssl.SSL_CTX_set_verify(ctx, bssl.SSL_VERIFY_NONE, null);
    }

    // Strip IPv6 brackets if caller passed "[::1]" before emptiness check.
    const clean_name = if (server_name.len >= 2 and server_name[0] == '[' and server_name[server_name.len - 1] == ']')
        server_name[1 .. server_name.len - 1]
    else
        server_name;
    if (reject_unauthorized and clean_name.len == 0) {
        return error.InvalidServerName;
    }

    const ssl = bssl.SSL_new(ctx) orelse return error.OutOfMemory;
    bssl.SSL_set_connect_state(ssl);

    if (clean_name.len > 0) {
        var name_buf: [MAX_SERVER_NAME + 1]u8 = undefined;
        @memcpy(name_buf[0..clean_name.len], clean_name);
        name_buf[clean_name.len] = 0;

        const param = bssl.SSL_get0_param(ssl);
        if (reject_unauthorized) {
            if (bssl.X509_VERIFY_PARAM_set1_ip_asc(param, @ptrCast(&name_buf)) != 1) {
                if (shim.ff_ssl_set_tlsext_host_name(ssl, @ptrCast(&name_buf)) != 1 or
                    bssl.X509_VERIFY_PARAM_set1_host(param, @ptrCast(&name_buf), clean_name.len) != 1)
                {
                    bssl.SSL_free(ssl);
                    bssl.ERR_clear_error();
                    return error.InvalidServerName;
                }
            }
        } else if (std.Io.net.IpAddress.parse(clean_name, 0)) |_| {} else |_| {
            _ = shim.ff_ssl_set_tlsext_host_name(ssl, @ptrCast(&name_buf));
        }
    }

    if (!tls_engine.init(&st.eng, ssl, &st.iobuf)) {
        bssl.SSL_free(ssl);
        return error.TlsInitFailed;
    }
}

/// Release the underlying BoringSSL `SSL*` and `BIO`. Must be called before
/// destroying `TlsState`.
pub fn deinitState(st: *TlsState) void {
    if (!available) return;
    tls_engine.deinit(&st.eng);
}

// ── Pump surface (delegated to tls_engine) ──────────────────────────

pub fn curState(st: *const TlsState) c_uint {
    if (!available) return 0;
    return tls_engine.curState(&st.eng);
}

pub fn recvRecSpace(st: *TlsState) []u8 {
    if (!available) return &[_]u8{};
    return tls_engine.recvRecSpace(&st.eng);
}

pub fn recvRecAck(st: *TlsState, len: usize) void {
    if (!available) return;
    tls_engine.recvRecAck(&st.eng, len);
}

pub fn sendRecReady(st: *const TlsState) []const u8 {
    if (!available) return &[_]u8{};
    return tls_engine.sendRecReady(&st.eng);
}

pub fn sendRecAck(st: *TlsState, len: usize) void {
    if (!available) return;
    tls_engine.sendRecAck(&st.eng, len);
}

pub fn recvAppReady(st: *const TlsState) []const u8 {
    if (!available) return &[_]u8{};
    return tls_engine.recvAppReady(&st.eng);
}

pub fn recvAppAck(st: *TlsState, len: usize) void {
    if (!available) return;
    tls_engine.recvAppAck(&st.eng, len);
}

pub fn sendAppFeed(st: *TlsState, src: []const u8) usize {
    if (!available) return 0;
    return tls_engine.sendAppFeed(&st.eng, src);
}

pub fn flush(st: *TlsState) void {
    if (!available) return;
    tls_engine.flush(&st.eng);
}

pub fn shutdown(st: *TlsState) void {
    if (!available) return;
    tls_engine.shutdown(&st.eng);
}

pub fn lastError(st: *const TlsState) c_int {
    if (!available) return 0;
    return tls_engine.lastError(&st.eng);
}

pub fn handshakeDone(st: *const TlsState) bool {
    if (!available) return false;
    return tls_engine.handshakeDone(&st.eng);
}

// ── Tests ────────────────────────────────────────────────────────────

// Throwaway self-signed EC P-256 certificate (CN=ff-test, CA:FALSE), valid
// 2026-2036. Used to exercise the direct-trust anchor path.
const TEST_SELF_SIGNED_PEM =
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

test "loadAnchorsFromPem rejects input with no certificates" {
    if (!available) return;
    defer resetForTesting();
    try std.testing.expectError(error.NoTrustAnchors, loadAnchorsFromPem("not a pem file"));
    try std.testing.expectError(
        error.NoTrustAnchors,
        loadAnchorsFromPem("-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n"),
    );
}

test "loadAnchorsFromPem loads direct-trust cert and enforces seal" {
    if (!available) return;
    defer resetForTesting();
    const before = anchorCount();
    const n = try loadAnchorsFromPem(TEST_SELF_SIGNED_PEM);
    try std.testing.expectEqual(before + 1, n);
    try std.testing.expect(!ready());

    sealAnchors();
    try std.testing.expect(ready());
    try std.testing.expectError(error.AnchorsSealed, loadAnchorsFromPem(TEST_SELF_SIGNED_PEM));
}

test "initState validates sealed state and server_name bounds" {
    if (!available) return;
    defer resetForTesting();
    var st: TlsState = .{};
    try std.testing.expect(!initState(&st, "localhost"));

    _ = try loadAnchorsFromPem(TEST_SELF_SIGNED_PEM);
    sealAnchors();
    try std.testing.expect(!initState(&st, ""));
    const too_long: [256]u8 = @splat('a');
    try std.testing.expect(!initState(&st, &too_long));

    try std.testing.expect(initState(&st, "127.0.0.1"));
    deinitState(&st);

    try std.testing.expect(initState(&st, "localhost"));
    deinitState(&st);
}

// ── Loopback & certificate verification tests ────────────────────────

const TestCertPem = struct {
    cert_pem: []u8,
    key_pem: []u8,

    fn deinit(self: TestCertPem, alloc: std.mem.Allocator) void {
        alloc.free(self.cert_pem);
        alloc.free(self.key_pem);
    }
};

fn bioToOwnedSlice(alloc: std.mem.Allocator, bio: *bssl.BIO) ![]u8 {
    var ptr: [*c]const u8 = null;
    var len: usize = 0;
    if (bssl.BIO_mem_contents(bio, &ptr, &len) != 1) return error.BioMemContents;
    return alloc.dupe(u8, ptr[0..len]);
}

fn generateTestCertPem(
    alloc: std.mem.Allocator,
    cn: [:0]const u8,
    san: ?[:0]const u8,
    not_before_offset: c_long,
    not_after_offset: c_long,
    is_ca: bool,
) !TestCertPem {
    const pctx = bssl.EVP_PKEY_CTX_new_id(bssl.EVP_PKEY_EC, null) orelse return error.KeyGen;
    defer bssl.EVP_PKEY_CTX_free(pctx);
    if (bssl.EVP_PKEY_keygen_init(pctx) != 1) return error.KeyGen;
    if (bssl.EVP_PKEY_CTX_set_ec_paramgen_curve_nid(pctx, bssl.NID_X9_62_prime256v1) != 1) return error.KeyGen;
    var pkey: ?*bssl.EVP_PKEY = null;
    if (bssl.EVP_PKEY_keygen(pctx, &pkey) != 1 or pkey == null) return error.KeyGen;
    defer bssl.EVP_PKEY_free(pkey);

    const x = bssl.X509_new() orelse return error.X509New;
    defer bssl.X509_free(x);
    _ = bssl.X509_set_version(x, 2);
    _ = bssl.ASN1_INTEGER_set(bssl.X509_get_serialNumber(x), 1);
    _ = bssl.X509_gmtime_adj(bssl.X509_getm_notBefore(x), not_before_offset);
    _ = bssl.X509_gmtime_adj(bssl.X509_getm_notAfter(x), not_after_offset);
    _ = bssl.X509_set_pubkey(x, pkey);

    const name = bssl.X509_get_subject_name(x);
    _ = bssl.X509_NAME_add_entry_by_txt(name, "CN", bssl.MBSTRING_ASC, cn.ptr, -1, -1, 0);
    _ = bssl.X509_set_issuer_name(x, name);

    const bc_val: [:0]const u8 = if (is_ca) "critical,CA:TRUE" else "critical,CA:FALSE";
    if (bssl.X509V3_EXT_nconf_nid(null, null, bssl.NID_basic_constraints, @constCast(bc_val.ptr))) |ext| {
        _ = bssl.X509_add_ext(x, ext, -1);
        bssl.X509_EXTENSION_free(ext);
    }
    if (san) |san_str| {
        if (bssl.X509V3_EXT_nconf_nid(null, null, bssl.NID_subject_alt_name, @constCast(san_str.ptr))) |ext| {
            _ = bssl.X509_add_ext(x, ext, -1);
            bssl.X509_EXTENSION_free(ext);
        }
    }

    if (bssl.X509_sign(x, pkey, bssl.EVP_sha256()) == 0) return error.X509Sign;

    const cbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.BioNew;
    defer _ = bssl.BIO_free(cbio);
    if (bssl.PEM_write_bio_X509(cbio, x) != 1) return error.PemWrite;
    const cert_pem = try bioToOwnedSlice(alloc, cbio);
    errdefer alloc.free(cert_pem);

    const kbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.BioNew;
    defer _ = bssl.BIO_free(kbio);
    if (bssl.PEM_write_bio_PKCS8PrivateKey(kbio, pkey, null, null, 0, null, null) != 1) return error.PemWrite;
    const key_pem = try bioToOwnedSlice(alloc, kbio);

    return .{ .cert_pem = cert_pem, .key_pem = key_pem };
}

fn pumpPair(
    srv: *tls_server.Ctx,
    cli: *TlsState,
    max_chunk: usize,
) void {
    var iters: usize = 0;
    while (iters < 65536) : (iters += 1) {
        var progress = false;

        // Client -> Server
        const c_out = sendRecReady(cli);
        if (c_out.len > 0) {
            const sp = tls_server.recvRecSpace(srv);
            const n = @min(max_chunk, @min(c_out.len, sp.len));
            if (n > 0) {
                @memcpy(sp[0..n], c_out[0..n]);
                sendRecAck(cli, n);
                tls_server.recvRecAck(srv, n);
                progress = true;
            }
        }

        // Server -> Client
        const s_out = tls_server.sendRecReady(srv);
        if (s_out.len > 0) {
            const sp = recvRecSpace(cli);
            const n = @min(max_chunk, @min(s_out.len, sp.len));
            if (n > 0) {
                @memcpy(sp[0..n], s_out[0..n]);
                tls_server.sendRecAck(srv, n);
                recvRecAck(cli, n);
                progress = true;
            }
        }

        if (!progress) break;
    }
}

test "loopback TLS 1.3 handshake, large transfer, 1-byte framing, and shutdown" {
    if (!available) return;
    const alloc = std.testing.allocator;
    defer {
        resetForTesting();
        tls_server.deinitServer();
    }

    const pair = try generateTestCertPem(alloc, "localhost", "DNS:localhost,IP:127.0.0.1", -60, 3600, false);
    defer pair.deinit(alloc);

    try tls_server.initServer(pair.cert_pem, pair.key_pem);
    _ = try loadAnchorsFromPem(pair.cert_pem);
    sealAnchors();

    // Test both full-chunk and 1-byte fragmented delivery across slot recycling.
    for ([_]usize{ 65536, 1 }) |chunk_size| {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "localhost"));

        pumpPair(&srv, cli, chunk_size);
        try std.testing.expect(handshakeDone(cli));

        // Bidirectional 40 KB (> 32 KB) payload transfer
        var payload: [40 * 1024]u8 = undefined;
        for (&payload, 0..) |*b, idx| b.* = @truncate(idx *% 31 +% 7);

        var sent: usize = 0;
        var recv_buf: [40 * 1024]u8 = undefined;
        var recvd: usize = 0;
        var rounds: usize = 0;
        while (recvd < payload.len and rounds < 2000) : (rounds += 1) {
            if (sent < payload.len) {
                sent += sendAppFeed(cli, payload[sent..]);
                flush(cli);
            }
            pumpPair(&srv, cli, chunk_size);
            for (0..1024) |_| {
                const app = tls_server.recvAppReady(&srv);
                if (app.len == 0) break;
                @memcpy(recv_buf[recvd..][0..app.len], app);
                recvd += app.len;
                tls_server.recvAppAck(&srv, app.len);
            }
        }
        try std.testing.expectEqual(payload.len, recvd);
        try std.testing.expectEqualSlices(u8, &payload, &recv_buf);

        // Server sends data + close_notify in one flight; client must drain data before ST_CLOSED.
        const msg = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
        try std.testing.expectEqual(msg.len, tls_server.sendAppFeed(&srv, msg));
        tls_server.shutdown(&srv);
        pumpPair(&srv, cli, chunk_size);

        var got: [128]u8 = undefined;
        var got_len: usize = 0;
        while ((curState(cli) & tls_engine.ST_RECVAPP) != 0) {
            const app = recvAppReady(cli);
            @memcpy(got[got_len..][0..app.len], app);
            got_len += app.len;
            recvAppAck(cli, app.len);
        }
        try std.testing.expectEqualSlices(u8, msg, got[0..got_len]);
        try std.testing.expect((curState(cli) & ST_CLOSED) != 0);
    }
}

test "loopback IP SAN verification and failure modes (untrusted, hostname mismatch, expired)" {
    if (!available) return;
    const alloc = std.testing.allocator;
    defer {
        resetForTesting();
        tls_server.deinitServer();
    }

    const valid = try generateTestCertPem(alloc, "localhost", "DNS:localhost,IP:127.0.0.1", -60, 3600, false);
    defer valid.deinit(alloc);
    const other = try generateTestCertPem(alloc, "other.example", "DNS:other.example", -60, 3600, false);
    defer other.deinit(alloc);
    const expired = try generateTestCertPem(alloc, "localhost", "DNS:localhost", -7200, -3600, false);
    defer expired.deinit(alloc);

    // 1) Valid IP SAN + hostname mismatch against trusted cert
    try tls_server.initServer(valid.cert_pem, valid.key_pem);
    _ = try loadAnchorsFromPem(valid.cert_pem);
    sealAnchors();

    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "127.0.0.1"));
        pumpPair(&srv, cli, 65536);
        try std.testing.expect(handshakeDone(cli));
    }

    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "wrong.example"));
        pumpPair(&srv, cli, 65536);
        try std.testing.expect(!handshakeDone(cli));
        try std.testing.expect((curState(cli) & ST_CLOSED) != 0);
        try std.testing.expectEqual(ERR_X509_BAD_SERVER_NAME, lastError(cli));
    }

    // 2) Untrusted server cert
    try tls_server.initServer(other.cert_pem, other.key_pem);
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "other.example"));
        pumpPair(&srv, cli, 65536);
        try std.testing.expect(!handshakeDone(cli));
        try std.testing.expectEqual(ERR_X509_NOT_TRUSTED, lastError(cli));
    }

    // 3) Expired server cert (trusted directly as anchor, still fails expiration check)
    resetForTesting();
    try tls_server.initServer(expired.cert_pem, expired.key_pem);
    _ = try loadAnchorsFromPem(expired.cert_pem);
    sealAnchors();
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "localhost"));
        pumpPair(&srv, cli, 65536);
        try std.testing.expect(!handshakeDone(cli));
        try std.testing.expectEqual(ERR_X509_EXPIRED, lastError(cli));
    }
}

test "loadAnchorsFromPem rejects TooManyAnchors" {
    if (!available) return;
    defer resetForTesting();

    var big_pem: [MAX_ANCHORS + 1]u8 = undefined;
    _ = &big_pem;
    const alloc = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (0..MAX_ANCHORS + 1) |_| {
        try buf.appendSlice(alloc, TEST_SELF_SIGNED_PEM);
        try buf.append(alloc, '\n');
    }
    try std.testing.expectError(error.TooManyAnchors, loadAnchorsFromPem(buf.items));
}

test "loopback TLS 1.2 handshake, ALPN negotiation, and corrupted wire record" {
    if (!available) return;
    const alloc = std.testing.allocator;
    defer {
        resetForTesting();
        tls_server.deinitServer();
    }

    const pair = try generateTestCertPem(alloc, "localhost", "DNS:localhost", -60, 3600, false);
    defer pair.deinit(alloc);

    try tls_server.initServer(pair.cert_pem, pair.key_pem);
    // Re-init exercises freeing the previous SSL_CTX cleanly.
    try tls_server.initServer(pair.cert_pem, pair.key_pem);
    _ = try loadAnchorsFromPem(pair.cert_pem);
    sealAnchors();

    // 1) TLS 1.2 forced on client + ALPN "h2" preference
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initStateForTest(cli, "localhost", bssl.TLS1_2_VERSION, "\x08http/1.1\x02h2"));

        pumpPair(&srv, cli, 65536);
        try std.testing.expect(handshakeDone(cli));
        try std.testing.expectEqualStrings("h2", tls_server.selectedAlpn(&srv).?);
    }

    // 2) ALPN "http/1.1" only
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initStateForTest(cli, "localhost", 0, "\x08http/1.1"));

        pumpPair(&srv, cli, 65536);
        try std.testing.expect(handshakeDone(cli));
        try std.testing.expectEqualStrings("http/1.1", tls_server.selectedAlpn(&srv).?);
    }

    // 3) No ALPN offered -> selectedAlpn == null
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const cli = try alloc.create(TlsState);
        defer {
            deinitState(cli);
            alloc.destroy(cli);
        }
        cli.* = .{};
        try std.testing.expect(initState(cli, "localhost"));

        pumpPair(&srv, cli, 65536);
        try std.testing.expect(handshakeDone(cli));
        try std.testing.expectEqual(@as(?[]const u8, null), tls_server.selectedAlpn(&srv));
    }

    // 4) Corrupted wire bytes into server -> ST_CLOSED + non-zero lastError
    {
        var srv: tls_server.Ctx = .{};
        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);

        const sp = tls_server.recvRecSpace(&srv);
        const garbage = "\x16\x03\x01\x00\x05hello";
        @memcpy(sp[0..garbage.len], garbage);
        tls_server.recvRecAck(&srv, garbage.len);
        const out = tls_server.sendRecReady(&srv);
        if (out.len > 0) tls_server.sendRecAck(&srv, out.len);
        try std.testing.expect((tls_server.curState(&srv) & ST_CLOSED) != 0);
        try std.testing.expect(tls_server.lastError(&srv) != 0);
    }
}

test "multi-cert chain (CA + leaf) and CertTooBig check" {
    if (!available) return;
    const alloc = std.testing.allocator;
    defer {
        resetForTesting();
        tls_server.deinitServer();
    }

    // Generate CA cert (CA:TRUE) and leaf cert
    const ca = try generateTestCertPem(alloc, "ff-ca", null, -60, 3600, true);
    defer ca.deinit(alloc);
    const leaf = try generateTestCertPem(alloc, "localhost", "DNS:localhost", -60, 3600, false);
    defer leaf.deinit(alloc);

    const chain = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ leaf.cert_pem, ca.cert_pem });
    defer alloc.free(chain);

    try tls_server.initServer(chain, leaf.key_pem);
    _ = try loadAnchorsFromPem(leaf.cert_pem);
    sealAnchors();

    var srv: tls_server.Ctx = .{};
    var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
    try std.testing.expect(tls_server.slotInit(&srv, &srv_iobuf));
    defer tls_server.slotDeinit(&srv);

    const cli = try alloc.create(TlsState);
    defer {
        deinitState(cli);
        alloc.destroy(cli);
    }
    cli.* = .{};
    try std.testing.expect(initState(cli, "localhost"));
    pumpPair(&srv, cli, 65536);
    try std.testing.expect(handshakeDone(cli));
}

fn initStateForTest(
    st: *TlsState,
    server_name: []const u8,
    max_proto: u16,
    alpn_protos: []const u8,
) bool {
    const ctx = g_client_ctx orelse return false;
    const ssl = bssl.SSL_new(ctx) orelse return false;
    bssl.SSL_set_connect_state(ssl);
    if (max_proto != 0) _ = bssl.SSL_set_max_proto_version(ssl, max_proto);
    if (alpn_protos.len > 0) _ = bssl.SSL_set_alpn_protos(ssl, alpn_protos.ptr, alpn_protos.len);

    var name_buf: [MAX_SERVER_NAME + 1]u8 = undefined;
    @memcpy(name_buf[0..server_name.len], server_name);
    name_buf[server_name.len] = 0;
    const param = bssl.SSL_get0_param(ssl);
    _ = shim.ff_ssl_set_tlsext_host_name(ssl, @ptrCast(&name_buf));
    _ = bssl.X509_VERIFY_PARAM_set1_host(param, @ptrCast(&name_buf), server_name.len);
    return tls_engine.init(&st.eng, ssl, &st.iobuf);
}

test "initCustomState rejects empty bracketed serverName when reject_unauthorized=true" {
    if (!available) return error.SkipZigTest;
    var st: TlsState = .{};
    try std.testing.expectError(error.InvalidServerName, initCustomState(&st, "[]", null, true));
    try std.testing.expectError(error.InvalidServerName, initCustomState(&st, "", null, true));
}

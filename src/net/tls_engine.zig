//! Shared non-blocking BoringSSL engine (DOD).
//!
//! Zero hot-path heap allocations for I/O buffers: all ciphertext and
//! decrypted plaintext staging lives in a caller-owned `iobuf: [IOBUF_LEN]u8`
//! slice (e.g. a static SoA pool in `http_native.zig` or `TlsState` in
//! `tls_client.zig`). Custom `BIO_METHOD` callbacks read/write directly from
//! `iobuf` without per-record allocations or copies beyond the TLS record
//! boundary itself.
//!
//! Pump contract (identical for server and client):
//!   - `recvRecSpace` / `recvRecAck` feed wire ciphertext in and advance TLS.
//!   - `sendRecReady` / `sendRecAck` drain wire ciphertext out and advance TLS.
//!   - `recvAppReady` / `recvAppAck` drain decrypted plaintext and advance TLS.
//!   - `sendAppFeed` encrypts plaintext into the outbound ciphertext region.

const std = @import("std");
const ffcfg = @import("ffcfg");
const boringssl = @import("../boringssl.zig");
const bssl = boringssl.bssl;
const shim = boringssl.shim;

pub const available: bool = ffcfg.boringssl;

// Caller-owned iobuf layout:
//   [0 .. ENC_IN_CAP)                         = enc_in  (ciphertext from socket)
//   [ENC_IN_CAP .. ENC_IN_CAP + ENC_OUT_CAP)  = enc_out (ciphertext to socket)
//   [ENC_IN_CAP + ENC_OUT_CAP .. IOBUF_LEN)   = dec_in  (decrypted plaintext)
pub const ENC_IN_CAP: usize = 16896;
pub const ENC_OUT_CAP: usize = 16896;
pub const DEC_IN_CAP: usize = 16384;
pub const IOBUF_LEN: usize = if (available) ENC_IN_CAP + ENC_OUT_CAP + DEC_IN_CAP else 1;

// Engine state bits (bitmask, matching the pump surface).
pub const ST_CLOSED: c_uint = 0x0001;
pub const ST_SENDREC: c_uint = 0x0002;
pub const ST_RECVREC: c_uint = 0x0004;
pub const ST_SENDAPP: c_uint = 0x0008;
pub const ST_RECVAPP: c_uint = 0x0010;

// Semantic error codes exposed to callers (pg_client / redis_client).
pub const ERR_NONE: c_int = 0;
pub const ERR_UNSUPPORTED_VERSION: c_int = 3;
pub const ERR_X509_EXPIRED: c_int = 54;
pub const ERR_X509_BAD_SERVER_NAME: c_int = 56;
pub const ERR_X509_NOT_TRUSTED: c_int = 62;
pub const ERR_HANDSHAKE_FAILED: c_int = 100;
pub const ERR_PROTOCOL: c_int = 101;

pub const Flags = packed struct(u8) {
    handshake_done: bool = false,
    closed: bool = false,
    shutdown_sent: bool = false,
    _pad: u5 = 0,
};

pub const Engine = if (available) struct {
    ssl: ?*bssl.SSL = null,
    iobuf: ?[*]u8 = null,
    enc_in_r: u32 = 0,
    enc_in_w: u32 = 0,
    enc_out_r: u32 = 0,
    enc_out_w: u32 = 0,
    dec_in_r: u32 = 0,
    dec_in_w: u32 = 0,
    last_err: c_int = ERR_NONE,
    flags: Flags = .{},
} else struct {
    _pad: u8 = 0,
};

comptime {
    if (available) {
        std.debug.assert(IOBUF_LEN >= 49152);
        std.debug.assert(@sizeOf(Engine) <= 48);
    }
}

// ── Process-wide custom BIO_METHOD (initialized once) ────────────────

var g_bio_method_lock: std.atomic.Mutex = .unlocked;
var g_bio_method: ?*bssl.BIO_METHOD = null;

fn checkInvariants(eng: *const Engine) void {
    std.debug.assert(eng.enc_in_r <= eng.enc_in_w);
    std.debug.assert(eng.enc_in_w <= ENC_IN_CAP);
    std.debug.assert(eng.enc_out_r <= eng.enc_out_w);
    std.debug.assert(eng.enc_out_w <= ENC_OUT_CAP);
    std.debug.assert(eng.dec_in_r <= eng.dec_in_w);
    std.debug.assert(eng.dec_in_w <= DEC_IN_CAP);
}

fn bioWrite(bio: ?*bssl.BIO, data: ?[*]const u8, len: c_int) callconv(.c) c_int {
    const b = bio orelse return -1;
    shim.ff_bio_clear_retry_flags(b);
    const raw = bssl.BIO_get_data(b) orelse return -1;
    const eng: *Engine = @ptrCast(@alignCast(raw));
    checkInvariants(eng);
    if (len <= 0) return 0;
    const src = data orelse return -1;
    const ulen: usize = @intCast(len);
    const avail = ENC_OUT_CAP - eng.enc_out_w;
    if (avail == 0) {
        shim.ff_bio_set_retry_write(b);
        return -1;
    }
    const n = @min(ulen, avail);
    const dst = encOutMut(eng)[eng.enc_out_w..];
    @memcpy(dst[0..n], src[0..n]);
    eng.enc_out_w += @intCast(n);
    checkInvariants(eng);
    return @intCast(n);
}

fn bioRead(bio: ?*bssl.BIO, data: ?[*]u8, len: c_int) callconv(.c) c_int {
    const b = bio orelse return -1;
    shim.ff_bio_clear_retry_flags(b);
    const raw = bssl.BIO_get_data(b) orelse return -1;
    const eng: *Engine = @ptrCast(@alignCast(raw));
    checkInvariants(eng);
    if (len <= 0) return 0;
    const dst = data orelse return -1;
    const avail = eng.enc_in_w - eng.enc_in_r;
    if (avail == 0) {
        shim.ff_bio_set_retry_read(b);
        return -1;
    }
    const ulen: usize = @intCast(len);
    const n = @min(ulen, avail);
    const src = encInConst(eng)[eng.enc_in_r..];
    @memcpy(dst[0..n], src[0..n]);
    eng.enc_in_r += @intCast(n);
    if (eng.enc_in_r == eng.enc_in_w) {
        eng.enc_in_r = 0;
        eng.enc_in_w = 0;
    }
    checkInvariants(eng);
    return @intCast(n);
}

fn bioCtrl(bio: ?*bssl.BIO, cmd: c_int, _: c_long, _: ?*anyopaque) callconv(.c) c_long {
    const b = bio orelse return 0;
    const raw = bssl.BIO_get_data(b) orelse return 0;
    const eng: *const Engine = @ptrCast(@alignCast(raw));
    return switch (cmd) {
        bssl.BIO_CTRL_FLUSH => 1,
        bssl.BIO_CTRL_PENDING => @intCast(eng.enc_in_w - eng.enc_in_r),
        bssl.BIO_CTRL_WPENDING => @intCast(eng.enc_out_w - eng.enc_out_r),
        bssl.BIO_CTRL_EOF => 0,
        else => 0,
    };
}

fn getBioMethod() ?*bssl.BIO_METHOD {
    if (@atomicLoad(?*bssl.BIO_METHOD, &g_bio_method, .acquire)) |m| return m;
    while (!g_bio_method_lock.tryLock()) std.atomic.spinLoopHint();
    defer g_bio_method_lock.unlock();
    if (g_bio_method) |m| return m;
    const m = bssl.BIO_meth_new(bssl.BIO_TYPE_MEM, "ff_iobuf") orelse return null;
    _ = bssl.BIO_meth_set_write(m, &bioWrite);
    _ = bssl.BIO_meth_set_read(m, &bioRead);
    _ = bssl.BIO_meth_set_ctrl(m, &bioCtrl);
    @atomicStore(?*bssl.BIO_METHOD, &g_bio_method, m, .release);
    return m;
}

// ── Buffer slice helpers ─────────────────────────────────────────────

inline fn encInMut(eng: *Engine) [*]u8 {
    return eng.iobuf.?;
}

inline fn encInConst(eng: *const Engine) [*]const u8 {
    return eng.iobuf.?;
}

inline fn encOutMut(eng: *Engine) [*]u8 {
    return eng.iobuf.? + ENC_IN_CAP;
}

inline fn encOutConst(eng: *const Engine) [*]const u8 {
    return eng.iobuf.? + ENC_IN_CAP;
}

inline fn decInMut(eng: *Engine) [*]u8 {
    return eng.iobuf.? + ENC_IN_CAP + ENC_OUT_CAP;
}

inline fn decInConst(eng: *const Engine) [*]const u8 {
    return eng.iobuf.? + ENC_IN_CAP + ENC_OUT_CAP;
}

// ── Lifecycle ────────────────────────────────────────────────────────

/// Bind an `SSL*` and caller-owned `iobuf` to `eng`. Returns false on OOM.
pub fn init(eng: *Engine, ssl: *bssl.SSL, iobuf: []u8) bool {
    if (!available) return false;
    std.debug.assert(iobuf.len >= IOBUF_LEN);
    if (eng.ssl != null) deinit(eng);

    const meth = getBioMethod() orelse {
        bssl.SSL_free(ssl);
        return false;
    };
    const bio = bssl.BIO_new(meth) orelse {
        bssl.SSL_free(ssl);
        return false;
    };

    eng.* = .{
        .ssl = ssl,
        .iobuf = iobuf.ptr,
    };
    bssl.BIO_set_data(bio, eng);
    bssl.BIO_set_init(bio, 1);
    // SSL_set_bio(ssl, bio, bio) takes a single reference when rbio == wbio.
    bssl.SSL_set_bio(ssl, bio, bio);

    drive(eng);
    return true;
}

/// Release the underlying `SSL*` (and its `BIO`). Idempotent.
pub fn deinit(eng: *Engine) void {
    if (!available) return;
    if (eng.ssl) |ssl| {
        bssl.SSL_free(ssl);
    }
    eng.* = .{};
}

// ── State machine driver ─────────────────────────────────────────────

fn mapVerifyError(vr: c_long) c_int {
    return switch (vr) {
        bssl.X509_V_ERR_CERT_HAS_EXPIRED,
        bssl.X509_V_ERR_CERT_NOT_YET_VALID,
        => ERR_X509_EXPIRED,
        bssl.X509_V_ERR_HOSTNAME_MISMATCH,
        bssl.X509_V_ERR_IP_ADDRESS_MISMATCH,
        => ERR_X509_BAD_SERVER_NAME,
        else => ERR_X509_NOT_TRUSTED,
    };
}

fn recordFailure(eng: *Engine, ssl: *bssl.SSL, ssl_err: c_int) void {
    eng.flags.closed = true;
    const vr = bssl.SSL_get_verify_result(ssl);
    if (vr != bssl.X509_V_OK) {
        eng.last_err = mapVerifyError(vr);
        bssl.ERR_clear_error();
        return;
    }
    const packed_err = bssl.ERR_peek_error();
    if (packed_err != 0) {
        const reason = shim.ff_err_get_reason(packed_err);
        if (reason == bssl.SSL_R_UNSUPPORTED_PROTOCOL or
            reason == bssl.SSL_R_WRONG_VERSION_NUMBER or
            reason == bssl.SSL_R_NO_SUPPORTED_VERSIONS_ENABLED)
        {
            eng.last_err = ERR_UNSUPPORTED_VERSION;
        } else {
            eng.last_err = ERR_HANDSHAKE_FAILED;
        }
    } else if (ssl_err == bssl.SSL_ERROR_ZERO_RETURN) {
        eng.last_err = ERR_NONE;
    } else {
        eng.last_err = ERR_PROTOCOL;
    }
    bssl.ERR_clear_error();
}

/// Advance the BoringSSL handshake and drain decrypted application data into `dec_in`.
pub fn drive(eng: *Engine) void {
    if (!available) return;
    checkInvariants(eng);
    defer checkInvariants(eng);
    const ssl = eng.ssl orelse return;
    if (eng.flags.closed) return;

    if (!eng.flags.handshake_done) {
        const rc = bssl.SSL_do_handshake(ssl);
        if (rc == 1) {
            eng.flags.handshake_done = true;
        } else {
            const err = bssl.SSL_get_error(ssl, rc);
            if (err == bssl.SSL_ERROR_WANT_READ or err == bssl.SSL_ERROR_WANT_WRITE) {
                return;
            }
            recordFailure(eng, ssl, err);
            return;
        }
    }

    var reads: u32 = 0;
    while (eng.dec_in_w < DEC_IN_CAP and reads < 64) : (reads += 1) {
        const space = DEC_IN_CAP - eng.dec_in_w;
        const dst = decInMut(eng)[eng.dec_in_w..];
        const n = bssl.SSL_read(ssl, @ptrCast(dst), @intCast(space));
        if (n > 0) {
            eng.dec_in_w += @intCast(n);
            continue;
        }
        const err = bssl.SSL_get_error(ssl, n);
        if (err == bssl.SSL_ERROR_WANT_READ or err == bssl.SSL_ERROR_WANT_WRITE) break;
        if (err == bssl.SSL_ERROR_ZERO_RETURN) {
            eng.flags.closed = true;
            break;
        }
        recordFailure(eng, ssl, err);
        break;
    }
}

// ── Pump surface ─────────────────────────────────────────────────────

pub fn curState(eng: *const Engine) c_uint {
    if (!available) return 0;
    checkInvariants(eng);
    var st: c_uint = 0;
    if (eng.dec_in_w > eng.dec_in_r) st |= ST_RECVAPP;
    if (eng.enc_out_w > eng.enc_out_r) st |= ST_SENDREC;
    // Drain decrypted plaintext and staged ciphertext before reporting ST_CLOSED
    // so data followed by close_notify in the same flight is never dropped.
    if (st != 0) {
        if ((st & ST_RECVAPP) != 0) std.debug.assert(eng.dec_in_w > eng.dec_in_r);
        if ((st & ST_SENDREC) != 0) std.debug.assert(eng.enc_out_w > eng.enc_out_r);
        return st;
    }
    if (eng.flags.closed or eng.ssl == null) return ST_CLOSED;
    if (eng.flags.handshake_done) st |= ST_SENDAPP;
    if (eng.enc_in_w < ENC_IN_CAP) st |= ST_RECVREC;
    return st;
}

/// Ciphertext landing buffer the kernel may write directly into.
pub fn recvRecSpace(eng: *Engine) []u8 {
    if (!available or eng.iobuf == null or eng.flags.closed) return &[_]u8{};
    checkInvariants(eng);
    defer checkInvariants(eng);
    if (eng.enc_in_w == ENC_IN_CAP and eng.enc_in_r > 0) {
        const rem = eng.enc_in_w - eng.enc_in_r;
        const base = encInMut(eng);
        @memmove(base[0..rem], base[eng.enc_in_r..eng.enc_in_w]);
        eng.enc_in_r = 0;
        eng.enc_in_w = rem;
    }
    if (eng.enc_in_w >= ENC_IN_CAP) return &[_]u8{};
    return encInMut(eng)[eng.enc_in_w..ENC_IN_CAP];
}

pub fn recvRecAck(eng: *Engine, len: usize) void {
    if (!available or eng.iobuf == null) return;
    checkInvariants(eng);
    std.debug.assert(eng.enc_in_w + len <= ENC_IN_CAP);
    eng.enc_in_w += @intCast(len);
    drive(eng);
}

/// Ciphertext the engine wants on the wire (single contiguous span).
pub fn sendRecReady(eng: *const Engine) []const u8 {
    if (!available or eng.iobuf == null) return &[_]u8{};
    if (eng.enc_out_w <= eng.enc_out_r) return &[_]u8{};
    return encOutConst(eng)[eng.enc_out_r..eng.enc_out_w];
}

pub fn sendRecAck(eng: *Engine, len: usize) void {
    if (!available or eng.iobuf == null) return;
    checkInvariants(eng);
    std.debug.assert(eng.enc_out_r + len <= eng.enc_out_w);
    eng.enc_out_r += @intCast(len);
    if (eng.enc_out_r == eng.enc_out_w) {
        eng.enc_out_r = 0;
        eng.enc_out_w = 0;
        // Unblock any WANT_WRITE condition once outbound ciphertext drains.
        drive(eng);
    }
    checkInvariants(eng);
}

/// Decrypted bytes available to the application.
pub fn recvAppReady(eng: *const Engine) []const u8 {
    if (!available or eng.iobuf == null) return &[_]u8{};
    if (eng.dec_in_w <= eng.dec_in_r) return &[_]u8{};
    return decInConst(eng)[eng.dec_in_r..eng.dec_in_w];
}

pub fn recvAppAck(eng: *Engine, len: usize) void {
    if (!available or eng.iobuf == null) return;
    checkInvariants(eng);
    std.debug.assert(eng.dec_in_r + len <= eng.dec_in_w);
    eng.dec_in_r += @intCast(len);
    if (eng.dec_in_r == eng.dec_in_w) {
        eng.dec_in_r = 0;
        eng.dec_in_w = 0;
        // Room freed in dec_in: drain any buffered TLS records.
        drive(eng);
    }
    checkInvariants(eng);
}

/// Encrypt as much plaintext `src` as fits in `enc_out`; returns fed count.
pub fn sendAppFeed(eng: *Engine, src: []const u8) usize {
    if (!available or eng.flags.closed or !eng.flags.handshake_done or src.len == 0) return 0;
    checkInvariants(eng);
    defer checkInvariants(eng);
    const ssl = eng.ssl orelse return 0;
    const max_chunk = @min(src.len, @as(usize, std.math.maxInt(c_int)));
    const n = bssl.SSL_write(ssl, @ptrCast(src.ptr), @intCast(max_chunk));
    if (n > 0) return @intCast(n);
    const err = bssl.SSL_get_error(ssl, n);
    if (err == bssl.SSL_ERROR_WANT_READ or err == bssl.SSL_ERROR_WANT_WRITE) return 0;
    recordFailure(eng, ssl, err);
    return 0;
}

pub fn flush(_: *Engine) void {
    // SSL_write immediately writes full TLS records into enc_out via bioWrite.
}

pub fn shutdown(eng: *Engine) void {
    if (!available or eng.flags.shutdown_sent) return;
    const ssl = eng.ssl orelse return;
    eng.flags.shutdown_sent = true;
    _ = bssl.SSL_shutdown(ssl);
    bssl.ERR_clear_error();
    eng.flags.closed = true;
}

pub fn lastError(eng: *const Engine) c_int {
    if (!available) return 0;
    return eng.last_err;
}

pub fn handshakeDone(eng: *const Engine) bool {
    if (!available) return false;
    return eng.flags.handshake_done and !eng.flags.closed;
}

/// Negotiated ALPN protocol after the TLS handshake ("h2", "http/1.1"),
/// or null if the peer sent no ALPN extension / no match.
pub fn selectedAlpn(eng: *const Engine) ?[]const u8 {
    if (!available) return null;
    const ssl = eng.ssl orelse return null;
    var ptr: [*c]const u8 = null;
    var len: c_uint = 0;
    bssl.SSL_get0_alpn_selected(ssl, &ptr, &len);
    if (ptr == null or len == 0) return null;
    return ptr[0..len];
}

// ── Tests ────────────────────────────────────────────────────────────

test "Engine comptime layout and zero-state safety" {
    if (!available) return;
    var eng: Engine = .{};
    try std.testing.expectEqual(ST_CLOSED, curState(&eng));
    try std.testing.expectEqual(@as(usize, 0), recvRecSpace(&eng).len);
    try std.testing.expectEqual(@as(usize, 0), sendRecReady(&eng).len);
    try std.testing.expectEqual(@as(usize, 0), recvAppReady(&eng).len);
    try std.testing.expectEqual(@as(usize, 0), sendAppFeed(&eng, "hi"));
    try std.testing.expectEqual(@as(?[]const u8, null), selectedAlpn(&eng));
    try std.testing.expect(!handshakeDone(&eng));
    deinit(&eng);

    // Exercise enc_in compaction when enc_in_w == ENC_IN_CAP and enc_in_r > 0.
    var iobuf: [IOBUF_LEN]u8 = undefined;
    eng.iobuf = &iobuf;
    eng.enc_in_r = ENC_IN_CAP - 6;
    eng.enc_in_w = ENC_IN_CAP;
    @memset(iobuf[ENC_IN_CAP - 6 .. ENC_IN_CAP], 0x55);
    const space = recvRecSpace(&eng);
    try std.testing.expectEqual(@as(usize, ENC_IN_CAP - 6), space.len);
    try std.testing.expectEqual(@as(usize, 0), eng.enc_in_r);
    try std.testing.expectEqual(@as(usize, 6), eng.enc_in_w);
}

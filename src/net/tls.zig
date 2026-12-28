const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const proxy_mod = @import("proxy.zig");
const safe_open = @import("../security/safe_open.zig");
// ============================================================
// Outbound TLS transport — DOD / SoA connection slot pool.
//
// Same idiom as net/http_native.zig: dense per-slot arrays instead of N
// heap structs, with an O(1) free-list slot allocator. Today fetch is
// single-connection-serial, so one slot is live at a time; the pool is
// sized for the async-fetch buildout where several requests overlap.
//
// Note: vectorized scanning/case-folding helpers live where they are used
// (types/headers.zig: lowerAsciiSimd, net/http_native.zig: findHeaderEnd);
// this module previously carried unused copies that have been removed.
// ============================================================
const Io = std.Io;
pub const MAX_CONN = 64;

/// Hard bound on any single socket read/write on pooled connections: a
/// dead/slow upstream must fail the job (surfacing as a JS rejection via
/// the existing catch paths) instead of parking a pool worker forever.
pub const IO_TIMEOUT_SEC: u32 = 30;

const ConnState = enum(u8) { free, connecting, active, closing };
var states: [MAX_CONN]ConnState = @splat(.free);
var fds: [MAX_CONN]std.posix.fd_t = undefined;
var tls_active: [MAX_CONN]bool = @splat(false);
var free_list: [MAX_CONN]u16 = undefined;
var free_count: usize = MAX_CONN;
var pool_inited: bool = false;
// Async-fetch buildout: workers call attach/detach from their own threads,
// so the free-list head is guarded by a tiny spinlock (std.atomic.Mutex).
var pool_lock: std.atomic.Mutex = .unlocked;
fn poolLock() void {
    while (!pool_lock.tryLock()) std.atomic.spinLoopHint();
}
fn poolUnlock() void {
    pool_lock.unlock();
}
// ---- O(1) slot allocator ----
pub fn checkPoolInvariants() void {
    if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
    if (!pool_inited) return;
    std.debug.assert(free_count <= MAX_CONN);
    var seen: [MAX_CONN]bool = @splat(false);
    for (free_list[0..free_count]) |slot| {
        std.debug.assert(slot < MAX_CONN);
        std.debug.assert(!seen[slot]);
        seen[slot] = true;
    }
}

fn poolInit() void {
    for (0..MAX_CONN) |i| free_list[i] = @intCast(MAX_CONN - 1 - i);
    free_count = MAX_CONN;
    pool_inited = true;
    checkPoolInvariants();
}
fn acquireSlot() ?usize {
    if (free_count == 0) return null;
    free_count -= 1;
    const s: usize = free_list[free_count];
    states[s] = .connecting;
    checkPoolInvariants();
    return s;
}
fn releaseSlot(s: usize) void {
    states[s] = .free;
    fds[s] = 0;
    tls_active[s] = false;
    free_list[free_count] = @intCast(s);
    free_count += 1;
    checkPoolInvariants();
}
// ============================================================
// TLS-capable HTTP client (std-backed, shared singleton)
// ============================================================
var io_backend: Io.Threaded = undefined;
var http_client: http.Client = undefined;
var client_initialized = false;

/// Optional client CA file (PEM) loaded into the shared HTTP client's CA
/// bundle at init(). Set by start.zig (--cert) or via FF_CA_FILE/FF_CERT env.
pub var ca_file: ?[]const u8 = null;
var ca_pem_bytes: ?[]u8 = null;

// ---- Proxy configuration ----
// initProxies() populates http_client.http_proxy / https_proxy from the
// standard env vars (http_proxy, HTTP_PROXY, all_proxy, ALL_PROXY and the
// https variants) through std's initDefaultProxies. std then does the
// actual proxying: absolute-form request lines for forward proxies,
// CONNECT tunnels for TLS, proxy-authorization from URL userinfo.
//
// std does not implement NO_PROXY, so matching hosts are routed to a
// second, proxy-free client instead. Both clients share the same io
// backend and CA configuration.
var proxy_arena_state: std.heap.ArenaAllocator = undefined;
var proxy_arena_ready = false;
var no_proxy: ?proxy_mod.NoProxy = null;
var direct_client: http.Client = undefined;
var direct_initialized = false;

// std.http's shared client dispatches blocking DNS/connect/TLS/read ops onto
// std.Io.Threaded. Zig's default worker stack is 16 MiB
// (std.Thread.SpawnConfig.default_stack_size); the static-musl backend commits
// ~2-3 MiB RSS per worker. Bound the pool and size stacks for std.http + TLS
// frames (poll_buffer[64] + handshake state).
// Keep IO_POOL_MAX >= async_fetch.MAX_FETCH (16). Beyond it, std.Io runs the
// task inline instead of spawning — correct, just serialized.
const IO_POOL_MAX: usize = 32;
const IO_STACK_SIZE: usize = 1024 * 1024;

pub fn init() void {
    if (client_initialized) return;
    poolInit();
    io_backend = std.Io.Threaded.init(std.heap.page_allocator, .{
        .stack_size = IO_STACK_SIZE,
        .async_limit = .limited(IO_POOL_MAX),
    });
    http_client = .{
        .allocator = std.heap.page_allocator,
        .io = io_backend.io(),
    };
    // DO NOT set http_client.now here — leave it null so request()
    // auto-scans system root certificates on the first HTTPS call.
    initProxies();
    const ca_env: ?[]const u8 = ca_file orelse blk: {
        const p = std.c.getenv("FF_CA_FILE") orelse std.c.getenv("FF_CERT") orelse break :blk null;
        break :blk std.mem.span(p);
    };
    if (ca_env) |path| {
        applyCaFile(&http_client, path);
        if (direct_initialized) applyCaFile(&direct_client, path);
    }
    if (ca_pem_bytes) |pem| {
        applyCaPemBytes(&http_client, pem);
        if (direct_initialized) applyCaPemBytes(&direct_client, pem);
    }
    client_initialized = true;
}

/// Register a CA PEM file path and load it into any already-initialized HTTP
/// clients. Safe to call both before `init()` (CLI `--ca`) and after `init()`.
pub fn addCaFile(path: []const u8) void {
    if (ca_file == null) {
        ca_file = std.heap.page_allocator.dupe(u8, path) catch null;
    }
    if (client_initialized) {
        applyCaFile(&http_client, path);
        if (direct_initialized) applyCaFile(&direct_client, path);
    }
}

/// Register already-validated PEM CA bytes so later outbound TLS init never
/// re-opens a saved caller path after chdir or permission revocation.
pub fn addCaPem(pem: []const u8) void {
    if (ca_pem_bytes) |old| std.heap.page_allocator.free(old);
    ca_pem_bytes = std.heap.page_allocator.dupe(u8, pem) catch null;
    if (client_initialized) {
        applyCaPemBytes(&http_client, pem);
        if (direct_initialized) applyCaPemBytes(&direct_client, pem);
    }
}

const CertBundle = std.crypto.Certificate.Bundle;
const CertDer = std.crypto.Certificate.der;

const SubjectAdapter = struct {
    cb: *const CertBundle,
    pub fn hash(_: @This(), k: []const u8) u64 {
        return std.hash_map.hashString(k);
    }
    pub fn eql(ctx: @This(), a: []const u8, b_key: CertDer.Element.Slice) bool {
        const b = ctx.cb.bytes.items[b_key.start..b_key.end];
        return std.mem.eql(u8, a, b);
    }
};

const MAX_CA_FILE_BYTES: usize = 8 * 1024 * 1024;

fn addCertsFromPemBytes(cb: *CertBundle, alloc: std.mem.Allocator, pem_bytes: []const u8, now_sec: i64) !void {
    const b64 = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";

    var start_index: usize = 0;
    for (0..pem_bytes.len + 1) |_| {
        const begin_pos = std.mem.findPos(u8, pem_bytes, start_index, begin_marker) orelse break;
        const cert_start = begin_pos + begin_marker.len;
        const cert_end = std.mem.findPos(u8, pem_bytes, cert_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start_index = cert_end + end_marker.len;
        const encoded_cert = std.mem.trim(u8, pem_bytes[cert_start..cert_end], " \t\r\n");
        const upper_len = b64.calcSizeUpperBound(encoded_cert.len);
        try cb.bytes.ensureUnusedCapacity(alloc, upper_len);
        const decoded_start = std.math.cast(u32, cb.bytes.items.len) orelse
            return error.CertificateAuthorityBundleTooBig;
        const dest_buf = cb.bytes.allocatedSlice()[decoded_start..];
        cb.bytes.items.len += try b64.decode(dest_buf, encoded_cert);
        try cb.parseCert(alloc, decoded_start, now_sec);
    }
}

fn applyCaPemBytes(target: *http.Client, pem: []const u8) void {
    target.ca_bundle_lock.lock(target.io) catch return;
    defer target.ca_bundle_lock.unlock(target.io);
    // Populate system roots and set `target.now` BEFORE adding custom certs;
    // otherwise std.http.Client.request() sees `client.now == null` on the
    // first HTTPS call, rescans OS roots into a fresh bundle, and swaps out
    // `target.ca_bundle` — wiping the custom CA loaded here.
    const now = target.now orelse blk: {
        const ts = Io.Clock.real.now(target.io);
        target.ca_bundle.rescan(target.allocator, target.io, ts) catch {};
        target.now = ts;
        break :blk ts;
    };

    // Parse into a temporary bundle first so we can evict any colliding
    // Subject (e.g. a stale `CN=localhost` in macOS System.keychain) before
    // inserting into `target.ca_bundle` (whose parseCert keeps the first cert
    // per Subject and silently drops later duplicates).
    var tmp: CertBundle = .empty;
    defer tmp.deinit(target.allocator);
    addCertsFromPemBytes(&tmp, target.allocator, pem, now.toSeconds()) catch |e| {
        std.debug.print("[tls] CA file: load failed ({s})\n", .{@errorName(e)});
        return;
    };
    var it = tmp.map.keyIterator();
    while (it.next()) |k| {
        const subj = tmp.bytes.items[k.start..k.end];
        _ = target.ca_bundle.map.removeAdapted(subj, SubjectAdapter{ .cb = &target.ca_bundle });
    }

    addCertsFromPemBytes(&target.ca_bundle, target.allocator, pem, now.toSeconds()) catch |e| {
        std.debug.print("[tls] CA file: load failed ({s})\n", .{@errorName(e)});
    };
}

/// Load a PEM CA bundle into one client using a single pinned read so the
/// subject-eviction pass and bundle insert always operate on identical bytes.
/// Parameter is `target`, not `client`: Zig forbids shadowing the
/// container-level `pub fn client()`.
fn applyCaFile(target: *http.Client, path: []const u8) void {
    const pem = safe_open.readFilePinned(target.allocator, path, MAX_CA_FILE_BYTES) catch {
        std.debug.print("[tls] CA file: could not open '{s}'\n", .{path});
        return;
    };
    defer target.allocator.free(pem);
    applyCaPemBytes(target, pem);
}

fn initProxies() void {
    proxy_arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    proxy_arena_ready = true;
    const arena = proxy_arena_state.allocator();

    // initDefaultProxies takes an Environ.Map; build a borrowed one from
    // the process environment (same iteration as api/process.zig's env
    // setup). The map itself is only needed for this call.
    var env = std.process.Environ.Map.init(std.heap.page_allocator);
    defer env.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const entry_str = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, entry_str, '=') orelse continue;
        if (eq == 0) continue;
        env.put(entry_str[0..eq], entry_str[eq + 1 ..]) catch return;
    }
    http_client.initDefaultProxies(arena, &env) catch |e| {
        std.debug.print("[proxy] env parse failed: {s}\n", .{@errorName(e)});
    };

    // Uri.getHostAlloc only copies when the host is percent-encoded; for a
    // normal URL it BORROWS the string it was parsed from — here, the env
    // map value that `defer env.deinit()` frees when this function returns.
    // Re-home both host slices in the arena (alive until tls.deinit), or the
    // first connect() self-proxy comparison reads freed memory (SIGSEGV).
    // supports_connect stays at std's default (true): CONNECT serves https://
    // tunnels and the ws:// raw handshake, and std falls back to forward-proxy
    // mode when the proxy rejects CONNECT (covered by test/proxy.test.js).
    if (http_client.http_proxy) |p| {
        if (arena.dupe(u8, p.host.bytes)) |owned| {
            p.host.bytes = owned;
        } else |_| {
            http_client.http_proxy = null;
        }
    }
    if (http_client.https_proxy) |p| {
        if (arena.dupe(u8, p.host.bytes)) |owned| {
            p.host.bytes = owned;
        } else |_| {
            http_client.https_proxy = null;
        }
    }

    if (http_client.http_proxy == null and http_client.https_proxy == null) return;

    // NO_PROXY: parsed here (std has no support) and enforced by routing
    // matching hosts to `direct_client` in clientForHost below.
    if (std.c.getenv("no_proxy") orelse std.c.getenv("NO_PROXY")) |raw| {
        if (proxy_mod.parse(arena, std.mem.span(raw))) |np| {
            no_proxy = np;
        } else |e| {
            std.debug.print("[proxy] NO_PROXY ignored ({s})\n", .{@errorName(e)});
        }
    }
    if (no_proxy) |np| {
        if (np.entries.len > 0 or np.bypass_all) {
            direct_client = .{
                .allocator = std.heap.page_allocator,
                .io = io_backend.io(),
            };
            direct_initialized = true;
        }
    }
    if (builtin.mode == .debug) logProxies();
}

fn logProxies() void {
    if (http_client.http_proxy) |p| {
        std.debug.print("[proxy] http -> {s}:{d}\n", .{ p.host.bytes, p.port });
    }
    if (http_client.https_proxy) |p| {
        std.debug.print("[proxy] https -> {s}:{d}\n", .{ p.host.bytes, p.port });
    }
    if (no_proxy) |np| {
        std.debug.print("[proxy] no_proxy: {d} entries, bypass_all={}\n", .{
            np.entries.len,
            np.bypass_all,
        });
    }
}

/// Pick the client for one outbound request: the direct client when
/// NO_PROXY matches the target (and a proxy is actually configured for the
/// request's protocol), otherwise the shared client.
/// Thread-safe: both clients and the NO_PROXY table are fixed after init().
pub fn clientForHost(host: []const u8, port: u16, protocol: http.Client.Protocol) *http.Client {
    std.debug.assert(client_initialized);
    if (direct_initialized) {
        const proxied = switch (protocol) {
            .plain => http_client.http_proxy != null,
            .tls => http_client.https_proxy != null,
        };
        if (proxied) {
            if (no_proxy) |np| {
                if (np.bypasses(host, port)) return &direct_client;
            }
        }
    }
    return &http_client;
}

/// Proxy to use for an https/wss request to `host:port`, or null when the
/// request goes direct (no https_proxy configured, or NO_PROXY matches).
/// Callers hand the result to net/tls_tunnel.connect, which upgrades the
/// CONNECT tunnel to TLS that std.http.Client cannot (ziglang/zig#19878).
pub fn httpsProxyFor(host: []const u8, port: u16) ?*http.Client.Proxy {
    std.debug.assert(client_initialized);
    const proxy = http_client.https_proxy orelse return null;
    if (no_proxy) |np| {
        if (np.bypasses(host, port)) return null;
    }
    return proxy;
}

pub fn deinit() void {
    if (!client_initialized) return;
    if (direct_initialized) {
        direct_client.deinit();
        direct_initialized = false;
    }
    http_client.deinit();
    io_backend.deinit();
    if (proxy_arena_ready) {
        proxy_arena_state.deinit();
        proxy_arena_ready = false;
    }
    no_proxy = null;
    client_initialized = false;
}
pub fn client() *http.Client {
    std.debug.assert(client_initialized);
    return &http_client;
}
// ============================================================
// Transport tuning
// ============================================================
/// Per-connection transport tuning: TCP_NODELAY + bounded idle waits.
///
/// NODELAY: std.http never sets it, so each small second write (TLS
/// Finished record, then the request segment) awaits a delayed-ACK round
/// trip — up to ~2 RTTs (~90ms) per fresh connection.
///
/// RCVTIMEO/SNDTIMEO: without them, any stalled upstream (half-open conn,
/// throttled host, mid-body stall) blocks a pool worker's read forever —
/// there is no other deadline in the fetch path. With them, the stalled
/// op errors after IO_TIMEOUT_SEC and the existing catch paths turn it
/// into a normal job failure -> JS rejection -> slot recycles.
pub fn tuneFd(fd: std.posix.fd_t) void {
    const one: c_int = 1;
    std.posix.setsockopt(
        fd,
        @intCast(std.posix.IPPROTO.TCP),
        @intCast(std.posix.TCP.NODELAY),
        std.mem.asBytes(&one),
    ) catch {};
    const tv = std.posix.timeval{ .sec = @intCast(IO_TIMEOUT_SEC), .usec = 0 };
    std.posix.setsockopt(
        fd,
        @intCast(std.posix.SOL.SOCKET),
        @intCast(std.posix.SO.RCVTIMEO),
        std.mem.asBytes(&tv),
    ) catch {};
    std.posix.setsockopt(
        fd,
        @intCast(std.posix.SOL.SOCKET),
        @intCast(std.posix.SO.SNDTIMEO),
        std.mem.asBytes(&tv),
    ) catch {};
}
/// Register a connection handed back by std.http into the pool: records its
/// fd + TLS flag so reuse/tuning is data-oriented at fetch time.
/// Thread-safe (spinlock-guarded) for the async worker buildout.
pub fn attach(conn: *http.Client.Connection) ?usize {
    poolLock();
    defer poolUnlock();
    const s = acquireSlot() orelse return null;
    fds[s] = conn.stream_reader.stream.socket.handle;
    tls_active[s] = conn.protocol == .tls;
    states[s] = .active;
    tuneFd(fds[s]);
    return s;
}
pub fn detach(s: usize) void {
    poolLock();
    defer poolUnlock();
    releaseSlot(s);
}

/// Iterate every DER-encoded root CA certificate in the shared HTTP client's
/// trust store (scanning OS roots on first call if not yet loaded). Returns
/// the number of certificates visited.
pub fn forEachCaCertDer(ctx: ?*anyopaque, cb: *const fn (ctx: ?*anyopaque, der: []const u8) void) usize {
    init();
    http_client.ca_bundle_lock.lock(http_client.io) catch return 0;
    defer http_client.ca_bundle_lock.unlock(http_client.io);
    if (http_client.now == null) {
        const now = Io.Clock.real.now(http_client.io);
        http_client.ca_bundle.rescan(http_client.allocator, http_client.io, now) catch {};
        http_client.now = now;
    }
    var count: usize = 0;
    var it = http_client.ca_bundle.map.valueIterator();
    while (it.next()) |offset_ptr| {
        const off: usize = offset_ptr.*;
        if (off >= http_client.ca_bundle.bytes.items.len) continue;
        cb(ctx, http_client.ca_bundle.bytes.items[off..]);
        count += 1;
    }
    return count;
}

test "tls addCertsFromPemBytes loads fixture PEM certificate and rejects truncated blocks" {
    const alloc = std.testing.allocator;
    const pem = try std.Io.Dir.cwd().readFileAlloc(
        std.Io.Threaded.global_single_threaded.io(),
        "test/fixtures/tls/cert.pem",
        alloc,
        .unlimited,
    );
    defer alloc.free(pem);

    var cb: std.crypto.Certificate.Bundle = .empty;
    defer cb.deinit(alloc);
    try addCertsFromPemBytes(&cb, alloc, pem, 1_700_000_000);
    try std.testing.expect(cb.map.count() >= 1);

    const before = cb.map.count();
    const truncated = "-----BEGIN CERTIFICATE-----\nAAAA";
    try std.testing.expectError(error.MissingEndCertificateMarker, addCertsFromPemBytes(&cb, alloc, truncated, 1_700_000_000));
    try std.testing.expectEqual(before, cb.map.count());

    // Exercise applyCaFile (valid fixture + missing path) and applyCaPemBytes (invalid PEM)
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    var cli: http.Client = .{
        .allocator = alloc,
        .io = threaded.io(),
    };
    defer cli.deinit();
    applyCaFile(&cli, "test/fixtures/tls/cert.pem");
    applyCaFile(&cli, "test/fixtures/tls/does-not-exist.pem");
    applyCaPemBytes(&cli, truncated);
    try std.testing.expect(cli.now != null);
    try std.testing.expect(cli.ca_bundle.map.count() >= 1);
}

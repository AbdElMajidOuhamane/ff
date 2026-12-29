//! Native async DNS client engine (DOD).
//!
//! Fixed-capacity SoA query pool (`MAX_QUERIES = 64`) over libxev UDP, TCP,
//! and Timer completions. Zero heap allocations in the query/response path;
//! JS arrays/objects are constructed only when settling the Promise.
//!
//! Supports:
//!   - UDP queries with EDNS0 (4096-byte receive buffer).
//!   - Automatic RFC 1035 §4.2.1 fallback to TCP when `TC=1` (truncated).
//!   - Optional `force_tcp` mode and per-query `timeout_ms` + `server` override.
//!   - Generation-checked xev cancel/close draining so `loop.active` never leaks.

const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const c = @import("../c.zig").c;
const engine = @import("../engine/engine.zig");
const dns_wire = @import("dns_wire.zig");
const perm = @import("../security/permissions.zig");

pub const MAX_QUERIES: usize = 64;
pub const DEFAULT_TIMEOUT_MS: u64 = 5000;

const State = enum(u8) {
    free,
    udp_send,
    udp_recv,
    tcp_connect,
    tcp_send,
    tcp_recv,
    closing,
};

const Flags = packed struct(u8) {
    udp_open: bool = false,
    tcp_open: bool = false,
    io_armed: bool = false,
    timer_armed: bool = false,
    io_drained: bool = false,
    timer_drained: bool = false,
    close_done: bool = false,
    settled: bool = false,
};

const ExtraFlags = packed struct(u8) {
    use_system_ns: bool = false,
    force_tcp: bool = false,
    failover_pending: bool = false,
    _pad: u5 = 0,
};

const SlotCtx = struct {
    slot: u16 = 0,
    gen: u16 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Flags) == 1);
    std.debug.assert(@sizeOf(ExtraFlags) == 1);
    std.debug.assert(@sizeOf(SlotCtx) == 4);
    std.debug.assert(MAX_QUERIES > 0);
    std.debug.assert(MAX_QUERIES <= 256);
}

// ── Query slot pool (dense SoA) ──────────────────────────────────────
var states: [MAX_QUERIES]State = @splat(.free);
var gens: [MAX_QUERIES]u16 = @splat(1);
var flags: [MAX_QUERIES]Flags = @splat(.{});
var udp_socks: [MAX_QUERIES]xev.UDP = undefined;
var tcp_socks: [MAX_QUERIES]xev.TCP = undefined;
var timers: [MAX_QUERIES]xev.Timer = undefined;
var io_comps: [MAX_QUERIES]xev.Completion = undefined;
var timer_comps: [MAX_QUERIES]xev.Completion = undefined;
var cancel_io_comps: [MAX_QUERIES]xev.Completion = undefined;
var cancel_timer_comps: [MAX_QUERIES]xev.Completion = undefined;
var close_comps: [MAX_QUERIES]xev.Completion = undefined;
var udp_states: [MAX_QUERIES]xev.UDP.State = undefined;
var io_ctx: [MAX_QUERIES]SlotCtx = @splat(.{});
var timer_ctx: [MAX_QUERIES]SlotCtx = @splat(.{});
var close_ctx: [MAX_QUERIES]SlotCtx = @splat(.{});

// [0..2) = big-endian TCP length prefix; [2..514) = DNS wire query
var tx_bufs: [MAX_QUERIES][2 + dns_wire.MAX_QUERY_LEN]u8 = undefined;
var tx_lens: [MAX_QUERIES]u16 = @splat(0);
var tx_offs: [MAX_QUERIES]u16 = @splat(0);
var rx_bufs: [MAX_QUERIES][4096]u8 = undefined;
var rx_lens: [MAX_QUERIES]u16 = @splat(0);
var tcp_wants: [MAX_QUERIES]u16 = @splat(0);

var resolve_fns: [MAX_QUERIES]?c.Value = @splat(null);
var reject_fns: [MAX_QUERIES]?c.Value = @splat(null);
var query_ids: [MAX_QUERIES]u16 = @splat(0);
var qtypes: [MAX_QUERIES]dns_wire.RecordType = @splat(.A);
var servers: [MAX_QUERIES]std.Io.net.IpAddress = undefined;
var timeout_ms_arr: [MAX_QUERIES]u64 = @splat(DEFAULT_TIMEOUT_MS);
var extra_flags: [MAX_QUERIES]ExtraFlags = @splat(.{});
var ns_idxs: [MAX_QUERIES]u8 = @splat(0);
var stray_counts: [MAX_QUERIES]u8 = @splat(0);

var free_list: [MAX_QUERIES]u16 = undefined;
var free_len: usize = 0;
var pool_ready: bool = false;
var g_ctx: ?*c.Context = null;

var cached_ns: [dns_wire.MAX_NAMESERVERS]std.Io.net.IpAddress = undefined;
var cached_ns_len: usize = 0;
var ns_loaded: bool = false;

pub fn init() void {
    if (pool_ready) return;
    pool_ready = true;
    var i: usize = MAX_QUERIES;
    while (i > 0) {
        i -= 1;
        free_list[free_len] = @intCast(i);
        free_len += 1;
    }
}

pub fn deinit() void {
    if (!pool_ready) return;
    for (0..MAX_QUERIES) |i| {
        if (states[i] != .free and !flags[i].settled) {
            settleError(@intCast(i), "ECANCELLED", "DNS query cancelled on shutdown");
            beginClose(@intCast(i));
        }
    }
    g_ctx = null;
    ns_loaded = false;
    cached_ns_len = 0;
}

/// Discover default system nameserver from `/etc/resolv.conf`, falling back
/// to `1.1.1.1:53` if unavailable.
pub fn defaultServer() std.Io.net.IpAddress {
    if (!ns_loaded) {
        ns_loaded = true;
        cached_ns_len = 0;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().readFileAlloc(
            io,
            "/etc/resolv.conf",
            std.heap.smp_allocator,
            .limited(16 * 1024),
        )) |content| {
            defer std.heap.smp_allocator.free(content);
            cached_ns_len = dns_wire.parseResolvConf(content, &cached_ns);
        } else |_| {}
    }
    if (cached_ns_len > 0) return cached_ns[0];
    return std.Io.net.IpAddress.parseIp4("1.1.1.1", 53) catch unreachable;
}

/// Verify pool conservation (`active + free_len == MAX_QUERIES`) and no duplicate
/// or corrupt free-list entries. Active in Debug and ReleaseSafe builds.
pub fn checkPoolInvariants() void {
    if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
    if (!pool_ready) return;
    std.debug.assert(free_len <= MAX_QUERIES);
    var active: usize = 0;
    for (0..MAX_QUERIES) |i| {
        if (states[i] != .free) active += 1;
        std.debug.assert(gens[i] != 0);
    }
    std.debug.assert(active + free_len == MAX_QUERIES);
    var seen: [MAX_QUERIES]bool = @splat(false);
    for (free_list[0..free_len]) |s| {
        std.debug.assert(s < MAX_QUERIES);
        std.debug.assert(states[s] == .free);
        std.debug.assert(!seen[s]);
        seen[s] = true;
    }
}

pub fn acquireSlotForTest() ?u16 {
    return acquireSlot();
}

pub fn releaseSlotForTest(slot: u16) void {
    releaseSlot(slot);
}

fn acquireSlot() ?u16 {
    init();
    checkPoolInvariants();
    if (free_len == 0) return null;
    free_len -= 1;
    const slot = free_list[free_len];
    std.debug.assert(slot < MAX_QUERIES);
    std.debug.assert(states[slot] == .free);
    states[slot] = .udp_send;
    checkPoolInvariants();
    return slot;
}

fn releaseSlot(slot: u16) void {
    std.debug.assert(slot < MAX_QUERIES);
    states[slot] = .free;
    flags[slot] = .{};
    extra_flags[slot] = .{};
    ns_idxs[slot] = 0;
    stray_counts[slot] = 0;
    gens[slot] +%= 1;
    if (gens[slot] == 0) gens[slot] = 1;
    std.debug.assert(free_len < MAX_QUERIES);
    free_list[free_len] = slot;
    free_len += 1;
    checkPoolInvariants();
}

fn ipAddrEql(a: std.Io.net.IpAddress, b: std.Io.net.IpAddress) bool {
    if (a.getPort() != b.getPort()) return false;
    return switch (a) {
        .ip4 => |x| switch (b) {
            .ip4 => |y| std.mem.eql(u8, &x.bytes, &y.bytes),
            .ip6 => false,
        },
        .ip6 => |x| switch (b) {
            .ip4 => false,
            .ip6 => |y| std.mem.eql(u8, &x.bytes, &y.bytes),
        },
    };
}

fn isServerPermitted(addr: std.Io.net.IpAddress) bool {
    var ip_buf: [64]u8 = undefined;
    const ip_str = switch (addr) {
        .ip4 => |a| dns_wire.formatIp4(a.bytes, ip_buf[0..16]),
        .ip6 => |a| dns_wire.formatIp6(a.bytes, &ip_buf),
    };
    const policy = perm.global();
    if (policy.checkNet(ip_str, addr.getPort()) != .allowed) return false;
    if (policy.needsIpValidation() and policy.checkResolvedIp(addr) != .allowed) return false;
    return true;
}

fn maybeFinalize(slot: u16) void {
    std.debug.assert(slot < MAX_QUERIES);
    const f = flags[slot];
    if (!f.io_drained or !f.timer_drained or !f.close_done) return;

    if (extra_flags[slot].failover_pending and !f.settled) {
        extra_flags[slot].failover_pending = false;
        var chosen: ?std.Io.net.IpAddress = null;
        while (ns_idxs[slot] < cached_ns_len) : (ns_idxs[slot] += 1) {
            const cand = cached_ns[ns_idxs[slot]];
            if (isServerPermitted(cand)) {
                chosen = cand;
                break;
            }
        }
        if (chosen) |next_ns| {
            if (engine.getEventLoop()) |l| {
                const qid = nextQueryId();
                query_ids[slot] = qid;
                std.mem.writeInt(u16, tx_bufs[slot][2..4], qid, .big);
                servers[slot] = next_ns;
                flags[slot] = .{};
                stray_counts[slot] = 0;
                tx_offs[slot] = 0;
                rx_lens[slot] = 0;
                tcp_wants[slot] = 0;
                gens[slot] +%= 1;
                if (gens[slot] == 0) gens[slot] = 1;
                io_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };
                timer_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };
                close_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };

                flags[slot].timer_armed = true;
                timers[slot].run(&l.loop, &timer_comps[slot], timeout_ms_arr[slot], SlotCtx, &timer_ctx[slot], timerCb);
                if (extra_flags[slot].force_tcp) {
                    startTcp(slot, l) catch |err| {
                        settleError(slot, "ENETERR", @errorName(err));
                        beginClose(slot);
                    };
                } else {
                    startUdp(slot, l) catch |err| {
                        settleError(slot, "ENETERR", @errorName(err));
                        beginClose(slot);
                    };
                }
                return;
            }
            settleError(slot, "ENETERR", "event loop unavailable");
        } else {
            settleError(slot, "ETIMEOUT", "DNS query timed out");
        }
    }

    if (g_ctx) |ctx| {
        if (resolve_fns[slot]) |v| c.freeValue(ctx, v);
        if (reject_fns[slot]) |v| c.freeValue(ctx, v);
    }
    resolve_fns[slot] = null;
    reject_fns[slot] = null;
    releaseSlot(slot);
}

fn nextQueryId() u16 {
    var buf: [2]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&buf);
    const id = std.mem.readInt(u16, &buf, .big);
    return if (id == 0) 1 else id;
}

/// Submit an async DNS query.
pub fn submitQuery(
    ctx: ?*c.Context,
    host: []const u8,
    qtype: dns_wire.RecordType,
    server: std.Io.net.IpAddress,
    use_system_ns: bool,
    timeout_ms: u64,
    force_tcp: bool,
    resolve_fn: c.Value,
    reject_fn: c.Value,
) !void {
    g_ctx = ctx;
    const l = engine.getEventLoop() orelse return error.NoEventLoop;
    const slot = acquireSlot() orelse return error.TooManyQueries;

    const qid = nextQueryId();
    const encoded = dns_wire.encodeQuery(tx_bufs[slot][2..], qid, host, qtype) catch |err| {
        releaseSlot(slot);
        return err;
    };
    const qlen: u16 = @intCast(encoded.len);
    std.mem.writeInt(u16, tx_bufs[slot][0..2], qlen, .big);

    timers[slot] = xev.Timer.init() catch {
        releaseSlot(slot);
        return error.SystemResources;
    };

    flags[slot] = .{};
    extra_flags[slot] = .{
        .use_system_ns = use_system_ns,
        .force_tcp = force_tcp,
    };
    ns_idxs[slot] = 0;
    stray_counts[slot] = 0;
    timeout_ms_arr[slot] = timeout_ms;
    tx_lens[slot] = 2 + qlen;
    tx_offs[slot] = 0;
    rx_lens[slot] = 0;
    tcp_wants[slot] = 0;
    query_ids[slot] = qid;
    qtypes[slot] = qtype;
    servers[slot] = server;
    io_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };
    timer_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };
    close_ctx[slot] = .{ .slot = slot, .gen = gens[slot] };

    resolve_fns[slot] = c.dupValue(ctx, resolve_fn);
    reject_fns[slot] = c.dupValue(ctx, reject_fn);

    // Start deadline timer
    flags[slot].timer_armed = true;
    timers[slot].run(&l.loop, &timer_comps[slot], timeout_ms, SlotCtx, &timer_ctx[slot], timerCb);

    if (force_tcp) {
        startTcp(slot, l) catch |err| {
            settleError(slot, "ENETERR", @errorName(err));
            beginClose(slot);
            return;
        };
    } else {
        startUdp(slot, l) catch |err| {
            settleError(slot, "ENETERR", @errorName(err));
            beginClose(slot);
            return;
        };
    }
}

fn startUdp(slot: u16, l: anytype) !void {
    std.debug.assert(slot < MAX_QUERIES);
    const bind_addr = switch (servers[slot]) {
        .ip4 => std.Io.net.IpAddress.parseIp4("0.0.0.0", 0) catch unreachable,
        .ip6 => std.Io.net.IpAddress.parseIp6("::", 0) catch unreachable,
    };
    udp_socks[slot] = try xev.UDP.init(bind_addr);
    flags[slot].udp_open = true;
    states[slot] = .udp_send;
    flags[slot].io_armed = true;
    const slice = tx_bufs[slot][2..tx_lens[slot]];
    udp_socks[slot].write(
        &l.loop,
        &io_comps[slot],
        &udp_states[slot],
        servers[slot],
        .{ .slice = slice },
        SlotCtx,
        &io_ctx[slot],
        udpWriteCb,
    );
}

fn startTcp(slot: u16, l: anytype) !void {
    std.debug.assert(slot < MAX_QUERIES);
    tcp_socks[slot] = try xev.TCP.init(servers[slot]);
    flags[slot].tcp_open = true;
    states[slot] = .tcp_connect;
    flags[slot].io_armed = true;
    rx_lens[slot] = 0;
    tcp_wants[slot] = 0;
    tx_offs[slot] = 0;
    tcp_socks[slot].connect(
        &l.loop,
        &io_comps[slot],
        servers[slot],
        SlotCtx,
        &io_ctx[slot],
        tcpConnectCb,
    );
}

// ── UDP callbacks ────────────────────────────────────────────────────

fn udpWriteCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    udp_s: *xev.UDP.State,
    sock: xev.UDP,
    buf: xev.WriteBuffer,
    res: xev.WriteError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = udp_s;
    _ = sock;
    _ = buf;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_armed = false;
    if (states[slot] == .closing or flags[slot].settled) {
        flags[slot].io_drained = true;
        maybeFinalize(slot);
        return .disarm;
    }

    _ = res catch {
        settleError(slot, "ENETERR", "DNS UDP send failed");
        beginClose(slot);
        return .disarm;
    };

    states[slot] = .udp_recv;
    flags[slot].io_armed = true;
    udp_socks[slot].read(
        l,
        &io_comps[slot],
        &udp_states[slot],
        .{ .slice = &rx_bufs[slot] },
        SlotCtx,
        &io_ctx[slot],
        udpReadCb,
    );
    return .disarm;
}

fn udpReadCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    udp_s: *xev.UDP.State,
    addr: std.Io.net.IpAddress,
    sock: xev.UDP,
    buf: xev.ReadBuffer,
    res: xev.ReadError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = udp_s;
    _ = sock;
    _ = buf;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_armed = false;
    if (states[slot] == .closing or flags[slot].settled) {
        flags[slot].io_drained = true;
        maybeFinalize(slot);
        return .disarm;
    }

    const n = res catch {
        settleError(slot, "ENETERR", "DNS UDP recv failed");
        beginClose(slot);
        return .disarm;
    };
    if (!ipAddrEql(addr, servers[slot])) {
        if (stray_counts[slot] < 4) {
            stray_counts[slot] += 1;
            flags[slot].io_armed = true;
            udp_socks[slot].read(
                l,
                &io_comps[slot],
                &udp_states[slot],
                .{ .slice = &rx_bufs[slot] },
                SlotCtx,
                &io_ctx[slot],
                udpReadCb,
            );
            return .disarm;
        }
        settleError(slot, "EBADRESP", "DNS response from unexpected source");
        beginClose(slot);
        return .disarm;
    }
    handleDnsPacket(slot, l, rx_bufs[slot][0..n], true);
    return .disarm;
}

// ── TCP callbacks (TC=1 fallback or force_tcp) ───────────────────────

fn tcpConnectCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    sock: xev.TCP,
    res: xev.ConnectError!void,
) xev.CallbackAction {
    _ = comp;
    _ = sock;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_armed = false;
    if (states[slot] == .closing or flags[slot].settled) {
        flags[slot].io_drained = true;
        maybeFinalize(slot);
        return .disarm;
    }

    res catch {
        settleError(slot, "ENETERR", "DNS TCP connect failed");
        beginClose(slot);
        return .disarm;
    };

    states[slot] = .tcp_send;
    flags[slot].io_armed = true;
    const slice = tx_bufs[slot][tx_offs[slot]..tx_lens[slot]];
    tcp_socks[slot].write(l, &io_comps[slot], .{ .slice = slice }, SlotCtx, &io_ctx[slot], tcpWriteCb);
    return .disarm;
}

fn tcpWriteCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    sock: xev.TCP,
    buf: xev.WriteBuffer,
    res: xev.WriteError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = sock;
    _ = buf;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_armed = false;
    if (states[slot] == .closing or flags[slot].settled) {
        flags[slot].io_drained = true;
        maybeFinalize(slot);
        return .disarm;
    }

    const n = res catch {
        settleError(slot, "ENETERR", "DNS TCP write failed");
        beginClose(slot);
        return .disarm;
    };
    tx_offs[slot] += @intCast(n);
    std.debug.assert(tx_offs[slot] <= tx_lens[slot]);
    if (tx_offs[slot] < tx_lens[slot]) {
        flags[slot].io_armed = true;
        const slice = tx_bufs[slot][tx_offs[slot]..tx_lens[slot]];
        tcp_socks[slot].write(l, &io_comps[slot], .{ .slice = slice }, SlotCtx, &io_ctx[slot], tcpWriteCb);
        return .disarm;
    }

    states[slot] = .tcp_recv;
    flags[slot].io_armed = true;
    tcp_socks[slot].read(l, &io_comps[slot], .{ .slice = &rx_bufs[slot] }, SlotCtx, &io_ctx[slot], tcpReadCb);
    return .disarm;
}

fn tcpReadCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    sock: xev.TCP,
    buf: xev.ReadBuffer,
    res: xev.ReadError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = sock;
    _ = buf;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_armed = false;
    if (states[slot] == .closing or flags[slot].settled) {
        flags[slot].io_drained = true;
        maybeFinalize(slot);
        return .disarm;
    }

    const n = res catch {
        settleError(slot, "ENETERR", "DNS TCP read failed");
        beginClose(slot);
        return .disarm;
    };
    if (n == 0) {
        settleError(slot, "EBADRESP", "DNS TCP connection closed prematurely");
        beginClose(slot);
        return .disarm;
    }
    rx_lens[slot] += @intCast(n);
    std.debug.assert(rx_lens[slot] <= rx_bufs[slot].len);

    if (tcp_wants[slot] == 0 and rx_lens[slot] >= 2) {
        const msg_len = std.mem.readInt(u16, rx_bufs[slot][0..2], .big);
        if (msg_len == 0 or 2 + @as(usize, msg_len) > rx_bufs[slot].len) {
            settleError(slot, "EBADRESP", "DNS TCP response too large");
            beginClose(slot);
            return .disarm;
        }
        tcp_wants[slot] = 2 + msg_len;
    }

    if (tcp_wants[slot] > 0 and rx_lens[slot] >= tcp_wants[slot]) {
        handleDnsPacket(slot, l, rx_bufs[slot][2..tcp_wants[slot]], false);
        return .disarm;
    }

    if (rx_lens[slot] >= rx_bufs[slot].len) {
        settleError(slot, "EBADRESP", "DNS TCP buffer overflow");
        beginClose(slot);
        return .disarm;
    }

    flags[slot].io_armed = true;
    tcp_socks[slot].read(
        l,
        &io_comps[slot],
        .{ .slice = rx_bufs[slot][rx_lens[slot]..] },
        SlotCtx,
        &io_ctx[slot],
        tcpReadCb,
    );
    return .disarm;
}

// ── Packet handling & fallback ───────────────────────────────────────

fn handleDnsPacket(slot: u16, l: *xev.Loop, pkt: []const u8, from_udp: bool) void {
    std.debug.assert(slot < MAX_QUERIES);
    var recs: [dns_wire.MAX_RECORDS]dns_wire.Record = undefined;
    var str_pool: [4096]u8 = undefined;
    var qname_buf: [dns_wire.MAX_NAME_LEN + 1]u8 = undefined;
    const expected_qname: ?[]const u8 = blk: {
        if (tx_lens[slot] < 14) break :blk null;
        const qpkt = tx_bufs[slot][2..tx_lens[slot]];
        const qn = dns_wire.decodeName(qpkt, 12, &qname_buf) catch break :blk null;
        break :blk qn.name;
    };
    const parsed = dns_wire.parseResponse(
        pkt,
        query_ids[slot],
        qtypes[slot],
        expected_qname,
        &recs,
        &str_pool,
    ) catch |err| {
        if (from_udp and (err == error.IdMismatch or err == error.QuestionMismatch) and stray_counts[slot] < 4) {
            stray_counts[slot] += 1;
            flags[slot].io_armed = true;
            udp_socks[slot].read(
                l,
                &io_comps[slot],
                &udp_states[slot],
                .{ .slice = &rx_bufs[slot] },
                SlotCtx,
                &io_ctx[slot],
                udpReadCb,
            );
            return;
        }
        settleError(slot, "EBADRESP", "malformed DNS response");
        beginClose(slot);
        return;
    };

    if (from_udp and parsed.truncated) {
        // Close UDP socket and retry over TCP (keep timer alive).
        flags[slot].udp_open = false;
        _ = std.c.close(udp_socks[slot].fd);
        const loop_wrap = engine.getEventLoop() orelse {
            settleError(slot, "ENETERR", "event loop unavailable");
            beginClose(slot);
            return;
        };
        startTcp(slot, loop_wrap) catch {
            settleError(slot, "ENETERR", "DNS TCP fallback failed");
            beginClose(slot);
        };
        return;
    }

    switch (parsed.rcode) {
        .no_error => {
            settleRecords(slot, recs[0..parsed.count]);
        },
        .nx_domain => settleError(slot, "ENOTFOUND", "DNS query returned NXDOMAIN"),
        .serv_fail => settleError(slot, "ESERVFAIL", "DNS query returned SERVFAIL"),
        .refused => settleError(slot, "EREFUSED", "DNS query returned REFUSED"),
        .form_err => settleError(slot, "EFORMERR", "DNS query returned FORMERR"),
        .not_imp => settleError(slot, "ENOTIMP", "DNS query returned NOTIMP"),
        _ => settleError(slot, "EBADRESP", "DNS query failed"),
    }
    beginClose(slot);
}

// ── Timer & cancellation ─────────────────────────────────────────────

fn timerCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    res: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = l;
    _ = comp;
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].timer_armed = false;
    flags[slot].timer_drained = true;
    _ = res catch {
        maybeFinalize(slot);
        return .disarm;
    };
    if (states[slot] == .closing or flags[slot].settled) {
        maybeFinalize(slot);
        return .disarm;
    }
    if (extra_flags[slot].use_system_ns and @as(usize, ns_idxs[slot]) + 1 < cached_ns_len) {
        ns_idxs[slot] += 1;
        extra_flags[slot].failover_pending = true;
        beginClose(slot);
        return .disarm;
    }
    settleError(slot, "ETIMEOUT", "DNS query timed out");
    beginClose(slot);
    return .disarm;
}

fn cancelIoCb(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    r: xev.Result,
) xev.CallbackAction {
    _ = l;
    _ = comp;
    _ = r;
    const sc: *SlotCtx = @ptrCast(@alignCast(ud orelse return .disarm));
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].io_drained = true;
    maybeFinalize(slot);
    return .disarm;
}

fn cancelTimerCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    res: xev.Timer.CancelError!void,
) xev.CallbackAction {
    _ = l;
    _ = comp;
    _ = res catch {};
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].timer_drained = true;
    maybeFinalize(slot);
    return .disarm;
}

fn udpCloseCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    sock: xev.UDP,
    res: xev.CloseError!void,
) xev.CallbackAction {
    _ = l;
    _ = comp;
    _ = sock;
    _ = res catch {};
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].udp_open = false;
    flags[slot].close_done = true;
    maybeFinalize(slot);
    return .disarm;
}

fn tcpCloseCb(
    ud: ?*SlotCtx,
    l: *xev.Loop,
    comp: *xev.Completion,
    sock: xev.TCP,
    res: xev.CloseError!void,
) xev.CallbackAction {
    _ = l;
    _ = comp;
    _ = sock;
    _ = res catch {};
    const sc = ud orelse return .disarm;
    const slot = sc.slot;
    if (gens[slot] != sc.gen) return .disarm;
    flags[slot].tcp_open = false;
    flags[slot].close_done = true;
    maybeFinalize(slot);
    return .disarm;
}

fn beginClose(slot: u16) void {
    std.debug.assert(slot < MAX_QUERIES);
    states[slot] = .closing;
    const l = engine.getEventLoop() orelse {
        if (flags[slot].udp_open) {
            _ = std.c.close(udp_socks[slot].fd);
            flags[slot].udp_open = false;
        }
        if (flags[slot].tcp_open) {
            _ = std.c.close(tcp_socks[slot].fd);
            flags[slot].tcp_open = false;
        }
        flags[slot].io_drained = true;
        flags[slot].timer_drained = true;
        flags[slot].close_done = true;
        maybeFinalize(slot);
        return;
    };

    if (flags[slot].io_armed) {
        flags[slot].io_armed = false;
        cancel_io_comps[slot] = .{
            .op = .{ .cancel = .{ .c = &io_comps[slot] } },
            .userdata = &io_ctx[slot],
            .callback = cancelIoCb,
        };
        l.loop.add(&cancel_io_comps[slot]);
    } else {
        flags[slot].io_drained = true;
    }

    if (flags[slot].timer_armed) {
        flags[slot].timer_armed = false;
        timers[slot].cancel(&l.loop, &timer_comps[slot], &cancel_timer_comps[slot], SlotCtx, &timer_ctx[slot], cancelTimerCb);
    } else {
        flags[slot].timer_drained = true;
    }

    if (flags[slot].udp_open) {
        udp_socks[slot].close(&l.loop, &close_comps[slot], SlotCtx, &close_ctx[slot], udpCloseCb);
    } else if (flags[slot].tcp_open) {
        tcp_socks[slot].close(&l.loop, &close_comps[slot], SlotCtx, &close_ctx[slot], tcpCloseCb);
    } else {
        flags[slot].close_done = true;
    }

    maybeFinalize(slot);
}

// ── JS settlement ────────────────────────────────────────────────────

fn settleRecords(slot: u16, records: []const dns_wire.Record) void {
    std.debug.assert(slot < MAX_QUERIES);
    if (flags[slot].settled) return;
    flags[slot].settled = true;
    const ctx = g_ctx orelse return;
    const res_fn = resolve_fns[slot] orelse return;

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return;

    for (records, 0..) |rec, idx| {
        const elem: c.Value = switch (rec) {
            .A => |ip4| blk: {
                var buf: [16]u8 = undefined;
                const s = dns_wire.formatIp4(ip4, &buf);
                break :blk c.newStringLen(ctx, s.ptr, s.len);
            },
            .AAAA => |ip6| blk: {
                var buf: [64]u8 = undefined;
                const s = dns_wire.formatIp6(ip6, &buf);
                break :blk c.newStringLen(ctx, s.ptr, s.len);
            },
            .CNAME, .NS, .PTR => |name| c.newStringLen(ctx, name.ptr, name.len),
            .MX => |mx| blk: {
                const obj = c.newObject(ctx);
                _ = c.setPropertyStr(ctx, obj, "exchange", c.newStringLen(ctx, mx.exchange.ptr, mx.exchange.len));
                _ = c.setPropertyStr(ctx, obj, "priority", c.newInt32(ctx, @intCast(mx.priority)));
                break :blk obj;
            },
            .SRV => |srv| blk: {
                const obj = c.newObject(ctx);
                _ = c.setPropertyStr(ctx, obj, "name", c.newStringLen(ctx, srv.name.ptr, srv.name.len));
                _ = c.setPropertyStr(ctx, obj, "port", c.newInt32(ctx, @intCast(srv.port)));
                _ = c.setPropertyStr(ctx, obj, "priority", c.newInt32(ctx, @intCast(srv.priority)));
                _ = c.setPropertyStr(ctx, obj, "weight", c.newInt32(ctx, @intCast(srv.weight)));
                break :blk obj;
            },
            .TXT => |txt| blk: {
                const inner = c.newArray(ctx);
                var off: usize = 0;
                var ci: u32 = 0;
                while (off < txt.packed_chunks.len) : (ci += 1) {
                    const clen: usize = txt.packed_chunks[off];
                    off += 1;
                    const chunk = txt.packed_chunks[off..][0..clen];
                    off += clen;
                    _ = c.setPropertyUint32(ctx, inner, ci, c.newStringLen(ctx, chunk.ptr, chunk.len));
                }
                break :blk inner;
            },
        };
        _ = c.setPropertyUint32(ctx, arr, @intCast(idx), elem);
    }

    var argv = [_]c.Value{arr};
    const r = c.call(ctx, res_fn, c.JS_UNDEFINED, 1, &argv);
    c.freeValue(ctx, r);
    c.freeValue(ctx, arr);
}

fn settleError(slot: u16, code: []const u8, msg: []const u8) void {
    std.debug.assert(slot < MAX_QUERIES);
    if (flags[slot].settled) return;
    flags[slot].settled = true;
    const ctx = g_ctx orelse return;
    const rej_fn = reject_fns[slot] orelse return;

    const err = c.newError(ctx);
    _ = c.setPropertyStr(ctx, err, "message", c.newStringLen(ctx, msg.ptr, msg.len));
    _ = c.setPropertyStr(ctx, err, "code", c.newStringLen(ctx, code.ptr, code.len));
    var argv = [_]c.Value{err};
    const r = c.call(ctx, rej_fn, c.JS_UNDEFINED, 1, &argv);
    c.freeValue(ctx, r);
    c.freeValue(ctx, err);
}

// ── Tests ────────────────────────────────────────────────────────────

test "slot pool acquire and release symmetry" {
    init();
    const before = free_len;
    const s = acquireSlot().?;
    try std.testing.expectEqual(before - 1, free_len);
    const g0 = gens[s];
    releaseSlot(s);
    try std.testing.expectEqual(before, free_len);
    try std.testing.expect(gens[s] != g0);
}

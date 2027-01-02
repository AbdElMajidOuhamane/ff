const std = @import("std");
const xev = @import("xev");
const c = @import("../c.zig").c;
const engine = @import("../engine/engine.zig");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");
const safe_open = @import("../security/safe_open.zig");
const tls_client = @import("tls_client.zig");
const gpa = std.heap.smp_allocator;

const MAX_CA_FILE_BYTES: usize = 4 * 1024 * 1024;

pub const MAX_TCP = 128;
pub const RBUF_SIZE = 16 * 1024;
pub const WBUF_SIZE = 16 * 1024;

pub const TcpSlotState = enum(u8) {
    free = 0,
    connecting = 1,
    connected = 2,
    closed = 3,
};

pub var states: [MAX_TCP]TcpSlotState = @splat(.free);
pub var gens: [MAX_TCP]u16 = @splat(1);
pub var fds: [MAX_TCP]xev.TCP = undefined;
pub var connect_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var read_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var write_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var close_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var read_cancel_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var write_cancel_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var connect_cancel_comps: [MAX_TCP]xev.Completion = @splat(.{});
pub var read_bufs: [MAX_TCP][RBUF_SIZE]u8 = undefined;
pub var write_bufs: [MAX_TCP][WBUF_SIZE]u8 = undefined;

pub var connect_resolves: [MAX_TCP]?c.Value = @splat(null);
pub var connect_rejects: [MAX_TCP]?c.Value = @splat(null);
pub var read_resolves: [MAX_TCP]?c.Value = @splat(null);
pub var read_rejects: [MAX_TCP]?c.Value = @splat(null);
pub var write_resolves: [MAX_TCP]?c.Value = @splat(null);
pub var write_rejects: [MAX_TCP]?c.Value = @splat(null);
pub var slot_ctx: [MAX_TCP]?*c.Context = @splat(null);

var tls_states: [MAX_TCP]?*tls_client.TlsState = @splat(null);
var tls_handshaking: [MAX_TCP]bool = @splat(false);
var tls_upgrade_resolves: [MAX_TCP]?c.Value = @splat(null);
var tls_upgrade_rejects: [MAX_TCP]?c.Value = @splat(null);
var tls_sock_objs: [MAX_TCP]?c.Value = @splat(null);
var tls_pending_write_len: [MAX_TCP]usize = @splat(0);
var tls_host_bufs: [MAX_TCP][256]u8 = undefined;
var tls_host_lens: [MAX_TCP]usize = @splat(0);
var peer_ports: [MAX_TCP]u16 = @splat(0);
var tls_read_armed: [MAX_TCP]bool = @splat(false);
var tls_write_armed: [MAX_TCP]bool = @splat(false);

var tcp_class_id: c.ClassID = 0;

/// Completion userdata: slot number plus the generation it was armed for.
/// A completion that fires after its slot was closed and reused is discarded
/// instead of consuming the new owner's promise resolvers. udp_native.zig
/// uses the same fencing for the same reason.
const SlotCtx = extern struct {
    slot: u16,
    gen: u16,
};

var slot_ud: [MAX_TCP]SlotCtx = undefined;

/// Resolve completion userdata to a live slot, or null when stale.
inline fn completionSlot(ud: ?*anyopaque) ?usize {
    const ptr = ud orelse return null;
    const ctx_ptr: *const SlotCtx = @ptrCast(@alignCast(ptr));
    const slot: usize = ctx_ptr.slot;
    if (slot >= MAX_TCP) return null;
    if (ctx_ptr.gen != gens[slot]) return null;
    return slot;
}

inline fn packHandle(slot: u16, gen: u16) ?*anyopaque {
    const raw = (@as(usize, gen) << 16) | @as(usize, slot);
    return @ptrFromInt(raw + 1);
}

inline fn unpackHandle(ptr: ?*anyopaque) struct { slot: u16, gen: u16 } {
    const raw = @intFromPtr(ptr) - 1;
    return .{
        .slot = @truncate(raw),
        .gen = @truncate(raw >> 16),
    };
}

fn liveSlot(ctx: ?*c.Context, this_val: c.Value) ?usize {
    const ptr = c.getOpaque2(ctx, this_val, tcp_class_id) orelse return null;
    const h = unpackHandle(ptr);
    const slot = h.slot;
    if (slot >= MAX_TCP) return null;
    if (states[slot] == .free) return null;
    if (gens[slot] != h.gen) return null;
    return slot;
}

fn rejectSlotPair(ctx: ?*c.Context, res_slot: *?c.Value, rej_slot: *?c.Value, msg: []const u8) void {
    const res_fn = res_slot.*;
    const rej_fn = rej_slot.*;
    res_slot.* = null;
    rej_slot.* = null;
    if (rej_fn) |rf| {
        defer c.freeValue(ctx, rf);
        const err_str = c.newStringLen(ctx, msg.ptr, @intCast(msg.len));
        var argv = [_]c.Value{err_str};
        const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
        if (c.isException(ret) != 0) {
            c.freeValue(ctx, c.getException(ctx));
        } else {
            c.freeValue(ctx, ret);
        }
        c.freeValue(ctx, err_str);
    }
    if (res_fn) |res| c.freeValue(ctx, res);
}

fn failTlsSlot(slot: usize, msg: []const u8) void {
    const ctx = slot_ctx[slot] orelse return;
    const sock_obj = tls_sock_objs[slot];
    const was_handshaking = tls_handshaking[slot];
    tls_sock_objs[slot] = null;
    tls_handshaking[slot] = false;
    tls_pending_write_len[slot] = 0;
    // Reject pending promises BEFORE freeing sock_obj: freeing an unreturned
    // sock_obj invokes tcpFinalizer -> cleanupSlotImpl(from_finalizer=true),
    // which would drop tls_upgrade_rejects without calling it.
    rejectSlotPair(ctx, &tls_upgrade_resolves[slot], &tls_upgrade_rejects[slot], msg);
    rejectSlotPair(ctx, &read_resolves[slot], &read_rejects[slot], msg);
    rejectSlotPair(ctx, &write_resolves[slot], &write_rejects[slot], msg);
    if (sock_obj) |so| c.freeValue(ctx, so);
    if (was_handshaking and states[slot] != .free) {
        cleanupSlotImpl(ctx, null, slot, false);
    }
}

fn tlsErrorMessage(code: c_int) []const u8 {
    return switch (code) {
        tls_client.ERR_X509_EXPIRED => "TLS certificate expired",
        tls_client.ERR_X509_BAD_SERVER_NAME => "TLS certificate hostname/IP mismatch",
        tls_client.ERR_X509_NOT_TRUSTED => "TLS certificate not trusted",
        tls_client.ERR_UNSUPPORTED_VERSION => "TLS unsupported protocol version",
        else => "TLS handshake/transport failed",
    };
}

fn pumpTls(slot: usize, l: *xev.Loop) void {
    const st = tls_states[slot] orelse return;
    const ctx = slot_ctx[slot] orelse return;

    const err_code = tls_client.lastError(st);
    if (err_code != tls_client.ERR_NONE) {
        failTlsSlot(slot, tlsErrorMessage(err_code));
        return;
    }

    if (tls_handshaking[slot] and tls_client.handshakeDone(st)) {
        tls_handshaking[slot] = false;
        const res_fn = tls_upgrade_resolves[slot];
        const rej_fn = tls_upgrade_rejects[slot];
        const sock_obj = tls_sock_objs[slot];
        tls_upgrade_resolves[slot] = null;
        tls_upgrade_rejects[slot] = null;
        tls_sock_objs[slot] = null;
        if (res_fn) |rf| {
            defer c.freeValue(ctx, rf);
            const arg = sock_obj orelse c.JS_UNDEFINED;
            var argv = [_]c.Value{arg};
            const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
            if (c.isException(ret) != 0) {
                c.freeValue(ctx, c.getException(ctx));
            } else {
                c.freeValue(ctx, ret);
            }
        }
        if (sock_obj) |so| c.freeValue(ctx, so);
        if (rej_fn) |rej| c.freeValue(ctx, rej);
    }

    if (states[slot] != .connected) return;
    if (tls_states[slot] == null) return;

    if (!tls_handshaking[slot]) {
        if (read_resolves[slot] != null) {
            const app = tls_client.recvAppReady(st);
            if (app.len > 0) {
                const res_fn = read_resolves[slot];
                const rej_fn = read_rejects[slot];
                read_resolves[slot] = null;
                read_rejects[slot] = null;
                const u8_arr = c.newUint8ArrayCopy(ctx, app.ptr, app.len);
                tls_client.recvAppAck(st, app.len);
                if (res_fn) |rf| {
                    defer c.freeValue(ctx, rf);
                    var argv = [_]c.Value{u8_arr};
                    const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
                    if (c.isException(ret) != 0) {
                        c.freeValue(ctx, c.getException(ctx));
                    } else {
                        c.freeValue(ctx, ret);
                    }
                }
                c.freeValue(ctx, u8_arr);
                if (rej_fn) |rej| c.freeValue(ctx, rej);
            } else if ((tls_client.curState(st) & tls_client.ST_CLOSED) != 0) {
                const res_fn = read_resolves[slot];
                const rej_fn = read_rejects[slot];
                read_resolves[slot] = null;
                read_rejects[slot] = null;
                if (res_fn) |rf| {
                    defer c.freeValue(ctx, rf);
                    var argv = [_]c.Value{c.JS_NULL};
                    const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
                    if (c.isException(ret) != 0) {
                        c.freeValue(ctx, c.getException(ctx));
                    } else {
                        c.freeValue(ctx, ret);
                    }
                }
                if (rej_fn) |rej| c.freeValue(ctx, rej);
            }
        }
        if (states[slot] != .connected or tls_states[slot] == null) return;

        if (write_resolves[slot] != null and tls_pending_write_len[slot] > 0 and
            !tls_write_armed[slot] and tls_client.sendRecReady(st).len == 0)
        {
            const res_fn = write_resolves[slot];
            const rej_fn = write_rejects[slot];
            const n = tls_pending_write_len[slot];
            write_resolves[slot] = null;
            write_rejects[slot] = null;
            tls_pending_write_len[slot] = 0;
            if (res_fn) |rf| {
                defer c.freeValue(ctx, rf);
                var argv = [_]c.Value{c.newInt32(ctx, @intCast(n))};
                const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
                if (c.isException(ret) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    c.freeValue(ctx, ret);
                }
            }
            if (rej_fn) |rej| c.freeValue(ctx, rej);
        }
    }

    if (states[slot] != .connected or tls_states[slot] == null) return;

    if (!tls_write_armed[slot]) {
        const out = tls_client.sendRecReady(st);
        if (out.len > 0) {
            tls_write_armed[slot] = true;
            slot_ud[slot] = .{ .slot = @intCast(slot), .gen = gens[slot] };
            fds[slot].write(l, &write_comps[slot], .{ .slice = out }, anyopaque, &slot_ud[slot], onTlsWrite);
        }
    }

    if (!tls_read_armed[slot] and (tls_handshaking[slot] or read_resolves[slot] != null)) {
        const space = tls_client.recvRecSpace(st);
        if (space.len > 0) {
            tls_read_armed[slot] = true;
            slot_ud[slot] = .{ .slot = @intCast(slot), .gen = gens[slot] };
            fds[slot].read(l, &read_comps[slot], .{ .slice = space }, anyopaque, &slot_ud[slot], onTlsRead);
        }
    }
}

fn onTlsRead(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    tcp: xev.TCP,
    buf: xev.ReadBuffer,
    r: xev.ReadError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = tcp;
    _ = buf;
    const slot = completionSlot(ud) orelse return .disarm;
    tls_read_armed[slot] = false;
    const st = tls_states[slot] orelse return .disarm;
    const n = r catch |err| {
        var err_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "TLS read failed: {s}", .{@errorName(err)}) catch "TLS read failed";
        failTlsSlot(slot, msg);
        return .disarm;
    };
    if (n == 0) {
        if (tls_handshaking[slot]) {
            failTlsSlot(slot, "TLS connection closed during handshake");
        } else {
            const ctx = slot_ctx[slot] orelse return .disarm;
            const res_fn = read_resolves[slot];
            const rej_fn = read_rejects[slot];
            read_resolves[slot] = null;
            read_rejects[slot] = null;
            if (res_fn) |rf| {
                defer c.freeValue(ctx, rf);
                var argv = [_]c.Value{c.JS_NULL};
                const ret = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
                if (c.isException(ret) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    c.freeValue(ctx, ret);
                }
            }
            if (rej_fn) |rej| c.freeValue(ctx, rej);
        }
        return .disarm;
    }
    tls_client.recvRecAck(st, n);
    pumpTls(slot, l);
    return .disarm;
}

fn onTlsWrite(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    tcp: xev.TCP,
    buf: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = tcp;
    _ = buf;
    const slot = completionSlot(ud) orelse return .disarm;
    tls_write_armed[slot] = false;
    const st = tls_states[slot] orelse return .disarm;
    const n = r catch |err| {
        var err_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "TLS write failed: {s}", .{@errorName(err)}) catch "TLS write failed";
        failTlsSlot(slot, msg);
        return .disarm;
    };
    tls_client.sendRecAck(st, n);
    pumpTls(slot, l);
    return .disarm;
}

fn onConnect(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    tcp: xev.TCP,
    r: xev.ConnectError!void,
) xev.CallbackAction {
    _ = comp;
    _ = tcp;
    const slot = completionSlot(ud) orelse return .disarm;
    std.debug.assert(slot < MAX_TCP);
    std.debug.assert(states[slot] == .connecting);
    const ctx = slot_ctx[slot] orelse return .disarm;
    const res_fn = connect_resolves[slot];
    const rej_fn = connect_rejects[slot];
    connect_resolves[slot] = null;
    connect_rejects[slot] = null;

    r catch |err| {
        if (tls_states[slot]) |st| {
            tls_client.deinitState(st);
            gpa.destroy(st);
            tls_states[slot] = null;
        }
        tls_handshaking[slot] = false;
        _ = std.c.close(fds[slot].fd);
        states[slot] = .free;
        gens[slot] +%= 1;
        slot_ctx[slot] = null;

        if (rej_fn) |rf| {
            defer c.freeValue(ctx, rf);
            var err_buf: [96]u8 = undefined;
            const err_msg = std.fmt.bufPrint(&err_buf, "connect failed: {s}", .{@errorName(err)}) catch "connect failed";
            const err_str = c.newStringLen(ctx, err_msg.ptr, @intCast(err_msg.len));
            var argv = [_]c.Value{err_str};
            _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
            c.freeValue(ctx, err_str);
        }
        if (res_fn) |res| c.freeValue(ctx, res);
        return .disarm;
    };

    states[slot] = .connected;
    const sock_obj = c.newObjectClass(ctx, tcp_class_id);
    _ = c.setOpaque(sock_obj, packHandle(@intCast(slot), gens[slot]));

    if (tls_states[slot] != null) {
        tls_handshaking[slot] = true;
        tls_upgrade_resolves[slot] = res_fn;
        tls_upgrade_rejects[slot] = rej_fn;
        tls_sock_objs[slot] = sock_obj;
        pumpTls(slot, l);
        return .disarm;
    }

    if (res_fn) |rf| {
        defer c.freeValue(ctx, rf);
        var argv = [_]c.Value{sock_obj};
        _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
    }
    c.freeValue(ctx, sock_obj);
    if (rej_fn) |rej| c.freeValue(ctx, rej);
    return .disarm;
}

fn onRead(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    tcp: xev.TCP,
    buf: xev.ReadBuffer,
    r: xev.ReadError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = l;
    _ = tcp;
    _ = buf;
    const slot = completionSlot(ud) orelse return .disarm;
    std.debug.assert(slot < MAX_TCP);
    std.debug.assert(states[slot] != .free);
    const ctx = slot_ctx[slot] orelse return .disarm;
    const res_fn = read_resolves[slot];
    const rej_fn = read_rejects[slot];
    read_resolves[slot] = null;
    read_rejects[slot] = null;

    const n = r catch |err| {
        if (rej_fn) |rf| {
            defer c.freeValue(ctx, rf);
            var err_buf: [96]u8 = undefined;
            const err_msg = std.fmt.bufPrint(&err_buf, "read failed: {s}", .{@errorName(err)}) catch "read failed";
            const err_str = c.newStringLen(ctx, err_msg.ptr, @intCast(err_msg.len));
            var argv = [_]c.Value{err_str};
            _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
            c.freeValue(ctx, err_str);
        }
        if (res_fn) |res| c.freeValue(ctx, res);
        return .disarm;
    };

    if (res_fn) |rf| {
        defer c.freeValue(ctx, rf);
        if (n == 0) {
            var argv = [_]c.Value{c.JS_NULL};
            _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
        } else {
            const u8_arr = c.newUint8ArrayCopy(ctx, read_bufs[slot][0..n].ptr, n);
            var argv = [_]c.Value{u8_arr};
            _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
            c.freeValue(ctx, u8_arr);
        }
    }
    if (rej_fn) |rej| c.freeValue(ctx, rej);
    return .disarm;
}

fn onWrite(
    ud: ?*anyopaque,
    l: *xev.Loop,
    comp: *xev.Completion,
    tcp: xev.TCP,
    buf: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    _ = comp;
    _ = l;
    _ = tcp;
    _ = buf;
    const slot = completionSlot(ud) orelse return .disarm;
    std.debug.assert(slot < MAX_TCP);
    std.debug.assert(states[slot] != .free);
    const ctx = slot_ctx[slot] orelse return .disarm;
    const res_fn = write_resolves[slot];
    const rej_fn = write_rejects[slot];
    write_resolves[slot] = null;
    write_rejects[slot] = null;

    const n = r catch |err| {
        if (rej_fn) |rf| {
            defer c.freeValue(ctx, rf);
            var err_buf: [96]u8 = undefined;
            const err_msg = std.fmt.bufPrint(&err_buf, "write failed: {s}", .{@errorName(err)}) catch "write failed";
            const err_str = c.newStringLen(ctx, err_msg.ptr, @intCast(err_msg.len));
            var argv = [_]c.Value{err_str};
            _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
            c.freeValue(ctx, err_str);
        }
        if (res_fn) |res| c.freeValue(ctx, res);
        return .disarm;
    };

    if (res_fn) |rf| {
        defer c.freeValue(ctx, rf);
        var argv = [_]c.Value{c.newInt32(ctx, @intCast(n))};
        _ = c.call(ctx, rf, c.JS_UNDEFINED, 1, &argv);
    }
    if (rej_fn) |rej| c.freeValue(ctx, rej);
    return .disarm;
}

fn socketReadCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const slot = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "socket not connected or invalid");
    if (states[slot] != .connected) return c.throwTypeError(ctx, "socket not connected");
    const peer_host = tls_host_bufs[slot][0..tls_host_lens[slot]];
    if (perm.global().checkNet(peer_host, peer_ports[slot]) == .denied) {
        return deny.throw(ctx, "tcp.read", .net, peer_host);
    }

    // Fix 3: Reject concurrent read to avoid dropping previous promises
    if (read_resolves[slot] != null or tls_handshaking[slot]) {
        return c.throwTypeError(ctx, "concurrent read or TLS handshake already in progress");
    }

    const loop_ptr = engine.getEventLoop() orelse return c.throwTypeError(ctx, "no event loop");

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) return promise;

    read_resolves[slot] = resolving_funcs[0];
    read_rejects[slot] = resolving_funcs[1];
    slot_ctx[slot] = ctx;
    slot_ud[slot] = .{ .slot = @intCast(slot), .gen = gens[slot] };

    if (tls_states[slot] != null) {
        pumpTls(slot, &loop_ptr.loop);
        return promise;
    }

    fds[slot].read(&loop_ptr.loop, &read_comps[slot], .{ .slice = read_bufs[slot][0..] }, anyopaque, &slot_ud[slot], onRead);
    return promise;
}

fn socketWriteCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_UNDEFINED;
    const initial_slot = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "socket not connected or invalid");
    if (states[initial_slot] != .connected) return c.throwTypeError(ctx, "socket not connected");
    if (write_resolves[initial_slot] != null) return c.throwTypeError(ctx, "concurrent write already in progress");

    var slice: []const u8 = undefined;
    var u8_len: usize = 0;
    var cstr_to_free: ?[*c]const u8 = null;
    defer if (cstr_to_free) |cs| c.freeCString(ctx, cs);

    if (c.getUint8Array(ctx, &u8_len, argv[0])) |u8_ptr| {
        if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
        slice = u8_ptr[0..u8_len];
    } else {
        if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
        var str_len: usize = 0;
        const cstr = c.toCStringLen(ctx, &str_len, argv[0]) orelse return c.JS_EXCEPTION;
        cstr_to_free = cstr;
        slice = cstr[0..str_len];
    }

    // Re-validate handle and state after argument coercion in case toString()
    // closed or recycled this socket slot or revoked net permission.
    const slot = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "socket not connected or invalid");
    if (states[slot] != .connected) return c.throwTypeError(ctx, "socket not connected");
    const peer_host = tls_host_bufs[slot][0..tls_host_lens[slot]];
    if (perm.global().checkNet(peer_host, peer_ports[slot]) == .denied) {
        return deny.throw(ctx, "tcp.write", .net, peer_host);
    }
    if (write_resolves[slot] != null or tls_handshaking[slot]) return c.throwTypeError(ctx, "concurrent write or TLS handshake already in progress");
    const loop_ptr = engine.getEventLoop() orelse return c.throwTypeError(ctx, "no event loop");

    if (slice.len > write_bufs[slot].len) {
        return c.throwTypeError(ctx, "write payload exceeds buffer size (16KB)");
    }

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) return promise;

    if (tls_states[slot]) |st| {
        const fed = tls_client.sendAppFeed(st, slice);
        tls_client.flush(st);
        if (fed < slice.len) {
            c.freeValue(ctx, resolving_funcs[0]);
            c.freeValue(ctx, resolving_funcs[1]);
            c.freeValue(ctx, promise);
            return c.throwTypeError(ctx, "TLS send buffer full");
        }
        write_resolves[slot] = resolving_funcs[0];
        write_rejects[slot] = resolving_funcs[1];
        tls_pending_write_len[slot] = fed;
        slot_ctx[slot] = ctx;
        pumpTls(slot, &loop_ptr.loop);
        return promise;
    }

    @memcpy(write_bufs[slot][0..slice.len], slice);

    write_resolves[slot] = resolving_funcs[0];
    write_rejects[slot] = resolving_funcs[1];
    slot_ctx[slot] = ctx;
    slot_ud[slot] = .{ .slot = @intCast(slot), .gen = gens[slot] };

    // Fix 4: Use xev write completions for correctness under backpressure
    fds[slot].write(&loop_ptr.loop, &write_comps[slot], .{ .slice = write_bufs[slot][0..slice.len] }, anyopaque, &slot_ud[slot], onWrite);
    return promise;
}

fn cleanupSlotImpl(ctx: ?*c.Context, rt: ?*c.Runtime, slot: usize, from_finalizer: bool) void {
    if (slot >= MAX_TCP or states[slot] == .free) return;

    // Settle or release pending connect/read/write promise handles.
    // Never invoke JS callbacks during GC finalization.
    const pending_pairs = [_]struct { res: *?c.Value, rej: *?c.Value }{
        .{ .res = &connect_resolves[slot], .rej = &connect_rejects[slot] },
        .{ .res = &tls_upgrade_resolves[slot], .rej = &tls_upgrade_rejects[slot] },
        .{ .res = &read_resolves[slot], .rej = &read_rejects[slot] },
        .{ .res = &write_resolves[slot], .rej = &write_rejects[slot] },
    };
    for (pending_pairs) |pair| {
        if (pair.res.*) |rf| {
            if (from_finalizer) {
                if (rt) |r| c.freeValueRT(r, rf);
            } else {
                c.freeValue(ctx, rf);
            }
            pair.res.* = null;
        }
        if (pair.rej.*) |rej| {
            if (from_finalizer) {
                if (rt) |r| c.freeValueRT(r, rej);
            } else {
                defer c.freeValue(ctx, rej);
                const err_str = c.newStringLen(ctx, "socket closed", 13);
                var argv = [_]c.Value{err_str};
                const ret = c.call(ctx, rej, c.JS_UNDEFINED, 1, &argv);
                if (c.isException(ret) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    c.freeValue(ctx, ret);
                }
                c.freeValue(ctx, err_str);
            }
            pair.rej.* = null;
        }
    }

    // Fix: Cancel read, write, and connect watchers before close.
    // Cancel only completions that are actually active, and reuse a cancel
    // completion only while it is dead: overwriting one that is still in the
    // loop's intrusive queue corrupts that queue.
    if (engine.getEventLoop()) |loop_ptr| {
        if (read_comps[slot].state() == .active and read_cancel_comps[slot].state() == .dead) {
            read_cancel_comps[slot] = .{
                .op = .{ .cancel = .{ .c = &read_comps[slot] } },
            };
            loop_ptr.loop.add(&read_cancel_comps[slot]);
        }

        if (write_comps[slot].state() == .active and write_cancel_comps[slot].state() == .dead) {
            write_cancel_comps[slot] = .{
                .op = .{ .cancel = .{ .c = &write_comps[slot] } },
            };
            loop_ptr.loop.add(&write_cancel_comps[slot]);
        }

        if (connect_comps[slot].state() == .active and connect_cancel_comps[slot].state() == .dead) {
            connect_cancel_comps[slot] = .{
                .op = .{ .cancel = .{ .c = &connect_comps[slot] } },
            };
            loop_ptr.loop.add(&connect_cancel_comps[slot]);
        }
    }

    if (tls_sock_objs[slot]) |so| {
        if (from_finalizer) {
            if (rt) |r| c.freeValueRT(r, so);
        } else {
            c.freeValue(ctx, so);
        }
        tls_sock_objs[slot] = null;
    }
    if (tls_states[slot]) |st| {
        tls_client.deinitState(st);
        gpa.destroy(st);
        tls_states[slot] = null;
    }
    tls_handshaking[slot] = false;
    tls_pending_write_len[slot] = 0;
    tls_read_armed[slot] = false;
    tls_write_armed[slot] = false;
    tls_host_lens[slot] = 0;

    _ = std.c.close(fds[slot].fd);
    states[slot] = .free;
    gens[slot] +%= 1;
    slot_ctx[slot] = null;
}

fn socketCloseCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const slot = liveSlot(ctx, this_val) orelse return c.JS_UNDEFINED;
    cleanupSlotImpl(ctx, null, slot, false);
    return c.JS_UNDEFINED;
}

fn tcpFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const opaque_ptr = c.getOpaque(val, tcp_class_id);
    if (opaque_ptr) |ptr| {
        const h = unpackHandle(ptr);
        const slot = h.slot;
        if (slot < MAX_TCP and gens[slot] == h.gen and states[slot] != .free) {
            cleanupSlotImpl(null, rt, slot, true);
        }
    }
}

const TlsOptions = struct {
    use_tls: bool = false,
    reject_unauthorized: bool = true,
    server_name: ?[]u8 = null,
    ca_pem: ?[]u8 = null,
    perm_denied_path: ?[]u8 = null,
    failed: bool = false,

    fn deinit(self: *TlsOptions) void {
        if (self.server_name) |s| gpa.free(s);
        if (self.ca_pem) |s| gpa.free(s);
        if (self.perm_denied_path) |s| gpa.free(s);
        self.* = .{};
    }
};

fn parseTlsOptions(ctx: ?*c.Context, opts_val: c.Value, default_tls: bool) TlsOptions {
    var out: TlsOptions = .{ .use_tls = default_tls };
    if (c.isObject(opts_val) == 0 or c.isNull(opts_val) != 0) return out;

    if (!default_tls) {
        const tv = c.getPropertyStr(ctx, opts_val, "tls");
        defer c.freeValue(ctx, tv);
        if (c.isException(tv) != 0) {
            out.failed = true;
            return out;
        }
        if (c.isUndefined(tv) == 0) out.use_tls = c.toBool(ctx, tv) != 0;
    }

    const rv = c.getPropertyStr(ctx, opts_val, "rejectUnauthorized");
    defer c.freeValue(ctx, rv);
    if (c.isException(rv) != 0) {
        out.failed = true;
        return out;
    }
    if (c.isUndefined(rv) == 0) out.reject_unauthorized = c.toBool(ctx, rv) != 0;

    const sv = c.getPropertyStr(ctx, opts_val, "serverName");
    defer c.freeValue(ctx, sv);
    if (c.isException(sv) != 0) {
        out.failed = true;
        return out;
    }
    if (c.isUndefined(sv) == 0 and c.isNull(sv) == 0) {
        var slen: usize = 0;
        const scs = c.toCStringLen(ctx, &slen, sv) orelse {
            out.failed = true;
            return out;
        };
        defer c.freeCString(ctx, scs);
        const raw_name = scs[0..slen];
        const clean_name = if (raw_name.len >= 2 and raw_name[0] == '[' and raw_name[raw_name.len - 1] == ']')
            raw_name[1 .. raw_name.len - 1]
        else
            raw_name;
        if (out.reject_unauthorized and clean_name.len == 0) {
            _ = c.throwTypeError(ctx, "invalid serverName");
            out.failed = true;
            return out;
        }
        out.server_name = gpa.dupe(u8, raw_name) catch {
            out.failed = true;
            return out;
        };
    }

    const cv = c.getPropertyStr(ctx, opts_val, "ca");
    defer c.freeValue(ctx, cv);
    if (c.isException(cv) != 0) {
        out.failed = true;
        return out;
    }
    if (c.isUndefined(cv) == 0 and c.isNull(cv) == 0) {
        var clen: usize = 0;
        const ccs = c.toCStringLen(ctx, &clen, cv) orelse {
            out.failed = true;
            return out;
        };
        defer c.freeCString(ctx, ccs);
        const ca_str = ccs[0..clen];
        if (std.mem.indexOf(u8, ca_str, "-----BEGIN") != null) {
            out.ca_pem = gpa.dupe(u8, ca_str) catch {
                out.failed = true;
                return out;
            };
        } else {
            var canon_buf: [perm.max_path]u8 = undefined;
            const canon = perm.canonicalizeInput(ca_str, &canon_buf) catch {
                _ = c.throwTypeError(ctx, "invalid TLS CA file path");
                out.failed = true;
                return out;
            };
            if (perm.global().checkPathCanon(.read, canon) == .denied) {
                out.perm_denied_path = gpa.dupe(u8, ca_str) catch null;
                out.failed = true;
                return out;
            }
            out.ca_pem = safe_open.readFileCanon(gpa, canon, MAX_CA_FILE_BYTES) catch {
                _ = c.throwTypeError(ctx, "failed to read TLS CA file");
                out.failed = true;
                return out;
            };
        }
    }
    return out;
}

fn throwTlsInitErr(ctx: ?*c.Context, err: anyerror) c.Value {
    var buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "TLS init failed: {s}", .{@errorName(err)}) catch "TLS init failed";
    if (msg.len < buf.len) {
        buf[msg.len] = 0;
        return c.throwTypeError(ctx, @ptrCast(&buf));
    }
    return c.throwTypeError(ctx, "TLS init failed");
}

fn socketStartTlsCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var opts: TlsOptions = if (argc >= 1) parseTlsOptions(ctx, argv[0], true) else .{ .use_tls = true };
    defer opts.deinit();
    if (opts.failed) {
        if (opts.perm_denied_path) |p| return deny.throw(ctx, "socket.startTls", .read, p);
        return c.JS_EXCEPTION;
    }

    const slot = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "socket not connected or invalid");
    if (states[slot] != .connected) return c.throwTypeError(ctx, "socket not connected");
    const peer_host = tls_host_bufs[slot][0..tls_host_lens[slot]];
    if (perm.global().checkNet(peer_host, peer_ports[slot]) == .denied) {
        return deny.throw(ctx, "socket.startTls", .net, peer_host);
    }
    if (tls_states[slot] != null or tls_handshaking[slot]) return c.throwTypeError(ctx, "TLS already enabled on socket");
    if (read_resolves[slot] != null or write_resolves[slot] != null) {
        return c.throwTypeError(ctx, "cannot startTls while read/write is pending");
    }

    const server_name = opts.server_name orelse tls_host_bufs[slot][0..tls_host_lens[slot]];
    const st = gpa.create(tls_client.TlsState) catch return c.throwOutOfMemory(ctx);
    st.* = .{};
    tls_client.initCustomState(st, server_name, opts.ca_pem, opts.reject_unauthorized) catch |err| {
        gpa.destroy(st);
        return throwTlsInitErr(ctx, err);
    };

    const loop_ptr = engine.getEventLoop() orelse {
        tls_client.deinitState(st);
        gpa.destroy(st);
        return c.throwTypeError(ctx, "no event loop");
    };

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) {
        tls_client.deinitState(st);
        gpa.destroy(st);
        return promise;
    }

    tls_states[slot] = st;
    tls_handshaking[slot] = true;
    tls_upgrade_resolves[slot] = resolving_funcs[0];
    tls_upgrade_rejects[slot] = resolving_funcs[1];
    tls_sock_objs[slot] = c.dupValue(ctx, this_val);
    slot_ctx[slot] = ctx;
    pumpTls(slot, &loop_ptr.loop);
    return promise;
}

fn tcpConnectCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (argc < 2 or c.isString(argv[0]) == 0 or c.isNumber(argv[1]) == 0) {
        return c.throwTypeError(ctx, "tcp.connect requires (hostname, port, options?)");
    }

    var h_len: usize = 0;
    const h_cstr = c.toCStringLen(ctx, &h_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, h_cstr);
    const raw_host = h_cstr[0..h_len];
    const host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;

    var port_int: i32 = 0;
    if (c.toInt32(ctx, &port_int, argv[1]) != 0) return c.JS_EXCEPTION;
    if (port_int < 1 or port_int > 65535) {
        return c.throwTypeError(ctx, "port out of range (1..65535)");
    }
    const port: u16 = @intCast(port_int);

    // Parse all options BEFORE allocating/mutating any socket slot.
    var opts: TlsOptions = if (argc >= 3) parseTlsOptions(ctx, argv[2], false) else .{};
    defer opts.deinit();
    if (opts.failed) {
        if (opts.perm_denied_path) |p| return deny.throw(ctx, "tcp.connect", .read, p);
        return c.JS_EXCEPTION;
    }

    if (perm.global().checkNet(host, port) == .denied) {
        var detail_buf: [64]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ host, port }) catch "net";
        return deny.throw(ctx, "tcp.connect", .net, detail);
    }

    const addr = perm.global().resolveAndCheckHost(host, port) catch |err| {
        if (err == error.PermissionDenied) {
            var detail_buf: [64]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ host, port }) catch "net";
            return deny.throw(ctx, "tcp.connect", .net, detail);
        }
        return c.throwTypeError(ctx, "failed to resolve host for tcp.connect");
    };

    const loop_ptr = engine.getEventLoop() orelse return c.throwTypeError(ctx, "no event loop");

    var target_slot: ?usize = null;
    for (0..MAX_TCP) |i| {
        if (states[i] == .free) {
            target_slot = i;
            break;
        }
    }
    const slot = target_slot orelse return c.throwTypeError(ctx, "max TCP connections exceeded (128)");

    var tls_st: ?*tls_client.TlsState = null;
    if (opts.use_tls) {
        const sname = opts.server_name orelse host;
        const st = gpa.create(tls_client.TlsState) catch return c.throwOutOfMemory(ctx);
        st.* = .{};
        tls_client.initCustomState(st, sname, opts.ca_pem, opts.reject_unauthorized) catch |err| {
            gpa.destroy(st);
            return throwTlsInitErr(ctx, err);
        };
        tls_st = st;
    }

    const tcp_sock = xev.TCP.init(addr) catch {
        if (tls_st) |st| {
            tls_client.deinitState(st);
            gpa.destroy(st);
        }
        return c.throwTypeError(ctx, "failed to create TCP socket");
    };

    fds[slot] = tcp_sock;
    states[slot] = .connecting;
    tls_states[slot] = tls_st;
    tls_handshaking[slot] = false;
    tls_read_armed[slot] = false;
    tls_write_armed[slot] = false;
    tls_pending_write_len[slot] = 0;
    const copy_len = @min(host.len, tls_host_bufs[slot].len);
    @memcpy(tls_host_bufs[slot][0..copy_len], host[0..copy_len]);
    tls_host_lens[slot] = copy_len;
    peer_ports[slot] = port;
    slot_ctx[slot] = ctx;
    slot_ud[slot] = .{ .slot = @intCast(slot), .gen = gens[slot] };

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) {
        if (tls_states[slot]) |st| {
            tls_client.deinitState(st);
            gpa.destroy(st);
            tls_states[slot] = null;
        }
        _ = std.c.close(tcp_sock.fd);
        states[slot] = .free;
        return promise;
    }

    connect_resolves[slot] = resolving_funcs[0];
    connect_rejects[slot] = resolving_funcs[1];

    tcp_sock.connect(&loop_ptr.loop, &connect_comps[slot], addr, anyopaque, &slot_ud[slot], onConnect);
    return promise;
}

pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    if (tcp_class_id == 0) {
        _ = c.newClassID(rt, &tcp_class_id);
        const class_def: c.ClassDef = .{
            .class_name = "Socket",
            .finalizer = tcpFinalizer,
            .gc_mark = null,
            .call = null,
            .exotic = null,
        };
        _ = c.newClass(rt, tcp_class_id, &class_def);
    }

    const proto = c.newObject(ctx);
    defer c.freeValue(ctx, proto);

    const read_fn = c.newCFunction(ctx, socketReadCallback, "read", 0);
    _ = c.definePropertyValueStr(ctx, proto, "read", read_fn, c.PROP_C_W_E);
    const write_fn = c.newCFunction(ctx, socketWriteCallback, "write", 1);
    _ = c.definePropertyValueStr(ctx, proto, "write", write_fn, c.PROP_C_W_E);
    const close_fn = c.newCFunction(ctx, socketCloseCallback, "close", 0);
    _ = c.definePropertyValueStr(ctx, proto, "close", close_fn, c.PROP_C_W_E);
    const start_tls_fn = c.newCFunction(ctx, socketStartTlsCallback, "startTls", 1);
    _ = c.definePropertyValueStr(ctx, proto, "startTls", start_tls_fn, c.PROP_C_W_E);

    c.setClassProto(ctx, tcp_class_id, c.dupValue(ctx, proto));

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const tcp_obj = c.newObject(ctx);
    const connect_fn = c.newCFunction(ctx, tcpConnectCallback, "connect", 3);
    _ = c.definePropertyValueStr(ctx, tcp_obj, "connect", connect_fn, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "tcp", tcp_obj, c.PROP_C_W_E);
}

//! WinterTC / HTML MessageChannel and MessagePort.
//! Supports entangled port pairs, queued delivery before start(), implicit
//! start() on onmessage setter, EventTarget listener API, close(),
//! structured clone via worker/serialize.zig, ArrayBuffer transfer (detach),
//! and MessagePort transfer (delivered via MessageEvent.ports).

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const web_events = @import("web_events.zig");
const serialize = @import("../worker/serialize.zig");

const gpa = std.heap.smp_allocator;

pub const MAX_PORTS: usize = 512;
pub const MAX_PORT_QUEUE: usize = 64;
pub const MAX_TRANSFERS: usize = 64;

const PortState = enum(u8) {
    free = 0,
    open = 1,
    closed = 2,
};

const QueuedMsg = struct {
    payload: []u8,
    ports: []u16,
    port_gens: []u32,

    fn deinit(self: *QueuedMsg) void {
        if (self.payload.len > 0) gpa.free(self.payload);
        if (self.ports.len > 0) gpa.free(self.ports);
        if (self.port_gens.len > 0) gpa.free(self.port_gens);
        self.* = .{ .payload = &.{}, .ports = &.{}, .port_gens = &.{} };
    }
};

// Dense bounded SoA columns — zero RSS until used.
var port_state: [MAX_PORTS]PortState = @splat(.free);
var port_gen: [MAX_PORTS]u32 = @splat(0);
var port_has_peer: [MAX_PORTS]bool = @splat(false);
var port_peer_slot: [MAX_PORTS]u16 = @splat(0);
var port_peer_gen: [MAX_PORTS]u32 = @splat(0);
var port_started: [MAX_PORTS]bool = @splat(false);
var port_drain_scheduled: [MAX_PORTS]bool = @splat(false);
var port_q_head: [MAX_PORTS]u8 = @splat(0);
var port_q_len: [MAX_PORTS]u8 = @splat(0);
var port_queue: [MAX_PORTS][MAX_PORT_QUEUE]QueuedMsg = undefined;
var port_onmessage: [MAX_PORTS]c.Value = undefined;
var port_onmessageerror: [MAX_PORTS]c.Value = undefined;
var port_et: [MAX_PORTS]c.Value = undefined;
// Held only while a drain microtask is queued so the receiver stays alive for delivery.
var port_drain_obj: [MAX_PORTS]c.Value = undefined;
// Non-owning raw JSObject pointer for lookup? Avoid dangling ptrs: keep peer_obj only
// inside a GC-traced slot while entangled and cleared on finalizer/close.
var port_peer_js: [MAX_PORTS]c.Value = undefined;

var port_free: [MAX_PORTS]u16 = undefined;
var port_free_count: usize = 0;
var initialized: bool = false;

var port_class_id: c.ClassID = 0;
var channel_class_id: c.ClassID = 0;

fn isMyClass(ctx: ?*c.Context, rt: ?*c.Runtime, id: c.ClassID, expected: []const u8) bool {
    if (id == 0 or !c.isRegisteredClass(rt, id)) return false;
    const atom = c.getClassName(rt, id);
    defer c.freeAtom(ctx, atom);
    const name = c.atomToCString(ctx, atom) orelse return false;
    defer c.freeCString(ctx, name);
    return std.mem.eql(u8, std.mem.span(name), expected);
}

fn initPool() void {
    if (initialized) return;
    initialized = true;
    port_free_count = MAX_PORTS;
    var i: usize = 0;
    while (i < MAX_PORTS) : (i += 1) {
        port_free[i] = @intCast(MAX_PORTS - 1 - i);
        port_state[i] = .free;
        port_gen[i] = 1;
        port_has_peer[i] = false;
        port_started[i] = false;
        port_drain_scheduled[i] = false;
        port_q_head[i] = 0;
        port_q_len[i] = 0;
        port_onmessage[i] = c.JS_NULL;
        port_onmessageerror[i] = c.JS_NULL;
        port_et[i] = c.JS_UNDEFINED;
        port_drain_obj[i] = c.JS_UNDEFINED;
        port_peer_js[i] = c.JS_UNDEFINED;
    }
}

inline fn packHandle(slot: u16, gen: u32) ?*anyopaque {
    const raw = (@as(usize, gen) << 16) | @as(usize, slot);
    return @ptrFromInt(raw + 1);
}

inline fn unpackHandle(ptr: ?*anyopaque) struct { slot: u16, gen: u32 } {
    const raw = @intFromPtr(ptr) - 1;
    return .{
        .slot = @truncate(raw),
        .gen = @truncate(raw >> 16),
    };
}

fn isLivePort(slot: u16, gen: u32) bool {
    return slot < MAX_PORTS and port_state[slot] != .free and gen != 0 and port_gen[slot] == gen;
}

fn liveSlot(ctx: ?*c.Context, val: c.Value) ?u16 {
    const ptr = c.getOpaque2(ctx, val, port_class_id) orelse return null;
    const h = unpackHandle(ptr);
    if (!isLivePort(h.slot, h.gen)) return null;
    return h.slot;
}

fn allocPortSlot() ?u16 {
    initPool();
    if (port_free_count == 0) return null;
    port_free_count -= 1;
    const idx = port_free[port_free_count];
    assert(idx < MAX_PORTS);
    assert(port_state[idx] == .free);
    port_gen[idx] +%= 1;
    if (port_gen[idx] == 0) port_gen[idx] = 1;
    port_state[idx] = .open;
    port_has_peer[idx] = false;
    port_peer_slot[idx] = 0;
    port_peer_gen[idx] = 0;
    port_started[idx] = false;
    port_drain_scheduled[idx] = false;
    port_q_head[idx] = 0;
    port_q_len[idx] = 0;
    port_onmessage[idx] = c.JS_NULL;
    port_onmessageerror[idx] = c.JS_NULL;
    port_et[idx] = c.JS_UNDEFINED;
    port_drain_obj[idx] = c.JS_UNDEFINED;
    port_peer_js[idx] = c.JS_UNDEFINED;
    return idx;
}

fn clearQueue(idx: u16) void {
    while (port_q_len[idx] > 0) {
        const qi = port_q_head[idx];
        port_q_head[idx] = @intCast((@as(usize, qi) + 1) % MAX_PORT_QUEUE);
        port_q_len[idx] -= 1;
        var msg = port_queue[idx][qi];
        // Close any unconsumed transferred ports sitting in this queue.
        for (msg.ports, msg.port_gens) |ps, pg| {
            if (isLivePort(ps, pg)) closePortSlot(null, ps);
        }
        msg.deinit();
    }
}

fn freePortSlot(rt: ?*c.Runtime, idx: u16) void {
    if (idx >= MAX_PORTS or port_state[idx] == .free) return;
    clearQueue(idx);
    if (rt) |r| {
        if (c.isUndefined(port_onmessage[idx]) == 0) c.freeValueRT(r, port_onmessage[idx]);
        if (c.isUndefined(port_onmessageerror[idx]) == 0) c.freeValueRT(r, port_onmessageerror[idx]);
        if (c.isUndefined(port_et[idx]) == 0) c.freeValueRT(r, port_et[idx]);
        if (c.isUndefined(port_drain_obj[idx]) == 0) c.freeValueRT(r, port_drain_obj[idx]);
        if (c.isUndefined(port_peer_js[idx]) == 0) c.freeValueRT(r, port_peer_js[idx]);
    }
    port_onmessage[idx] = c.JS_NULL;
    port_onmessageerror[idx] = c.JS_NULL;
    port_et[idx] = c.JS_UNDEFINED;
    port_drain_obj[idx] = c.JS_UNDEFINED;
    port_peer_js[idx] = c.JS_UNDEFINED;
    port_has_peer[idx] = false;
    port_started[idx] = false;
    port_drain_scheduled[idx] = false;
    port_state[idx] = .free;
    port_gen[idx] +%= 1;
    if (port_gen[idx] == 0) port_gen[idx] = 1;
    assert(port_free_count < MAX_PORTS);
    port_free[port_free_count] = idx;
    port_free_count += 1;
}

fn closePortSlot(ctx: ?*c.Context, idx: u16) void {
    if (idx >= MAX_PORTS or port_state[idx] != .open) return;
    port_state[idx] = .closed;
    if (port_has_peer[idx]) {
        const ps = port_peer_slot[idx];
        const pg = port_peer_gen[idx];
        port_has_peer[idx] = false;
        if (isLivePort(ps, pg) and port_has_peer[ps] and port_peer_slot[ps] == idx and port_peer_gen[ps] == port_gen[idx]) {
            port_has_peer[ps] = false;
            if (ctx) |cx| {
                if (c.isUndefined(port_peer_js[ps]) == 0) {
                    c.freeValue(cx, port_peer_js[ps]);
                    port_peer_js[ps] = c.JS_UNDEFINED;
                }
            }
        }
    }
    if (ctx) |cx| {
        if (c.isUndefined(port_peer_js[idx]) == 0) {
            c.freeValue(cx, port_peer_js[idx]);
            port_peer_js[idx] = c.JS_UNDEFINED;
        }
    }
}

fn portGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, port_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (!isLivePort(h.slot, h.gen)) return;
    const idx = h.slot;
    c.markValue(rt, port_onmessage[idx], mark_func);
    c.markValue(rt, port_onmessageerror[idx], mark_func);
    c.markValue(rt, port_et[idx], mark_func);
    c.markValue(rt, port_drain_obj[idx], mark_func);
    c.markValue(rt, port_peer_js[idx], mark_func);
}

fn portFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, port_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (!isLivePort(h.slot, h.gen)) return;
    freePortSlot(rt, h.slot);
}

fn throwDataCloneError(ctx: ?*c.Context, msg: []const u8) c.Value {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ctor = c.getPropertyStr(ctx, global, "DOMException");
    defer c.freeValue(ctx, ctor);
    if (c.isFunction(ctx, ctor) != 0) {
        const mv = c.newStringLen(ctx, msg.ptr, msg.len);
        const nv = c.newStringLen(ctx, "DataCloneError", 14);
        defer c.freeValue(ctx, mv);
        defer c.freeValue(ctx, nv);
        var args = [_]c.Value{ mv, nv };
        const ex = c.callConstructor(ctx, ctor, 2, &args);
        if (c.isException(ex) == 0) return c.throw(ctx, ex);
        c.freeValue(ctx, c.getException(ctx));
    }
    return c.throwTypeError(ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
}

fn makePortObject(ctx: ?*c.Context, slot: u16) c.Value {
    const obj = c.newObjectClass(ctx, port_class_id);
    if (c.isException(obj) != 0) return obj;
    c.setOpaque(obj, packHandle(slot, port_gen[slot]));
    return obj;
}

fn ensurePortEventTarget(ctx: ?*c.Context, idx: u16) ?c.Value {
    if (c.isObject(port_et[idx]) != 0) return port_et[idx];
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    var ctor = c.getPropertyStr(ctx, global, "EventTarget");
    if (c.isFunction(ctx, ctor) == 0) {
        c.freeValue(ctx, ctor);
        web_events.setup(ctx);
        ctor = c.getPropertyStr(ctx, global, "EventTarget");
    }
    defer c.freeValue(ctx, ctor);
    if (c.isFunction(ctx, ctor) == 0) return null;
    const et = c.callConstructor(ctx, ctor, 0, null);
    if (c.isException(et) != 0) {
        c.freeValue(ctx, c.getException(ctx));
        return null;
    }
    port_et[idx] = et;
    return port_et[idx];
}

fn drainPortJob(ctx: ?*c.Context, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.JS_UNDEFINED;
    var slot_i: i32 = 0;
    var gen_i: i64 = 0;
    if (c.toInt32(ctx, &slot_i, argv[0]) != 0 or c.toInt64(ctx, &gen_i, argv[1]) != 0) return c.JS_UNDEFINED;
    if (slot_i < 0 or slot_i >= MAX_PORTS or gen_i <= 0) return c.JS_UNDEFINED;
    const idx: u16 = @intCast(slot_i);
    const gen: u32 = @truncate(@as(u64, @intCast(gen_i)));
    if (!isLivePort(idx, gen)) return c.JS_UNDEFINED;

    port_drain_scheduled[idx] = false;
    const target_obj = if (c.isUndefined(port_drain_obj[idx]) == 0) blk: {
        const v = port_drain_obj[idx];
        port_drain_obj[idx] = c.JS_UNDEFINED;
        break :blk v;
    } else c.JS_UNDEFINED;
    defer if (c.isUndefined(target_obj) == 0) c.freeValue(ctx, target_obj);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const me_ctor = c.getPropertyStr(ctx, global, "MessageEvent");
    defer c.freeValue(ctx, me_ctor);

    while (port_state[idx] == .open and port_started[idx] and port_q_len[idx] > 0) {
        const qi = port_q_head[idx];
        port_q_head[idx] = @intCast((@as(usize, qi) + 1) % MAX_PORT_QUEUE);
        port_q_len[idx] -= 1;
        var msg = port_queue[idx][qi];
        defer msg.deinit();

        const data_val = serialize.parse(ctx, msg.payload) catch {
            // Dispatch messageerror if decoding fails.
            const err_cb = port_onmessageerror[idx];
            if (c.isFunction(ctx, err_cb) != 0 and c.isFunction(ctx, me_ctor) != 0) {
                const ev_type = c.newStringLen(ctx, "messageerror", 12);
                defer c.freeValue(ctx, ev_type);
                var ev_args = [_]c.Value{ev_type};
                const ev = c.callConstructor(ctx, me_ctor, 1, &ev_args);
                if (c.isException(ev) == 0) {
                    defer c.freeValue(ctx, ev);
                    var cb_args = [_]c.Value{ev};
                    const r = c.call(ctx, err_cb, target_obj, 1, &cb_args);
                    if (c.isException(r) != 0) c.freeValue(ctx, c.getException(ctx)) else c.freeValue(ctx, r);
                } else c.freeValue(ctx, c.getException(ctx));
            }
            continue;
        };
        defer c.freeValue(ctx, data_val);

        const ports_arr = c.newArray(ctx);
        defer c.freeValue(ctx, ports_arr);
        for (msg.ports, msg.port_gens, 0..) |ps, pg, pi| {
            if (isLivePort(ps, pg)) {
                const pobj = makePortObject(ctx, ps);
                if (c.isException(pobj) == 0) {
                    if (port_has_peer[ps]) {
                        const ops = port_peer_slot[ps];
                        const opg = port_peer_gen[ps];
                        if (isLivePort(ops, opg)) {
                            if (c.isUndefined(port_peer_js[ops]) == 0) c.freeValue(ctx, port_peer_js[ops]);
                            port_peer_js[ops] = c.dupValue(ctx, pobj);
                        }
                    }
                    _ = c.setPropertyUint32(ctx, ports_arr, @intCast(pi), pobj);
                }
            }
        }

        const ev = if (c.isFunction(ctx, me_ctor) != 0) blk: {
            const ev_type = c.newStringLen(ctx, "message", 7);
            defer c.freeValue(ctx, ev_type);
            const init_dict = c.newObject(ctx);
            defer c.freeValue(ctx, init_dict);
            _ = c.definePropertyValueStr(ctx, init_dict, "data", c.dupValue(ctx, data_val), c.PROP_C_W_E);
            var ev_args = [_]c.Value{ ev_type, init_dict };
            const obj = c.callConstructor(ctx, me_ctor, 2, &ev_args);
            if (c.isException(obj) != 0) {
                c.freeValue(ctx, c.getException(ctx));
                break :blk c.newObject(ctx);
            }
            _ = c.definePropertyValueStr(ctx, obj, "ports", c.dupValue(ctx, ports_arr), c.PROP_C_W_E);
            break :blk obj;
        } else blk: {
            const obj = c.newObject(ctx);
            _ = c.definePropertyValueStr(ctx, obj, "type", c.newStringLen(ctx, "message", 7), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "data", c.dupValue(ctx, data_val), c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, obj, "ports", c.dupValue(ctx, ports_arr), c.PROP_C_W_E);
            break :blk obj;
        };
        defer c.freeValue(ctx, ev);

        if (c.isUndefined(target_obj) == 0) {
            _ = c.setPropertyStr(ctx, ev, "target", c.dupValue(ctx, target_obj));
            _ = c.setPropertyStr(ctx, ev, "currentTarget", c.dupValue(ctx, target_obj));
        }

        const cb = port_onmessage[idx];
        if (c.isFunction(ctx, cb) != 0) {
            const dup_cb = c.dupValue(ctx, cb);
            defer c.freeValue(ctx, dup_cb);
            var cb_args = [_]c.Value{ev};
            const r = c.call(ctx, dup_cb, target_obj, 1, &cb_args);
            if (c.isException(r) != 0) {
                c.freeValue(ctx, c.getException(ctx));
            } else {
                c.freeValue(ctx, r);
            }
        }
        if (c.isObject(port_et[idx]) != 0) {
            const et = c.dupValue(ctx, port_et[idx]);
            defer c.freeValue(ctx, et);
            const disp = c.getPropertyStr(ctx, et, "dispatchEvent");
            defer c.freeValue(ctx, disp);
            if (c.isFunction(ctx, disp) != 0) {
                var dargs = [_]c.Value{ev};
                const r = c.call(ctx, disp, et, 1, &dargs);
                if (c.isException(r) != 0) {
                    c.freeValue(ctx, c.getException(ctx));
                } else {
                    c.freeValue(ctx, r);
                }
            }
        }
    }
    return c.JS_UNDEFINED;
}

fn scheduleDrain(ctx: ?*c.Context, idx: u16, target_obj: c.Value) void {
    if (port_drain_scheduled[idx]) return;
    if (port_state[idx] != .open or !port_started[idx] or port_q_len[idx] == 0) return;
    port_drain_scheduled[idx] = true;
    if (c.isUndefined(port_drain_obj[idx]) == 0) c.freeValue(ctx, port_drain_obj[idx]);
    port_drain_obj[idx] = c.dupValue(ctx, target_obj);
    var args = [_]c.Value{
        c.newInt32(ctx, @intCast(idx)),
        c.newInt64(ctx, @intCast(port_gen[idx])),
    };
    _ = c.enqueueJob(ctx, drainPortJob, 2, &args);
}

fn portStart(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    if (port_state[idx] != .open) return c.JS_UNDEFINED;
    port_started[idx] = true;
    scheduleDrain(ctx, idx, this_val);
    return c.JS_UNDEFINED;
}

fn portClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    closePortSlot(ctx, idx);
    return c.JS_UNDEFINED;
}

fn portOnMessageGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return c.dupValue(ctx, port_onmessage[idx]);
}

fn portOnMessageSetter(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    if (c.isUndefined(port_onmessage[idx]) == 0) c.freeValue(ctx, port_onmessage[idx]);
    if (argc >= 1 and c.isFunction(ctx, argv[0]) != 0) {
        port_onmessage[idx] = c.dupValue(ctx, argv[0]);
        if (port_state[idx] == .open) {
            port_started[idx] = true;
            scheduleDrain(ctx, idx, this_val);
        }
    } else {
        port_onmessage[idx] = c.JS_NULL;
    }
    return c.JS_UNDEFINED;
}

fn portOnMessageErrorGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return c.dupValue(ctx, port_onmessageerror[idx]);
}

fn portOnMessageErrorSetter(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    if (c.isUndefined(port_onmessageerror[idx]) == 0) c.freeValue(ctx, port_onmessageerror[idx]);
    if (argc >= 1 and c.isFunction(ctx, argv[0]) != 0) {
        port_onmessageerror[idx] = c.dupValue(ctx, argv[0]);
    } else {
        port_onmessageerror[idx] = c.JS_NULL;
    }
    return c.JS_UNDEFINED;
}

fn portAddEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    const et = ensurePortEventTarget(ctx, idx) orelse return c.JS_UNDEFINED;
    const func = c.getPropertyStr(ctx, et, "addEventListener");
    defer c.freeValue(ctx, func);
    return c.call(ctx, func, et, argc, argv);
}

fn portRemoveEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    if (c.isObject(port_et[idx]) == 0) return c.JS_UNDEFINED;
    const func = c.getPropertyStr(ctx, port_et[idx], "removeEventListener");
    defer c.freeValue(ctx, func);
    return c.call(ctx, func, port_et[idx], argc, argv);
}

fn portDispatchEvent(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    const et = ensurePortEventTarget(ctx, idx) orelse return c.JS_FALSE;
    const func = c.getPropertyStr(ctx, et, "dispatchEvent");
    defer c.freeValue(ctx, func);
    return c.call(ctx, func, et, argc, argv);
}

fn isSameValue(a: c.Value, b: c.Value) bool {
    return a.tag == b.tag and a.u.ptr == b.u.ptr;
}

fn portPostMessage(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    if (argc < 1) return c.throwTypeError(ctx, "MessagePort.postMessage requires at least 1 argument");

    // Extract optional transfer list from array (2nd arg) or { transfer: [...] }.
    var transfer_arr: c.Value = c.JS_UNDEFINED;
    defer if (c.isUndefined(transfer_arr) == 0) c.freeValue(ctx, transfer_arr);
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isArray(ctx, argv[1]) != 0) {
            transfer_arr = c.dupValue(ctx, argv[1]);
        } else if (c.isObject(argv[1]) != 0) {
            const tv = c.getPropertyStr(ctx, argv[1], "transfer");
            if (c.isException(tv) != 0) return tv;
            if (c.isUndefined(tv) == 0 and c.isNull(tv) == 0) {
                if (c.isArray(ctx, tv) == 0) {
                    c.freeValue(ctx, tv);
                    return c.throwTypeError(ctx, "transfer option must be an array");
                }
                transfer_arr = tv;
            } else {
                c.freeValue(ctx, tv);
            }
        } else {
            return c.throwTypeError(ctx, "Invalid postMessage options");
        }
    }

    var ab_list: [MAX_TRANSFERS]c.Value = undefined;
    var ab_count: usize = 0;
    defer {
        for (ab_list[0..ab_count]) |ab| c.freeValue(ctx, ab);
    }
    var port_refs: [MAX_TRANSFERS]struct { slot: u16, gen: u32 } = undefined;
    var port_count: usize = 0;
    var seen_vals: [MAX_TRANSFERS]c.Value = undefined;
    var seen_count: usize = 0;
    defer {
        for (seen_vals[0..seen_count]) |sv| c.freeValue(ctx, sv);
    }

    if (c.isUndefined(transfer_arr) == 0) {
        const len_v = c.getPropertyStr(ctx, transfer_arr, "length");
        defer c.freeValue(ctx, len_v);
        var len_i: i32 = 0;
        if (c.toInt32(ctx, &len_i, len_v) != 0 or len_i < 0) return c.throwTypeError(ctx, "Invalid transfer list");
        if (@as(usize, @intCast(len_i)) > MAX_TRANSFERS) {
            return throwDataCloneError(ctx, "Transfer list exceeds maximum size");
        }
        const tlen: u32 = @intCast(len_i);
        var ti: u32 = 0;
        while (ti < tlen) : (ti += 1) {
            const item = c.getPropertyUint32(ctx, transfer_arr, ti);
            defer c.freeValue(ctx, item);
            if (c.isObject(item) == 0) {
                return throwDataCloneError(ctx, "Value in transfer list is not transferable");
            }
            for (seen_vals[0..seen_count]) |sv| {
                if (isSameValue(sv, item)) {
                    return throwDataCloneError(ctx, "Duplicate value in transfer list");
                }
            }
            // Retain each seen object so GC cannot finalize/recycle pointers or port slots
            // while subsequent transfer-list getters run.
            seen_vals[seen_count] = c.dupValue(ctx, item);
            seen_count += 1;

            if (c.getOpaque2(ctx, item, port_class_id)) |pptr| {
                const h = unpackHandle(pptr);
                if (!isLivePort(h.slot, h.gen) or port_state[h.slot] != .open) {
                    return throwDataCloneError(ctx, "Cannot transfer closed or detached MessagePort");
                }
                if (h.slot == idx) {
                    return throwDataCloneError(ctx, "Cannot transfer a MessagePort to itself");
                }
                if (port_has_peer[idx] and h.slot == port_peer_slot[idx] and h.gen == port_peer_gen[idx]) {
                    return throwDataCloneError(ctx, "Cannot transfer entangled target MessagePort");
                }
                port_refs[port_count] = .{ .slot = h.slot, .gen = h.gen };
                port_count += 1;
            } else {
                var ab_len: usize = 0;
                if (c.getArrayBuffer(ctx, &ab_len, item) == null) {
                    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
                    return throwDataCloneError(ctx, "Value in transfer list is not transferable");
                }
                ab_list[ab_count] = c.dupValue(ctx, item);
                ab_count += 1;
            }
        }
    }

    // Clone payload BEFORE detaching transferred ArrayBuffers so the clone retains bytes.
    const view = serialize.stringifyView(ctx, argv[0]) catch {
        return c.JS_EXCEPTION;
    };
    defer view.deinit();

    // Re-validate sender and every transferred port after all JS getters/serialization.
    const cur_idx = liveSlot(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    for (port_refs[0..port_count]) |pref| {
        if (!isLivePort(pref.slot, pref.gen) or port_state[pref.slot] != .open) {
            return throwDataCloneError(ctx, "Cannot transfer closed or detached MessagePort");
        }
        if (pref.slot == cur_idx) {
            return throwDataCloneError(ctx, "Cannot transfer a MessagePort to itself");
        }
        if (port_has_peer[cur_idx] and pref.slot == port_peer_slot[cur_idx] and pref.gen == port_peer_gen[cur_idx]) {
            return throwDataCloneError(ctx, "Cannot transfer entangled target MessagePort");
        }
    }

    // Detach transferred ArrayBuffers on sender side.
    for (ab_list[0..ab_count]) |ab| {
        c.detachArrayBuffer(ctx, ab);
    }

    // If sender is closed or disentangled, drop message cleanly.
    if (port_state[cur_idx] != .open or !port_has_peer[cur_idx]) return c.JS_UNDEFINED;
    const dst = port_peer_slot[cur_idx];
    const dst_gen = port_peer_gen[cur_idx];
    if (!isLivePort(dst, dst_gen) or port_state[dst] != .open) return c.JS_UNDEFINED;
    if (port_q_len[dst] >= MAX_PORT_QUEUE) return c.JS_UNDEFINED;

    if (port_count > port_free_count) {
        return c.throwRangeError(ctx, "MessagePort pool exhausted");
    }

    const payload_copy = gpa.dupe(u8, view.slice()) catch return c.throwOutOfMemory(ctx);
    var committed = false;
    var new_ports: []u16 = &.{};
    var new_gens: []u32 = &.{};
    defer if (!committed) {
        gpa.free(payload_copy);
        if (new_ports.len > 0) gpa.free(new_ports);
        if (new_gens.len > 0) gpa.free(new_gens);
    };

    if (port_count > 0) {
        new_ports = gpa.alloc(u16, port_count) catch return c.throwOutOfMemory(ctx);
        new_gens = gpa.alloc(u32, port_count) catch return c.throwOutOfMemory(ctx);

        for (port_refs[0..port_count], 0..) |pref, pi| {
            const orig = pref.slot;
            assert(isLivePort(orig, pref.gen));
            assert(port_state[orig] == .open);
            const np = allocPortSlot() orelse return c.throwRangeError(ctx, "MessagePort pool exhausted");
            // Move peer link and queued messages from orig -> np.
            if (port_has_peer[orig]) {
                const ops = port_peer_slot[orig];
                const opg = port_peer_gen[orig];
                if (isLivePort(ops, opg)) {
                    port_has_peer[np] = true;
                    port_peer_slot[np] = ops;
                    port_peer_gen[np] = opg;
                    port_peer_slot[ops] = np;
                    port_peer_gen[ops] = port_gen[np];
                }
                port_has_peer[orig] = false;
            }
            // Transfer queued messages.
            port_q_head[np] = port_q_head[orig];
            port_q_len[np] = port_q_len[orig];
            var qi: usize = 0;
            while (qi < port_q_len[orig]) : (qi += 1) {
                const pos = (@as(usize, port_q_head[orig]) + qi) % MAX_PORT_QUEUE;
                port_queue[np][pos] = port_queue[orig][pos];
            }
            port_q_len[orig] = 0;
            port_state[orig] = .closed;
            // Move peer JS ref so the transferred port can still schedule drains onto its peer.
            if (c.isUndefined(port_peer_js[orig]) == 0) {
                port_peer_js[np] = port_peer_js[orig];
                port_peer_js[orig] = c.JS_UNDEFINED;
            }
            new_ports[pi] = np;
            new_gens[pi] = port_gen[np];
        }
    }

    const tail = (@as(usize, port_q_head[dst]) + @as(usize, port_q_len[dst])) % MAX_PORT_QUEUE;
    port_queue[dst][tail] = .{
        .payload = payload_copy,
        .ports = new_ports,
        .port_gens = new_gens,
    };
    port_q_len[dst] += 1;
    committed = true;

    if (port_started[dst] and c.isUndefined(port_peer_js[cur_idx]) == 0) {
        scheduleDrain(ctx, dst, port_peer_js[cur_idx]);
    }
    return c.JS_UNDEFINED;
}

fn illegalPortCtor(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.throwTypeError(ctx, "Illegal constructor");
}

fn messageChannelCtor(ctx: ?*c.Context, new_target: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "MessageChannel constructor requires 'new'");
    }
    const s1 = allocPortSlot() orelse return c.throwRangeError(ctx, "MessagePort pool exhausted");
    const s2 = allocPortSlot() orelse {
        freePortSlot(c.getRuntime(ctx), s1);
        return c.throwRangeError(ctx, "MessagePort pool exhausted");
    };
    port_has_peer[s1] = true;
    port_peer_slot[s1] = s2;
    port_peer_gen[s1] = port_gen[s2];
    port_has_peer[s2] = true;
    port_peer_slot[s2] = s1;
    port_peer_gen[s2] = port_gen[s1];

    const p1 = makePortObject(ctx, s1);
    if (c.isException(p1) != 0) {
        freePortSlot(c.getRuntime(ctx), s1);
        freePortSlot(c.getRuntime(ctx), s2);
        return p1;
    }
    const p2 = makePortObject(ctx, s2);
    if (c.isException(p2) != 0) {
        c.freeValue(ctx, p1);
        freePortSlot(c.getRuntime(ctx), s2);
        return p2;
    }

    // Keep entangled peer refs GC-traced so peer.onmessage / EventTarget stays alive
    // for microtask delivery; cleared on close() or finalizer.
    port_peer_js[s1] = c.dupValue(ctx, p2);
    port_peer_js[s2] = c.dupValue(ctx, p1);

    const ch = c.newObjectClass(ctx, channel_class_id);
    if (c.isException(ch) != 0) {
        c.freeValue(ctx, p1);
        c.freeValue(ctx, p2);
        return ch;
    }
    _ = c.definePropertyValueStr(ctx, ch, "port1", p1, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ch, "port2", p2, c.PROP_C_W_E);
    return ch;
}

pub fn setup(ctx: ?*c.Context) void {
    initPool();
    web_events.setup(ctx);
    const rt = c.getRuntime(ctx);
    if (!isMyClass(ctx, rt, port_class_id, "MessagePort")) {
        port_class_id = 0;
        channel_class_id = 0;
        _ = c.newClassID(rt, &port_class_id);
        _ = c.newClassID(rt, &channel_class_id);

        const pdef: c.ClassDef = .{
            .class_name = "MessagePort",
            .finalizer = portFinalizer,
            .gc_mark = portGcMark,
        };
        _ = c.newClass(rt, port_class_id, &pdef);

        const cdef: c.ClassDef = .{ .class_name = "MessageChannel" };
        _ = c.newClass(rt, channel_class_id, &cdef);
    }

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    // MessagePort prototype inherits from EventTarget.prototype
    const pproto = c.newObject(ctx);
    const et_ctor = c.getPropertyStr(ctx, global, "EventTarget");
    if (c.isObject(et_ctor) != 0) {
        const et_proto = c.getPropertyStr(ctx, et_ctor, "prototype");
        if (c.isObject(et_proto) != 0) _ = c.setPrototype(ctx, pproto, et_proto);
        c.freeValue(ctx, et_proto);
    }
    c.freeValue(ctx, et_ctor);

    _ = c.definePropertyValueStr(ctx, pproto, "postMessage", c.newCFunction(ctx, portPostMessage, "postMessage", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pproto, "start", c.newCFunction(ctx, portStart, "start", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pproto, "close", c.newCFunction(ctx, portClose, "close", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pproto, "addEventListener", c.newCFunction(ctx, portAddEventListener, "addEventListener", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pproto, "removeEventListener", c.newCFunction(ctx, portRemoveEventListener, "removeEventListener", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pproto, "dispatchEvent", c.newCFunction(ctx, portDispatchEvent, "dispatchEvent", 1), c.PROP_C_W_E);

    const om_atom = c.newAtomLen(ctx, "onmessage", 9);
    _ = c.definePropertyGetSet(ctx, pproto, om_atom, c.newCFunction(ctx, portOnMessageGetter, "get onmessage", 0), c.newCFunction(ctx, portOnMessageSetter, "set onmessage", 1), c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    c.freeAtom(ctx, om_atom);

    const ome_atom = c.newAtomLen(ctx, "onmessageerror", 14);
    _ = c.definePropertyGetSet(ctx, pproto, ome_atom, c.newCFunction(ctx, portOnMessageErrorGetter, "get onmessageerror", 0), c.newCFunction(ctx, portOnMessageErrorSetter, "set onmessageerror", 1), c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    c.freeAtom(ctx, ome_atom);

    web_events.setToStringTag(ctx, pproto, "MessagePort");
    const pctor = c.newCFunction2(ctx, illegalPortCtor, "MessagePort", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, pctor, pproto);
    c.setClassProto(ctx, port_class_id, pproto);
    _ = c.definePropertyValueStr(ctx, global, "MessagePort", pctor, c.PROP_C_W_E);

    // MessageChannel constructor + prototype
    const cproto = c.newObject(ctx);
    web_events.setToStringTag(ctx, cproto, "MessageChannel");
    const cctor = c.newCFunction2(ctx, messageChannelCtor, "MessageChannel", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, cctor, cproto);
    c.setClassProto(ctx, channel_class_id, cproto);
    _ = c.definePropertyValueStr(ctx, global, "MessageChannel", cctor, c.PROP_C_W_E);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "MessageChannel and MessagePort round-trip, queue, transfer, and close" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    {
        const ctx = c.newContext(rt) orelse return error.OutOfMemory;
        defer c.freeContext(ctx);
        setup(ctx);

        const js =
            \\globalThis.__mc_res = "pending";
            \\(async () => {
            \\  const ch = new MessageChannel();
            \\  if (!(ch instanceof MessageChannel)) return "ch-inst";
            \\  if (!(ch.port1 instanceof MessagePort)) return "p1-inst";
            \\  if (!(ch.port1 instanceof EventTarget)) return "p1-et";
            \\  if (Object.prototype.toString.call(ch) !== "[object MessageChannel]") return "ch-tag";
            \\  if (Object.prototype.toString.call(ch.port1) !== "[object MessagePort]") return "p1-tag";
            \\  let illegal = false;
            \\  try { new MessagePort(); } catch (e) { illegal = e instanceof TypeError; }
            \\  if (!illegal) return "illegal";
            \\
            \\  // Queue before start(), then implicit start() via onmessage
            \\  ch.port1.postMessage({ n: 1 });
            \\  ch.port1.postMessage({ n: 2 });
            \\  const got = [];
            \\  let doneFn;
            \\  const done = new Promise(r => { doneFn = r; });
            \\  ch.port2.onmessage = (ev) => {
            \\    got.push(ev.data.n);
            \\    if (got.length === 2) doneFn();
            \\  };
            \\  await done;
            \\  if (got.join(",") !== "1,2") return "got:" + got.join(",");
            \\
            \\  // addEventListener + start()
            \\  const got2 = [];
            \\  let done2Fn;
            \\  const done2 = new Promise(r => { done2Fn = r; });
            \\  const ch2 = new MessageChannel();
            \\  ch2.port2.addEventListener("message", (ev) => { got2.push(ev.data); done2Fn(); });
            \\  ch2.port1.postMessage("hi");
            \\  ch2.port2.start();
            \\  await done2;
            \\  if (got2[0] !== "hi") return "got2";
            \\
            \\  // ArrayBuffer transfer detaches sender buffer
            \\  const ch3 = new MessageChannel();
            \\  const ab = new ArrayBuffer(4);
            \\  new Uint8Array(ab).set([9, 8, 7, 6]);
            \\  let abGot = null;
            \\  const p3 = new Promise(r => { ch3.port2.onmessage = (ev) => { abGot = new Uint8Array(ev.data); r(); }; });
            \\  ch3.port1.postMessage(ab, [ab]);
            \\  if (ab.byteLength !== 0) return "not-detached:" + ab.byteLength;
            \\  await p3;
            \\  if (!abGot || abGot[0] !== 9 || abGot[3] !== 6) return "ab-bytes";
            \\
            \\  // DataCloneError on self/peer/duplicate transfer
            \\  let dc = 0;
            \\  try { ch.port1.postMessage(1, [ch.port1]); } catch (e) { if (e.name === "DataCloneError") dc++; }
            \\  try { ch.port1.postMessage(1, [ch.port2]); } catch (e) { if (e.name === "DataCloneError") dc++; }
            \\  const ab2 = new ArrayBuffer(2);
            \\  try { ch.port1.postMessage(1, [ab2, ab2]); } catch (e) { if (e.name === "DataCloneError") dc++; }
            \\  if (dc !== 3) return "dc:" + dc;
            \\
            \\  // MessagePort transfer delivers new port in ev.ports
            \\  const ch4 = new MessageChannel();
            \\  const sub = new MessageChannel();
            \\  let xferPort = null;
            \\  const p4 = new Promise(r => { ch4.port2.onmessage = (ev) => { xferPort = ev.ports[0]; r(); }; });
            \\  ch4.port1.postMessage("port", [sub.port2]);
            \\  await p4;
            \\  if (!(xferPort instanceof MessagePort)) return "xfer-port";
            \\  let subGot = null;
            \\  const p5 = new Promise(r => { sub.port1.onmessage = (ev) => { subGot = ev.data; r(); }; });
            \\  xferPort.postMessage("via-xfer");
            \\  await p5;
            \\  if (subGot !== "via-xfer") return "sub-got:" + subGot;
            \\
            \\  ch.port1.close(); ch.port2.close();
            \\  ch2.port1.close(); ch2.port2.close();
            \\  ch3.port1.close(); ch3.port2.close();
            \\  ch4.port1.close(); ch4.port2.close();
            \\  sub.port1.close(); xferPort.close();
            \\  return "ok";
            \\})().then(v => { globalThis.__mc_res = v; }, e => { globalThis.__mc_res = "ERR:" + e; });
        ;
        const res = c.eval(ctx, js.ptr, js.len, "<mc_test>", c.EVAL_TYPE_GLOBAL);
        defer c.freeValue(ctx, res);
        var pctx: ?*c.Context = null;
        while (c.executePendingJob(rt, &pctx) > 0) {}

        const g = c.getGlobalObject(ctx);
        defer c.freeValue(ctx, g);
        const rv = c.getPropertyStr(ctx, g, "__mc_res");
        defer c.freeValue(ctx, rv);
        const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
        defer c.freeCString(ctx, cs);
        try std.testing.expectEqualStrings("ok", std.mem.span(cs));
        c.runGC(rt);
    }
    try std.testing.expectEqual(MAX_PORTS, port_free_count);
}

test "message_channel: error paths, event listeners, handlers, and queue limits" {
    {
        const rt = c.newRuntime() orelse return error.OutOfMemory;
        defer c.freeRuntime(rt);
        const ctx = c.newContext(rt) orelse return error.OutOfMemory;
        defer c.freeContext(ctx);
        web_events.setup(ctx);
        setup(ctx);

        const js =
            \\globalThis.__mc_edge = "pending";
            \\(async () => {
            \\  const ch = new MessageChannel();
            \\  const p1 = ch.port1, p2 = ch.port2;
            \\
            \\  // onmessage / onmessageerror getters & setters (function + null)
            \\  if (p2.onmessage !== null || p2.onmessageerror !== null) return "init-null";
            \\  const errFn = () => {};
            \\  p2.onmessageerror = errFn;
            \\  if (p2.onmessageerror !== errFn) return "ome-get";
            \\  p2.onmessageerror = null;
            \\  if (p2.onmessageerror !== null) return "ome-null";
            \\
            \\  // removeEventListener before addEventListener is a safe no-op
            \\  p2.removeEventListener("message", errFn);
            \\  let customHit = 0;
            \\  const customCb = () => { customHit++; };
            \\  p2.addEventListener("custom", customCb);
            \\  p2.dispatchEvent(new Event("custom"));
            \\  p2.removeEventListener("custom", customCb);
            \\  p2.dispatchEvent(new Event("custom"));
            \\  if (customHit !== 1) return "custom-hit:" + customHit;
            \\
            \\  // Throwing inside onmessage must not break dispatch
            \\  let hits = 0;
            \\  let doneFn;
            \\  const done = new Promise(r => { doneFn = r; });
            \\  p2.onmessage = () => { hits++; if (hits === 1) throw new Error("ignored"); doneFn(); };
            \\  p1.postMessage("one");
            \\  p1.postMessage("two", { transfer: [] });
            \\  await done;
            \\  if (hits !== 2) return "hits:" + hits;
            \\  p2.onmessage = null;
            \\
            \\  // Illegal invocation + postMessage arg/option errors
            \\  let errs = 0;
            \\  try { MessagePort.prototype.start.call({}); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { MessagePort.prototype.close.call({}); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { MessagePort.prototype.postMessage.call({}, 1); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { p1.postMessage(); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { p1.postMessage(1, 123); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { p1.postMessage(1, { transfer: "bad" }); } catch (e) { if (e instanceof TypeError) errs++; }
            \\  try { p1.postMessage(1, [42]); } catch (e) { if (e.name === "DataCloneError") errs++; }
            \\  try { p1.postMessage(1, [{}]); } catch (e) { if (e.name === "DataCloneError") errs++; }
            \\  if (errs !== 8) return "errs:" + errs;
            \\
            \\  // Transfer list > MAX_TRANSFERS (64)
            \\  const tooMany = [];
            \\  for (let i = 0; i < 65; i++) tooMany.push(new ArrayBuffer(1));
            \\  let tmErr = false;
            \\  try { p1.postMessage(1, tooMany); } catch (e) { tmErr = e.name === "DataCloneError"; }
            \\  if (!tmErr) return "too-many";
            \\
            \\  // Duplicate MessagePort in transfer list
            \\  const dupCh = new MessageChannel();
            \\  let dupPort = false;
            \\  try { p1.postMessage(1, [dupCh.port1, dupCh.port1]); } catch (e) { dupPort = e.name === "DataCloneError"; }
            \\  if (!dupPort) return "dup-port";
            \\
            \\  // Queue overflow (> 64 queued messages before start())
            \\  const qCh = new MessageChannel();
            \\  for (let i = 0; i < 70; i++) qCh.port1.postMessage(i);
            \\  let qGot = 0;
            \\  const qDone = new Promise(r => { qCh.port2.onmessage = () => { qGot++; if (qGot === 64) r(); }; });
            \\  await qDone;
            \\  if (qGot !== 64) return "q-got:" + qGot;
            \\
            \\  // Transfer closed port -> DataCloneError; post to closed port is silent no-op
            \\  dupCh.port1.close();
            \\  let xClosed = false;
            \\  try { p1.postMessage(1, [dupCh.port1]); } catch (e) { xClosed = e.name === "DataCloneError"; }
            \\  if (!xClosed) return "xfer-closed";
            \\  dupCh.port2.postMessage("after-close");
            \\  dupCh.port2.close();
            \\
            \\  p1.close(); p2.close();
            \\  qCh.port1.close(); qCh.port2.close();
            \\  return "ok";
            \\})().then(v => { globalThis.__mc_edge = v; }, e => { globalThis.__mc_edge = "ERR:" + e; });
        ;
        const res = c.eval(ctx, js.ptr, js.len, "<mc_edge>", c.EVAL_TYPE_GLOBAL);
        defer c.freeValue(ctx, res);
        var pctx: ?*c.Context = null;
        while (c.executePendingJob(rt, &pctx) > 0) {}

        const g = c.getGlobalObject(ctx);
        defer c.freeValue(ctx, g);
        const rv = c.getPropertyStr(ctx, g, "__mc_edge");
        defer c.freeValue(ctx, rv);
        const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
        defer c.freeCString(ctx, cs);
        try std.testing.expectEqualStrings("ok", std.mem.span(cs));
        c.runGC(rt);
    }
    try std.testing.expectEqual(MAX_PORTS, port_free_count);
}

test "message_channel: reentrant transfer-list getter cannot hijack or close stale slot" {
    {
        const rt = c.newRuntime() orelse return error.OutOfMemory;
        defer c.freeRuntime(rt);
        const ctx = c.newContext(rt) orelse return error.OutOfMemory;
        defer c.freeContext(ctx);
        web_events.setup(ctx);
        setup(ctx);

        const js =
            \\globalThis.__mc_reent = "pending";
            \\(async () => {
            \\  // Reentrant getter closing an already-listed port must fail with DataCloneError
            \\  const c = new MessageChannel();
            \\  const p = new MessageChannel();
            \\  let victim = p.port1;
            \\  const list = [victim];
            \\  Object.defineProperty(list, 1, {
            \\    get() {
            \\      victim.close();
            \\      return new ArrayBuffer(4);
            \\    }
            \\  });
            \\  let closedErr = false;
            \\  try { c.port1.postMessage("x", list); } catch (e) { closedErr = e.name === "DataCloneError"; }
            \\  if (!closedErr) return "closed-not-rejected";
            \\
            \\  // Transfer-list getter creating a new MessageChannel must keep new channel isolated
            \\  const p2 = new MessageChannel();
            \\  let z = null;
            \\  let got = null;
            \\  const list2 = [p2.port1];
            \\  Object.defineProperty(list2, 1, {
            \\    get() {
            \\      z = new MessageChannel();
            \\      return new ArrayBuffer(4);
            \\    }
            \\  });
            \\  const d1 = new Promise(r => { z_res = r; });
            \\  const d2 = new Promise(r => { c.port2.onmessage = (ev) => { got = ev.ports[0]; r(); }; });
            \\  c.port1.postMessage("ok", list2);
            \\  await d2;
            \\  let zGot = null;
            \\  const dz = new Promise(r => { z.port2.onmessage = (ev) => { zGot = ev.data; r(); }; });
            \\  z.port1.postMessage("z-ok");
            \\  await dz;
            \\  if (zGot !== "z-ok") return "z-hijacked:" + zGot;
            \\  let p2Got = null;
            \\  const dp2 = new Promise(r => { p2.port2.onmessage = (ev) => { p2Got = ev.data; r(); }; });
            \\  got.postMessage("p2-ok");
            \\  await dp2;
            \\  if (p2Got !== "p2-ok") return "p2-broken:" + p2Got;
            \\  delete globalThis.z_res;
            \\
            \\  c.port1.close(); c.port2.close();
            \\  p.port2.close();
            \\  p2.port2.close(); got.close();
            \\  z.port1.close(); z.port2.close();
            \\  return "ok";
            \\})().then(v => { globalThis.__mc_reent = v; }, e => { globalThis.__mc_reent = "ERR:" + e; });
        ;
        const res = c.eval(ctx, js.ptr, js.len, "<mc_reent>", c.EVAL_TYPE_GLOBAL);
        defer c.freeValue(ctx, res);
        var pctx: ?*c.Context = null;
        while (c.executePendingJob(rt, &pctx) > 0) {}

        const g = c.getGlobalObject(ctx);
        defer c.freeValue(ctx, g);
        const rv = c.getPropertyStr(ctx, g, "__mc_reent");
        defer c.freeValue(ctx, rv);
        const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
        defer c.freeCString(ctx, cs);
        try std.testing.expectEqualStrings("ok", std.mem.span(cs));
        c.runGC(rt);
    }
    try std.testing.expectEqual(MAX_PORTS, port_free_count);
}

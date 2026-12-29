const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const xev = @import("xev");
const c = @import("../c.zig").c;
const broker_mod = @import("pubsub_broker.zig");
const serialize = @import("../worker/serialize.zig");
const microtasks = @import("../event/microtasks.zig");
const interrupt = @import("../engine/interrupt.zig");

const gpa = std.heap.smp_allocator;
const PubSubBroker = broker_mod.PubSubBroker;
const PayloadKind = broker_mod.PayloadKind;
const QueuedMessage = broker_mod.QueuedMessage;

pub const MAX_LOCAL_HANDLERS: usize = 64;

var g_init_mutex: broker_mod.Mutex = .{};
var g_broker_storage: PubSubBroker = undefined;
var g_broker_inited: bool = false;
var g_main_ep: ?u8 = null;

var async_h: xev.Async = undefined;
var async_inited: bool = false;
var async_comp: xev.Completion = .{};
var async_armed: bool = false;

threadlocal var tls_ep: ?u8 = null;
threadlocal var tls_bc_class_id: c.ClassID = 0;
threadlocal var tls_next_sender_tag: u32 = 1;

const LocalHandler = struct {
    active: bool = false,
    once: bool = false,
    sub_id: u32 = 0,
    callback: c.Value = c.JS_UNDEFINED,
    bc_obj: c.Value = c.JS_UNDEFINED,
    topic_len: u8 = 0,
    topic_buf: [broker_mod.MAX_TOPIC_BYTES]u8 = undefined,
};

threadlocal var tls_handlers: [MAX_LOCAL_HANDLERS]LocalHandler = @splat(.{});

const BroadcastChannelState = struct {
    closed: bool = false,
    sub_id: u32 = 0,
    sender_tag: u32 = 0,
    name_len: u8 = 0,
    name_buf: [broker_mod.MAX_TOPIC_BYTES]u8 = undefined,
    onmessage: c.Value = c.JS_UNDEFINED,
    listeners: [8]c.Value = @splat(c.JS_UNDEFINED),
    listener_count: u8 = 0,

    fn nameSlice(self: *const BroadcastChannelState) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn getBroker() *PubSubBroker {
    g_init_mutex.lock();
    defer g_init_mutex.unlock();
    if (!g_broker_inited) {
        g_broker_storage.initInto(gpa);
        g_broker_inited = true;
    }
    return &g_broker_storage;
}

fn ensureEndpoint(is_main: bool) !u8 {
    if (tls_ep) |ep| return ep;
    const br = getBroker();
    const ep = try br.registerEndpoint();
    tls_ep = ep;
    if (is_main) g_main_ep = ep;
    return ep;
}

fn ensureAsyncInit() void {
    if (!async_inited) {
        async_h = xev.Async.init() catch unreachable;
        async_inited = true;
        async_armed = false;
    }
}

pub fn arm(loop: *xev.Loop) void {
    if (!async_inited or async_armed) return;
    if (g_main_ep == null) return;
    async_h.wait(loop, &async_comp, void, null, asyncWakeCb);
    async_armed = true;
}

fn asyncWakeCb(
    _: ?*void,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch {};
    async_armed = false;
    return .disarm;
}

pub fn unrefAsyncCount() usize {
    return if (async_armed) 1 else 0;
}

fn notifyMainIfNeeded(endpoints_mask: u16) void {
    if (!async_inited) return;
    if (g_main_ep) |mep| {
        const bit = @as(u16, 1) << @intCast(mep);
        if ((endpoints_mask & bit) != 0) {
            async_h.notify() catch {};
        }
    }
}

pub fn hasPendingMain() bool {
    if (!g_broker_inited) return false;
    const mep = g_main_ep orelse return false;
    return g_broker_storage.hasPending(mep);
}

fn allocLocalHandler(
    ctx: ?*c.Context,
    sub_id: u32,
    topic: []const u8,
    callback: c.Value,
    bc_obj: c.Value,
    once: bool,
) !void {
    for (&tls_handlers) |*h| {
        if (!h.active) {
            h.* = .{
                .active = true,
                .once = once,
                .sub_id = sub_id,
                .callback = c.dupValue(ctx, callback),
                .bc_obj = c.dupValue(ctx, bc_obj),
                .topic_len = @intCast(topic.len),
            };
            @memcpy(h.topic_buf[0..topic.len], topic);
            return;
        }
    }
    return error.TooManyHandlers;
}

fn freeLocalHandler(ctx: ?*c.Context, h: *LocalHandler) void {
    if (!h.active) return;
    c.freeValue(ctx, h.callback);
    c.freeValue(ctx, h.bc_obj);
    h.* = .{};
}

fn findLocalHandler(sub_id: u32) ?*LocalHandler {
    for (&tls_handlers) |*h| {
        if (h.active and h.sub_id == sub_id) return h;
    }
    return null;
}

fn nextSenderTag() u32 {
    const ep_bits: u32 = @as(u32, tls_ep orelse 0) << 24;
    const seq = tls_next_sender_tag & 0x00FF_FFFF;
    tls_next_sender_tag +%= 1;
    if ((tls_next_sender_tag & 0x00FF_FFFF) == 0) tls_next_sender_tag = 1;
    return ep_bits | seq | 1;
}

// ── JS: pubsub ──────────────────────────────────────────────────────

fn subscribeCommon(ctx: ?*c.Context, argc: c_int, argv: [*c]c.Value, once: bool) c.Value {
    if (argc < 2 or c.isString(argv[0]) == 0 or c.isFunction(ctx, argv[1]) == 0) {
        return c.throwTypeError(ctx, "subscribe(topic, callback) requires a topic string and function");
    }
    var tlen: usize = 0;
    const tptr = c.toCStringLen(ctx, &tlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, tptr);
    const topic = tptr[0..tlen];

    const ep = ensureEndpoint(g_main_ep == null and tls_ep == null) catch {
        return c.throwRangeError(ctx, "pubsub endpoint limit reached");
    };
    const br = getBroker();
    const sub_id = br.subscribe(ep, topic, 0, once) catch |err| {
        return switch (err) {
            error.InvalidTopic => c.throwTypeError(ctx, "invalid pubsub topic"),
            error.TooManySubscriptions => c.throwRangeError(ctx, "too many pubsub subscriptions"),
            else => c.throwInternalError(ctx, "pubsub subscribe failed"),
        };
    };

    allocLocalHandler(ctx, sub_id, topic, argv[1], c.JS_UNDEFINED, once) catch {
        _ = br.unsubscribe(ep, sub_id);
        return c.throwRangeError(ctx, "too many local pubsub handlers");
    };

    const unsub_data = c.newUint32(ctx, sub_id);
    defer c.freeValue(ctx, unsub_data);
    var data = [1]c.Value{unsub_data};
    return c.newCFunctionData(ctx, jsUnsubById, 0, 0, 1, &data);
}

fn jsUnsubById(
    ctx: ?*c.Context,
    _: c.Value,
    _: c_int,
    _: [*c]c.Value,
    _: c_int,
    func_data: [*c]c.Value,
) callconv(.c) c.Value {
    var sub_id: u32 = 0;
    if (c.toUint32(ctx, &sub_id, func_data[0]) != 0 or sub_id == 0) return c.JS_FALSE;
    const ep = tls_ep orelse return c.JS_FALSE;
    const br = getBroker();
    const removed = br.unsubscribe(ep, sub_id);
    if (findLocalHandler(sub_id)) |h| {
        freeLocalHandler(ctx, h);
    }
    return if (removed) c.JS_TRUE else c.JS_FALSE;
}

fn jsPubSubSubscribe(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    return subscribeCommon(ctx, argc, argv, false);
}

fn jsPubSubOnce(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    return subscribeCommon(ctx, argc, argv, true);
}

fn publishValue(
    ctx: ?*c.Context,
    topic: []const u8,
    val: c.Value,
    exclude_sender_tag: u32,
) ?broker_mod.PublishResult {
    const br = getBroker();
    const res = switch (val.tag) {
        c.TAG_UNDEFINED => br.publish(topic, .undefined_val, &.{}, exclude_sender_tag),
        c.TAG_NULL => br.publish(topic, .null_val, &.{}, exclude_sender_tag),
        c.TAG_BOOL => blk: {
            const b = [1]u8{if (val.u.int32 != 0) 1 else 0};
            break :blk br.publish(topic, .bool_val, &b, exclude_sender_tag);
        },
        c.TAG_INT => blk: {
            const n: i32 = val.u.int32;
            const bytes = std.mem.asBytes(&n);
            break :blk br.publish(topic, .int32_val, bytes, exclude_sender_tag);
        },
        c.TAG_FLOAT64 => blk: {
            var f: f64 = 0;
            _ = c.toFloat64(ctx, &f, val);
            const bytes = std.mem.asBytes(&f);
            break :blk br.publish(topic, .float64_val, bytes, exclude_sender_tag);
        },
        c.TAG_STRING, c.TAG_STRING_ROPE => blk: {
            var slen: usize = 0;
            const sptr = c.toCStringLen(ctx, &slen, val) orelse return null;
            defer c.freeCString(ctx, sptr);
            break :blk br.publish(topic, .string_val, sptr[0..slen], exclude_sender_tag);
        },
        else => blk: {
            var ulen: usize = 0;
            if (c.getUint8Array(ctx, &ulen, val)) |uptr| {
                break :blk br.publish(topic, .bytes_val, uptr[0..ulen], exclude_sender_tag);
            }
            if (c.hasException(ctx)) {
                c.freeValue(ctx, c.getException(ctx));
            }
            const view = serialize.stringifyView(ctx, val) catch return null;
            defer view.deinit();
            break :blk br.publish(topic, .structured, view.slice(), exclude_sender_tag);
        },
    } catch |err| {
        _ = switch (err) {
            error.InvalidTopic => c.throwTypeError(ctx, "invalid pubsub topic"),
            error.PayloadTooLarge => c.throwRangeError(ctx, "pubsub payload exceeds 1MB limit"),
            else => c.throwOutOfMemory(ctx),
        };
        return null;
    };
    notifyMainIfNeeded(res.endpoints_mask);
    return res;
}

fn decodeMessage(ctx: *c.Context, msg: *const QueuedMessage) c.Value {
    return switch (msg.kind) {
        .undefined_val => c.JS_UNDEFINED,
        .null_val => c.JS_NULL,
        .bool_val => if (msg.payload.len > 0 and msg.payload[0] != 0) c.JS_TRUE else c.JS_FALSE,
        .int32_val => blk: {
            assert(msg.payload.len == 4);
            var n: i32 = 0;
            @memcpy(std.mem.asBytes(&n), msg.payload[0..4]);
            break :blk c.newInt32(ctx, n);
        },
        .float64_val => blk: {
            assert(msg.payload.len == 8);
            var f: f64 = 0;
            @memcpy(std.mem.asBytes(&f), msg.payload[0..8]);
            break :blk c.newFloat64(ctx, f);
        },
        .string_val => c.newStringLen(ctx, msg.payload.ptr, msg.payload.len),
        .bytes_val => c.newUint8ArrayCopy(ctx, msg.payload.ptr, msg.payload.len),
        .structured => if (msg.payload.len > 0)
            serialize.parse(ctx, msg.payload) catch c.JS_UNDEFINED
        else
            c.JS_UNDEFINED,
    };
}

fn jsPubSubPublish(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "pubsub.publish(topic, data) requires a topic string");
    }
    var tlen: usize = 0;
    const tptr = c.toCStringLen(ctx, &tlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, tptr);
    const topic = tptr[0..tlen];

    const payload_val = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
    const res = publishValue(ctx, topic, payload_val, 0) orelse return c.JS_EXCEPTION;
    return c.newUint32(ctx, res.delivered);
}

fn jsPubSubUnsubscribe(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "pubsub.unsubscribe(topic, callback?) requires a topic string");
    }
    var tlen: usize = 0;
    const tptr = c.toCStringLen(ctx, &tlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, tptr);
    const topic = tptr[0..tlen];

    const ep = tls_ep orelse return c.newUint32(ctx, 0);
    const br = getBroker();
    const has_cb = argc >= 2 and c.isFunction(ctx, argv[1]) != 0;
    var removed: u32 = 0;

    if (!has_cb) {
        removed = br.unsubscribeTopic(ep, topic);
        for (&tls_handlers) |*h| {
            if (h.active and c.isUndefined(h.bc_obj) != 0 and
                std.mem.eql(u8, h.topic_buf[0..h.topic_len], topic))
            {
                freeLocalHandler(ctx, h);
            }
        }
        return c.newUint32(ctx, removed);
    }

    for (&tls_handlers) |*h| {
        if (h.active and c.isUndefined(h.bc_obj) != 0 and
            std.mem.eql(u8, h.topic_buf[0..h.topic_len], topic) and
            h.callback.u.ptr == argv[1].u.ptr)
        {
            if (br.unsubscribe(ep, h.sub_id)) removed += 1;
            freeLocalHandler(ctx, h);
        }
    }
    return c.newUint32(ctx, removed);
}

fn jsPubSubStats(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getBroker().stats();
    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;
    _ = c.definePropertyValueStr(ctx, obj, "endpoints", c.newUint32(ctx, st.endpoints), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "subscriptions", c.newUint32(ctx, st.subscriptions), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "published", c.newFloat64(ctx, @floatFromInt(st.published)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "delivered", c.newFloat64(ctx, @floatFromInt(st.delivered)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "dropped", c.newFloat64(ctx, @floatFromInt(st.dropped)), c.PROP_C_W_E);
    return obj;
}

// ── JS: BroadcastChannel ────────────────────────────────────────────

fn bcGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, tls_bc_class_id) orelse return;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    c.markValue(rt, st.onmessage, mark_func);
    for (st.listeners[0..st.listener_count]) |l| c.markValue(rt, l, mark_func);
}

fn bcFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, tls_bc_class_id) orelse return;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    if (!st.closed and st.sub_id != 0) {
        if (tls_ep) |ep| {
            _ = getBroker().unsubscribe(ep, st.sub_id);
        }
    }
    c.freeValueRT(rt, st.onmessage);
    for (st.listeners[0..st.listener_count]) |l| c.freeValueRT(rt, l);
    gpa.destroy(st);
}

fn jsBcCtor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "BroadcastChannel(name) requires a channel name string");
    }
    var nlen: usize = 0;
    const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, nptr);
    const name = nptr[0..nlen];
    if (name.len == 0 or name.len > broker_mod.MAX_TOPIC_BYTES) {
        return c.throwTypeError(ctx, "BroadcastChannel name length must be 1..128 bytes");
    }

    const ep = ensureEndpoint(g_main_ep == null and tls_ep == null) catch {
        return c.throwRangeError(ctx, "pubsub endpoint limit reached");
    };
    const tag = nextSenderTag();
    const sub_id = getBroker().subscribe(ep, name, tag, false) catch {
        return c.throwRangeError(ctx, "too many subscriptions");
    };

    const st = gpa.create(BroadcastChannelState) catch {
        _ = getBroker().unsubscribe(ep, sub_id);
        return c.throwOutOfMemory(ctx);
    };
    st.* = .{
        .sub_id = sub_id,
        .sender_tag = tag,
        .name_len = @intCast(name.len),
    };
    @memcpy(st.name_buf[0..name.len], name);

    const proto = if (c.isUndefined(new_target) == 0) blk: {
        const p = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isException(p) != 0 or c.isObject(p) == 0) {
            c.freeValue(ctx, p);
            break :blk c.getClassProto(ctx, tls_bc_class_id);
        }
        break :blk p;
    } else c.getClassProto(ctx, tls_bc_class_id);
    defer c.freeValue(ctx, proto);

    const obj = c.newObjectProtoClass(ctx, proto, tls_bc_class_id);
    if (c.isException(obj) != 0) {
        _ = getBroker().unsubscribe(ep, sub_id);
        gpa.destroy(st);
        return obj;
    }
    c.setOpaque(obj, st);
    _ = c.definePropertyValueStr(ctx, obj, "name", c.newStringLen(ctx, name.ptr, name.len), c.PROP_ENUMERABLE);

    allocLocalHandler(ctx, sub_id, name, c.JS_UNDEFINED, obj, false) catch {
        _ = getBroker().unsubscribe(ep, sub_id);
        c.freeValue(ctx, obj);
        return c.throwRangeError(ctx, "too many local pubsub handlers");
    };
    return obj;
}

fn jsBcPostMessage(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *const BroadcastChannelState = @ptrCast(@alignCast(ptr));
    if (st.closed) return c.throwTypeError(ctx, "BroadcastChannel is closed");

    const val = if (argc >= 1) argv[0] else c.JS_UNDEFINED;
    _ = publishValue(ctx, st.nameSlice(), val, st.sender_tag) orelse return c.JS_EXCEPTION;
    return c.JS_UNDEFINED;
}

fn jsBcClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    if (st.closed) return c.JS_UNDEFINED;
    st.closed = true;
    if (tls_ep) |ep| {
        _ = getBroker().unsubscribe(ep, st.sub_id);
    }
    if (findLocalHandler(st.sub_id)) |h| {
        freeLocalHandler(ctx, h);
    }
    st.sub_id = 0;
    return c.JS_UNDEFINED;
}

fn jsBcGetOnMessage(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *const BroadcastChannelState = @ptrCast(@alignCast(ptr));
    return c.dupValue(ctx, st.onmessage);
}

fn jsBcSetOnMessage(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    c.freeValue(ctx, st.onmessage);
    st.onmessage = if (argc >= 1 and c.isFunction(ctx, argv[0]) != 0) c.dupValue(ctx, argv[0]) else c.JS_NULL;
    return c.JS_UNDEFINED;
}

fn jsBcAddEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    if (argc < 2 or c.isString(argv[0]) == 0 or c.isFunction(ctx, argv[1]) == 0) return c.JS_UNDEFINED;
    var elen: usize = 0;
    const eptr = c.toCStringLen(ctx, &elen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, eptr);
    if (!std.mem.eql(u8, eptr[0..elen], "message")) return c.JS_UNDEFINED;
    for (st.listeners[0..st.listener_count]) |l| {
        if (l.u.ptr == argv[1].u.ptr) return c.JS_UNDEFINED;
    }
    if (st.listener_count < st.listeners.len) {
        st.listeners[st.listener_count] = c.dupValue(ctx, argv[1]);
        st.listener_count += 1;
    }
    return c.JS_UNDEFINED;
}

fn jsBcRemoveEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, tls_bc_class_id) orelse return c.JS_EXCEPTION;
    const st: *BroadcastChannelState = @ptrCast(@alignCast(ptr));
    if (argc < 2 or c.isString(argv[0]) == 0) return c.JS_UNDEFINED;
    var i: usize = 0;
    while (i < st.listener_count) {
        if (st.listeners[i].u.ptr == argv[1].u.ptr) {
            c.freeValue(ctx, st.listeners[i]);
            st.listener_count -= 1;
            st.listeners[i] = st.listeners[st.listener_count];
            st.listeners[st.listener_count] = c.JS_UNDEFINED;
            return c.JS_UNDEFINED;
        }
        i += 1;
    }
    return c.JS_UNDEFINED;
}

// ── Dispatch / Drain ────────────────────────────────────────────────

fn invokeSafe(ctx: *c.Context, fn_val: c.Value, this_val: c.Value, args: []c.Value) void {
    const fn_hold = c.dupValue(ctx, fn_val);
    defer c.freeValue(ctx, fn_hold);
    const rt = c.getRuntime(ctx);
    const idx = interrupt.getRuntimeIdx(rt) orelse 0;
    interrupt.enterJsAuto(idx);
    const ret = c.call(ctx, fn_hold, this_val, @intCast(args.len), if (args.len > 0) args.ptr else null);
    interrupt.leaveJsAuto(idx);
    if (c.isException(ret) != 0) {
        if (comptime builtin.is_test) {
            c.freeValue(ctx, c.getException(ctx));
            microtasks.had_error = true;
        } else {
            microtasks.reportUncaught(ctx, "pubsub handler error");
        }
    } else {
        c.freeValue(ctx, ret);
    }
}

fn drainEndpoint(ctx: *c.Context, ep: u8) void {
    if (!g_broker_inited) return;
    const br = &g_broker_storage;
    const MAX_DRAIN_ROUNDS: usize = 4;
    var batch: [32]QueuedMessage = undefined;
    var round: usize = 0;
    while (round < MAX_DRAIN_ROUNDS) : (round += 1) {
        const n = br.drainEndpoint(ep, &batch);
        if (n == 0) break;
        for (batch[0..n]) |*msg| {
            defer br.freeMessage(msg.*);
            const h = findLocalHandler(msg.sub_id) orelse continue;
            const data = decodeMessage(ctx, msg);
            defer c.freeValue(ctx, data);

            if (c.isUndefined(h.bc_obj) == 0) {
                const bc_ptr = c.getOpaque(h.bc_obj, tls_bc_class_id) orelse continue;
                const st: *const BroadcastChannelState = @ptrCast(@alignCast(bc_ptr));
                if (st.closed) continue;
                const ev = c.newObject(ctx);
                _ = c.definePropertyValueStr(ctx, ev, "data", c.dupValue(ctx, data), c.PROP_C_W_E);
                _ = c.definePropertyValueStr(ctx, ev, "type", c.newStringLen(ctx, "message", 7), c.PROP_C_W_E);
                defer c.freeValue(ctx, ev);

                var ev_args = [_]c.Value{ev};
                if (c.isFunction(ctx, st.onmessage) != 0) {
                    invokeSafe(ctx, st.onmessage, h.bc_obj, &ev_args);
                }
                const lcount = st.listener_count;
                var lcopy: [8]c.Value = undefined;
                for (0..lcount) |i| lcopy[i] = c.dupValue(ctx, st.listeners[i]);
                defer for (0..lcount) |i| c.freeValue(ctx, lcopy[i]);
                for (0..lcount) |i| {
                    invokeSafe(ctx, lcopy[i], h.bc_obj, &ev_args);
                }
            } else {
                const topic_s = msg.topic();
                const topic_js = c.newStringLen(ctx, topic_s.ptr, topic_s.len);
                defer c.freeValue(ctx, topic_js);
                const cb = c.dupValue(ctx, h.callback);
                defer c.freeValue(ctx, cb);
                const is_once = h.once;
                if (is_once) freeLocalHandler(ctx, h);
                var args = [_]c.Value{ data, topic_js };
                invokeSafe(ctx, cb, c.JS_UNDEFINED, &args);
            }
        }
        microtasks.pumpMicrotasks(ctx);
    }
}

pub fn drainMain(ctx: *c.Context) void {
    const mep = g_main_ep orelse return;
    drainEndpoint(ctx, mep);
}

pub fn drainWorker(ctx: *c.Context) void {
    const wep = tls_ep orelse return;
    drainEndpoint(ctx, wep);
}

// ── Setup & Teardown ────────────────────────────────────────────────

fn installGlobals(ctx: *c.Context, is_main: bool) void {
    if (is_main) ensureAsyncInit();
    _ = ensureEndpoint(is_main) catch {};

    const rt = c.getRuntime(ctx);
    if (tls_bc_class_id == 0) _ = c.newClassID(rt, &tls_bc_class_id);
    const bc_def = c.ClassDef{
        .class_name = "BroadcastChannel",
        .finalizer = bcFinalizer,
        .gc_mark = bcGcMark,
        .call = null,
        .exotic = null,
    };
    _ = c.newClass(rt, tls_bc_class_id, &bc_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "postMessage", c.newCFunction(ctx, jsBcPostMessage, "postMessage", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "close", c.newCFunction(ctx, jsBcClose, "close", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "addEventListener", c.newCFunction(ctx, jsBcAddEventListener, "addEventListener", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "removeEventListener", c.newCFunction(ctx, jsBcRemoveEventListener, "removeEventListener", 2), c.PROP_C_W_E);

    const om_atom = c.newAtom(ctx, "onmessage");
    defer c.freeAtom(ctx, om_atom);
    const om_get = c.newCFunction(ctx, jsBcGetOnMessage, "get onmessage", 0);
    const om_set = c.newCFunction(ctx, jsBcSetOnMessage, "set onmessage", 1);
    _ = c.definePropertyGetSet(ctx, proto, om_atom, om_get, om_set, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);

    c.setClassProto(ctx, tls_bc_class_id, c.dupValue(ctx, proto));
    const bc_ctor = c.newCFunction2(ctx, jsBcCtor, "BroadcastChannel", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, bc_ctor, proto);
    c.freeValue(ctx, proto);

    const ps = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, ps, "subscribe", c.newCFunction(ctx, jsPubSubSubscribe, "subscribe", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ps, "once", c.newCFunction(ctx, jsPubSubOnce, "once", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ps, "publish", c.newCFunction(ctx, jsPubSubPublish, "publish", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ps, "unsubscribe", c.newCFunction(ctx, jsPubSubUnsubscribe, "unsubscribe", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ps, "stats", c.newCFunction(ctx, jsPubSubStats, "stats", 0), c.PROP_C_W_E);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "BroadcastChannel", bc_ctor, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "pubsub", ps, c.PROP_C_W_E);
}

pub fn setup(ctx: *c.Context) void {
    installGlobals(ctx, true);
}

pub fn setupWorker(ctx: *c.Context) void {
    installGlobals(ctx, false);
}

pub fn deinitThread(ctx: *c.Context) void {
    for (&tls_handlers) |*h| {
        if (h.active) freeLocalHandler(ctx, h);
    }
    if (tls_ep) |ep| {
        if (g_broker_inited) g_broker_storage.unregisterEndpoint(ep);
        if (g_main_ep != null and g_main_ep.? == ep) g_main_ep = null;
        tls_ep = null;
    }
}

test "pubsub and BroadcastChannel JS integration and GC" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer {
        deinitThread(ctx);
        c.freeContext(ctx);
    }
    setup(ctx);
    serialize.setup(ctx);

    const script =
        \\const seen = [];
        \\const unsub = pubsub.subscribe("room:*", (data, topic) => {
        \\  seen.push(topic + ":" + data.msg);
        \\});
        \\pubsub.once("room:1", (data) => seen.push("once:" + data.msg));
        \\pubsub.publish("room:1", { msg: "hi" });
        \\pubsub.publish("room:1", { msg: "again" });
        \\
        \\const bc1 = new BroadcastChannel("chat");
        \\const bc2 = new BroadcastChannel("chat");
        \\const bcSeen = [];
        \\bc1.onmessage = (e) => bcSeen.push("bc1:" + e.data);
        \\bc2.addEventListener("message", (e) => bcSeen.push("bc2:" + e.data));
        \\bc1.postMessage("from-1");
        \\bc2.postMessage("from-2");
        \\globalThis.__res = () => {
        \\  unsub();
        \\  pubsub.publish("room:1", { msg: "after" });
        \\  bc1.close();
        \\  bc2.close();
        \\  return { seen, bcSeen };
        \\};
    ;
    const v = c.eval(ctx, script, script.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, v);
    try std.testing.expect(c.isException(v) == 0);

    drainMain(ctx);

    const check_src = "const r = globalThis.__res(); r.seen.join(',') === 'room:1:hi,once:hi,room:1:again' && r.bcSeen.join(',') === 'bc2:from-1,bc1:from-2'";
    const check = c.eval(
        ctx,
        check_src,
        check_src.len,
        "<check>",
        c.EVAL_TYPE_GLOBAL,
    );
    defer c.freeValue(ctx, check);
    try std.testing.expect(c.toBool(ctx, check) > 0);
    c.runGC(rt);
}

test "pubsub and BroadcastChannel edge cases, error paths, unsubscribe, stats, and async arm" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer {
        deinitThread(ctx);
        c.freeContext(ctx);
    }

    try std.testing.expect(!hasPendingMain());
    try std.testing.expectEqual(@as(usize, 0), unrefAsyncCount());

    setup(ctx);
    serialize.setup(ctx);

    const script =
        \\let errs = 0;
        \\try { pubsub.subscribe(123, () => {}); } catch (_) { errs++; }
        \\try { pubsub.subscribe("", () => {}); } catch (_) { errs++; }
        \\try { pubsub.publish(123, {}); } catch (_) { errs++; }
        \\try { pubsub.publish("", {}); } catch (_) { errs++; }
        \\try { pubsub.unsubscribe(123); } catch (_) { errs++; }
        \\try { new BroadcastChannel(); } catch (_) { errs++; }
        \\try { new BroadcastChannel(""); } catch (_) { errs++; }
        \\
        \\const cb1 = () => { throw new Error("handler boom"); };
        \\const cb2 = () => {};
        \\pubsub.subscribe("u:topic", cb1);
        \\pubsub.subscribe("u:topic", cb2);
        \\pubsub.subscribe("u:all", cb2);
        \\const r1 = pubsub.unsubscribe("u:topic", cb1);
        \\const r2 = pubsub.unsubscribe("u:all");
        \\const st = pubsub.stats();
        \\
        \\const bc = new BroadcastChannel("edge");
        \\const bc2 = new BroadcastChannel("edge");
        \\const fnA = () => {};
        \\bc.onmessage = fnA;
        \\const gotOn = bc.onmessage === fnA;
        \\bc.onmessage = null;
        \\bc.addEventListener("other", fnA);
        \\bc.addEventListener("message", fnA);
        \\bc.addEventListener("message", fnA);
        \\bc.removeEventListener("message", fnA);
        \\bc.removeEventListener("message");
        \\const badProtoBc = Reflect.construct(BroadcastChannel, ["proto"], Object.assign(function(){}, { prototype: 123 }));
        \\bc2.postMessage("ok");
        \\bc.close();
        \\bc.close();
        \\try { bc.postMessage("closed"); } catch (_) { errs++; }
        \\bc2.close();
        \\badProtoBc.close();
        \\
        \\// Trigger invokeSafe exception path
        \\pubsub.subscribe("boom", () => { throw new Error("expected"); });
        \\pubsub.publish("boom", 1);
        \\
        \\// Native Zig fast-path round-trip for all 8 PayloadKinds
        \\const kinds = [];
        \\const unsubK = pubsub.subscribe("kinds", (v) => kinds.push(v));
        \\pubsub.publish("kinds", undefined);
        \\pubsub.publish("kinds", null);
        \\pubsub.publish("kinds", true);
        \\pubsub.publish("kinds", false);
        \\pubsub.publish("kinds", -42);
        \\pubsub.publish("kinds", 3.5);
        \\pubsub.publish("kinds", "zig-fast");
        \\pubsub.publish("kinds", new Uint8Array([7, 8, 9]));
        \\pubsub.publish("kinds", { obj: 1 });
        \\globalThis.__checkKinds = () => {
        \\  unsubK();
        \\  return kinds.length === 9 &&
        \\    kinds[0] === undefined &&
        \\    kinds[1] === null &&
        \\    kinds[2] === true &&
        \\    kinds[3] === false &&
        \\    kinds[4] === -42 &&
        \\    kinds[5] === 3.5 &&
        \\    kinds[6] === "zig-fast" &&
        \\    kinds[7] instanceof Uint8Array && kinds[7][2] === 9 &&
        \\    kinds[8].obj === 1;
        \\};
        \\
        \\errs === 8 && r1 === 1 && r2 === 1 && st.endpoints >= 1 && st.subscriptions >= 1 && gotOn && badProtoBc.name === "proto"
    ;
    const v = c.eval(ctx, script, script.len, "<edge>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, v);
    try std.testing.expect(c.isException(v) == 0);
    try std.testing.expect(c.toBool(ctx, v) > 0);
    try std.testing.expect(hasPendingMain());

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    arm(&loop);
    try std.testing.expectEqual(@as(usize, 1), unrefAsyncCount());
    loop.run(.no_wait) catch {};
    drainMain(ctx);
    const kchk = c.eval(ctx, "globalThis.__checkKinds()", 24, "<kchk>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, kchk);
    try std.testing.expect(c.toBool(ctx, kchk) > 0);
    microtasks.had_error = false;
    c.runGC(rt);
}

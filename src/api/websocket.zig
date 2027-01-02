const c = @import("../c.zig").c;
const http_native = @import("../net/http_native.zig");
const ws = @import("../net/ws_native.zig");
const deny = @import("../security/deny.zig");
const std = @import("std");

pub var ws_class_id: c.ClassID = 0;

// Handle, not a pointer (DOD §5 / udp_native precedent): the slot INDEX plus
// the connection GENERATION. The JS object outlives its connection — apps keep
// sockets in a broadcast set — and the slot is recycled by the next accept.
// Without the generation, a stale handle addresses a different peer's
// connection and delivers one tenant's message to another.
const WsData = struct {
    slot_id: u16,
    gen: u16,
    id: u64,
    user_data: c.Value,
};

fn wsMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    if (c.getOpaque(val, ws_class_id)) |ptr| {
        const data: *WsData = @ptrCast(@alignCast(ptr));
        c.markValue(rt, data.user_data, mark_func);
    }
}

fn wsFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    if (c.getOpaque(val, ws_class_id)) |ptr| {
        const data: *WsData = @ptrCast(@alignCast(ptr));
        c.freeValueRT(rt, data.user_data);
        std.heap.smp_allocator.destroy(data);
    }
}

pub fn makeSocket(ctx: ?*c.Context, id: u16, gen: u16, conn_id: u64) ?c.Value {
    if (id >= http_native.max_conn) return null;
    const obj = c.newObjectClass(ctx, @intCast(ws_class_id));
    if (c.isException(obj) != 0) return null;
    const data = std.heap.smp_allocator.create(WsData) catch {
        c.freeValue(ctx, obj);
        return null;
    };
    data.* = .{
        .slot_id = id,
        .gen = gen,
        .id = conn_id,
        .user_data = c.JS_UNDEFINED,
    };
    c.setOpaque(obj, data);
    return obj;
}

fn getWsData(ctx: ?*c.Context, this_val: c.Value) ?*WsData {
    const data_ptr = c.getOpaque2(ctx, this_val, ws_class_id) orelse return null;
    return @ptrCast(@alignCast(data_ptr));
}

/// Resolve this handle to a live slot, or null when the connection it was
/// created for is gone. Silent null (not a throw) keeps
/// `for (const ws of set) ws.send(...)` from aborting on the first
/// disconnected peer.
fn liveSlot(ctx: ?*c.Context, this_val: c.Value) ?usize {
    const data = getWsData(ctx, this_val) orelse return null;
    const id: usize = data.slot_id;
    if (id >= http_native.max_conn) return null;
    if (http_native.slotGen(id) != data.gen) return null;
    return id;
}

/// Replace 3-byte CESU-8 lone surrogates (ED A0..BF 80..BF) emitted by QuickJS
/// with UTF-8 U+FFFD (EF BF BD) in place — identical width, zero allocation.
fn sanitizeCesu8ToUtf8(buf: []u8) void {
    var i: usize = 0;
    while (i + 2 < buf.len) {
        if (buf[i] == 0xED and buf[i + 1] >= 0xA0 and buf[i + 1] <= 0xBF and buf[i + 2] >= 0x80 and buf[i + 2] <= 0xBF) {
            buf[i] = 0xEF;
            buf[i + 1] = 0xBF;
            buf[i + 2] = 0xBD;
            i += 3;
        } else {
            i += 1;
        }
    }
}

fn socketSend(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_UNDEFINED;
    const arg = argv[0];
    if (c.isString(arg) == 0) return c.JS_UNDEFINED;
    // Coerce before fetching/checking live slot to avoid stale state across JS calls.
    var ulen: usize = 0;
    const cstr = c.toCStringLen(ctx, &ulen, arg) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    const id = liveSlot(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (!http_native.isListenAllowed()) {
        http_native.wsRevokeClose(id);
        return deny.throw(ctx, "WebSocket.send", .net, http_native.listenHostSlice());
    }
    const slice = cstr[0..ulen];
    if (std.unicode.utf8ValidateSlice(slice)) {
        http_native.wsSendTextSlice(id, slice);
    } else if (ulen <= http_native.WRITE_BUF_SIZE) {
        var tmp: [http_native.WRITE_BUF_SIZE]u8 = undefined;
        @memcpy(tmp[0..ulen], slice);
        sanitizeCesu8ToUtf8(tmp[0..ulen]);
        if (std.unicode.utf8ValidateSlice(tmp[0..ulen])) {
            http_native.wsSendTextSlice(id, tmp[0..ulen]);
        }
    }
    return c.JS_UNDEFINED;
}

fn backingBytes(ctx: ?*c.Context, arg: c.Value) ?[]const u8 {
    // Raw ArrayBuffer
    var size: usize = 0;
    const p = c.getArrayBuffer(ctx, &size, arg);
    if (p != null and size > 0) return p[0..size];
    // Typed array view (Uint8Array etc.): JS_GetTypedArrayBuffer works
    // directly on views and reports offset/length — no JS property round-trip.
    var byte_offset: usize = 0;
    var byte_length: usize = 0;
    var bytes_per_element: usize = 0;
    const buf_val = c.getTypedArrayBuffer(ctx, arg, &byte_offset, &byte_length, &bytes_per_element);
    if (c.getTag(buf_val) == c.TAG_EXCEPTION) return null;
    // FIX: JS_GetTypedArrayBuffer returns js_dup(ta->buffer) — a new ref that
    // used to be dropped here. The slice below stays valid because `arg`
    // (the caller's typed array) keeps the backing ArrayBuffer alive.
    defer c.freeValue(ctx, buf_val);
    const p2 = c.getArrayBuffer(ctx, &size, buf_val) orelse return null;
    if (byte_offset + byte_length > size) return null;
    return p2[byte_offset..][0..byte_length];
}

fn socketSendBinary(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const id = liveSlot(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (!http_native.isListenAllowed()) {
        http_native.wsRevokeClose(id);
        return deny.throw(ctx, "WebSocket.sendBinary", .net, http_native.listenHostSlice());
    }
    if (argc < 1) return c.JS_UNDEFINED;
    const bytes = backingBytes(ctx, argv[0]) orelse return c.JS_UNDEFINED;
    http_native.wsSendBinary(id, bytes);
    return c.JS_UNDEFINED;
}

fn socketClose(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var code: u16 = 1000;
    if (argc >= 1 and c.isUndefined(argv[0]) == 0) {
        var code_i: i32 = 0;
        if (c.toInt32(ctx, &code_i, argv[0]) != 0) return c.JS_EXCEPTION;
        if (code_i != 1000 and (code_i < 3000 or code_i > 4999)) {
            return c.throwRangeError(ctx, "Invalid WebSocket close code (must be 1000 or 3000-4999)");
        }
        code = @intCast(code_i);
    }

    var reason_buf: [http_native.MAX_WS_CLOSE_REASON]u8 = undefined;
    var reason_len: usize = 0;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
        var slen: usize = 0;
        const cstr = c.toCStringLen(ctx, &slen, argv[1]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, cstr);
        if (slen > http_native.MAX_WS_CLOSE_REASON) {
            return c.throwRangeError(ctx, "WebSocket close reason exceeds 123 UTF-8 bytes");
        }
        if (slen > 0) {
            @memcpy(reason_buf[0..slen], cstr[0..slen]);
            sanitizeCesu8ToUtf8(reason_buf[0..slen]);
            if (!std.unicode.utf8ValidateSlice(reason_buf[0..slen])) {
                return c.throwTypeError(ctx, "WebSocket close reason must be valid UTF-8");
            }
        }
        reason_len = slen;
    }

    // Re-fetch and validate handle after argument coercion.
    const data = getWsData(ctx, this_val) orelse return c.JS_UNDEFINED;
    _ = http_native.wsSendCloseReason(data.slot_id, data.gen, code, reason_buf[0..reason_len]);
    return c.JS_UNDEFINED;
}

fn socketGetReadyState(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = getWsData(ctx, this_val) orelse return c.newInt32(ctx, 3);
    return c.newInt32(ctx, @intCast(http_native.wsReadyState(data.slot_id, data.gen)));
}

fn socketGetId(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = getWsData(ctx, this_val) orelse return c.newInt64(ctx, 0);
    return c.newInt64(ctx, @intCast(data.id));
}

fn socketGetData(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = getWsData(ctx, this_val) orelse return c.JS_UNDEFINED;
    return c.dupValue(ctx, data.user_data);
}

fn socketSetData(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const data = getWsData(ctx, this_val) orelse return c.JS_UNDEFINED;
    c.freeValue(ctx, data.user_data);
    data.user_data = if (argc >= 1) c.dupValue(ctx, argv[0]) else c.JS_UNDEFINED;
    return c.JS_UNDEFINED;
}

pub fn setup(ctx: ?*c.Context) void {
    var def = c.ClassDef{
        .class_name = "ServerWebSocket",
        .finalizer = wsFinalizer,
        .gc_mark = wsMark,
    };
    _ = c.newClassID(c.getRuntime(ctx), &ws_class_id);
    _ = c.newClass(c.getRuntime(ctx), ws_class_id, &def);

    const proto = c.newObject(ctx);
    const methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
        .{ .name = "send", .func = &socketSend, .len = 1 },
        .{ .name = "sendBinary", .func = &socketSendBinary, .len = 1 },
        .{ .name = "close", .func = &socketClose, .len = 2 },
    };
    for (methods) |m| {
        const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
        _ = c.definePropertyValueStr(ctx, proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    }

    const rs_atom = c.newAtom(ctx, "readyState");
    defer c.freeAtom(ctx, rs_atom);
    _ = c.definePropertyGetSet(ctx, proto, rs_atom, c.newCFunction(ctx, socketGetReadyState, "get readyState", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);

    const id_atom = c.newAtom(ctx, "id");
    defer c.freeAtom(ctx, id_atom);
    _ = c.definePropertyGetSet(ctx, proto, id_atom, c.newCFunction(ctx, socketGetId, "get id", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);

    const data_atom = c.newAtom(ctx, "data");
    defer c.freeAtom(ctx, data_atom);
    _ = c.definePropertyGetSet(
        ctx,
        proto,
        data_atom,
        c.newCFunction(ctx, socketGetData, "get data", 0),
        c.newCFunction(ctx, socketSetData, "set data", 1),
        c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE,
    );

    const constants = [_]struct { name: [*:0]const u8, val: i32 }{
        .{ .name = "CONNECTING", .val = 0 },
        .{ .name = "OPEN", .val = 1 },
        .{ .name = "CLOSING", .val = 2 },
        .{ .name = "CLOSED", .val = 3 },
    };
    for (constants) |kv| {
        _ = c.definePropertyValueStr(ctx, proto, kv.name, c.newInt32(ctx, kv.val), c.PROP_ENUMERABLE);
    }

    c.setClassProto(ctx, ws_class_id, proto);
}

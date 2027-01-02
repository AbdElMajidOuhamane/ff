const std = @import("std");
const c = @import("../c.zig").c;
const ws_client = @import("../net/ws_client.zig");
const ws = @import("../net/ws_native.zig");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");

const gpa = std.heap.smp_allocator;

pub var ws_client_class_id: c.ClassID = 0;

// Handle, not a path into the slot table: the JS object outlives its
// connection, and ws_client.releaseSlot() bumps the slot's generation. A stale
// handle must not be able to send on the next occupant's connection.
const WsClientData = struct {
    slot_id: u16,
    gen: u16,
};

fn wsClientFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, ws_client_class_id)) |ptr| {
        const data: *WsClientData = @ptrCast(@alignCast(ptr));
        gpa.destroy(data);
    }
}

const ParsedUrl = struct { host: []const u8, path: []const u8, port: u16, tls: bool };

/// Authority charset: no controls, no space, no '@' (userinfo would make the
/// string checkNet() sees differ from the host actually connected to), no
/// path/query/fragment delimiters.
fn validHost(h: []const u8) bool {
    if (h.len == 0) return false;
    for (h) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
        switch (ch) {
            '@', '/', '?', '#', '\\' => return false,
            else => {},
        }
    }
    return true;
}

/// Request-target charset. CR/LF here is a request-splitting primitive: the
/// path is formatted straight into "GET {path} HTTP/1.1".
fn validPath(p: []const u8) bool {
    for (p) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn parseWsUrl(url: []const u8) ?ParsedUrl {
    var tls_flag = false;
    var rest: []const u8 = url;
    if (std.mem.startsWith(u8, rest, "wss://")) {
        rest = rest[6..];
        tls_flag = true;
    } else if (std.mem.startsWith(u8, rest, "ws://")) {
        rest = rest[5..];
    } else return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const hostport = if (slash) |i| rest[0..i] else rest;
    if (hostport.len == 0) return null;
    var host: []const u8 = hostport;
    var port: u16 = if (tls_flag) 443 else 80;
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |ci| {
        host = hostport[0..ci];
        if (host.len == 0) return null;
        const ps = hostport[ci + 1 ..];
        if (ps.len == 0) return null;
        port = std.fmt.parseInt(u16, ps, 10) catch return null;
    }
    if (host.len > 255) return null;
    if (!validHost(host)) return null;
    var path: []const u8 = "/";
    if (slash) |i| {
        path = rest[i..];
        if (std.mem.indexOfScalar(u8, path, '#')) |h| path = path[0..h];
        if (path.len == 0) path = "/";
        if (path.len > 512) return null;
        if (!validPath(path)) return null;
    }
    return .{ .host = host, .path = path, .port = port, .tls = tls_flag };
}

fn throwTypeError(ctx: ?*c.Context, msg: []const u8) void {
    _ = c.throwTypeError(ctx, "WebSocket: %s", @as([*c]const u8, @ptrCast(msg.ptr)));
}

fn extractString(ctx: ?*c.Context, val: c.Value) ?[:0]const u8 {
    const cstr = c.toCString(ctx, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    const len = std.mem.len(cstr);
    const buf = gpa.allocSentinel(u8, len, 0) catch return null;
    @memcpy(buf[0..len], cstr[0..len]);
    return buf;
}

/// Resolve a JS receiver to a live handle, or null when its connection is gone.
/// Silent null keeps a `for (const s of set) s.send(...)` loop from aborting on
/// the first disconnected peer.
fn liveHandle(ctx: ?*c.Context, this_val: c.Value) ?ws_client.Handle {
    if (c.isObject(this_val) == 0) return null;
    const data_ptr = c.getOpaque2(ctx, this_val, ws_client_class_id) orelse return null;
    const data: *WsClientData = @ptrCast(@alignCast(data_ptr));
    const h = ws_client.Handle{ .slot = data.slot_id, .gen = data.gen };
    if (!ws_client.isValid(h)) return null;
    return h;
}

pub fn setup(ctx: ?*c.Context) void {
    ws_client.init(ctx); // CHANGED: pass ctx so the pump can dispatch events

    var def = c.ClassDef{
        .class_name = "WebSocket",
        .finalizer = wsClientFinalizer,
    };
    _ = c.newClassID(c.getRuntime(ctx), &ws_client_class_id);
    _ = c.newClass(c.getRuntime(ctx), ws_client_class_id, &def);

    const proto = c.newObject(ctx);
    const methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
        .{ .name = "send", .func = &wsSend, .len = 1 },
        .{ .name = "sendBinary", .func = &wsSendBinary, .len = 1 },
        .{ .name = "close", .func = &wsClose, .len = 0 },
    };
    for (methods) |m| {
        const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
        _ = c.definePropertyValueStr(ctx, proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    }
    c.setClassProto(ctx, ws_client_class_id, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const ctor = c.newCFunction2(ctx, &wsConstructor, "WebSocket", 2, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, global, "WebSocket", ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    // Static constants
    _ = c.definePropertyValueStr(ctx, ctor, "CONNECTING", c.newInt32(ctx, 0), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, ctor, "OPEN", c.newInt32(ctx, 1), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, ctor, "CLOSING", c.newInt32(ctx, 2), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, ctor, "CLOSED", c.newInt32(ctx, 3), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

fn wsConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        throwTypeError(ctx, "WebSocket constructor requires a URL");
        return c.JS_EXCEPTION;
    }
    const url_arg = argv[0];
    if (c.isString(url_arg) == 0) {
        throwTypeError(ctx, "WebSocket URL must be a string");
        return c.JS_EXCEPTION;
    }
    const url_buf = extractString(ctx, url_arg) orelse {
        throwTypeError(ctx, "WebSocket URL too long");
        return c.JS_EXCEPTION;
    };
    defer gpa.free(url_buf);
    const parsed = parseWsUrl(url_buf) orelse {
        throwTypeError(ctx, "invalid WebSocket URL (expected ws:// or wss://)");
        return c.JS_EXCEPTION;
    };

    if (perm.global().checkNet(parsed.host, parsed.port) == .denied) {
        var detail_buf: [300]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ parsed.host, parsed.port }) catch parsed.host;
        return deny.throw(ctx, "WebSocket", .net, detail);
    }

    const obj = c.newObjectClass(ctx, @intCast(ws_client_class_id));
    _ = c.definePropertyValueStr(ctx, obj, "readyState", c.newInt32(ctx, 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "CONNECTING", c.newInt32(ctx, 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "OPEN", c.newInt32(ctx, 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "CLOSING", c.newInt32(ctx, 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "CLOSED", c.newInt32(ctx, 3), c.PROP_C_W_E);

    const h = ws_client.submit(ctx, obj, parsed.host, parsed.path, parsed.port, parsed.tls) catch {
        throwTypeError(ctx, "WebSocket: no connection slots available");
        return c.JS_EXCEPTION;
    };

    const data = gpa.create(WsClientData) catch return c.throwOutOfMemory(ctx);
    data.* = .{ .slot_id = h.slot, .gen = h.gen };
    c.setOpaque(obj, data);

    return obj;
}

fn clearPendingException(ctx: ?*c.Context) void {
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
}

/// Extract bytes from ArrayBuffer, TypedArray, or DataView/view-like object.
/// For view-like objects, offset and length getters/coercions run BEFORE
/// borrowing the ArrayBuffer pointer so transfer(0) cannot cause a UAF.
fn extractBinaryViewBytes(ctx: ?*c.Context, arg: c.Value) ?[]const u8 {
    var size: usize = 0;
    if (c.getArrayBuffer(ctx, &size, arg)) |p| {
        clearPendingException(ctx);
        return p[0..size];
    }
    clearPendingException(ctx);

    var byte_off: usize = 0;
    var byte_len: usize = 0;
    var bpe: usize = 0;
    const ta_buf = c.getTypedArrayBuffer(ctx, arg, &byte_off, &byte_len, &bpe);
    if (c.isException(ta_buf) == 0) {
        defer c.freeValue(ctx, ta_buf);
        if (c.isNull(ta_buf) == 0 and c.isUndefined(ta_buf) == 0) {
            const p = c.getArrayBuffer(ctx, &size, ta_buf) orelse {
                clearPendingException(ctx);
                return "";
            };
            if (byte_off > size or byte_len > size - byte_off) return "";
            return if (byte_len == 0) "" else p[byte_off..][0..byte_len];
        }
    } else {
        clearPendingException(ctx);
    }

    if (c.isObject(arg) == 0) return null;
    const buf_val = c.getPropertyStr(ctx, arg, "buffer");
    if (c.isException(buf_val) != 0) return null;
    defer c.freeValue(ctx, buf_val);
    if (c.isObject(buf_val) == 0) return null;

    const offset_val = c.getPropertyStr(ctx, arg, "byteOffset");
    if (c.isException(offset_val) != 0) return null;
    defer c.freeValue(ctx, offset_val);

    const len_val = c.getPropertyStr(ctx, arg, "byteLength");
    if (c.isException(len_val) != 0) return null;
    defer c.freeValue(ctx, len_val);

    var offset: i64 = 0;
    if (c.toInt64(ctx, &offset, offset_val) != 0) return null;
    var view_len: i64 = 0;
    if (c.toInt64(ctx, &view_len, len_val) != 0) return null;

    const p2 = c.getArrayBuffer(ctx, &size, buf_val) orelse {
        clearPendingException(ctx);
        return "";
    };
    if (offset < 0 or view_len <= 0) return "";
    const start: usize = @intCast(offset);
    if (start >= size) return "";
    const avail = size - start;
    const take = @min(@as(usize, @intCast(view_len)), avail);
    return p2[start..][0..take];
}

fn wsSend(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const h0 = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (ws_client.peerHost(h0)) |host| {
        if (perm.global().checkNet(host, ws_client.peerPort(h0)) == .denied) {
            ws_client.closeWs(h0, 1008, "permission revoked");
            return deny.throw(ctx, "WebSocket.send", .net, host);
        }
    }
    if (argc < 1) return c.JS_UNDEFINED;
    const arg = argv[0];

    if (c.isString(arg) != 0) {
        var len: usize = 0;
        const cstr = c.toCStringLen(ctx, &len, arg) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, cstr);
        if (len == 0) return c.JS_UNDEFINED;
        const h = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;
        if (ws_client.peerHost(h)) |host| {
            if (perm.global().checkNet(host, ws_client.peerPort(h)) == .denied) {
                ws_client.closeWs(h, 1008, "permission revoked");
                return deny.throw(ctx, "WebSocket.send", .net, host);
            }
        }
        const cap = @min(len, ws.WS_MSG_SIZE);
        if (!ws_client.sendBytes(h, cstr[0..cap], false))
            return c.throwTypeError(ctx, "WebSocket: send buffer full");
        return c.JS_UNDEFINED;
    }

    const payload = extractBinaryViewBytes(ctx, arg) orelse {
        if (c.hasException(ctx)) return c.JS_EXCEPTION;
        return c.JS_UNDEFINED;
    };
    if (payload.len == 0) return c.JS_UNDEFINED;
    const h = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (ws_client.peerHost(h)) |host| {
        if (perm.global().checkNet(host, ws_client.peerPort(h)) == .denied) {
            ws_client.closeWs(h, 1008, "permission revoked");
            return deny.throw(ctx, "WebSocket.send", .net, host);
        }
    }
    const cap = @min(payload.len, ws.WS_MSG_SIZE);
    if (!ws_client.sendBytes(h, payload[0..cap], true))
        return c.throwTypeError(ctx, "WebSocket: send buffer full");
    return c.JS_UNDEFINED;
}

fn wsSendBinary(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const h0 = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (ws_client.peerHost(h0)) |host| {
        if (perm.global().checkNet(host, ws_client.peerPort(h0)) == .denied) {
            ws_client.closeWs(h0, 1008, "permission revoked");
            return deny.throw(ctx, "WebSocket.send", .net, host);
        }
    }
    if (argc < 1) return c.JS_UNDEFINED;
    const payload = extractBinaryViewBytes(ctx, argv[0]) orelse {
        if (c.hasException(ctx)) return c.JS_EXCEPTION;
        return c.JS_UNDEFINED;
    };
    if (payload.len == 0) return c.JS_UNDEFINED;
    const h = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (ws_client.peerHost(h)) |host| {
        if (perm.global().checkNet(host, ws_client.peerPort(h)) == .denied) {
            ws_client.closeWs(h, 1008, "permission revoked");
            return deny.throw(ctx, "WebSocket.send", .net, host);
        }
    }
    const cap = @min(payload.len, ws.WS_MSG_SIZE);
    if (!ws_client.sendBytes(h, payload[0..cap], true))
        return c.throwTypeError(ctx, "WebSocket: send buffer full");
    return c.JS_UNDEFINED;
}

fn wsClose(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const h = liveHandle(ctx, this_val) orelse return c.JS_UNDEFINED;

    var code: u16 = 1000;
    if (argc >= 1) {
        var maybe: i32 = 0;
        if (c.toInt32(ctx, &maybe, argv[0]) != -1 and maybe >= 0) {
            code = @intCast(@min(@as(i64, @intCast(maybe)), 65535));
        }
    }
    var reason: []const u8 = "";
    var reason_buf: [123]u8 = undefined;
    if (argc >= 2) {
        if (c.isString(argv[1]) != 0) {
            const cstr = c.toCString(ctx, argv[1]) orelse return c.JS_UNDEFINED;
            defer c.freeCString(ctx, cstr);
            const len = std.mem.len(cstr);
            if (len > 0) {
                const cap = @min(len, reason_buf.len);
                @memcpy(reason_buf[0..cap], cstr[0..cap]);
                reason = reason_buf[0..cap];
            }
        }
    }

    // readyState -> CLOSING (2) immediately
    setReadyState(ctx, this_val, 2);
    ws_client.closeWs(h, code, reason);
    return c.JS_UNDEFINED;
}

fn setReadyState(ctx: ?*c.Context, obj: c.Value, v: i32) void {
    _ = c.definePropertyValueStr(ctx, obj, "readyState", c.newInt32(ctx, v), c.PROP_C_W_E);
}

const std = @import("std");
const cli = @import("../util/cli.zig");
const c = @import("../c.zig").c;
const http_native = @import("http_native.zig");
const tls_server = @import("tls_server.zig");
const tls = @import("tls.zig");
const engine = @import("../engine/engine.zig");
const api_ws = @import("../api/websocket.zig");
const fetch_api = @import("../api/fetch.zig");
const process_api = @import("../api/process.zig");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");
const safe_open = @import("../security/safe_open.zig");

pub const server_running = &http_native.server_running;

fn serverCloseCallback(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return c.JS_EXCEPTION;
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    const cb_val = if (argc >= 1) argv[0] else c.JS_UNDEFINED;
    http_native.registerCloseWaiter(ctx, cap[0], cb_val);
    http_native.closeServer();
    return promise;
}

fn throwTypeError(ctx: ?*c.Context, msg: []const u8) void {
    _ = c.throwTypeError(ctx, "http.serve: %s", @as([*c]const u8, @ptrCast(msg.ptr)));
}

/// Extract a TCP port. Returns null when the value is present but not an
/// integer in 0..65535, so the caller can throw instead of binding a
/// silently wrapped port: `@intCast(i32 -> u16)` traps in ReleaseSafe and
/// is undefined behavior in ReleaseFast, so `port: 70000` used to do
/// different wrong things per optimize mode.
fn extractPortFromVal(ctx: ?*c.Context, val: c.Value, default: u16) ?u16 {
    if (c.isUndefined(val) != 0 or c.isNull(val) != 0) return default;
    var out: i32 = 0;
    if (c.toInt32(ctx, &out, val) == -1) return null;
    if (out < 0 or out > std.math.maxInt(u16)) return null;
    return @intCast(out);
}

/// Returns false with a pending JS exception when the bind is not allowed.
fn allowListen(ctx: ?*c.Context, host: []const u8, port: u16) bool {
    if (perm.global().checkNet(host, port) == .allowed) return true;
    var detail_buf: [64]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ host, port }) catch "0.0.0.0";
    _ = deny.throw(ctx, "http.serve", .net, detail);
    return false;
}

/// Copy a JS string into a page_allocator-owned Zig slice (caller frees).
fn dupeJsString(ctx: ?*c.Context, val: c.Value) ?[]u8 {
    const cstr = c.toCString(ctx, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    return std.heap.page_allocator.dupe(u8, cstr[0..std.mem.len(cstr)]) catch null;
}

/// TLS input auto-detection: "-----BEGIN..." is PEM content (returned as-is),
/// anything else is a file path read from cwd (fresh allocation).
/// Caller frees the result unless it is the same pointer as `owned`.
fn resolvePemChecked(ctx: ?*c.Context, owned: []u8, api_name: []const u8) ?[]u8 {
    if (std.mem.startsWith(u8, owned, "-----BEGIN ")) return owned;
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = perm.canonicalizeInput(owned, &canon_buf) catch {
        if (perm.global().checkPath(.read, owned) == .denied) {
            _ = deny.throw(ctx, api_name, .read, owned);
            return null;
        }
        throwTypeError(ctx, "could not read TLS file");
        return null;
    };
    if (perm.global().checkPath(.read, canon) == .denied) {
        _ = deny.throw(ctx, api_name, .read, canon);
        return null;
    }
    return safe_open.readFileCanon(std.heap.page_allocator, canon, 512 * 1024) catch {
        std.debug.print("[https] could not read TLS file '{s}'\n", .{owned});
        throwTypeError(ctx, "could not read TLS file");
        return null;
    };
}

/// Apply `http.serve({ tls: { cert, key } })`: load the cert chain + key into
/// the BearSSL server config and arm TLS before the listener starts.
/// Returns false (with a JS exception thrown) on any failure.
fn loadTlsFromOptions(ctx: ?*c.Context, opts_val: c.Value) bool {
    // Cheap probe first so the no-tls path stays allocation-free.
    const probe = c.getPropertyStr(ctx, opts_val, "tls");
    defer c.freeValue(ctx, probe);
    if (c.isObject(probe) == 0) {
        http_native.disableTls();
        return true; // no tls requested — plain http
    }
    if (!tls_server.available) {
        throwTypeError(ctx, "built without TLS (rebuild without -Dboringssl=false)");
        return false;
    }
    tls.init();

    const cert_val = c.getPropertyStr(ctx, probe, "cert");
    defer c.freeValue(ctx, cert_val);
    const key_val = c.getPropertyStr(ctx, probe, "key");
    defer c.freeValue(ctx, key_val);
    if (c.isString(cert_val) == 0 or c.isString(key_val) == 0) {
        throwTypeError(ctx, "tls.cert and tls.key must be strings (PEM content or file path)");
        return false;
    }

    const cert_str = dupeJsString(ctx, cert_val) orelse {
        throwTypeError(ctx, "out of memory reading tls.cert");
        return false;
    };
    defer std.heap.page_allocator.free(cert_str);
    const key_str = dupeJsString(ctx, key_val) orelse {
        throwTypeError(ctx, "out of memory reading tls.key");
        return false;
    };
    defer std.heap.page_allocator.free(key_str);

    const cert_pem = resolvePemChecked(ctx, cert_str, "http.serve tls.cert") orelse return false;
    defer if (cert_pem.ptr != cert_str.ptr) std.heap.page_allocator.free(cert_pem);
    const key_pem = resolvePemChecked(ctx, key_str, "http.serve tls.key") orelse return false;
    defer if (key_pem.ptr != key_str.ptr) std.heap.page_allocator.free(key_pem);

    tls_server.initServer(cert_pem, key_pem) catch |e| {
        std.debug.print("[https] TLS init failed: {s}\n", .{@errorName(e)});
        throwTypeError(ctx, "TLS init failed");
        return false;
    };

    // Best-effort: when the cert came from a path, also make the runtime's own
    // fetch/wss client trust it (same as --cert). Process-lifetime by design.
    // (Skipped for inline PEM content.)
    if (cert_pem.ptr != cert_str.ptr) {
        tls.addCaPem(cert_pem);
    }

    http_native.enableTls();
    return true;
}

fn serveCallback(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) {
        throwTypeError(ctx, "http.serve requires (options, handler)");
        return c.JS_EXCEPTION;
    }

    const opts_val = argv[0];
    var port: u16 = 3000;
    var hostname_buf: [128]u8 = undefined;
    var hostname: []const u8 = "0.0.0.0";
    var reuse_port: bool = false;

    if (c.isObject(opts_val) != 0) {
        const port_val = c.getPropertyStr(ctx, opts_val, "port");
        port = extractPortFromVal(ctx, port_val, 3000) orelse {
            c.freeValue(ctx, port_val);
            throwTypeError(ctx, "port must be an integer in 0..65535");
            return c.JS_EXCEPTION;
        };
        c.freeValue(ctx, port_val);

        const host_val = c.getPropertyStr(ctx, opts_val, "hostname");
        defer c.freeValue(ctx, host_val);
        if (c.isString(host_val) != 0) {
            var hlen: usize = 0;
            if (c.toCStringLen(ctx, &hlen, host_val)) |cstr| {
                defer c.freeCString(ctx, cstr);
                const copy_len = @min(hlen, hostname_buf.len);
                @memcpy(hostname_buf[0..copy_len], cstr[0..copy_len]);
                hostname = hostname_buf[0..copy_len];
            }
        }

        const rp_val = c.getPropertyStr(ctx, opts_val, "reusePort");
        defer c.freeValue(ctx, rp_val);
        if (c.isBool(rp_val) != 0) {
            reuse_port = c.toBool(ctx, rp_val) != 0;
        }

        const ws_obj_val = c.getPropertyStr(ctx, opts_val, "websocket");
        defer c.freeValue(ctx, ws_obj_val);
        if (c.isObject(ws_obj_val) != 0) {
            http_native.ws_enabled = true;
            const open_val = c.getPropertyStr(ctx, ws_obj_val, "open");
            defer c.freeValue(ctx, open_val);
            if (c.isFunction(ctx, open_val) != 0) {
                http_native.ws_on_open = c.dupValue(ctx, open_val);
            }
            const msg_val = c.getPropertyStr(ctx, ws_obj_val, "message");
            defer c.freeValue(ctx, msg_val);
            if (c.isFunction(ctx, msg_val) != 0) {
                http_native.ws_on_message = c.dupValue(ctx, msg_val);
            }
            const close_val = c.getPropertyStr(ctx, ws_obj_val, "close");
            defer c.freeValue(ctx, close_val);
            if (c.isFunction(ctx, close_val) != 0) {
                http_native.ws_on_close = c.dupValue(ctx, close_val);
            }
        }
    } else if (c.isNumber(opts_val) != 0) {
        port = extractPortFromVal(ctx, opts_val, 3000) orelse {
            throwTypeError(ctx, "port must be an integer in 0..65535");
            return c.JS_EXCEPTION;
        };
    }

    const parsed_addr = if (std.Io.net.IpAddress.parseIp4(hostname, port)) |a4|
        a4
    else |_| if (std.Io.net.IpAddress.parseIp6(hostname, port)) |a6|
        a6
    else |_| {
        throwTypeError(ctx, "invalid hostname (IP literals only, e.g. '127.0.0.1' or '0.0.0.0')");
        return c.JS_EXCEPTION;
    };

    var canon_buf: [64]u8 = undefined;
    const canon_host = switch (parsed_addr) {
        .ip4 => |a| std.fmt.bufPrint(&canon_buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch "0.0.0.0",
        .ip6 => |a| blk: {
            const s = std.fmt.bufPrint(&canon_buf, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
                @as(u16, a.bytes[0]) << 8 | a.bytes[1],
                @as(u16, a.bytes[2]) << 8 | a.bytes[3],
                @as(u16, a.bytes[4]) << 8 | a.bytes[5],
                @as(u16, a.bytes[6]) << 8 | a.bytes[7],
                @as(u16, a.bytes[8]) << 8 | a.bytes[9],
                @as(u16, a.bytes[10]) << 8 | a.bytes[11],
                @as(u16, a.bytes[12]) << 8 | a.bytes[13],
                @as(u16, a.bytes[14]) << 8 | a.bytes[15],
            }) catch "::";
            break :blk s;
        },
    };
    if (!allowListen(ctx, hostname, port) and !allowListen(ctx, canon_host, port)) return c.JS_EXCEPTION;

    const handler_val = argv[1];
    if (c.isFunction(ctx, handler_val) == 0) {
        if (c.isObject(handler_val) != 0) {
            // routes table passed as second argument
            http_native.handler_fn = c.dupValue(ctx, handler_val);
            http_native.handler_ctx = ctx;
            http_native.handler_arity = 5;
        } else {
            throwTypeError(ctx, "handler must be a function or routes object");
            return c.JS_EXCEPTION;
        }
    } else {
        http_native.handler_fn = c.dupValue(ctx, handler_val);
        http_native.handler_ctx = ctx;
        const len_val = c.getPropertyStr(ctx, handler_val, "length");
        defer c.freeValue(ctx, len_val);
        var arity: i32 = 4;
        if (c.toInt32(ctx, &arity, len_val) == 0 and arity >= 0 and arity <= 4) {
            // Only use reduced arity when the function doesn't reference `arguments` or `...rest`
            const str_val = c.toString(ctx, handler_val);
            defer c.freeValue(ctx, str_val);
            var slen: usize = 0;
            if (c.toCStringLen(ctx, &slen, str_val)) |cstr| {
                defer c.freeCString(ctx, cstr);
                const src = cstr[0..slen];
                if (std.mem.indexOf(u8, src, "arguments") != null or std.mem.indexOf(u8, src, "...") != null) {
                    arity = 4;
                }
            }
            http_native.handler_arity = @intCast(arity);
        } else {
            http_native.handler_arity = 4;
        }
    }

    // TLS must be fully configured before the listener starts accepting.
    if (!loadTlsFromOptions(ctx, opts_val)) {
        return c.JS_EXCEPTION;
    }

    // Re-check listen permission after all JS getters/coercions (handler.length,
    // handler.toString(), tls option getters) in case permissions were revoked.
    if (!allowListen(ctx, hostname, port) and !allowListen(ctx, canon_host, port)) return c.JS_EXCEPTION;

    const loop_ptr = engine.getEventLoop() orelse {
        throwTypeError(ctx, "no event loop");
        return c.JS_EXCEPTION;
    };

    http_native.init(&loop_ptr.loop, parsed_addr, reuse_port) catch |err| {
        cli.errorMsg("cannot start server on port {d}: {s}", .{ port, @errorName(err) });
        throwTypeError(ctx, "failed to start server (is the port in use?)");
        return c.JS_EXCEPTION;
    };

    process_api.enableServerSignalTrap();

    if (c.isObject(opts_val) != 0) {
        const sig_val = c.getPropertyStr(ctx, opts_val, "signal");
        defer c.freeValue(ctx, sig_val);
        if (fetch_api.getAbortSignalData(ctx, sig_val) != null) {
            _ = fetch_api.attachServerToSignal(ctx, sig_val);
        }
    }

    const server_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, server_obj, "port", c.newInt32(ctx, @intCast(http_native.bound_port)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, server_obj, "close", c.newCFunction(ctx, serverCloseCallback, "close", 1), c.PROP_C_W_E);
    return server_obj;
}

pub fn setup(ctx: ?*c.Context) void {
    http_native.setupStrings(ctx);
    api_ws.setup(ctx);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const http_obj = c.newObject(ctx);
    const serve_func = c.newCFunction(ctx, &serveCallback, "serve", 2);
    _ = c.definePropertyValueStr(ctx, http_obj, "serve", serve_func, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, global, "http", http_obj, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

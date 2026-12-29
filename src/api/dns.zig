//! JS binding: global `dns` namespace:
//!   dns.resolve(host, rrtype?, options?)
//!   dns.resolve4(host, options?)
//!   dns.resolve6(host, options?)
//!   dns.resolveTxt(host, options?)
//!   dns.resolveMx(host, options?)
//!   dns.resolveCname(host, options?)
//!   dns.resolveSrv(host, options?)
//!   dns.resolveNs(host, options?)
//!   dns.resolvePtr(host, options?)

const std = @import("std");
const c = @import("../c.zig").c;
const dns_wire = @import("../net/dns_wire.zig");
const dns_native = @import("../net/dns_native.zig");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");

fn formatIpAddr(ip: std.Io.net.IpAddress, out: *[64]u8) []const u8 {
    return switch (ip) {
        .ip4 => |a| std.fmt.bufPrint(out, "{}.{}.{}.{}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch "",
        .ip6 => |a| dns_wire.formatIp6(a.bytes, out),
    };
}

fn checkNetPerm(ctx: ?*c.Context, server: std.Io.net.IpAddress) bool {
    var ip_buf: [64]u8 = undefined;
    const ip_str = formatIpAddr(server, &ip_buf);
    const port = server.getPort();
    const policy = perm.global();
    const allowed_net = policy.checkNet(ip_str, port) == .allowed;
    const allowed_ip = !policy.needsIpValidation() or policy.checkResolvedIp(server) == .allowed;
    if (allowed_net and allowed_ip) return true;
    var detail_buf: [80]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ ip_str, port }) catch ip_str;
    _ = deny.throw(ctx, "dns.resolve", .net, detail);
    return false;
}

fn parseOptions(
    ctx: ?*c.Context,
    opts: c.Value,
    server_out: *std.Io.net.IpAddress,
    use_system_ns_out: *bool,
    timeout_out: *u64,
    tcp_out: *bool,
) bool {
    if (c.isUndefined(opts) != 0 or c.isNull(opts) != 0) return true;
    if (c.isObject(opts) == 0) {
        _ = c.throwTypeError(ctx, "dns.resolve: options must be an object");
        return false;
    }

    const sv = c.getPropertyStr(ctx, opts, "server");
    defer c.freeValue(ctx, sv);
    if (c.isUndefined(sv) == 0) {
        if (c.isString(sv) == 0) {
            _ = c.throwTypeError(ctx, "dns.resolve: options.server must be a string");
            return false;
        }
        const cs = c.toCString(ctx, sv) orelse return false;
        defer c.freeCString(ctx, cs);
        server_out.* = dns_wire.parseServerSpec(std.mem.span(cs)) catch {
            _ = c.throwTypeError(ctx, "dns.resolve: invalid options.server");
            return false;
        };
        use_system_ns_out.* = false;
    }

    const tv = c.getPropertyStr(ctx, opts, "timeoutMs");
    defer c.freeValue(ctx, tv);
    if (c.isUndefined(tv) == 0) {
        if (c.isNumber(tv) == 0) {
            _ = c.throwTypeError(ctx, "dns.resolve: options.timeoutMs must be a number");
            return false;
        }
        var t_i32: i32 = 0;
        if (c.toInt32(ctx, &t_i32, tv) == -1 or t_i32 <= 0) {
            _ = c.throwTypeError(ctx, "dns.resolve: options.timeoutMs must be > 0");
            return false;
        }
        timeout_out.* = @intCast(t_i32);
    }

    const tcpv = c.getPropertyStr(ctx, opts, "tcp");
    defer c.freeValue(ctx, tcpv);
    if (c.isUndefined(tcpv) == 0) {
        tcp_out.* = c.toBool(ctx, tcpv) > 0;
    }

    return true;
}

fn doResolve(
    ctx: ?*c.Context,
    host_val: c.Value,
    qtype: dns_wire.RecordType,
    opts_val: c.Value,
) c.Value {
    if (c.isString(host_val) == 0) {
        _ = c.throwTypeError(ctx, "dns.resolve: host must be a string");
        return c.JS_EXCEPTION;
    }
    const host_cs = c.toCString(ctx, host_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, host_cs);
    const host = std.mem.span(host_cs);

    var server = dns_native.defaultServer();
    var use_system_ns = true;
    var timeout_ms: u64 = dns_native.DEFAULT_TIMEOUT_MS;
    var force_tcp = false;
    if (!parseOptions(ctx, opts_val, &server, &use_system_ns, &timeout_ms, &force_tcp)) return c.JS_EXCEPTION;

    if (!checkNetPerm(ctx, server)) return c.JS_EXCEPTION;

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);

    dns_native.submitQuery(ctx, host, qtype, server, use_system_ns, timeout_ms, force_tcp, cap[0], cap[1]) catch |err| {
        const msg = switch (err) {
            error.InvalidName => "dns.resolve: invalid hostname",
            error.TooManyQueries => "dns.resolve: too many concurrent DNS queries",
            else => "dns.resolve: failed to submit DNS query",
        };
        const err_obj = c.newError(ctx);
        if (c.isException(err_obj) != 0) {
            c.freeValue(ctx, promise);
            return c.JS_EXCEPTION;
        }
        _ = c.setPropertyStr(ctx, err_obj, "message", c.newStringLen(ctx, msg.ptr, msg.len));
        var argv = [_]c.Value{err_obj};
        const r = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &argv);
        c.freeValue(ctx, r);
        c.freeValue(ctx, err_obj);
        return promise;
    };

    return promise;
}

fn jsResolve(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "dns.resolve(host, rrtype?, options?) requires at least 1 argument");
        return c.JS_EXCEPTION;
    }
    var qtype: dns_wire.RecordType = .A;
    var opts_val: c.Value = c.JS_UNDEFINED;

    if (argc >= 2) {
        if (c.isString(argv[1]) != 0) {
            const rt_cs = c.toCString(ctx, argv[1]) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, rt_cs);
            qtype = dns_wire.RecordType.parse(std.mem.span(rt_cs)) orelse {
                _ = c.throwTypeError(ctx, "dns.resolve: unsupported rrtype (expected A, AAAA, CNAME, MX, NS, PTR, SRV, TXT)");
                return c.JS_EXCEPTION;
            };
            if (argc >= 3) opts_val = argv[2];
        } else if (c.isObject(argv[1]) != 0) {
            opts_val = argv[1];
        } else if (c.isUndefined(argv[1]) == 0) {
            _ = c.throwTypeError(ctx, "dns.resolve: rrtype must be a string");
            return c.JS_EXCEPTION;
        }
    }

    return doResolve(ctx, argv[0], qtype, opts_val);
}

fn makeTypedResolver(comptime qtype: dns_wire.RecordType) *const c.CFunction {
    return &(struct {
        fn call(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
            if (argc < 1) {
                _ = c.throwTypeError(ctx, "dns.resolve*: host argument required");
                return c.JS_EXCEPTION;
            }
            const opts = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
            return doResolve(ctx, argv[0], qtype, opts);
        }
    }).call;
}

pub fn setup(ctx: ?*c.Context) void {
    dns_native.init();
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const obj = c.newObject(ctx);
    const methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
        .{ .name = "resolve", .func = &jsResolve, .len = 3 },
        .{ .name = "resolve4", .func = makeTypedResolver(.A), .len = 2 },
        .{ .name = "resolve6", .func = makeTypedResolver(.AAAA), .len = 2 },
        .{ .name = "resolveTxt", .func = makeTypedResolver(.TXT), .len = 2 },
        .{ .name = "resolveMx", .func = makeTypedResolver(.MX), .len = 2 },
        .{ .name = "resolveCname", .func = makeTypedResolver(.CNAME), .len = 2 },
        .{ .name = "resolveSrv", .func = makeTypedResolver(.SRV), .len = 2 },
        .{ .name = "resolveNs", .func = makeTypedResolver(.NS), .len = 2 },
        .{ .name = "resolvePtr", .func = makeTypedResolver(.PTR), .len = 2 },
    };
    for (methods) |m| {
        const f = c.newCFunction(ctx, m.func, m.name, m.len);
        _ = c.definePropertyValueStr(ctx, obj, m.name, f, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    }
    _ = c.definePropertyValueStr(ctx, global, "dns", obj, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

pub fn deinit() void {
    dns_native.deinit();
}

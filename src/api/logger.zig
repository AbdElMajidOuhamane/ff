const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;

pub const MAX_LOG_LINE_BYTES: usize = 16 * 1024;
pub const MAX_LOG_FIELDS: usize = 64;

var last_test_log_buf: [MAX_LOG_LINE_BYTES]u8 = undefined;
var last_test_log_len: usize = 0;

var logger_class_id: c.ClassID = 0;

pub const LogLevel = enum(u8) {
    debug = 10,
    info = 20,
    warn = 30,
    @"error" = 40,
    silent = 50,

    pub fn name(self: LogLevel) []const u8 {
        return switch (self) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .@"error" => "error",
            .silent => "silent",
        };
    }

    pub fn fromStr(s: []const u8) ?LogLevel {
        if (std.ascii.eqlIgnoreCase(s, "debug")) return .debug;
        if (std.ascii.eqlIgnoreCase(s, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(s, "warn")) return .warn;
        if (std.ascii.eqlIgnoreCase(s, "error")) return .@"error";
        if (std.ascii.eqlIgnoreCase(s, "silent")) return .silent;
        return null;
    }
};

const LoggerState = struct {
    level: LogLevel = .info,
    bindings: c.Value = c.JS_UNDEFINED,
};

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn appendJsonEscaped(buf: []u8, pos: *usize, s: []const u8) void {
    std.debug.assert(pos.* <= buf.len);
    if (pos.* < buf.len) {
        buf[pos.*] = '"';
        pos.* += 1;
    }
    for (s) |ch| {
        const esc: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (esc) |e| {
            if (pos.* + e.len >= buf.len) break;
            @memcpy(buf[pos.* .. pos.* + e.len], e);
            pos.* += e.len;
        } else if (ch < 0x20) {
            var tmp: [6]u8 = undefined;
            const u = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{ch}) catch break;
            if (pos.* + u.len >= buf.len) break;
            @memcpy(buf[pos.* .. pos.* + u.len], u);
            pos.* += u.len;
        } else {
            if (pos.* + 1 >= buf.len) break;
            buf[pos.*] = ch;
            pos.* += 1;
        }
    }
    if (pos.* < buf.len) {
        buf[pos.*] = '"';
        pos.* += 1;
    }
}

fn appendSliceBounded(buf: []u8, pos: *usize, s: []const u8) void {
    std.debug.assert(pos.* <= buf.len);
    const avail = buf.len -| pos.*;
    const n = @min(avail, s.len);
    @memcpy(buf[pos.* .. pos.* + n], s[0..n]);
    pos.* += n;
    std.debug.assert(pos.* <= buf.len);
}

pub fn formatJsonLogHeader(buf: []u8, level: LogLevel, ts_ms: i64, msg: []const u8) usize {
    std.debug.assert(buf.len >= 64);
    var pos: usize = 0;
    var hdr_tmp: [128]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_tmp, "{{\"level\":\"{s}\",\"time\":{d},\"msg\":", .{
        level.name(),
        ts_ms,
    }) catch return 0;
    appendSliceBounded(buf, &pos, hdr);
    appendJsonEscaped(buf, &pos, msg);
    std.debug.assert(pos <= buf.len);
    return pos;
}

fn appendObjectFields(ctx: ?*c.Context, buf: []u8, pos: *usize, obj: c.Value) void {
    if (c.isObject(obj) == 0 or c.isArray(ctx, obj) != 0 or c.isNull(obj) != 0) return;
    var ptab: [*c]c.PropertyEnum = null;
    var plen: u32 = 0;
    if (c.getOwnPropertyNames(ctx, &ptab, &plen, obj, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) != 0) return;
    defer c.freePropertyEnum(ctx, ptab, plen);

    const bound = @min(@as(usize, plen), MAX_LOG_FIELDS);
    var i: usize = 0;
    while (i < bound) : (i += 1) {
        const atom = ptab[i].atom;
        const k_cstr = c.atomToCString(ctx, atom) orelse continue;
        defer c.freeCString(ctx, k_cstr);
        const key = std.mem.span(k_cstr);
        if (std.mem.eql(u8, key, "level") or std.mem.eql(u8, key, "time") or std.mem.eql(u8, key, "msg")) continue;

        const prop_val = c.getProperty(ctx, obj, atom);
        defer c.freeValue(ctx, prop_val);
        if (c.isUndefined(prop_val) != 0 or c.isFunction(ctx, prop_val) != 0) continue;

        const json_val = c.jsonStringify(ctx, prop_val, c.JS_UNDEFINED, c.JS_UNDEFINED);
        defer c.freeValue(ctx, json_val);
        if (c.isException(json_val) != 0 or c.isString(json_val) == 0) continue;

        var vlen: usize = 0;
        const vptr = c.toCStringLen(ctx, &vlen, json_val) orelse continue;
        defer c.freeCString(ctx, vptr);

        appendSliceBounded(buf, pos, ",");
        appendJsonEscaped(buf, pos, key);
        appendSliceBounded(buf, pos, ":");
        appendSliceBounded(buf, pos, vptr[0..vlen]);
    }
}

fn emitLog(
    ctx: ?*c.Context,
    state: *const LoggerState,
    level: LogLevel,
    argc: c_int,
    argv: [*c]c.Value,
) c.Value {
    if (@backingInt(level) < @backingInt(state.level)) return c.JS_UNDEFINED;

    var msg_slice: []const u8 = "";
    var msg_ptr: ?[*:0]const u8 = null;
    defer if (msg_ptr) |p| c.freeCString(ctx, p);

    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        var mlen: usize = 0;
        if (c.toCStringLen(ctx, &mlen, argv[0])) |p| {
            msg_ptr = p;
            msg_slice = p[0..mlen];
        }
    }

    var buf: [MAX_LOG_LINE_BYTES]u8 = undefined;
    var pos = formatJsonLogHeader(buf[0 .. buf.len - 2], level, nowMs(), msg_slice);
    appendObjectFields(ctx, buf[0 .. buf.len - 2], &pos, state.bindings);
    if (argc >= 2) appendObjectFields(ctx, buf[0 .. buf.len - 2], &pos, argv[1]);
    buf[pos] = '}';
    pos += 1;
    buf[pos] = '\n';
    pos += 1;
    std.debug.assert(pos <= buf.len);

    if (comptime builtin.is_test) {
        @memcpy(last_test_log_buf[0..pos], buf[0..pos]);
        last_test_log_len = pos;
    } else {
        _ = std.c.write(std.c.STDOUT_FILENO, buf[0..pos].ptr, pos);
    }
    return c.JS_UNDEFINED;
}

fn loggerGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, logger_class_id) orelse return;
    const state: *LoggerState = @ptrCast(@alignCast(ptr));
    c.markValue(rt, state.bindings, mark_func);
}

fn loggerFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, logger_class_id) orelse return;
    const state: *LoggerState = @ptrCast(@alignCast(ptr));
    c.freeValueRT(rt, state.bindings);
    std.heap.smp_allocator.destroy(state);
}

fn mergeBindings(ctx: ?*c.Context, base: c.Value, extra: c.Value) c.Value {
    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    const sources = [_]c.Value{ base, extra };
    for (sources) |src| {
        if (c.isObject(src) == 0 or c.isNull(src) != 0 or c.isArray(ctx, src) != 0) continue;
        var ptab: [*c]c.PropertyEnum = null;
        var plen: u32 = 0;
        if (c.getOwnPropertyNames(ctx, &ptab, &plen, src, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) != 0) continue;
        defer c.freePropertyEnum(ctx, ptab, plen);
        const bound = @min(@as(usize, plen), MAX_LOG_FIELDS);
        var i: usize = 0;
        while (i < bound) : (i += 1) {
            const atom = ptab[i].atom;
            const v = c.getProperty(ctx, src, atom);
            _ = c.setProperty(ctx, out, atom, v);
        }
    }
    return out;
}

fn createLoggerObj(ctx: ?*c.Context, proto: c.Value, level: LogLevel, bindings: c.Value) c.Value {
    std.debug.assert(ctx != null);
    const state = std.heap.smp_allocator.create(LoggerState) catch return c.throwOutOfMemory(ctx);
    state.* = .{ .level = level, .bindings = c.dupValue(ctx, bindings) };
    const obj = c.newObjectProtoClass(ctx, proto, logger_class_id);
    if (c.isException(obj) != 0) {
        c.freeValue(ctx, state.bindings);
        std.heap.smp_allocator.destroy(state);
        return obj;
    }
    c.setOpaque(obj, state);
    return obj;
}

fn jsLoggerConstructor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    var level: LogLevel = .info;
    var bindings: c.Value = c.JS_UNDEFINED;

    if (argc >= 1 and c.isObject(argv[0]) != 0) {
        const lvl_v = c.getPropertyStr(ctx, argv[0], "level");
        defer c.freeValue(ctx, lvl_v);
        if (c.isString(lvl_v) != 0) {
            var llen: usize = 0;
            if (c.toCStringLen(ctx, &llen, lvl_v)) |lptr| {
                defer c.freeCString(ctx, lptr);
                level = LogLevel.fromStr(lptr[0..llen]) orelse {
                    return c.throwTypeError(ctx, "Invalid log level");
                };
            }
        }
        const b_v = c.getPropertyStr(ctx, argv[0], "bindings");
        if (c.isObject(b_v) != 0 and c.isNull(b_v) == 0) {
            bindings = b_v;
        } else {
            c.freeValue(ctx, b_v);
        }
    }
    defer c.freeValue(ctx, bindings);

    const proto = if (c.isUndefined(new_target) == 0) blk: {
        const p = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isException(p) != 0 or c.isObject(p) == 0) {
            c.freeValue(ctx, p);
            break :blk c.getClassProto(ctx, logger_class_id);
        }
        break :blk p;
    } else c.getClassProto(ctx, logger_class_id);
    defer c.freeValue(ctx, proto);

    return createLoggerObj(ctx, proto, level, bindings);
}

fn makeLogFn(comptime level: LogLevel) fn (?*c.Context, c.Value, c_int, [*c]c.Value) callconv(.c) c.Value {
    return struct {
        fn call(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
            const ptr = c.getOpaque2(ctx, this_val, logger_class_id) orelse return c.JS_EXCEPTION;
            const state: *const LoggerState = @ptrCast(@alignCast(ptr));
            return emitLog(ctx, state, level, argc, argv);
        }
    }.call;
}

fn jsLoggerSetLevel(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, logger_class_id) orelse return c.JS_EXCEPTION;
    const state: *LoggerState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.throwTypeError(ctx, "setLevel(level) requires a level string");
    var llen: usize = 0;
    const lptr = c.toCStringLen(ctx, &llen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, lptr);
    state.level = LogLevel.fromStr(lptr[0..llen]) orelse return c.throwTypeError(ctx, "Invalid log level");
    return c.JS_UNDEFINED;
}

fn jsLoggerGetLevel(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, logger_class_id) orelse return c.JS_EXCEPTION;
    const state: *const LoggerState = @ptrCast(@alignCast(ptr));
    const n = state.level.name();
    return c.newStringLen(ctx, n.ptr, n.len);
}

fn jsLoggerChild(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, logger_class_id) orelse return c.JS_EXCEPTION;
    const state: *const LoggerState = @ptrCast(@alignCast(ptr));
    const extra = if (argc >= 1) argv[0] else c.JS_UNDEFINED;
    const merged = mergeBindings(ctx, state.bindings, extra);
    if (c.isException(merged) != 0) return merged;
    defer c.freeValue(ctx, merged);

    const proto = c.getClassProto(ctx, logger_class_id);
    defer c.freeValue(ctx, proto);
    return createLoggerObj(ctx, proto, state.level, merged);
}

const logger_class_def = c.ClassDef{
    .class_name = "Logger",
    .finalizer = loggerFinalizer,
    .gc_mark = loggerGcMark,
    .call = null,
    .exotic = null,
};

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (logger_class_id == 0) _ = c.newClassID(rt, &logger_class_id);
    _ = c.newClass(rt, logger_class_id, &logger_class_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "debug", c.newCFunction(ctx, makeLogFn(.debug), "debug", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "info", c.newCFunction(ctx, makeLogFn(.info), "info", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "warn", c.newCFunction(ctx, makeLogFn(.warn), "warn", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "error", c.newCFunction(ctx, makeLogFn(.@"error"), "error", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "setLevel", c.newCFunction(ctx, jsLoggerSetLevel, "setLevel", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "getLevel", c.newCFunction(ctx, jsLoggerGetLevel, "getLevel", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "child", c.newCFunction(ctx, jsLoggerChild, "child", 1), c.PROP_C_W_E);
    c.setClassProto(ctx, logger_class_id, c.dupValue(ctx, proto));

    const ctor = c.newCFunction2(ctx, jsLoggerConstructor, "Logger", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);

    const default_log = createLoggerObj(ctx, proto, .info, c.JS_UNDEFINED);
    c.freeValue(ctx, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "Logger", ctor, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "log", default_log, c.PROP_C_W_E);
}

test "formatJsonLogHeader escapes JSON strings and handles control chars" {
    var buf: [256]u8 = undefined;
    const n = formatJsonLogHeader(&buf, .warn, 12345, "hello \"world\"\n\r\t\\\x07line2");
    try std.testing.expectEqualStrings(
        "{\"level\":\"warn\",\"time\":12345,\"msg\":\"hello \\\"world\\\"\\n\\r\\t\\\\\\u0007line2\"",
        buf[0..n],
    );

    var tiny: [16]u8 = undefined;
    var pos: usize = 0;
    appendJsonEscaped(&tiny, &pos, "abcdef\x01ghijklmnop");
    try std.testing.expect(pos <= tiny.len);

    try std.testing.expectEqual(LogLevel.debug, LogLevel.fromStr("DEBUG").?);
    try std.testing.expectEqual(LogLevel.info, LogLevel.fromStr("info").?);
    try std.testing.expectEqual(LogLevel.warn, LogLevel.fromStr("warn").?);
    try std.testing.expectEqual(LogLevel.@"error", LogLevel.fromStr("error").?);
    try std.testing.expectEqual(LogLevel.silent, LogLevel.fromStr("silent").?);
    try std.testing.expect(LogLevel.fromStr("bogus") == null);
}

test "Logger JS child, levels, bindings, fields, GC and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const script =
        \\const def = new Logger();
        \\const l = new Logger({ level: "debug", bindings: { svc: "api", count: 1 } });
        \\l.debug("d", { extra: true, level: "ignored", time: 0, msg: "ignored", fnVal: () => {}, undef: undefined });
        \\l.info("i");
        \\l.warn();
        \\l.error(null, { arr: [1, 2] });
        \\const child = l.child({ reqId: "r-1" });
        \\const childEmpty = l.child();
        \\child.setLevel("warn");
        \\let err1 = false, err2 = false, err3 = false;
        \\try { new Logger({ level: "bogus" }); } catch (_) { err1 = true; }
        \\try { l.setLevel(); } catch (_) { err2 = true; }
        \\try { l.setLevel("invalid"); } catch (_) { err3 = true; }
        \\const badProtoLog = Reflect.construct(Logger, [], Object.assign(function(){}, { prototype: 123 }));
        \\def.getLevel() === "info" && child.getLevel() === "warn" &&
        \\childEmpty.getLevel() === "debug" && err1 && err2 && err3 && badProtoLog.getLevel() === "info"
    ;
    const val = c.eval(ctx, script, script.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, val);
    try std.testing.expect(c.isException(val) == 0);
    try std.testing.expect(c.toBool(ctx, val) > 0);
    try std.testing.expect(last_test_log_len > 0);
    try std.testing.expect(std.mem.indexOf(u8, last_test_log_buf[0..last_test_log_len], "\"level\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, last_test_log_buf[0..last_test_log_len], "\"arr\":[1,2]") != null);
    c.runGC(rt);
}

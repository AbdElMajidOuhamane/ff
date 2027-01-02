const std = @import("std");
const c = @import("../c.zig").c;
const limits = @import("../util/limits.zig");
const RED = "\x1b[31m";
const YELLOW = "\x1b[33m";
const RESET = "\x1b[0m";
const GREEN = "\x1b[32m";

const LINE_MAX = 4096;

var log_bytes_written: std.atomic.Value(usize) = .{ .raw = 0 };
var log_truncated_noticed: std.atomic.Value(bool) = .{ .raw = false };

pub fn takeLogBudget(requested: usize, limit: usize, written: *std.atomic.Value(usize)) usize {
    if (limit == 0) return requested;
    var cur = written.load(.acquire);
    for (0..65536) |_| {
        if (cur >= limit) return 0;
        const allowed = @min(requested, limit - cur);
        if (written.cmpxchgWeak(cur, cur + allowed, .acq_rel, .acquire)) |actual| {
            cur = actual;
            continue;
        }
        return allowed;
    }
    return 0;
}

fn appendChunk(buf: []u8, len: *usize, s: []const u8) void {
    const space = buf.len - len.*;
    const n = @min(s.len, space);
    @memcpy(buf[len.*..][0..n], s[0..n]);
    len.* += n;
}

fn flush(buf: []u8, len: *usize) void {
    if (len.* == 0) return;
    const requested = len.*;
    const allowed = takeLogBudget(requested, limits.get().max_log_bytes, &log_bytes_written);
    if (allowed > 0) {
        std.debug.print("{s}", .{buf[0..allowed]});
    }
    if (allowed < requested and !log_truncated_noticed.swap(true, .acq_rel)) {
        std.debug.print("\n[console] log limit exceeded; further output suppressed\n", .{});
    }
    len.* = 0;
}

fn stageString(ctx: ?*c.Context, val: c.Value, buf: []u8, len: *usize) void {
    var sval: ?c.Value = null;
    defer if (sval) |s| c.freeValue(ctx, s);
    if (c.isString(val) == 0) {
        // numbers/bools/etc → string via JS_ToString (no more empty lines)
        const s = c.toString(ctx, val);
        if (c.getTag(s) == c.TAG_EXCEPTION) return;
        sval = s;
    }
    var str_len: usize = 0;
    const str_ptr = c.toCStringLen(ctx, &str_len, sval orelse val) orelse return;
    defer c.freeCString(ctx, str_ptr);
    var written: usize = 0;
    while (written < str_len) {
        if (len.* == buf.len) flush(buf, len);
        const n = @min(str_len - written, buf.len - len.*);
        @memcpy(buf[len.*..][0..n], str_ptr[written..][0..n]);
        len.* += n;
        written += n;
    }
}

fn consoleLogCallbackWithColor(ctx: ?*c.Context, argc: c_int, argv: [*c]const c.Value, color: []const u8) void {
    var buf: [LINE_MAX]u8 = undefined;
    var len: usize = 0;
    if (color.len > 0) appendChunk(&buf, &len, color);
    var i: c_int = 0;
    while (i < argc) : (i += 1) {
        if (i > 0) appendChunk(&buf, &len, " ");
        stageString(ctx, argv[@intCast(i)], &buf, &len);
    }
    if (color.len > 0) appendChunk(&buf, &len, RESET);
    appendChunk(&buf, &len, "\n");
    flush(&buf, &len);
}

fn consoleLogCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    consoleLogCallbackWithColor(ctx, argc, argv, "");
    return c.JS_UNDEFINED;
}
fn consoleSlopsCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    consoleLogCallbackWithColor(ctx, argc, argv, YELLOW);
    return c.JS_UNDEFINED;
}
fn consoleRedbalCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    consoleLogCallbackWithColor(ctx, argc, argv, RED);
    return c.JS_UNDEFINED;
}
fn consoleDetailCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    consoleLogCallbackWithColor(ctx, argc, argv, GREEN);
    return c.JS_UNDEFINED;
}

// ── console.time / timeLog / timeEnd ──
const TimerMap = std.StringHashMap(i64);
threadlocal var timers: ?TimerMap = null;

fn timerMap() *TimerMap {
    if (timers == null) {
        timers = TimerMap.init(std.heap.smp_allocator);
    }
    return &timers.?;
}

pub fn deinitThread() void {
    if (timers) |*map| {
        var it = map.keyIterator();
        while (it.next()) |k| {
            std.heap.smp_allocator.free(k.*);
        }
        map.deinit();
        timers = null;
    }
}

fn writeLogLine(line: []const u8) void {
    const requested = line.len;
    const allowed = takeLogBudget(requested, limits.get().max_log_bytes, &log_bytes_written);
    if (allowed > 0) {
        std.debug.print("{s}", .{line[0..allowed]});
    }
    if (allowed < requested and !log_truncated_noticed.swap(true, .acq_rel)) {
        std.debug.print("\n[console] log limit exceeded; further output suppressed\n", .{});
    }
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divTrunc(ts.nsec, std.time.ns_per_ms);
}

const Label = struct {
    ctx: ?*c.Context,
    cstr: ?[*c]const u8,
    slice: []const u8,

    fn deinit(self: Label) void {
        if (self.cstr) |p| c.freeCString(self.ctx, p);
    }
};

fn acquireLabel(ctx: ?*c.Context, argc: c_int, argv: [*c]c.Value) ?Label {
    if (argc < 1) return .{ .ctx = ctx, .cstr = null, .slice = "default" };
    const cstr = c.toCString(ctx, argv[0]) orelse return null;
    return .{ .ctx = ctx, .cstr = cstr, .slice = std.mem.span(cstr) };
}

fn consoleTimeCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    const label = acquireLabel(ctx, argc, argv) orelse return c.JS_EXCEPTION;
    defer label.deinit();
    const map = timerMap();
    const gop = map.getOrPut(label.slice) catch return c.JS_EXCEPTION;
    if (!gop.found_existing) {
        gop.key_ptr.* = std.heap.smp_allocator.dupe(u8, label.slice) catch {
            _ = map.remove(label.slice);
            return c.JS_EXCEPTION;
        };
    }
    gop.value_ptr.* = nowMs();
    return c.JS_UNDEFINED;
}

fn consoleTimeLogCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    const label = acquireLabel(ctx, argc, argv) orelse return c.JS_EXCEPTION;
    defer label.deinit();
    const map = timerMap();
    var buf: [LINE_MAX]u8 = undefined;
    const start = map.get(label.slice) orelse {
        const msg = std.fmt.bufPrint(&buf, "warning: unknown timer '{s}'\n", .{label.slice}) catch "warning: unknown timer\n";
        writeLogLine(msg);
        return c.JS_UNDEFINED;
    };
    const msg = std.fmt.bufPrint(&buf, "{s}: {d}ms\n", .{ label.slice, nowMs() - start }) catch "timer overflow\n";
    writeLogLine(msg);
    return c.JS_UNDEFINED;
}

fn consoleTimeEndCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    const label = acquireLabel(ctx, argc, argv) orelse return c.JS_EXCEPTION;
    defer label.deinit();
    const map = timerMap();
    var buf: [LINE_MAX]u8 = undefined;
    if (map.fetchRemove(label.slice)) |kv| {
        defer std.heap.smp_allocator.free(kv.key);
        const msg = std.fmt.bufPrint(&buf, "{s}: {d}ms\n", .{ label.slice, nowMs() - kv.value }) catch "timer overflow\n";
        writeLogLine(msg);
    } else {
        const msg = std.fmt.bufPrint(&buf, "warning: unknown timer '{s}'\n", .{label.slice}) catch "warning: unknown timer\n";
        writeLogLine(msg);
    }
    return c.JS_UNDEFINED;
}

pub fn setup(ctx: *c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const console_obj = c.newObject(ctx);

    const log_func = c.newCFunction(ctx, consoleLogCallback, "log", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "log", log_func, c.PROP_C_W_E);

    const slops_func = c.newCFunction(ctx, consoleSlopsCallback, "slops", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "slops", slops_func, c.PROP_C_W_E);

    const warn_func = c.newCFunction(ctx, consoleRedbalCallback, "redbal", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "redbal", warn_func, c.PROP_C_W_E);

    const detail_func = c.newCFunction(ctx, consoleDetailCallback, "detail", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "detail", detail_func, c.PROP_C_W_E);

    const error_fn = c.newCFunction(ctx, consoleRedbalCallback, "error", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "error", error_fn, c.PROP_C_W_E);

    const std_warn_fn = c.newCFunction(ctx, consoleSlopsCallback, "warn", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "warn", std_warn_fn, c.PROP_C_W_E);

    const info_fn = c.newCFunction(ctx, consoleLogCallback, "info", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "info", info_fn, c.PROP_C_W_E);

    const debug_fn = c.newCFunction(ctx, consoleLogCallback, "debug", 2);
    _ = c.definePropertyValueStr(ctx, console_obj, "debug", debug_fn, c.PROP_C_W_E);

    const time_fn = c.newCFunction(ctx, consoleTimeCallback, "time", 1); // CHANGED
    _ = c.definePropertyValueStr(ctx, console_obj, "time", time_fn, c.PROP_C_W_E);

    const time_log_fn = c.newCFunction(ctx, consoleTimeLogCallback, "timeLog", 1); // CHANGED
    _ = c.definePropertyValueStr(ctx, console_obj, "timeLog", time_log_fn, c.PROP_C_W_E);

    const time_end_fn = c.newCFunction(ctx, consoleTimeEndCallback, "timeEnd", 1); // CHANGED
    _ = c.definePropertyValueStr(ctx, console_obj, "timeEnd", time_end_fn, c.PROP_C_W_E);

    _ = c.definePropertyValueStr(ctx, global, "console", console_obj, c.PROP_C_W_E);
}

test "takeLogBudget enforces cap without overflow" {
    var written: std.atomic.Value(usize) = .{ .raw = 0 };
    // limit == 0 is unlimited
    try std.testing.expectEqual(@as(usize, 500), takeLogBudget(500, 0, &written));
    try std.testing.expectEqual(@as(usize, 0), written.load(.acquire));

    // exact fit, partial fit, then exhausted
    try std.testing.expectEqual(@as(usize, 20), takeLogBudget(20, 32, &written));
    try std.testing.expectEqual(@as(usize, 12), takeLogBudget(20, 32, &written));
    try std.testing.expectEqual(@as(usize, 0), takeLogBudget(10, 32, &written));
    try std.testing.expectEqual(@as(usize, 32), written.load(.acquire));
}

test "console.time/timeLog/timeEnd handle dynamic and default labels cleanly" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);
    defer deinitThread();

    const script =
        \\console.time("lbl");
        \\console.time("lbl");
        \\console.timeLog("lbl");
        \\console.timeEnd("lbl");
        \\console.timeLog("missing");
        \\console.timeEnd("missing");
        \\console.time();
        \\console.timeEnd();
        \\true;
    ;
    const res = c.eval(ctx, script.ptr, script.len, "<console-time-test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

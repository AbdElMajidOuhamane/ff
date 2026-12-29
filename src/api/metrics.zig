//! Built-in runtime metrics hook (`ff.metrics()` and `ff.metrics.prometheus()`).
//! Computes heap, RSS, CPU, active HTTP/WebSocket connection counts, and event
//! loop lag on demand so idle/hot-path overhead stays negligible.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const http_native = @import("../net/http_native.zig");
const event_loop = @import("../event/loop.zig");

pub const Snapshot = struct {
    uptime_ms: f64,
    heap_used: i64,
    heap_limit: i64,
    malloc_size: i64,
    obj_count: i64,
    rss_bytes: u64,
    http: http_native.HttpMetrics,
    lag_ms: f64,
    max_lag_ms: f64,
    loop_ticks: u64,
    active_timers: usize,
    pid: i32,
    cpu_user_us: u64,
    cpu_system_us: u64,
};

fn readRusage() struct { rss_bytes: u64, cpu_user_us: u64, cpu_system_us: u64 } {
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    if (std.c.getrusage(std.c.rusage.SELF, &ru) != 0) {
        return .{ .rss_bytes = 0, .cpu_user_us = 0, .cpu_system_us = 0 };
    }
    const raw_rss: u64 = @intCast(@max(ru.maxrss, 0));
    // macOS reports ru_maxrss in bytes; Linux reports KiB.
    const rss_bytes: u64 = if (builtin.os.tag == .macos) raw_rss else raw_rss *| 1024;
    const ut_s: u64 = @intCast(@max(ru.utime.sec, 0));
    const ut_us: u64 = @intCast(@max(ru.utime.usec, 0));
    const st_s: u64 = @intCast(@max(ru.stime.sec, 0));
    const st_us: u64 = @intCast(@max(ru.stime.usec, 0));
    return .{
        .rss_bytes = rss_bytes,
        .cpu_user_us = ut_s *| 1_000_000 +| ut_us,
        .cpu_system_us = st_s *| 1_000_000 +| st_us,
    };
}

pub fn collect(ctx: ?*c.Context) Snapshot {
    event_loop.ensureStartTime();
    const now_ns = event_loop.monotonicNowNs();
    const uptime_ns = now_ns -| event_loop.process_start_ns;

    var heap_used: i64 = 0;
    var heap_limit: i64 = 0;
    var malloc_size: i64 = 0;
    var obj_count: i64 = 0;
    if (ctx) |jc| {
        const rt = c.getRuntime(jc);
        var stats: c.MemoryUsage = undefined;
        c.computeMemoryUsage(rt, &stats);
        heap_used = stats.memory_used_size;
        heap_limit = stats.malloc_limit;
        malloc_size = stats.malloc_size;
        obj_count = stats.obj_count;
    }

    const ru = readRusage();
    const hm = http_native.metricsSnapshot();
    const active_timers: usize = if (event_loop.timer_mgr) |tm| tm.activeCount() else 0;

    return .{
        .uptime_ms = @as(f64, @floatFromInt(uptime_ns)) / 1_000_000.0,
        .heap_used = heap_used,
        .heap_limit = heap_limit,
        .malloc_size = malloc_size,
        .obj_count = obj_count,
        .rss_bytes = ru.rss_bytes,
        .http = hm,
        .lag_ms = @as(f64, @floatFromInt(event_loop.metric_last_lag_ns)) / 1_000_000.0,
        .max_lag_ms = @as(f64, @floatFromInt(event_loop.metric_max_lag_ns)) / 1_000_000.0,
        .loop_ticks = event_loop.metric_ticks,
        .active_timers = active_timers,
        .pid = @intCast(std.c.getpid()),
        .cpu_user_us = ru.cpu_user_us,
        .cpu_system_us = ru.cpu_system_us,
    };
}

pub fn formatPrometheus(buf: []u8, snap: Snapshot) []const u8 {
    return std.fmt.bufPrint(buf,
        \\# HELP ff_uptime_seconds Process uptime in seconds.
        \\# TYPE ff_uptime_seconds gauge
        \\ff_uptime_seconds {d:.6}
        \\# HELP ff_memory_heap_used_bytes QuickJS heap memory currently used.
        \\# TYPE ff_memory_heap_used_bytes gauge
        \\ff_memory_heap_used_bytes {d}
        \\# HELP ff_memory_heap_limit_bytes QuickJS malloc limit in bytes.
        \\# TYPE ff_memory_heap_limit_bytes gauge
        \\ff_memory_heap_limit_bytes {d}
        \\# HELP ff_memory_malloc_bytes QuickJS tracked malloc bytes.
        \\# TYPE ff_memory_malloc_bytes gauge
        \\ff_memory_malloc_bytes {d}
        \\# HELP ff_memory_objects_count QuickJS live object count.
        \\# TYPE ff_memory_objects_count gauge
        \\ff_memory_objects_count {d}
        \\# HELP ff_memory_rss_bytes Peak resident set size in bytes.
        \\# TYPE ff_memory_rss_bytes gauge
        \\ff_memory_rss_bytes {d}
        \\# HELP ff_http_active_connections Live HTTP/WebSocket connections.
        \\# TYPE ff_http_active_connections gauge
        \\ff_http_active_connections {d}
        \\# HELP ff_http_active_websockets Live WebSocket server connections.
        \\# TYPE ff_http_active_websockets gauge
        \\ff_http_active_websockets {d}
        \\# HELP ff_http_parked_handlers In-flight async HTTP handlers.
        \\# TYPE ff_http_parked_handlers gauge
        \\ff_http_parked_handlers {d}
        \\# HELP ff_http_requests_total Total HTTP requests dispatched.
        \\# TYPE ff_http_requests_total counter
        \\ff_http_requests_total {d}
        \\# HELP ff_http_errors_5xx_total Total HTTP 5xx responses emitted.
        \\# TYPE ff_http_errors_5xx_total counter
        \\ff_http_errors_5xx_total {d}
        \\# HELP ff_event_loop_lag_seconds Last event loop tick duration in seconds.
        \\# TYPE ff_event_loop_lag_seconds gauge
        \\ff_event_loop_lag_seconds {d:.6}
        \\# HELP ff_event_loop_max_lag_seconds Max observed event loop tick duration in seconds.
        \\# TYPE ff_event_loop_max_lag_seconds gauge
        \\ff_event_loop_max_lag_seconds {d:.6}
        \\# HELP ff_event_loop_ticks_total Total event loop ticks processed.
        \\# TYPE ff_event_loop_ticks_total counter
        \\ff_event_loop_ticks_total {d}
        \\# HELP ff_event_loop_active_timers Currently active timers.
        \\# TYPE ff_event_loop_active_timers gauge
        \\ff_event_loop_active_timers {d}
        \\# HELP ff_process_cpu_user_seconds_total User CPU time in seconds.
        \\# TYPE ff_process_cpu_user_seconds_total counter
        \\ff_process_cpu_user_seconds_total {d:.6}
        \\# HELP ff_process_cpu_system_seconds_total System CPU time in seconds.
        \\# TYPE ff_process_cpu_system_seconds_total counter
        \\ff_process_cpu_system_seconds_total {d:.6}
        \\
    , .{
        snap.uptime_ms / 1000.0,
        snap.heap_used,
        snap.heap_limit,
        snap.malloc_size,
        snap.obj_count,
        snap.rss_bytes,
        snap.http.active_connections,
        snap.http.active_websockets,
        snap.http.parked_handlers,
        snap.http.total_requests,
        snap.http.total_errors_5xx,
        snap.lag_ms / 1000.0,
        snap.max_lag_ms / 1000.0,
        snap.loop_ticks,
        snap.active_timers,
        @as(f64, @floatFromInt(snap.cpu_user_us)) / 1_000_000.0,
        @as(f64, @floatFromInt(snap.cpu_system_us)) / 1_000_000.0,
    }) catch "";
}

fn jsMetricsPrometheus(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const snap = collect(ctx);
    var buf: [4096]u8 = undefined;
    const text = formatPrometheus(&buf, snap);
    return c.newStringLen(ctx, text.ptr, text.len);
}

fn jsMetrics(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc >= 1 and c.isString(argv[0]) != 0) {
        var len: usize = 0;
        const cs = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, cs);
        const fmt = cs[0..len];
        if (std.mem.eql(u8, fmt, "prometheus") or std.mem.eql(u8, fmt, "text")) {
            return jsMetricsPrometheus(ctx, c.JS_UNDEFINED, 0, null);
        }
        return c.throwTypeError(ctx, "Invalid metrics format (expected 'prometheus')");
    }

    const snap = collect(ctx);
    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;

    _ = c.definePropertyValueStr(ctx, out, "uptimeMs", c.newFloat64(ctx, snap.uptime_ms), c.PROP_C_W_E);

    const mem = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, mem, "heapUsed", c.newInt64(ctx, snap.heap_used), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, mem, "heapLimit", c.newInt64(ctx, snap.heap_limit), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, mem, "mallocSize", c.newInt64(ctx, snap.malloc_size), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, mem, "objCount", c.newInt64(ctx, snap.obj_count), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, mem, "rssBytes", c.newInt64(ctx, @intCast(snap.rss_bytes)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "memory", mem, c.PROP_C_W_E);

    const http_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, http_obj, "activeConnections", c.newInt64(ctx, @intCast(snap.http.active_connections)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, http_obj, "activeWebSockets", c.newInt64(ctx, @intCast(snap.http.active_websockets)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, http_obj, "parkedHandlers", c.newInt64(ctx, @intCast(snap.http.parked_handlers)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, http_obj, "totalRequests", c.newInt64(ctx, @intCast(snap.http.total_requests)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, http_obj, "totalErrors5xx", c.newInt64(ctx, @intCast(snap.http.total_errors_5xx)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, http_obj, "maxConnections", c.newInt64(ctx, @intCast(snap.http.max_connections)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "http", http_obj, c.PROP_C_W_E);

    const el = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, el, "lagMs", c.newFloat64(ctx, snap.lag_ms), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, el, "maxLagMs", c.newFloat64(ctx, snap.max_lag_ms), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, el, "ticks", c.newInt64(ctx, @intCast(snap.loop_ticks)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, el, "activeTimers", c.newInt64(ctx, @intCast(snap.active_timers)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "eventLoop", el, c.PROP_C_W_E);

    const proc = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proc, "pid", c.newInt32(ctx, snap.pid), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proc, "cpuUserUs", c.newInt64(ctx, @intCast(snap.cpu_user_us)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proc, "cpuSystemUs", c.newInt64(ctx, @intCast(snap.cpu_system_us)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "process", proc, c.PROP_C_W_E);

    return out;
}

pub fn setup(ctx: *c.Context) void {
    event_loop.ensureStartTime();
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const ff_val = c.getPropertyStr(ctx, global, "ff");
    defer c.freeValue(ctx, ff_val);

    const ff_obj = if (c.isObject(ff_val) != 0)
        c.dupValue(ctx, ff_val)
    else
        c.newObject(ctx);

    const metrics_fn = c.newCFunction(ctx, jsMetrics, "metrics", 1);
    const prom_fn = c.newCFunction(ctx, jsMetricsPrometheus, "prometheus", 0);
    _ = c.definePropertyValueStr(ctx, metrics_fn, "prometheus", prom_fn, c.PROP_C_W_E);

    _ = c.definePropertyValueStr(ctx, ff_obj, "metrics", metrics_fn, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "ff", ff_obj, c.PROP_C_W_E);
}

test "formatPrometheus emits valid exposition text" {
    var buf: [4096]u8 = undefined;
    const text = formatPrometheus(&buf, .{
        .uptime_ms = 1234.5,
        .heap_used = 4096,
        .heap_limit = 65536,
        .malloc_size = 2048,
        .obj_count = 10,
        .rss_bytes = 8 * 1024 * 1024,
        .http = .{
            .active_connections = 3,
            .active_websockets = 1,
            .parked_handlers = 0,
            .total_requests = 42,
            .total_errors_5xx = 2,
            .max_connections = 512,
        },
        .lag_ms = 0.5,
        .max_lag_ms = 2.0,
        .loop_ticks = 99,
        .active_timers = 4,
        .pid = 123,
        .cpu_user_us = 1500,
        .cpu_system_us = 500,
    });
    try std.testing.expect(std.mem.indexOf(u8, text, "# TYPE ff_http_requests_total counter\nff_http_requests_total 42\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ff_http_active_websockets 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ff_http_errors_5xx_total 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ff_event_loop_ticks_total 99\n") != null);
}

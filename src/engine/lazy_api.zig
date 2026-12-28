const std = @import("std");
const assert = std.debug.assert;
const qjs = @import("quickjs_shim.zig");

const sqlite_api = @import("../api/sqlite.zig");
const sql_api = @import("../api/sql.zig");
const ffi_api = @import("../api/ffi.zig");
const worker_mod = @import("../worker/worker.zig");
const child_process_api = @import("../api/child_process.zig");
const websocket_client = @import("../api/websocket_client.zig");
const udp_api = @import("../api/udp.zig");
const tcp_api = @import("../net/tcp_api.zig");
const http = @import("../net/http.zig");
const cron_api = @import("../api/cron.zig");
const crypto_api = @import("../api/crypto.zig");
const url_api = @import("../api/url.zig");
const url_pattern_api = @import("../api/url_pattern.zig");
const text_encoding = @import("../api/text_encoding.zig");
const fetch_api = @import("../api/fetch.zig");
const fs_api = @import("../api/fs.zig");
const permissions_api = @import("../api/permissions.zig");
const writable_stream = @import("../types/writable_stream.zig");
const compression_api = @import("../api/compression.zig");
const router_api = @import("../api/router.zig");
const text_utils = @import("../api/text_utils.zig");
const redis_api = @import("../api/redis.zig");
const web_events = @import("../api/web_events.zig");
const jwt = @import("../api/jwt.zig");
const s3 = @import("../api/s3.zig");
const schema = @import("../api/schema.zig");
const web_store = @import("../api/web_store.zig");
const logger = @import("../api/logger.zig");
const kv_api = @import("../api/kv.zig");
const queue_api = @import("../api/queue.zig");
const embed_api = @import("../api/embed.zig");
const metrics_api = @import("../api/metrics.zig");
const sandbox_api = @import("../api/sandbox_api.zig");
const pubsub_api = @import("../api/pubsub.zig");
const message_channel_api = @import("../api/message_channel.zig");
const dns_api = @import("../api/dns.zig");
const toml_native = @import("../api/toml_native.zig");
const csv_native = @import("../api/csv_native.zig");
const resilience = @import("../api/resilience.zig");

// ── TigerStyle Lazy Global API Registry ─────────────────────────────────────
// Heavy subsystems are registered as self-replacing getters on `globalThis`
// instead of eagerly running all 16 `setup(ctx)` functions at Runtime.init().
// First access deletes the lazy accessor, initializes the EventLoop if needed,
// runs `setup(ctx)` once, and returns the real data property. Subsequent
// accesses have zero overhead.

pub const ApiId = enum(u6) {
    sqlite,
    sql,
    ffi,
    worker,
    child_process,
    websocket,
    udp,
    tcp,
    http,
    cron,
    crypto,
    url,
    url_pattern,
    text_encoding,
    fetch,
    fs,
    permissions,
    writable_stream,
    compression,
    router,
    text_utils,
    redis,
    web_events,
    jwt,
    s3,
    schema,
    web_store,
    logger,
    kv,
    queue,
    pubsub,
    message_channel,
    dns,
    toml,
    csv,
    resilience,
};

const Entry = struct {
    name: [:0]const u8,
    api: ApiId,
    needs_loop: bool,

    comptime {
        assert(@sizeOf(Entry) <= 24);
        assert(@alignOf(Entry) >= @alignOf(usize));
    }
};

const ENTRIES = [_]Entry{
    .{ .name = "Database", .api = .sqlite, .needs_loop = false },
    .{ .name = "sql", .api = .sql, .needs_loop = true },
    .{ .name = "SQL", .api = .sql, .needs_loop = true },
    .{ .name = "ffi", .api = .ffi, .needs_loop = true },
    .{ .name = "Worker", .api = .worker, .needs_loop = true },
    .{ .name = "structuredClone", .api = .worker, .needs_loop = true },
    .{ .name = "child_process", .api = .child_process, .needs_loop = true },
    .{ .name = "WebSocket", .api = .websocket, .needs_loop = true },
    .{ .name = "udp", .api = .udp, .needs_loop = true },
    .{ .name = "tcp", .api = .tcp, .needs_loop = true },
    .{ .name = "http", .api = .http, .needs_loop = true },
    .{ .name = "ff", .api = .cron, .needs_loop = true },
    .{ .name = "crypto", .api = .crypto, .needs_loop = true },
    .{ .name = "Crypto", .api = .crypto, .needs_loop = true },
    .{ .name = "CryptoKey", .api = .crypto, .needs_loop = true },
    .{ .name = "SubtleCrypto", .api = .crypto, .needs_loop = true },
    .{ .name = "btoa", .api = .crypto, .needs_loop = true },
    .{ .name = "atob", .api = .crypto, .needs_loop = true },
    .{ .name = "URL", .api = .url, .needs_loop = false },
    .{ .name = "URLSearchParams", .api = .url, .needs_loop = false },
    .{ .name = "URLPattern", .api = .url_pattern, .needs_loop = false },
    .{ .name = "TextEncoder", .api = .text_encoding, .needs_loop = false },
    .{ .name = "TextDecoder", .api = .text_encoding, .needs_loop = false },
    .{ .name = "TextEncoderStream", .api = .text_encoding, .needs_loop = false },
    .{ .name = "TextDecoderStream", .api = .text_encoding, .needs_loop = false },
    .{ .name = "fetch", .api = .fetch, .needs_loop = true },
    .{ .name = "AbortController", .api = .fetch, .needs_loop = true },
    .{ .name = "AbortSignal", .api = .fetch, .needs_loop = true },
    .{ .name = "fs", .api = .fs, .needs_loop = true },
    .{ .name = "permissions", .api = .permissions, .needs_loop = false },
    .{ .name = "WritableStream", .api = .writable_stream, .needs_loop = false },
    .{ .name = "WritableStreamDefaultWriter", .api = .writable_stream, .needs_loop = false },
    .{ .name = "WritableStreamDefaultController", .api = .writable_stream, .needs_loop = false },
    .{ .name = "TransformStream", .api = .writable_stream, .needs_loop = false },
    .{ .name = "TransformStreamDefaultController", .api = .writable_stream, .needs_loop = false },
    .{ .name = "MessageChannel", .api = .message_channel, .needs_loop = false },
    .{ .name = "MessagePort", .api = .message_channel, .needs_loop = false },
    .{ .name = "CountQueuingStrategy", .api = .writable_stream, .needs_loop = false },
    .{ .name = "ByteLengthQueuingStrategy", .api = .writable_stream, .needs_loop = false },
    .{ .name = "CompressionStream", .api = .compression, .needs_loop = false },
    .{ .name = "DecompressionStream", .api = .compression, .needs_loop = false },
    .{ .name = "Router", .api = .router, .needs_loop = false },
    .{ .name = "escapeHtml", .api = .text_utils, .needs_loop = false },
    .{ .name = "redis", .api = .redis, .needs_loop = true },
    .{ .name = "Redis", .api = .redis, .needs_loop = true },
    .{ .name = "DOMException", .api = .web_events, .needs_loop = false },
    .{ .name = "Event", .api = .web_events, .needs_loop = false },
    .{ .name = "CustomEvent", .api = .web_events, .needs_loop = false },
    .{ .name = "EventTarget", .api = .web_events, .needs_loop = false },
    .{ .name = "ErrorEvent", .api = .web_events, .needs_loop = false },
    .{ .name = "MessageEvent", .api = .web_events, .needs_loop = false },
    .{ .name = "CloseEvent", .api = .web_events, .needs_loop = false },
    .{ .name = "PromiseRejectionEvent", .api = .web_events, .needs_loop = false },
    .{ .name = "jwt", .api = .jwt, .needs_loop = false },
    .{ .name = "S3Client", .api = .s3, .needs_loop = false },
    .{ .name = "validate", .api = .schema, .needs_loop = false },
    .{ .name = "Schema", .api = .schema, .needs_loop = false },
    .{ .name = "cookies", .api = .web_store, .needs_loop = false },
    .{ .name = "Cache", .api = .web_store, .needs_loop = false },
    .{ .name = "RateLimiter", .api = .web_store, .needs_loop = false },
    .{ .name = "log", .api = .logger, .needs_loop = false },
    .{ .name = "Logger", .api = .logger, .needs_loop = false },
    .{ .name = "KV", .api = .kv, .needs_loop = false },
    .{ .name = "Queue", .api = .queue, .needs_loop = true },
    .{ .name = "pubsub", .api = .pubsub, .needs_loop = true },
    .{ .name = "BroadcastChannel", .api = .pubsub, .needs_loop = true },
    .{ .name = "dns", .api = .dns, .needs_loop = true },
    .{ .name = "TOML", .api = .toml, .needs_loop = false },
    .{ .name = "CSV", .api = .csv, .needs_loop = false },
    .{ .name = "CircuitBreaker", .api = .resilience, .needs_loop = false },
    .{ .name = "retry", .api = .resilience, .needs_loop = true },
};

comptime {
    // Bitmask fits in u64.
    assert(@typeInfo(ApiId).@"enum".field_names.len <= 64);
    // Magic index fits in c_int.
    assert(ENTRIES.len <= 128);
}

var initialized_mask: u64 = 0;
var g_ensure_loop: ?*const fn () void = null;
var g_setup_fn: ?*const fn (?*qjs.Context, ApiId) void = null;

pub fn reset() void {
    initialized_mask = 0;
    g_ensure_loop = null;
    g_setup_fn = null;
}

pub fn isInitialized(api: ApiId) bool {
    const bit: u64 = @as(u64, 1) << @backingInt(api);
    return (initialized_mask & bit) != 0;
}

fn markInitialized(api: ApiId) void {
    const bit: u64 = @as(u64, 1) << @backingInt(api);
    initialized_mask |= bit;
}

fn runSetup(ctx: ?*qjs.Context, api: ApiId) void {
    assert(ctx != null);
    switch (api) {
        .sqlite => sqlite_api.setup(ctx.?),
        .sql => sql_api.setup(ctx),
        .ffi => ffi_api.setup(ctx.?),
        .worker => worker_mod.setup(ctx),
        .child_process => child_process_api.setup(ctx.?),
        .websocket => websocket_client.setup(ctx),
        .udp => udp_api.setup(ctx),
        .tcp => tcp_api.setup(ctx.?),
        .http => http.setup(ctx),
        .cron => {
            cron_api.setup(ctx.?);
            embed_api.setup(ctx.?);
            metrics_api.setup(ctx.?);
            sandbox_api.setup(ctx.?);
        },
        .crypto => crypto_api.setup(ctx.?),
        .url => url_api.setup(ctx.?),
        .url_pattern => url_pattern_api.setup(ctx.?),
        .text_encoding => text_encoding.setup(ctx.?),
        .fetch => fetch_api.setup(ctx),
        .fs => fs_api.setup(ctx.?),
        .permissions => permissions_api.setup(ctx.?),
        .writable_stream => writable_stream.setup(ctx),
        .compression => compression_api.setup(ctx),
        .router => router_api.setup(ctx),
        .text_utils => text_utils.setup(ctx),
        .redis => redis_api.setup(ctx),
        .web_events => web_events.setup(ctx),
        .jwt => jwt.setup(ctx),
        .s3 => s3.setup(ctx),
        .schema => schema.setup(ctx),
        .web_store => web_store.setup(ctx),
        .logger => logger.setup(ctx),
        .kv => kv_api.setup(ctx.?),
        .queue => queue_api.setup(ctx.?),
        .pubsub => pubsub_api.setup(ctx.?),
        .message_channel => message_channel_api.setup(ctx),
        .dns => dns_api.setup(ctx.?),
        .toml => toml_native.setup(ctx.?),
        .csv => csv_native.setup(ctx.?),
        .resilience => resilience.setup(ctx),
    }
}

pub fn installAll(ctx: ?*qjs.Context, global: qjs.Value, ensure_loop_fn: *const fn () void) void {
    installAllWith(ctx, global, ensure_loop_fn, runSetup);
}

pub fn installAllWith(
    ctx: ?*qjs.Context,
    global: qjs.Value,
    ensure_loop_fn: *const fn () void,
    setup_fn: *const fn (?*qjs.Context, ApiId) void,
) void {
    assert(ctx != null);
    initialized_mask = 0;
    g_ensure_loop = ensure_loop_fn;
    g_setup_fn = setup_fn;

    for (ENTRIES, 0..) |entry, idx| {
        const atom = qjs.newAtom(ctx, entry.name.ptr);
        defer qjs.freeAtom(ctx, atom);
        const getter = qjs.newCFunctionMagic(ctx, lazyGetter, "get", 0, qjs.JS_CFUNC_generic_magic, @intCast(idx));
        const setter = qjs.newCFunctionMagic(ctx, lazySetter, "set", 1, qjs.JS_CFUNC_generic_magic, @intCast(idx));
        _ = qjs.definePropertyGetSet(
            ctx,
            global,
            atom,
            getter,
            setter,
            qjs.PROP_CONFIGURABLE | qjs.PROP_ENUMERABLE,
        );
    }
}

fn deleteAccessorsForApi(ctx: ?*qjs.Context, global: qjs.Value, api: ApiId) void {
    for (ENTRIES) |e| {
        if (e.api != api) continue;
        const atom = qjs.newAtom(ctx, e.name.ptr);
        defer qjs.freeAtom(ctx, atom);
        _ = qjs.deleteProperty(ctx, global, atom, 0);
    }
}

fn lazyGetter(
    ctx: ?*qjs.Context,
    _: qjs.Value,
    _: c_int,
    _: [*c]qjs.Value,
    magic: c_int,
) callconv(.c) qjs.Value {
    assert(ctx != null);
    assert(magic >= 0);
    assert(magic < ENTRIES.len);
    const entry = ENTRIES[@intCast(magic)];

    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);

    if (!isInitialized(entry.api)) {
        deleteAccessorsForApi(ctx, global, entry.api);
        if (entry.needs_loop) {
            if (g_ensure_loop) |ensure_fn| ensure_fn();
        }
        if (g_setup_fn) |setup_fn| setup_fn(ctx, entry.api);
        markInitialized(entry.api);
    }
    assert(isInitialized(entry.api));
    return qjs.getPropertyStr(ctx, global, entry.name.ptr);
}

fn lazySetter(
    ctx: ?*qjs.Context,
    this_val: qjs.Value,
    argc: c_int,
    argv: [*c]qjs.Value,
    magic: c_int,
) callconv(.c) qjs.Value {
    assert(ctx != null);
    assert(magic >= 0);
    assert(magic < ENTRIES.len);
    const entry = ENTRIES[@intCast(magic)];

    const atom = qjs.newAtom(ctx, entry.name.ptr);
    defer qjs.freeAtom(ctx, atom);
    _ = qjs.deleteProperty(ctx, this_val, atom, 0);

    const val = if (argc > 0) qjs.dupValue(ctx, argv[0]) else qjs.JS_UNDEFINED;
    _ = qjs.definePropertyValue(ctx, this_val, atom, val, qjs.PROP_C_W_E);
    return qjs.JS_UNDEFINED;
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

var test_loop_calls: u32 = 0;
fn testEnsureLoop() void {
    test_loop_calls += 1;
}

fn testSetupStub(ctx: ?*qjs.Context, api: ApiId) void {
    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);
    const fn_stub = qjs.newCFunction(ctx, struct {
        fn f(_: ?*qjs.Context, _: qjs.Value, _: c_int, _: [*c]qjs.Value) callconv(.c) qjs.Value {
            return qjs.JS_UNDEFINED;
        }
    }.f, "stub", 0);
    switch (api) {
        .url => _ = qjs.definePropertyValueStr(ctx, global, "URL", fn_stub, qjs.PROP_C_W_E),
        .sqlite => _ = qjs.definePropertyValueStr(ctx, global, "Database", fn_stub, qjs.PROP_C_W_E),
        .writable_stream => _ = qjs.definePropertyValueStr(ctx, global, "WritableStream", fn_stub, qjs.PROP_C_W_E),
        .compression => _ = qjs.definePropertyValueStr(ctx, global, "CompressionStream", fn_stub, qjs.PROP_C_W_E),
        .router => _ = qjs.definePropertyValueStr(ctx, global, "Router", fn_stub, qjs.PROP_C_W_E),
        .text_utils => _ = qjs.definePropertyValueStr(ctx, global, "escapeHtml", fn_stub, qjs.PROP_C_W_E),
        .kv => {
            const obj = qjs.newObject(ctx);
            _ = qjs.definePropertyValueStr(ctx, global, "KV", obj, qjs.PROP_C_W_E);
            qjs.freeValue(ctx, fn_stub);
        },
        .queue => {
            const obj = qjs.newObject(ctx);
            _ = qjs.definePropertyValueStr(ctx, global, "Queue", obj, qjs.PROP_C_W_E);
            qjs.freeValue(ctx, fn_stub);
        },
        .http => {
            const obj = qjs.newObject(ctx);
            _ = qjs.definePropertyValueStr(ctx, global, "http", obj, qjs.PROP_C_W_E);
            qjs.freeValue(ctx, fn_stub);
        },
        else => qjs.freeValue(ctx, fn_stub),
    }
}

test "lazy_api: zero init on boot, self-replacing getter, and setter override" {
    const rt = qjs.newRuntime() orelse return error.OutOfMemory;
    defer qjs.freeRuntime(rt);
    const ctx = qjs.newContext(rt) orelse return error.OutOfMemory;
    defer qjs.freeContext(ctx);
    defer reset();

    test_loop_calls = 0;
    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);
    installAllWith(ctx, global, testEnsureLoop, testSetupStub);

    try std.testing.expectEqual(@as(u64, 0), initialized_mask);
    try std.testing.expectEqual(@as(u32, 0), test_loop_calls);

    // 1. Access URL (needs_loop = false): initializes .url only, not .sqlite or .ffi.
    const js_url = "typeof URL === 'function'";
    const r1 = qjs.eval(ctx, js_url.ptr, js_url.len, "<test>", qjs.EVAL_TYPE_GLOBAL);
    defer qjs.freeValue(ctx, r1);
    try std.testing.expect(qjs.toBool(ctx, r1) == 1);
    try std.testing.expect(isInitialized(.url));
    try std.testing.expect(!isInitialized(.sqlite));
    try std.testing.expect(!isInitialized(.ffi));
    try std.testing.expectEqual(@as(u32, 0), test_loop_calls);

    // 2. Overwriting globalThis.ffi does NOT trigger ffi setup or loop init.
    const js_over = "globalThis.ffi = 123; globalThis.ffi";
    const r2 = qjs.eval(ctx, js_over.ptr, js_over.len, "<test>", qjs.EVAL_TYPE_GLOBAL);
    defer qjs.freeValue(ctx, r2);
    try std.testing.expect(qjs.isException(r2) == 0);
    try std.testing.expectEqual(@as(i32, 123), r2.u.int32);
    try std.testing.expect(!isInitialized(.ffi));
    try std.testing.expectEqual(@as(u32, 0), test_loop_calls);

    // 3. Accessing Database initializes sqlite without starting the event loop.
    const js_db = "typeof Database";
    const r3 = qjs.eval(ctx, js_db.ptr, js_db.len, "<test>", qjs.EVAL_TYPE_GLOBAL);
    defer qjs.freeValue(ctx, r3);
    try std.testing.expect(qjs.isException(r3) == 0);
    try std.testing.expect(isInitialized(.sqlite));
    try std.testing.expectEqual(@as(u32, 0), test_loop_calls);

    // 4. New lazy APIs initialize only their own ApiId and stay loop-free.
    const js_new =
        \\typeof WritableStream === 'function' &&
        \\typeof CompressionStream === 'function' &&
        \\typeof Router === 'function' &&
        \\typeof escapeHtml === 'function' &&
        \\typeof KV === 'object';
    ;
    const r4 = qjs.eval(ctx, js_new.ptr, js_new.len, "<test>", qjs.EVAL_TYPE_GLOBAL);
    defer qjs.freeValue(ctx, r4);
    try std.testing.expect(qjs.toBool(ctx, r4) == 1);
    try std.testing.expect(isInitialized(.writable_stream));
    try std.testing.expect(isInitialized(.compression));
    try std.testing.expect(isInitialized(.router));
    try std.testing.expect(isInitialized(.text_utils));
    try std.testing.expect(isInitialized(.kv));
    try std.testing.expectEqual(@as(u32, 0), test_loop_calls);

    // 5. Accessing loop-dependent API triggers ensure_loop_fn once.
    const js_http = "typeof http === 'object' && typeof http === 'object' && typeof Queue === 'object'";
    const r5 = qjs.eval(ctx, js_http.ptr, js_http.len, "<test>", qjs.EVAL_TYPE_GLOBAL);
    defer qjs.freeValue(ctx, r5);
    try std.testing.expect(qjs.toBool(ctx, r5) == 1);
    try std.testing.expect(isInitialized(.http));
    try std.testing.expect(isInitialized(.queue));
    try std.testing.expectEqual(@as(u32, 2), test_loop_calls);
}

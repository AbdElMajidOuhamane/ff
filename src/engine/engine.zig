const std = @import("std");
const builtin = @import("builtin");
const ffcfg = @import("ffcfg");
const qjs = @import("quickjs_shim.zig");
const mod = @import("../modules/mod.zig");
const EventLoop = @import("../event/loop.zig").EventLoop;
const loop_mod = @import("../event/loop.zig");
const TimerManager = @import("../event/timers.zig").TimerManager;
const microtasks = @import("../event/microtasks.zig");
const console_api = @import("../api/console.zig");
const fs_api = @import("../api/fs.zig");
const process_api = @import("../api/process.zig");
const permissions_api = @import("../api/permissions.zig");
const crypto_api = @import("../api/crypto.zig");
const url_api = @import("../api/url.zig");
const fetch_api = @import("../api/fetch.zig");
const header = @import("../types/headers.zig");
const request = @import("../types/request.zig");
const response = @import("../types/response.zig");
const http = @import("../net/http.zig");
const websocket_client = @import("../api/websocket_client.zig");
const http_native = @import("../net/http_native.zig");
const async_fetch = @import("../net/async_fetch.zig");
const ws_client = @import("../net/ws_client.zig");
const text_encoding = @import("../api/text_encoding.zig");
const json_native = @import("../api/json_native.zig");
const binary_native = @import("../api/binary_native.zig");
const formdata = @import("../types/formdata.zig");
const blob = @import("../types/blob.zig");
const sqlite_api = @import("../api/sqlite.zig");
const worker_mod = @import("../worker/worker.zig");
const sql_api = @import("../api/sql.zig");
const pg_client = @import("../net/pg_client.zig");
const redis_api = @import("../api/redis.zig");
const redis_client = @import("../net/redis_client.zig");
const web_events = @import("../api/web_events.zig");
const ffi_api = @import("../api/ffi.zig");
const udp_api = @import("../api/udp.zig");
const dns_api = @import("../api/dns.zig");
const child_process_api = @import("../api/child_process.zig");
const bcrypt_pool = @import("../crypto/bcrypt_pool.zig");

const gpa = std.heap.smp_allocator;
const limits = @import("../util/limits.zig");
const ts_strip = @import("../util/ts_strip.zig");
const interrupt = @import("interrupt.zig");
const rstream = @import("../types/readable_stream.zig");
const cron_api = @import("../api/cron.zig");
const lazy_api = @import("lazy_api.zig");
const pubsub_api = @import("../api/pubsub.zig");
const perm = @import("../security/permissions.zig");
const tcp_api = @import("../net/tcp_api.zig");
var boot_arena: std.heap.ArenaAllocator = undefined;
var boot_inited: bool = false;

const SabHeader = extern struct {
    refs: std.atomic.Value(u32),
    total_len: usize,
};

fn sabAlloc(_: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const hdr_size = std.mem.alignForward(usize, @sizeOf(SabHeader), 16);
    const total = std.math.add(usize, hdr_size, size) catch return null;
    const mem = gpa.alignedAlloc(u8, .@"16", total) catch return null;
    @memset(mem, 0);
    const hdr: *SabHeader = @ptrCast(@alignCast(mem.ptr));
    hdr.* = .{
        .refs = std.atomic.Value(u32).init(1),
        .total_len = total,
    };
    return mem.ptr + hdr_size;
}

fn sabDup(_: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;
    const hdr_size = std.mem.alignForward(usize, @sizeOf(SabHeader), 16);
    const base: [*]u8 = @as([*]u8, @ptrCast(p)) - hdr_size;
    const hdr: *SabHeader = @ptrCast(@alignCast(base));
    _ = hdr.refs.fetchAdd(1, .acq_rel);
}

fn sabFree(_: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;
    const hdr_size = std.mem.alignForward(usize, @sizeOf(SabHeader), 16);
    const base: [*]u8 = @as([*]u8, @ptrCast(p)) - hdr_size;
    const hdr: *SabHeader = @ptrCast(@alignCast(base));
    if (hdr.refs.fetchSub(1, .acq_rel) == 1) {
        gpa.free(@as([*]align(16) u8, @alignCast(base))[0..hdr.total_len]);
    }
}

const sab_functions = qjs.SharedArrayBufferFunctions{
    .sab_alloc = sabAlloc,
    .sab_free = sabFree,
    .sab_dup = sabDup,
    .sab_opaque = null,
};

pub fn getEventLoop() ?*EventLoop {
    const rt = g_runtime orelse return null;
    return rt.ensureEventLoop() catch return null;
}

fn ensureLoopFromLazy() void {
    _ = getEventLoop();
}

pub fn deinitNetwork() void {
    http_native.deinit();
    ws_client.deinit();
    worker_mod.deinit();
    sql_api.deinit();
    redis_api.deinit();
    dns_api.deinit();
    interrupt.stopMonitor();
}

var g_runtime: ?*Runtime = null;

var timeout_class_id: qjs.ClassID = 0;
var timeout_class_registered: bool = false;

// Timer handle encoded directly in the opaque pointer as
// (((gen << 8) | slot) + 1); +1 keeps slot 0 / gen 0 distinct from NULL.
// Type safety is preserved: getOpaque2 NULL-guards on timeout_class_id, and
// generation matching rejects stale Timeout handles after slot reuse.
const TimeoutHandle = struct {
    slot: u8,
    gen: u32,
};

fn encodeTimeoutOpaque(slot: usize, gen: u32) *anyopaque {
    const packed_val: usize = (@as(usize, gen) << 8) | (slot & 0xFF);
    return @ptrFromInt(packed_val + 1);
}

fn decodeTimeoutOpaque(ptr: *anyopaque) ?TimeoutHandle {
    const raw: usize = @intFromPtr(ptr);
    if (raw == 0) return null;
    const v = raw - 1;
    const slot = v & 0xFF;
    const gen: u32 = @truncate(v >> 8);
    if (slot >= 128 or gen == 0) return null;
    return .{ .slot = @intCast(slot), .gen = gen };
}

fn timeoutFinalizer(rt: ?*qjs.Runtime, val: qjs.Value) callconv(.c) void {
    _ = rt;
    _ = val;
    // No-op: the opaque is a tagged slot/generation handle, not a heap pointer.
}

fn timeoutSlotFromThis(ctx: ?*qjs.Context, this_val: qjs.Value, tm: *const TimerManager) ?u8 {
    const data_ptr = qjs.getOpaque2(ctx, this_val, timeout_class_id) orelse return null;
    const h = decodeTimeoutOpaque(data_ptr) orelse return null;
    if (tm.generation(h.slot) != h.gen) return null;
    return h.slot;
}

fn makeTimeout(ctx: ?*qjs.Context, id: usize, gen: u32) ?qjs.Value {
    ensureTimeoutClass(ctx);
    const obj = qjs.newObjectClass(ctx, @intCast(timeout_class_id));
    qjs.setOpaque(obj, encodeTimeoutOpaque(id, gen));
    return obj;
}

fn ensureTimeoutClass(ctx: ?*qjs.Context) void {
    if (timeout_class_registered) return;
    var timeout_def = qjs.ClassDef{
        .class_name = "Timeout",
        .finalizer = timeoutFinalizer,
    };
    _ = qjs.newClassID(qjs.getRuntime(ctx), &timeout_class_id);
    _ = qjs.newClass(qjs.getRuntime(ctx), timeout_class_id, &timeout_def);
    const timeout_proto = qjs.newObject(ctx);
    const unref_fn = qjs.newCFunction(ctx, Runtime.timeoutUnref, "unref", 0);
    _ = qjs.definePropertyValueStr(ctx, timeout_proto, "unref", unref_fn, qjs.PROP_C_W_E);
    const ref_fn = qjs.newCFunction(ctx, Runtime.timeoutRef, "ref", 0);
    _ = qjs.definePropertyValueStr(ctx, timeout_proto, "ref", ref_fn, qjs.PROP_C_W_E);
    const refresh_fn = qjs.newCFunction(ctx, Runtime.timeoutRefresh, "refresh", 0);
    _ = qjs.definePropertyValueStr(ctx, timeout_proto, "refresh", refresh_fn, qjs.PROP_C_W_E);
    const has_ref_fn = qjs.newCFunction(ctx, Runtime.timeoutHasRef, "hasRef", 0);
    _ = qjs.definePropertyValueStr(ctx, timeout_proto, "hasRef", has_ref_fn, qjs.PROP_C_W_E);
    qjs.setClassProto(ctx, timeout_class_id, timeout_proto);
    timeout_class_registered = true;
}

fn candidateExistsAllowed(entry_dir: ?[]const u8, path: []const u8) bool {
    if (perm.global().checkModuleRead(entry_dir, path) == .denied) return false;
    return mod.pathExists(gpa, path);
}

fn moduleNormalize(ctx: ?*qjs.Context, base_name: [*c]const u8, name: [*c]const u8, opaque_: ?*anyopaque) callconv(.c) [*c]u8 {
    _ = opaque_;
    const base = std.mem.span(base_name);
    const spec = std.mem.span(name);
    const dir = std.fs.path.dirname(base) orelse ".";
    const resolved = mod.resolveSpec(gpa, dir, spec) catch return null;
    defer gpa.free(resolved);
    const entry_dir = perm.getEntryDir();
    const has_ext = std.mem.lastIndexOfScalar(u8, std.fs.path.basename(resolved), '.') != null;
    var path_z: [:0]u8 = undefined;
    if (has_ext) {
        if (perm.global().checkModuleRead(entry_dir, resolved) == .denied) {
            path_z = gpa.allocSentinel(u8, resolved.len, 0) catch return null;
            @memcpy(path_z[0..resolved.len], resolved);
        } else if (std.mem.endsWith(u8, resolved, ".js") and !mod.pathExists(gpa, resolved)) {
            const ts_alt = std.fmt.allocPrint(gpa, "{s}.ts", .{resolved[0 .. resolved.len - 3]}) catch return null;
            defer gpa.free(ts_alt);
            const chosen = if (candidateExistsAllowed(entry_dir, ts_alt)) ts_alt else resolved;
            path_z = gpa.allocSentinel(u8, chosen.len, 0) catch return null;
            @memcpy(path_z[0..chosen.len], chosen);
        } else {
            path_z = gpa.allocSentinel(u8, resolved.len, 0) catch return null;
            @memcpy(path_z[0..resolved.len], resolved);
        }
    } else {
        if (perm.global().checkModuleRead(entry_dir, resolved) == .denied) {
            path_z = gpa.allocSentinel(u8, resolved.len, 0) catch return null;
            @memcpy(path_z[0..resolved.len], resolved);
        } else {
            const ts_path = std.fmt.allocPrint(gpa, "{s}.ts", .{resolved}) catch return null;
            defer gpa.free(ts_path);
            const js_path = std.fmt.allocPrint(gpa, "{s}.js", .{resolved}) catch return null;
            defer gpa.free(js_path);
            const idx_ts = std.fmt.allocPrint(gpa, "{s}/index.ts", .{resolved}) catch return null;
            defer gpa.free(idx_ts);
            const idx_path = std.fmt.allocPrint(gpa, "{s}/index.js", .{resolved}) catch return null;
            defer gpa.free(idx_path);
            const chosen: []const u8 = if (candidateExistsAllowed(entry_dir, ts_path))
                ts_path
            else if (candidateExistsAllowed(entry_dir, js_path))
                js_path
            else if (candidateExistsAllowed(entry_dir, idx_ts))
                idx_ts
            else if (candidateExistsAllowed(entry_dir, idx_path))
                idx_path
            else
                js_path;
            path_z = gpa.allocSentinel(u8, chosen.len, 0) catch return null;
            @memcpy(path_z[0..chosen.len], chosen);
        }
    }
    defer gpa.free(path_z);
    return qjs.js_strdup(ctx, path_z.ptr);
}

fn moduleLoader(ctx: ?*qjs.Context, module_name: [*c]const u8, opaque_: ?*anyopaque) callconv(.c) ?*qjs.ModuleDef {
    _ = opaque_;
    const name = std.mem.span(module_name);
    if (perm.global().checkModuleRead(perm.getEntryDir(), name) == .denied) {
        _ = qjs.throwReferenceError(ctx, "PermissionDenied: import requires --allow-read for '%s'", name.ptr);
        return null;
    }
    const src = mod.readFile(gpa, name) catch {
        _ = qjs.throwReferenceError(ctx, "could not load module filename '%s'", name.ptr);
        return null;
    };
    defer gpa.free(src);
    // QuickJS requires input[input_len] == '\0' (quickjs.h:1034).
    // readFile returns a non-sentinel buffer, so dupeZ it — same
    // pattern as start.zig uses for the entry file.
    const src_z = gpa.dupeSentinel(u8, src, 0) catch {
        _ = qjs.throwReferenceError(ctx, "out of memory loading module '%s'", name.ptr);
        return null;
    };
    defer gpa.free(src_z);
    if (ts_strip.isTypeScriptPath(name)) {
        ts_strip.stripTypesInPlace(src_z[0..src.len]);
    }
    // FIX: blocking stdout write on every module load is Debug-only.
    // In release it stalls the loader path for zero user benefit.
    if (builtin.mode == .debug) {
        std.debug.print("load {s} ({d} bytes) head=[{s}] tail=[{s}]\n", .{
            name,
            src.len,
            if (src.len >= 16) src[0..16] else src,
            if (src.len >= 16) src[src.len - 16 ..] else src,
        });
    }
    const func_val = qjs.eval(ctx, src_z.ptr, src.len, name.ptr, qjs.EVAL_TYPE_MODULE | qjs.EVAL_FLAG_COMPILE_ONLY);
    if (qjs.isException(func_val) != 0) return null;
    const m: *qjs.ModuleDef = @ptrCast(@alignCast(func_val.u.ptr));
    const meta = qjs.getImportMeta(ctx, m);
    if (qjs.isException(meta) == 0 and qjs.isNull(meta) == 0 and qjs.isUndefined(meta) == 0) {
        if (std.mem.indexOfScalar(u8, name, ':') == null) {
            const us = gpa.allocSentinel(u8, name.len + 7, 0) catch null;
            if (us) |uz| {
                defer gpa.free(uz);
                @memcpy(uz[0..7], "file://");
                @memcpy(uz[7..][0..name.len], name);
                _ = qjs.definePropertyValueStr(ctx, meta, "url", qjs.newStringLen(ctx, uz.ptr, name.len + 7), qjs.PROP_C_W_E);
            }
        }
    }
    qjs.freeValue(ctx, meta);
    qjs.freeValue(ctx, func_val);
    return m;
}

// Print an exception value (message, then stack if present) and mark the
// run as failed. Takes ownership of `exc` — the caller must not free it.
// Shared by eval() and evalModule().
fn reportAndFail(self: *Runtime, exc: qjs.Value) void {
    defer qjs.freeValue(self.ctx, exc);
    microtasks.had_error = true;
    const msg = qjs.toCString(self.ctx, exc);
    if (msg) |m| {
        defer qjs.freeCString(self.ctx, m);
        std.debug.print("Error: {s}\n", .{m});
    }
    const stack_val = qjs.getPropertyStr(self.ctx, exc, "stack");
    defer qjs.freeValue(self.ctx, stack_val);
    if (qjs.isException(stack_val) == 0 and qjs.isUndefined(stack_val) == 0) {
        const smsg = qjs.toCString(self.ctx, stack_val);
        if (smsg) |sm| {
            defer qjs.freeCString(self.ctx, sm);
            std.debug.print("{s}\n", .{sm});
        }
    }
}

pub const Runtime = struct {
    ctx: *qjs.Context,
    event_loop: ?*EventLoop = null,
    timer_manager: ?TimerManager = null,

    pub fn init(args: std.process.Args) !*Runtime {
        limits.initFromArgs(args) catch {};
        const lim = limits.get();

        const rt = qjs.newRuntime() orelse return error.InitFailed;
        qjs.setSharedArrayBufferFunctions(rt, &sab_functions);
        // Invariant (quickjs-ng PR #1700): thread native stack reservation is at
        // least 2 * stack_bytes, ensuring QuickJS triggers RangeError before native
        // stack exhaustion (SIGSEGV/SIGBUS).
        qjs.setMaxStackSize(rt, lim.stack_bytes);
        qjs.setMemoryLimit(rt, lim.heap_bytes);
        interrupt.registerRuntime(rt, 0, lim.cpu_budget_ms);
        interrupt.setWallTimeout(lim.wall_timeout_ms);
        qjs.setModuleLoaderFunc(rt, moduleNormalize, moduleLoader, null);
        qjs.setHostPromiseRejectionTracker(rt, microtasks.hostPromiseRejectionTracker, null);

        const ctx = qjs.newContext(rt) orelse return error.InitFailed;

        console_api.setup(ctx);
        process_api.setup(ctx, args);
        header.setup(ctx);
        blob.setup(ctx);
        rstream.setup(ctx);
        formdata.setup(ctx);
        request.setup(ctx);
        response.setup(ctx);
        json_native.setup(ctx);
        binary_native.setup(ctx);

        const global = qjs.getGlobalObject(ctx);
        defer qjs.freeValue(ctx, global);

        lazy_api.installAll(ctx, global, ensureLoopFromLazy);

        const setTimeout_func = qjs.newCFunction(ctx, setTimeoutCallback, "setTimeout", 2);
        const setInterval_func = qjs.newCFunction(ctx, setIntervalCallback, "setInterval", 2);
        const clearTimeout_func = qjs.newCFunction(ctx, clearTimeoutCallback, "clearTimeout", 1);
        const clearInterval_func = qjs.newCFunction(ctx, clearIntervalCallback, "clearInterval", 1);
        const queue_microtask_func = qjs.newCFunction(ctx, queueMicrotaskCallback, "queueMicrotask", 1);

        _ = qjs.definePropertyValueStr(ctx, global, "setTimeout", setTimeout_func, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "setInterval", setInterval_func, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "clearTimeout", clearTimeout_func, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "clearInterval", clearInterval_func, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "queueMicrotask", queue_microtask_func, qjs.PROP_C_W_E);
        setupPerformance(ctx);

        if (!boot_inited) {
            boot_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            boot_inited = true;
        }
        const boot = boot_arena.allocator();

        const runtime = try boot.create(Runtime);
        runtime.* = .{
            .ctx = ctx,
            .event_loop = null,
            .timer_manager = null,
        };
        g_runtime = runtime;
        return runtime;
    }

    pub fn ensureEventLoop(self: *Runtime) !*EventLoop {
        if (self.event_loop) |el| return el;
        if (!boot_inited) {
            boot_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            boot_inited = true;
        }
        const boot = boot_arena.allocator();
        const loop_ptr = try boot.create(EventLoop);
        EventLoop.initInto(loop_ptr);
        async_fetch.setLoop(&loop_ptr.loop);
        ws_client.setLoop(&loop_ptr.loop);
        pg_client.setLoop(&loop_ptr.loop);
        redis_client.setLoop(&loop_ptr.loop);
        ffi_api.setLoop(&loop_ptr.loop);
        fs_api.setLoop(&loop_ptr.loop);
        child_process_api.setLoop(&loop_ptr.loop);
        process_api.setLoop(&loop_ptr.loop);
        worker_mod.setLoop(&loop_ptr.loop);
        bcrypt_pool.setLoop(&loop_ptr.loop);

        self.timer_manager = TimerManager.init(&loop_ptr.loop);
        loop_mod.timer_mgr = &self.timer_manager.?;
        self.event_loop = loop_ptr;
        return loop_ptr;
    }

    pub fn runEventLoop(self: *Runtime) void {
        if (self.event_loop == null) {
            microtasks.pumpMicrotasks(self.ctx);
        }
        if (self.event_loop) |el| {
            el.runWithMicrotasks(self.ctx);
        } else {
            microtasks.flushUnhandledRejections(self.ctx);
        }
    }

    pub fn deinitEventLoop(self: *Runtime) void {
        if (self.event_loop) |el| {
            el.deinit();
            self.event_loop = null;
        }
    }

    fn setTimeoutCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        return scheduleTimeout(ctx, argc, argv, false, true);
    }

    fn setIntervalCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        return scheduleTimeout(ctx, argc, argv, true, true);
    }

    // Numeric-id variants for worker runtimes (no Timeout class there:
    // class IDs are parent-runtime globals). Workers phase consumes these.
    fn wSetTimeoutCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        return scheduleTimeout(ctx, argc, argv, false, false);
    }

    fn wSetIntervalCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        return scheduleTimeout(ctx, argc, argv, true, false);
    }

    pub fn setupWorkerTimers(ctx: ?*qjs.Context) void {
        const global = qjs.getGlobalObject(ctx);
        defer qjs.freeValue(ctx, global);
        const st = qjs.newCFunction(ctx, wSetTimeoutCallback, "setTimeout", 2);
        _ = qjs.definePropertyValueStr(ctx, global, "setTimeout", st, qjs.PROP_C_W_E);
        const si = qjs.newCFunction(ctx, wSetIntervalCallback, "setInterval", 2);
        _ = qjs.definePropertyValueStr(ctx, global, "setInterval", si, qjs.PROP_C_W_E);
        const ct = qjs.newCFunction(ctx, clearTimeoutCallback, "clearTimeout", 1);
        _ = qjs.definePropertyValueStr(ctx, global, "clearTimeout", ct, qjs.PROP_C_W_E);
        const ci = qjs.newCFunction(ctx, clearIntervalCallback, "clearInterval", 1);
        _ = qjs.definePropertyValueStr(ctx, global, "clearInterval", ci, qjs.PROP_C_W_E);
        const qm = qjs.newCFunction(ctx, queueMicrotaskCallback, "queueMicrotask", 1);
        _ = qjs.definePropertyValueStr(ctx, global, "queueMicrotask", qm, qjs.PROP_C_W_E);
        setupPerformance(ctx);
    }

    fn scheduleTimeout(ctx: ?*qjs.Context, argc: c_int, argv: [*c]qjs.Value, interval: bool, as_object: bool) qjs.Value {
        if (argc < 1 or qjs.isFunction(ctx, argv[0]) == 0) {
            _ = qjs.throwTypeError(ctx, "setTimeout requires a function as first argument");
            return qjs.JS_EXCEPTION;
        }
        var ms: i64 = 0;
        if (argc >= 2) _ = qjs.toInt64(ctx, &ms, argv[1]);
        if (ms < 0) ms = 0; // clamp: browsers/Node never drop, they defer
        var nargs: usize = 0;
        if (argc > 2) {
            nargs = @intCast(argc - 2);
            if (nargs > 8) {
                _ = qjs.throwTypeError(ctx, "setTimeout accepts at most 8 callback arguments");
                return qjs.JS_EXCEPTION;
            }
        }
        const rt = g_runtime orelse return qjs.JS_UNDEFINED;
        var sig_val: qjs.Value = qjs.JS_UNDEFINED;
        var sig_owned = false;
        if (argc >= 3 and qjs.isObject(argv[2]) != 0) {
            if (fetch_api.getAbortSignalData(ctx, argv[2]) != null) {
                sig_val = argv[2];
            } else {
                const prop = qjs.getPropertyStr(ctx, argv[2], "signal");
                if (fetch_api.getAbortSignalData(ctx, prop) != null) {
                    sig_val = prop;
                    sig_owned = true;
                } else {
                    qjs.freeValue(ctx, prop);
                }
            }
        }
        defer if (sig_owned) qjs.freeValue(ctx, sig_val);

        if (fetch_api.getAbortSignalData(ctx, sig_val)) |sd| {
            if (sd.aborted) {
                if (as_object) {
                    return makeTimeout(ctx, 128, 0) orelse qjs.throwOutOfMemory(ctx);
                }
                return qjs.newInt32(ctx, -1);
            }
        }

        _ = rt.ensureEventLoop() catch return qjs.throwOutOfMemory(ctx);
        const tm = &rt.timer_manager.?;
        const args_slice: []const qjs.Value = if (nargs > 0) argv[2..][0..nargs] else &.{};
        const id = if (interval)
            tm.setInterval(ctx.?, argv[0], @intCast(ms), args_slice)
        else
            tm.setTimeout(ctx.?, argv[0], @intCast(ms), args_slice);
        const slot = id catch {
            // TypeError, not RangeError: only throwTypeError is verified in-tree.
            _ = qjs.throwTypeError(ctx, "too many timers (max 128)");
            return qjs.JS_EXCEPTION;
        };
        _ = fetch_api.attachTimerToSignal(ctx, sig_val, slot);
        if (as_object) {
            return makeTimeout(ctx, slot, tm.generation(@intCast(slot))) orelse qjs.throwOutOfMemory(ctx);
        }
        return qjs.newInt32(ctx, @intCast(slot));
    }

    fn extractTimeoutId(ctx: ?*qjs.Context, val: qjs.Value, tm: *const TimerManager) ?usize {
        // Timeout object or bare numeric id (back-compat + worker numerics).
        if (qjs.getOpaque2(ctx, val, timeout_class_id)) |ptr| {
            const h = decodeTimeoutOpaque(ptr) orelse return null;
            if (tm.generation(h.slot) != h.gen) return null;
            return @intCast(h.slot);
        }
        if (qjs.isNumber(val) == 0) return null;
        var id: i32 = 0;
        if (qjs.toInt32(ctx, &id, val) != 0) return null;
        if (id < 0 or id >= 128) return null;
        return @intCast(id);
    }

    fn clearTimeoutCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        clearCallback(ctx, argc, argv);
        return qjs.JS_UNDEFINED;
    }

    fn clearIntervalCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        clearCallback(ctx, argc, argv);
        return qjs.JS_UNDEFINED;
    }

    fn clearCallback(ctx: ?*qjs.Context, argc: c_int, argv: [*c]qjs.Value) void {
        const rt = g_runtime orelse return;
        const tm = &(rt.timer_manager orelse return);
        if (argc < 1) return;
        const id = extractTimeoutId(ctx, argv[0], tm) orelse return;
        tm.clear(id);
    }

    fn timeoutUnref(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = argc;
        _ = argv;
        const rt = g_runtime orelse return qjs.JS_UNDEFINED;
        const tm = &(rt.timer_manager orelse return qjs.JS_UNDEFINED);
        const id = timeoutSlotFromThis(ctx, this_val, tm) orelse return qjs.JS_UNDEFINED;
        tm.unrefSlot(id);
        return qjs.dupValue(ctx, this_val);
    }

    fn timeoutRef(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = argc;
        _ = argv;
        const rt = g_runtime orelse return qjs.JS_UNDEFINED;
        const tm = &(rt.timer_manager orelse return qjs.JS_UNDEFINED);
        const id = timeoutSlotFromThis(ctx, this_val, tm) orelse return qjs.JS_UNDEFINED;
        tm.refSlot(id);
        return qjs.dupValue(ctx, this_val);
    }

    fn timeoutRefresh(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = argc;
        _ = argv;
        const rt = g_runtime orelse return qjs.JS_UNDEFINED;
        const tm = &(rt.timer_manager orelse return qjs.JS_UNDEFINED);
        const id = timeoutSlotFromThis(ctx, this_val, tm) orelse return qjs.JS_UNDEFINED;
        tm.refreshSlot(id);
        return qjs.dupValue(ctx, this_val);
    }

    fn timeoutHasRef(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = argc;
        _ = argv;
        const rt = g_runtime orelse return qjs.JS_FALSE;
        const tm = &(rt.timer_manager orelse return qjs.JS_FALSE);
        const id = timeoutSlotFromThis(ctx, this_val, tm) orelse return qjs.JS_FALSE;
        if (id >= 128) return qjs.JS_FALSE;
        return if (tm.isReferenced(id)) qjs.JS_TRUE else qjs.JS_FALSE;
    }

    var perf_origin_ns: i96 = 0;

    fn performanceNow(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        _ = argc;
        _ = argv;
        // Same Io spelling as fs.zig's getIo(); .awake = monotonic
        // (CLOCK_MONOTONIC / UPTIME_RAW), the correct performance.now basis.
        const io = std.Io.Threaded.global_single_threaded.io();
        const now_ns = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
        if (perf_origin_ns == 0) perf_origin_ns = now_ns;
        const ms: f64 = @as(f64, @floatFromInt(now_ns - perf_origin_ns)) / 1e6;
        return qjs.newFloat64(ctx, ms);
    }

    fn reportErrorCallback(ctx: ?*qjs.Context, _: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        if (argc >= 1) {
            const msg_val = if (qjs.isObject(argv[0]) != 0) blk: {
                const m = qjs.getPropertyStr(ctx, argv[0], "message");
                if (qjs.isUndefined(m) == 0) break :blk m;
                qjs.freeValue(ctx, m);
                break :blk qjs.toString(ctx, argv[0]);
            } else qjs.toString(ctx, argv[0]);
            defer qjs.freeValue(ctx, msg_val);
            if (qjs.toCString(ctx, msg_val)) |cstr| {
                defer qjs.freeCString(ctx, cstr);
                std.debug.print("reportError: {s}\n", .{std.mem.span(cstr)});
            }
        }
        return qjs.JS_UNDEFINED;
    }

    fn illegalPerfCtor(ctx: ?*qjs.Context, _: qjs.Value, _: c_int, _: [*c]qjs.Value) callconv(.c) qjs.Value {
        return qjs.throwTypeError(ctx, "Illegal constructor");
    }

    fn performanceToJSON(ctx: ?*qjs.Context, this_val: qjs.Value, _: c_int, _: [*c]qjs.Value) callconv(.c) qjs.Value {
        const obj = qjs.newObject(ctx);
        if (qjs.isException(obj) != 0) return obj;
        const origin = qjs.getPropertyStr(ctx, this_val, "timeOrigin");
        if (qjs.isException(origin) != 0) {
            qjs.freeValue(ctx, obj);
            return origin;
        }
        _ = qjs.definePropertyValueStr(ctx, obj, "timeOrigin", origin, qjs.PROP_C_W_E);
        return obj;
    }

    fn ensureGlobalEventTarget(ctx: ?*qjs.Context) ?qjs.Value {
        const global = qjs.getGlobalObject(ctx);
        defer qjs.freeValue(ctx, global);
        const existing = qjs.getPropertyStr(ctx, global, "__ff_global_et");
        if (qjs.isObject(existing) != 0) return existing;
        qjs.freeValue(ctx, existing);
        const et_ctor = qjs.getPropertyStr(ctx, global, "EventTarget");
        defer qjs.freeValue(ctx, et_ctor);
        if (qjs.isFunction(ctx, et_ctor) == 0) return null;
        const et = qjs.callConstructor(ctx, et_ctor, 0, null);
        if (qjs.isException(et) != 0) {
            qjs.freeValue(ctx, qjs.getException(ctx));
            return null;
        }
        _ = qjs.definePropertyValueStr(ctx, global, "__ff_global_et", qjs.dupValue(ctx, et), qjs.PROP_CONFIGURABLE);
        return et;
    }

    fn globalAddEventListener(ctx: ?*qjs.Context, _: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        const et = ensureGlobalEventTarget(ctx) orelse return qjs.JS_UNDEFINED;
        defer qjs.freeValue(ctx, et);
        const func = qjs.getPropertyStr(ctx, et, "addEventListener");
        defer qjs.freeValue(ctx, func);
        return qjs.call(ctx, func, et, argc, argv);
    }

    fn globalRemoveEventListener(ctx: ?*qjs.Context, _: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        const et = ensureGlobalEventTarget(ctx) orelse return qjs.JS_UNDEFINED;
        defer qjs.freeValue(ctx, et);
        const func = qjs.getPropertyStr(ctx, et, "removeEventListener");
        defer qjs.freeValue(ctx, func);
        return qjs.call(ctx, func, et, argc, argv);
    }

    fn globalDispatchEvent(ctx: ?*qjs.Context, _: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        const et = ensureGlobalEventTarget(ctx) orelse return qjs.JS_FALSE;
        defer qjs.freeValue(ctx, et);
        const func = qjs.getPropertyStr(ctx, et, "dispatchEvent");
        defer qjs.freeValue(ctx, func);
        return qjs.call(ctx, func, et, argc, argv);
    }

    fn setupPerformance(ctx: ?*qjs.Context) void {
        const global = qjs.getGlobalObject(ctx);
        defer qjs.freeValue(ctx, global);

        // self === globalThis + EventTarget delegation + global error handler slots
        _ = qjs.definePropertyValueStr(ctx, global, "self", qjs.dupValue(ctx, global), qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "onerror", qjs.JS_NULL, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "onunhandledrejection", qjs.JS_NULL, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "onrejectionhandled", qjs.JS_NULL, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "addEventListener", qjs.newCFunction(ctx, globalAddEventListener, "addEventListener", 2), qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "removeEventListener", qjs.newCFunction(ctx, globalRemoveEventListener, "removeEventListener", 2), qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "dispatchEvent", qjs.newCFunction(ctx, globalDispatchEvent, "dispatchEvent", 1), qjs.PROP_C_W_E);

        const perf_proto = qjs.newObject(ctx);
        const now_fn = qjs.newCFunction(ctx, performanceNow, "now", 0);
        _ = qjs.definePropertyValueStr(ctx, perf_proto, "now", now_fn, qjs.PROP_C_W_E);
        const to_json_fn = qjs.newCFunction(ctx, performanceToJSON, "toJSON", 0);
        _ = qjs.definePropertyValueStr(ctx, perf_proto, "toJSON", to_json_fn, qjs.PROP_C_W_E);
        web_events.setToStringTag(ctx, perf_proto, "Performance");
        const perf_ctor = qjs.newCFunction2(ctx, illegalPerfCtor, "Performance", 0, qjs.JS_CFUNC_constructor, 0);
        _ = qjs.setConstructor(ctx, perf_ctor, perf_proto);
        const perf = qjs.newObjectProto(ctx, perf_proto);
        qjs.freeValue(ctx, perf_proto);
        var ts_now: std.c.timespec = undefined;
        _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts_now);
        const origin_ms = @as(f64, @floatFromInt(ts_now.sec)) * 1000.0 + @as(f64, @floatFromInt(ts_now.nsec)) / 1_000_000.0;
        _ = qjs.definePropertyValueStr(ctx, perf, "timeOrigin", qjs.newFloat64(ctx, origin_ms), qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "Performance", perf_ctor, qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "performance", perf, qjs.PROP_C_W_E);

        const nav = qjs.newObject(ctx);
        const ua = "fairyfly/" ++ ffcfg.version;
        _ = qjs.definePropertyValueStr(ctx, nav, "userAgent", qjs.newStringLen(ctx, ua.ptr, ua.len), qjs.PROP_C_W_E);
        _ = qjs.definePropertyValueStr(ctx, global, "navigator", nav, qjs.PROP_C_W_E);

        const rep_fn = qjs.newCFunction(ctx, reportErrorCallback, "reportError", 1);
        _ = qjs.definePropertyValueStr(ctx, global, "reportError", rep_fn, qjs.PROP_C_W_E);
    }

    fn microtaskJob(ctx: ?*qjs.Context, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = argc;
        const ret = qjs.call(ctx, argv[0], qjs.JS_UNDEFINED, 0, null);
        if (qjs.isException(ret) != 0) {
            // ctx is optional at the ABI boundary; reportUncaught needs a
            // non-null one. QuickJS never hands us null here, but guard so a
            // null can never panic the runtime.
            if (ctx) |jc| microtasks.reportUncaught(jc, "queueMicrotask error");
            return qjs.JS_UNDEFINED;
        }
        return ret;
    }

    fn queueMicrotaskCallback(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
        _ = this_val;
        if (argc < 1 or qjs.isFunction(ctx, argv[0]) == 0) {
            _ = qjs.throwTypeError(ctx, "queueMicrotask requires a function argument");
            return qjs.JS_EXCEPTION;
        }
        if (qjs.enqueueJob(ctx, microtaskJob, 1, argv) != 0) return qjs.JS_EXCEPTION;
        return qjs.JS_UNDEFINED;
    }

    pub fn deinit(self: *Runtime) void {
        bcrypt_pool.deinit();
        fetch_api.deinitClient();
        process_api.deinit(self.ctx);
        if (self.timer_manager) |*tm| tm.cancelAll();
        microtasks.clearUnhandledRejections(self.ctx);
        pubsub_api.deinitThread(self.ctx);
        lazy_api.reset();
        timeout_class_registered = false;
        timeout_class_id = 0;
        g_runtime = null;
        const rt = qjs.getRuntime(self.ctx);
        qjs.freeContext(self.ctx);
        qjs.freeRuntime(rt);
        loop_mod.timer_mgr = null;
        if (boot_inited) {
            boot_arena.deinit();
            boot_inited = false;
        }
    }

    pub fn eval(self: *Runtime, source: [:0]const u8, filename: [:0]const u8) bool {
        const result = qjs.eval(
            self.ctx,
            source.ptr,
            source.len,
            filename.ptr,
            qjs.EVAL_TYPE_GLOBAL,
        );
        defer qjs.freeValue(self.ctx, result);
        if (qjs.isException(result) != 0) {
            reportAndFail(self, qjs.getException(self.ctx));
            return false;
        }
        microtasks.pumpMicrotasks(self.ctx);
        return true;
    }

    // Script-first parse probe: a plain script keeps script semantics
    // (top-level `this`, sloppy mode, globals). Module mode is only tried when
    // script parsing fails — import/export cannot parse as a script. The cost
    // is one extra parse for modules, zero for scripts, and only at startup.
    pub fn evalModule(self: *Runtime, source: []const u8, filename: [:0]const u8) bool {
        if (!std.mem.startsWith(u8, filename, "<") and !limits.get().sandbox_child) {
            perm.setEntryDir(std.fs.path.dirname(filename) orelse ".");
        }
        var stripped_heap: ?[:0]u8 = null;
        defer if (stripped_heap) |h| gpa.free(h);
        const effective_src: []const u8 = if (ts_strip.isTypeScriptPath(filename)) blk: {
            const copy = gpa.dupeSentinel(u8, source, 0) catch return false;
            ts_strip.stripTypesInPlace(copy[0..source.len]);
            stripped_heap = copy;
            break :blk copy[0..source.len];
        } else source;

        const forced_module = std.mem.endsWith(u8, filename, ".mjs") or std.mem.endsWith(u8, filename, ".mts");
        var is_module = forced_module;
        var flags: c_int = if (forced_module) qjs.EVAL_TYPE_MODULE else qjs.EVAL_TYPE_GLOBAL;

        var fun = qjs.eval(
            self.ctx,
            effective_src.ptr,
            effective_src.len,
            filename.ptr,
            flags | qjs.EVAL_FLAG_COMPILE_ONLY,
        );

        if (!forced_module and qjs.isException(fun) != 0) {
            qjs.freeValue(self.ctx, fun);
            const script_exc = qjs.getException(self.ctx); // clears current_exception
            flags = qjs.EVAL_TYPE_MODULE;
            fun = qjs.eval(
                self.ctx,
                effective_src.ptr,
                effective_src.len,
                filename.ptr,
                flags | qjs.EVAL_FLAG_COMPILE_ONLY,
            );
            if (qjs.isException(fun) != 0) {
                qjs.freeValue(self.ctx, script_exc);
                reportAndFail(self, qjs.getException(self.ctx));
                return false;
            }
            qjs.freeValue(self.ctx, script_exc);
            is_module = true;
        }

        if (qjs.isException(fun) != 0) {
            reportAndFail(self, qjs.getException(self.ctx));
            return false;
        }

        // JS_EvalFunction takes ownership of `fun` (quickjs.c:38085).
        // Do not free `fun` after this call.
        const result = qjs.evalFunction(self.ctx, fun);
        defer qjs.freeValue(self.ctx, result);

        if (qjs.isException(result) != 0) {
            reportAndFail(self, qjs.getException(self.ctx));
            return false;
        }

        // A module's top-level throw is routed into the module promise rather
        // than into JS_EXCEPTION. Inspect it directly.
        if (is_module) {
            const ps = qjs.promiseState(self.ctx, result);
            if (ps == 2) { // JS_PROMISE_REJECTED
                microtasks.discardRejection(self.ctx, result);
                const pr = qjs.promiseResult(self.ctx, result);
                reportAndFail(self, qjs.dupValue(self.ctx, pr));
                return false;
            }
        }

        microtasks.pumpMicrotasks(self.ctx);
        return true;
    }

    pub fn evalBytecode(self: *Runtime, bc: []const u8) bool {
        interrupt.enterJs(0, interrupt.monotonicNowMs());
        defer interrupt.leaveJs(0);

        const obj = qjs.readObject(self.ctx, bc.ptr, bc.len, qjs.READ_OBJ_BYTECODE);
        if (qjs.isException(obj) != 0) {
            qjs.freeValue(self.ctx, obj);
            reportAndFail(self, qjs.getException(self.ctx));
            return false;
        }

        // JS_EvalFunction takes ownership of `obj`.
        const result = qjs.evalFunction(self.ctx, obj);
        defer qjs.freeValue(self.ctx, result);

        if (qjs.isException(result) != 0) {
            reportAndFail(self, qjs.getException(self.ctx));
            return false;
        }

        if (qjs.promiseState(self.ctx, result) == 2) { // JS_PROMISE_REJECTED
            microtasks.discardRejection(self.ctx, result);
            const pr = qjs.promiseResult(self.ctx, result);
            reportAndFail(self, qjs.dupValue(self.ctx, pr));
            return false;
        }

        microtasks.pumpMicrotasks(self.ctx);
        return true;
    }
};

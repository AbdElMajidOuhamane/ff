const std = @import("std");
const xev = @import("xev");
const qjs = @import("../engine/quickjs_shim.zig");
const console_api = @import("../api/console.zig");
const microtasks = @import("../event/microtasks.zig");
const timers_mod = @import("../event/timers.zig");
const port_mod = @import("message_port.zig");
const serialize = @import("serialize.zig");
const crypto_api = @import("../api/crypto.zig");
const thread_marker = @import("thread_marker.zig");
const pubsub_api = @import("../api/pubsub.zig");
const perm = @import("../security/permissions.zig");
const safe_open = @import("../security/safe_open.zig");
const deny = @import("../security/deny.zig");
const web_events = @import("../api/web_events.zig");

const gpa = std.heap.smp_allocator;
const limits = @import("../util/limits.zig");
const interrupt = @import("../engine/interrupt.zig");

pub const MAX_WORKERS = 8;
const POLL_QUANTUM_MS: i32 = 5;

// ── Parent-side state (main thread only — worker threads never touch this) ──

var worker_class_id: qjs.ClassID = 0;
var g_parent_ctx: ?*qjs.Context = null;
var async_h: xev.Async = undefined;
var async_inited: bool = false;
var async_comp: xev.Completion = .{};
var async_armed: bool = false;
var g_loop: ?*xev.Loop = null;

const Slot = struct {
    state: enum { free, alive } = .free,
    thread: ?std.Thread = null,
    port: ?port_mod.MessagePort = null, // parent end
    js_obj: ?qjs.Value = null, // dup'd Worker instance (for onmessage lookup)
};
var slots: [MAX_WORKERS]Slot = @splat(.{});
var slot_gens: [MAX_WORKERS]u32 = @splat(1);

const WorkerHandle = struct {
    slot: u16,
    gen: u32,
};

fn bumpSlotGen(slot: u16) void {
    slot_gens[slot] +%= 1;
    if (slot_gens[slot] == 0) slot_gens[slot] = 1;
}

fn encodeWorkerOpaque(slot: u16, gen: u32) *anyopaque {
    const packed_val: usize = (@as(usize, gen) << 8) | @as(usize, slot);
    return @ptrFromInt(packed_val + 1);
}

fn decodeWorkerOpaque(ptr: ?*anyopaque) ?WorkerHandle {
    const p = ptr orelse return null;
    const raw: usize = @intFromPtr(p);
    if (raw == 0) return null;
    const v = raw - 1;
    const slot = v & 0xFF;
    const gen: u32 = @truncate(v >> 8);
    if (slot >= MAX_WORKERS or gen == 0) return null;
    return .{ .slot = @intCast(slot), .gen = gen };
}

// ── Worker-thread thread-locals (one worker per thread, set by workerMain) ──

threadlocal var tls_port: ?port_mod.MessagePort = null;
threadlocal var tls_tm: ?*timers_mod.TimerManager = null;
threadlocal var tls_perf_origin: i96 = 0;
threadlocal var tls_slot: usize = 0;

pub const isWorkerThread = thread_marker.isWorkerThread;

const WorkerData = struct {
    slot: u16,
    module_path: [:0]u8, // owned
    initial_payload: ?[]u8, // owned, options.data cloned on parent thread
    channel: port_mod.MessagePort, // child end moved to the thread
};

// ── Zig 0.16 filesystem access (mirrors src/api/fs.zig) ──

fn workerIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn fileExists(path: []const u8) bool {
    return if (std.Io.Dir.cwd().access(workerIo(), path, .{})) true else |_| false;
}

// ── Registration (called once from Runtime.init on the parent context) ──

pub fn setup(ctx: ?*qjs.Context) void {
    g_parent_ctx = ctx;
    if (!async_inited) {
        async_h = xev.Async.init() catch unreachable;
        async_inited = true;
        async_armed = false;
    }
    const rt = qjs.getRuntime(ctx);
    _ = qjs.newClassID(rt, &worker_class_id);
    var def = qjs.ClassDef{ .class_name = "Worker", .finalizer = workerFinalizer };
    _ = qjs.newClass(rt, worker_class_id, &def);

    const proto = qjs.newObject(ctx);
    const pm = qjs.newCFunction(ctx, jsPostMessage, "postMessage", 1);
    _ = qjs.definePropertyValueStr(ctx, proto, "postMessage", pm, qjs.PROP_C_W_E);
    const tm = qjs.newCFunction(ctx, jsTerminate, "terminate", 0);
    _ = qjs.definePropertyValueStr(ctx, proto, "terminate", tm, qjs.PROP_C_W_E);

    const ctor = qjs.newCFunction(ctx, jsConstructor, "Worker", 2);
    _ = qjs.setConstructorBit(ctx, ctor, true);
    _ = qjs.setConstructor(ctx, ctor, proto);
    qjs.setClassProto(ctx, worker_class_id, proto);

    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);
    _ = qjs.definePropertyValueStr(ctx, global, "Worker", ctor, qjs.PROP_C_W_E);
    serialize.setup(ctx);
}

fn workerFinalizer(rt: ?*qjs.Runtime, val: qjs.Value) callconv(.c) void {
    _ = rt;
    // No ctx in a finalizer: use the non-ctx getOpaque variant.
    const h = decodeWorkerOpaque(qjs.getOpaque(val, worker_class_id)) orelse return;
    if (slot_gens[h.slot] != h.gen) return;
    terminateSlot(h.slot);
}

// ── Parent-side JS bindings ──

fn jsConstructor(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    if (argc < 1) {
        _ = qjs.throwTypeError(ctx, "Worker requires a module path");
        return qjs.JS_EXCEPTION;
    }
    const path_c = qjs.toCString(ctx, argv[0]) orelse return qjs.JS_EXCEPTION;
    defer qjs.freeCString(ctx, path_c);
    const path = std.mem.span(path_c);

    var initial: ?[]u8 = null;
    if (argc >= 2 and qjs.isObject(argv[1]) != 0) {
        const d = qjs.getPropertyStr(ctx, argv[1], "data");
        if (qjs.isUndefined(d) == 0 and qjs.isException(d) == 0) {
            initial = serialize.stringify(ctx, d) catch {
                // stringify left "value could not be cloned" pending — propagate.
                qjs.freeValue(ctx, d);
                return qjs.JS_EXCEPTION;
            };
        }
        qjs.freeValue(ctx, d);
    }

    // Every failure below is an explicit cleanup: this function returns
    // qjs.Value (not an error union), so `errdefer` cannot fire. Leaking the
    // serialized payload (up to MAX_FRAME) or a pipe pair on a constructible
    // failure is a bug a JS try/catch loop can repeat without bound.
    const slot = allocSlot() orelse {
        if (initial) |b| gpa.free(b);
        _ = qjs.throwTypeError(ctx, "too many workers (max 8)");
        return qjs.JS_EXCEPTION;
    };
    std.debug.assert(slot < MAX_WORKERS);

    const abs = resolveWorkerPath(path) catch {
        freeSlot(slot);
        if (initial) |b| gpa.free(b);
        _ = qjs.throwTypeError(ctx, "Worker module not found");
        return qjs.JS_EXCEPTION;
    };

    if (perm.global().checkModuleRead(perm.getEntryDir(), abs) == .denied) {
        freeSlot(slot);
        gpa.free(abs);
        if (initial) |b| gpa.free(b);
        return deny.throw(ctx, "Worker", .read, path);
    }

    var ch = port_mod.MessagePort.create() catch {
        freeSlot(slot);
        gpa.free(abs);
        if (initial) |b| gpa.free(b);
        _ = qjs.throwInternalError(ctx, "Worker pipe creation failed");
        return qjs.JS_EXCEPTION;
    };
    std.debug.assert(ch.parent.send_fd >= 0);
    std.debug.assert(ch.child.send_fd >= 0);

    const wdata = gpa.create(WorkerData) catch {
        ch.closeAll();
        freeSlot(slot);
        gpa.free(abs);
        if (initial) |b| gpa.free(b);
        _ = qjs.throwOutOfMemory(ctx);
        return qjs.JS_EXCEPTION;
    };
    wdata.* = .{ .slot = slot, .module_path = abs, .initial_payload = initial, .channel = ch.child };

    slots[slot].thread = std.Thread.spawn(.{ .stack_size = limits.get().worker_stack_bytes }, workerMain, .{wdata}) catch {
        // workerMain never ran, so it will not free (wdata, abs, initial,
        // ch.*): undo the ownership transfer here.
        gpa.destroy(wdata);
        ch.closeAll();
        freeSlot(slot);
        gpa.free(abs);
        if (initial) |b| gpa.free(b);
        _ = qjs.throwInternalError(ctx, "Worker thread spawn failed");
        return qjs.JS_EXCEPTION;
    };
    slots[slot].port = ch.parent;
    slots[slot].state = .alive;
    ensureArmed();

    const obj = qjs.newObjectClass(ctx, worker_class_id);
    qjs.setOpaque(obj, encodeWorkerOpaque(slot, slot_gens[slot]));
    // FIX: transfer the newObjectClass ref to the slot and hand the caller a
    // dup. The old code dup'd twice and never released the base ref, so the
    // Worker object could never reach refcount 0 and workerFinalizer (the GC
    // path that terminates + joins the thread) was unreachable after terminate().
    slots[slot].js_obj = obj;
    return qjs.dupValue(ctx, obj);
}

fn handleFromThis(ctx: ?*qjs.Context, this_val: qjs.Value) ?WorkerHandle {
    return decodeWorkerOpaque(qjs.getOpaque2(ctx, this_val, worker_class_id));
}

fn jsPostMessage(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    const h = handleFromThis(ctx, this_val) orelse {
        _ = qjs.throwTypeError(ctx, "postMessage called on invalid Worker");
        return qjs.JS_EXCEPTION;
    };
    if (slot_gens[h.slot] != h.gen or slots[h.slot].state != .alive) {
        _ = qjs.throwInternalError(ctx, "postMessage on terminated Worker");
        return qjs.JS_EXCEPTION;
    }
    const slot = h.slot;
    if (argc < 1) {
        _ = qjs.throwTypeError(ctx, "postMessage requires an argument");
        return qjs.JS_EXCEPTION;
    }
    // FIX (DOD §12): engine-owned view, zero Zig heap per send. The pipe
    // write is synchronous, so the buffer outlives the send by construction.
    const payload = serialize.stringifyView(ctx, argv[0]) catch {
        // stringifyView already threw "value could not be cloned" — propagate.
        return qjs.JS_EXCEPTION;
    };
    defer payload.deinit();
    var port = slots[slot].port orelse {
        _ = qjs.throwInternalError(ctx, "Worker channel closed");
        return qjs.JS_EXCEPTION;
    };
    port.sendMessage(payload.slice()) catch {
        _ = qjs.throwInternalError(ctx, "failed to send message to worker");
        return qjs.JS_EXCEPTION;
    };
    return qjs.JS_UNDEFINED;
}

fn jsTerminate(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = argc;
    _ = argv;
    const h = handleFromThis(ctx, this_val) orelse return qjs.JS_UNDEFINED;
    if (slot_gens[h.slot] != h.gen) return qjs.JS_UNDEFINED;
    terminateSlot(h.slot);
    return qjs.JS_UNDEFINED;
}

// ── Parent-side lifecycle ──

fn allocSlot() ?u16 {
    for (0..MAX_WORKERS) |i| {
        if (slots[i].state == .free) return @intCast(i);
    }
    return null;
}

fn freeSlot(slot: u16) void {
    bumpSlotGen(slot);
    slots[slot] = .{};
}

/// terminate() is idempotent. Closing the parent write end makes the
/// worker's pipe read return EOF, which breaks its loop; join() then reaps
/// the thread (bounded by the 5 ms poll quantum — never hangs on timers
/// because the worker loop only ever blocks in poll, never in xev).
fn terminateSlot(slot: u16) void {
    if (slot >= MAX_WORKERS or slots[slot].state != .alive) return;
    slots[slot].state = .free;
    bumpSlotGen(slot);
    if (slots[slot].port) |*port| {
        port.closeSend();
    }
    if (slots[slot].thread) |*t| {
        t.join();
        slots[slot].thread = null;
    }
    if (slots[slot].port) |*port| {
        port.closeRecv();
        slots[slot].port = null;
    }
    if (slots[slot].js_obj) |o| {
        if (g_parent_ctx) |pctx| qjs.freeValue(pctx, o);
        slots[slot].js_obj = null;
    }
    if (liveCount() == 0 and async_armed and async_inited) {
        async_h.notify() catch {};
    }
}

pub fn setLoop(l: *xev.Loop) void {
    g_loop = l;
}

pub fn arm(l: *xev.Loop) void {
    if (!async_inited or async_armed) return;
    async_armed = true;
    g_loop = l;
    async_h.wait(l, &async_comp, void, null, asyncCb);
}

pub fn ensureArmed() void {
    if (async_armed) return;
    if (g_loop) |l| arm(l);
}

/// Included in loop.zig's `unrefArmed()` so a lingering armed async handle
/// after the last worker terminates does not keep `loop.active -| unrefArmed() > 0`.
pub inline fn unrefAsyncCount() usize {
    if (async_armed and liveCount() == 0) return 1;
    return 0;
}

fn asyncCb(
    _: ?*void,
    l: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch {
        async_armed = false;
        return .disarm;
    };
    if (g_parent_ctx) |ctx| {
        drainCompleted(ctx);
        microtasks.pumpMicrotasks(ctx);
    }
    if (liveCount() > 0) {
        async_armed = true;
        async_h.wait(l, &async_comp, void, null, asyncCb);
    } else {
        async_armed = false;
    }
    return .disarm;
}

fn notifyParent() void {
    if (async_inited) {
        async_h.notify() catch {};
    }
}

pub fn deinit() void {
    for (0..MAX_WORKERS) |i| {
        if (slots[i].state == .alive) {
            terminateSlot(@intCast(i));
        }
    }
    async_armed = false;
    g_loop = null;
}

fn resolveWorkerPath(path: []const u8) ![:0]u8 {
    // Canonicalize to an absolute path immediately so a subsequent
    // process.chdir() cannot redirect the worker thread to another file.
    var abs_buf: [perm.max_path]u8 = undefined;
    if (fileExists(path)) {
        const abs = perm.canonicalizeInput(path, &abs_buf) catch return error.FileNotFound;
        return gpa.dupeSentinel(u8, abs, 0);
    }
    const with_js = try std.fmt.allocPrint(gpa, "{s}.js", .{path});
    defer gpa.free(with_js);
    if (fileExists(with_js)) {
        const abs = perm.canonicalizeInput(with_js, &abs_buf) catch return error.FileNotFound;
        return gpa.dupeSentinel(u8, abs, 0);
    }
    return error.FileNotFound;
}

// ── Parent-side drain (called from the main event loop) ──

pub fn liveCount() usize {
    var n: usize = 0;
    for (slots) |s| {
        if (s.state == .alive) n += 1;
    }
    return n;
}

pub fn drainCompleted(ctx: *qjs.Context) void {
    for (0..MAX_WORKERS) |s| {
        if (slots[s].state != .alive) continue;
        var port = slots[s].port orelse continue;
        // FIX (DOD §12): payload is thread-local scratch — borrowed, not
        // owned. No per-frame free; valid until the next recv on this thread.
        while (port.tryRecvFrame()) |fr| {
            deliverToParent(ctx, @intCast(s), fr);
        }
    }
}

fn deliverToParent(ctx: *qjs.Context, slot: u16, fr: port_mod.Frame) void {
    const obj = slots[slot].js_obj orelse return;
    const is_err = fr.ftype == port_mod.FRAME_ERROR;
    const handler = qjs.getPropertyStr(ctx, obj, if (is_err) "onerror" else "onmessage");
    defer qjs.freeValue(ctx, handler);
    if (qjs.isFunction(ctx, handler) == 0) {
        if (is_err) std.debug.print("[worker] unhandled error: {s}\n", .{fr.payload});
        return;
    }
    const arg = if (is_err) makeErrorEvent(ctx, fr.payload) else blk: {
        const data = serialize.parse(ctx, fr.payload) catch return;
        const ev = qjs.newObject(ctx);
        _ = qjs.definePropertyValueStr(ctx, ev, "data", data, qjs.PROP_C_W_E);
        break :blk ev;
    };
    defer qjs.freeValue(ctx, arg);
    var args = [_]qjs.Value{arg};
    const ret = qjs.call(ctx, handler, obj, 1, &args[0]);
    if (qjs.isException(ret) != 0) {
        const exc = qjs.getException(ctx);
        defer qjs.freeValue(ctx, exc);
        const m = qjs.toCString(ctx, exc);
        if (m) |s| {
            defer qjs.freeCString(ctx, s);
            std.debug.print("worker onmessage error: {s}\n", .{s});
        }
    } else qjs.freeValue(ctx, ret);
}

fn makeErrorEvent(ctx: ?*qjs.Context, msg: []const u8) qjs.Value {
    const m = if (msg.len > 0) msg else "(unknown worker error)";
    const ev = qjs.newObject(ctx);
    const s = qjs.newStringLen(ctx, m.ptr, m.len);
    _ = qjs.definePropertyValueStr(ctx, ev, "message", s, qjs.PROP_C_W_E);
    return ev;
}

// ── Worker thread main ──

fn workerMain(data: *WorkerData) void {
    defer port_mod.deinitThreadScratch();
    defer gpa.destroy(data);
    defer gpa.free(data.module_path);
    defer {
        if (data.initial_payload) |b| gpa.free(b);
    }
    defer data.channel.closeAll();
    thread_marker.setWorkerThread(true);
    defer thread_marker.setWorkerThread(false);
    tls_port = data.channel;
    defer tls_port = null;
    tls_slot = @as(usize, data.slot) + 1;
    defer tls_slot = 0;

    const rt = qjs.newRuntime() orelse return;
    defer qjs.freeRuntime(rt);
    const lim = limits.get();
    qjs.setMaxStackSize(rt, lim.stack_bytes);
    qjs.setMemoryLimit(rt, lim.worker_heap_bytes);
    interrupt.registerRuntime(rt, @as(usize, data.slot) + 1, lim.cpu_budget_ms);

    const ctx = qjs.newContext(rt) orelse return;
    defer qjs.freeContext(ctx);
    defer pubsub_api.deinitThread(ctx);

    var loop = xev.Loop.init(.{}) catch return;
    defer loop.deinit();
    var tm = timers_mod.TimerManager.init(&loop);
    tm.on_error = onWorkerTimerError;
    tls_tm = &tm;
    defer {
        tm.cancelAll();
        tls_tm = null;
    }

    console_api.setup(ctx);
    defer console_api.deinitThread();
    setupWorkerGlobals(ctx, data.initial_payload);

    var canon_buf: [perm.max_path]u8 = undefined;
    const canon_path = perm.canonicalizeInput(data.module_path, &canon_buf) catch {
        sendErrorToParent("could not read worker module");
        return;
    };
    if (perm.global().checkModuleRead(perm.getEntryDir(), canon_path) == .denied) {
        sendErrorToParent("PermissionDenied: Worker module read denied");
        return;
    }
    const fd = safe_open.openPinnedReadNonBlocking(canon_path) catch {
        sendErrorToParent("could not read worker module");
        return;
    };
    defer safe_open.closeFd(fd);
    const src = safe_open.readAllFromFd(gpa, fd, 10 * 1024 * 1024) catch {
        sendErrorToParent("could not read worker module");
        return;
    };
    defer gpa.free(src);
    const src_z = gpa.dupeSentinel(u8, src, 0) catch {
        sendErrorToParent("out of memory");
        return;
    };
    defer gpa.free(src_z);

    interrupt.enterJs(@as(usize, data.slot) + 1, interrupt.monotonicNowMs());
    const res = qjs.eval(ctx, src_z.ptr, src.len, data.module_path.ptr, qjs.EVAL_TYPE_GLOBAL);
    interrupt.leaveJs(@as(usize, data.slot) + 1);
    if (qjs.isException(res) != 0) {
        const exc = qjs.getException(ctx);
        defer qjs.freeValue(ctx, exc);
        const m = qjs.toCString(ctx, exc);
        if (m) |s| {
            defer qjs.freeCString(ctx, s);
            const span = std.mem.span(s);
            sendErrorToParent(span);
            std.debug.print("[worker] error: {s}\n", .{span});
        }
        qjs.freeValue(ctx, res);
        return;
    }
    qjs.freeValue(ctx, res);
    microtasks.pumpMicrotasks(ctx);

    runWorkerLoop(ctx, &loop, &data.channel);
}

fn onWorkerTimerError(ctx: *qjs.Context) void {
    const exc = qjs.getException(ctx);
    defer qjs.freeValue(ctx, exc);
    const m = qjs.toCString(ctx, exc);
    if (m) |s| {
        defer qjs.freeCString(ctx, s);
        const span = std.mem.span(s);
        sendErrorToParent(span);
        std.debug.print("[worker] timer error: {s}\n", .{span});
    }
}

fn sendErrorToParent(msg: []const u8) void {
    if (tls_port) |*p| {
        p.sendError(msg) catch {};
        notifyParent();
    }
}

// ── Worker-side globals: postMessage / onmessage / self / workerData /
//    timers (numeric IDs — no Timeout class: class IDs are per-runtime) ──

fn setupWorkerGlobals(ctx: *qjs.Context, initial_payload: ?[]u8) void {
    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);

    const pm = qjs.newCFunction(ctx, jsWorkerPostMessage, "postMessage", 1);
    _ = qjs.definePropertyValueStr(ctx, global, "postMessage", pm, qjs.PROP_C_W_E);

    _ = qjs.definePropertyValueStr(ctx, global, "self", qjs.dupValue(ctx, global), qjs.PROP_C_W_E);
    _ = qjs.definePropertyValueStr(ctx, global, "onerror", qjs.JS_NULL, qjs.PROP_C_W_E);
    _ = qjs.definePropertyValueStr(ctx, global, "onunhandledrejection", qjs.JS_NULL, qjs.PROP_C_W_E);
    _ = qjs.definePropertyValueStr(ctx, global, "onrejectionhandled", qjs.JS_NULL, qjs.PROP_C_W_E);

    const wd = if (initial_payload) |j| serialize.parse(ctx, j) catch qjs.JS_UNDEFINED else qjs.JS_UNDEFINED;
    _ = qjs.definePropertyValueStr(ctx, global, "workerData", wd, qjs.PROP_C_W_E);

    const st = qjs.newCFunction(ctx, wSetTimeout, "setTimeout", 2);
    _ = qjs.definePropertyValueStr(ctx, global, "setTimeout", st, qjs.PROP_C_W_E);
    const si = qjs.newCFunction(ctx, wSetInterval, "setInterval", 2);
    _ = qjs.definePropertyValueStr(ctx, global, "setInterval", si, qjs.PROP_C_W_E);
    const ct = qjs.newCFunction(ctx, wClearTimeout, "clearTimeout", 1);
    _ = qjs.definePropertyValueStr(ctx, global, "clearTimeout", ct, qjs.PROP_C_W_E);
    const ci = qjs.newCFunction(ctx, wClearInterval, "clearInterval", 1);
    _ = qjs.definePropertyValueStr(ctx, global, "clearInterval", ci, qjs.PROP_C_W_E);
    const qm = qjs.newCFunction(ctx, wQueueMicrotask, "queueMicrotask", 1);
    _ = qjs.definePropertyValueStr(ctx, global, "queueMicrotask", qm, qjs.PROP_C_W_E);

    const perf_proto = qjs.newObject(ctx);
    const now_fn = qjs.newCFunction(ctx, wPerformanceNow, "now", 0);
    _ = qjs.definePropertyValueStr(ctx, perf_proto, "now", now_fn, qjs.PROP_C_W_E);
    const to_json_fn = qjs.newCFunction(ctx, wPerformanceToJSON, "toJSON", 0);
    _ = qjs.definePropertyValueStr(ctx, perf_proto, "toJSON", to_json_fn, qjs.PROP_C_W_E);
    web_events.setToStringTag(ctx, perf_proto, "Performance");
    const perf_ctor = qjs.newCFunction2(ctx, wIllegalCtor, "Performance", 0, qjs.JS_CFUNC_constructor, 0);
    _ = qjs.setConstructor(ctx, perf_ctor, perf_proto);
    const perf = qjs.newObjectProto(ctx, perf_proto);
    qjs.freeValue(ctx, perf_proto);
    var ts_now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts_now);
    const origin_ms = @as(f64, @floatFromInt(ts_now.sec)) * 1000.0 + @as(f64, @floatFromInt(ts_now.nsec)) / 1_000_000.0;
    _ = qjs.definePropertyValueStr(ctx, perf, "timeOrigin", qjs.newFloat64(ctx, origin_ms), qjs.PROP_C_W_E);
    _ = qjs.definePropertyValueStr(ctx, global, "Performance", perf_ctor, qjs.PROP_C_W_E);
    _ = qjs.definePropertyValueStr(ctx, global, "performance", perf, qjs.PROP_C_W_E);
    serialize.setup(ctx);
    crypto_api.setup(ctx);
    pubsub_api.setupWorker(ctx);
}

fn wIllegalCtor(ctx: ?*qjs.Context, _: qjs.Value, _: c_int, _: [*c]qjs.Value) callconv(.c) qjs.Value {
    return qjs.throwTypeError(ctx, "Illegal constructor");
}

fn wPerformanceToJSON(ctx: ?*qjs.Context, this_val: qjs.Value, _: c_int, _: [*c]qjs.Value) callconv(.c) qjs.Value {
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

fn jsWorkerPostMessage(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    if (argc < 1) {
        _ = qjs.throwTypeError(ctx, "postMessage requires an argument");
        return qjs.JS_EXCEPTION;
    }
    const port = tls_port orelse {
        _ = qjs.throwInternalError(ctx, "postMessage outside worker");
        return qjs.JS_EXCEPTION;
    };
    // FIX (DOD §12): same engine-owned view as the parent side.
    const payload = serialize.stringifyView(ctx, argv[0]) catch {
        // stringifyView already threw "value could not be cloned" — propagate.
        return qjs.JS_EXCEPTION;
    };
    defer payload.deinit();
    port.sendMessage(payload.slice()) catch {
        _ = qjs.throwInternalError(ctx, "failed to send message to parent");
        return qjs.JS_EXCEPTION;
    };
    notifyParent();
    return qjs.JS_UNDEFINED;
}

fn wScheduleTimeout(ctx: ?*qjs.Context, argc: c_int, argv: [*c]qjs.Value, interval: bool) qjs.Value {
    if (argc < 1 or qjs.isFunction(ctx, argv[0]) == 0) {
        _ = qjs.throwTypeError(ctx, "setTimeout requires a function as first argument");
        return qjs.JS_EXCEPTION;
    }
    var ms: i64 = 0;
    if (argc >= 2) _ = qjs.toInt64(ctx, &ms, argv[1]);
    if (ms < 0) ms = 0;
    var nargs: usize = 0;
    if (argc > 2) {
        nargs = @intCast(argc - 2);
        if (nargs > 8) {
            _ = qjs.throwTypeError(ctx, "setTimeout accepts at most 8 callback arguments");
            return qjs.JS_EXCEPTION;
        }
    }
    const tm = tls_tm orelse return qjs.JS_UNDEFINED;
    const args_slice: []const qjs.Value = if (nargs > 0) argv[2..][0..nargs] else &.{};
    const id = if (interval)
        tm.setInterval(ctx.?, argv[0], @intCast(ms), args_slice)
    else
        tm.setTimeout(ctx.?, argv[0], @intCast(ms), args_slice);
    const slot = id catch {
        _ = qjs.throwTypeError(ctx, "too many timers (max 128)");
        return qjs.JS_EXCEPTION;
    };
    return qjs.newInt32(ctx, @intCast(slot));
}

fn wSetTimeout(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    return wScheduleTimeout(ctx, argc, argv, false);
}

fn wSetInterval(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    return wScheduleTimeout(ctx, argc, argv, true);
}

fn wClearTimeout(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    const tm = tls_tm orelse return qjs.JS_UNDEFINED;
    if (argc < 1) return qjs.JS_UNDEFINED;
    var id: i32 = 0;
    _ = qjs.toInt32(ctx, &id, argv[0]);
    if (id < 0 or id >= 128) return qjs.JS_UNDEFINED;
    tm.clear(@intCast(id));
    return qjs.JS_UNDEFINED;
}

fn wClearInterval(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    const tm = tls_tm orelse return qjs.JS_UNDEFINED;
    if (argc < 1) return qjs.JS_UNDEFINED;
    var id: i32 = 0;
    _ = qjs.toInt32(ctx, &id, argv[0]);
    if (id < 0 or id >= 128) return qjs.JS_UNDEFINED;
    tm.clear(@intCast(id));
    return qjs.JS_UNDEFINED;
}

fn wMicrotaskJob(ctx: ?*qjs.Context, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = argc;
    const ret = qjs.call(ctx, argv[0], qjs.JS_UNDEFINED, 0, null);
    if (qjs.isException(ret) != 0) {
        const exc = qjs.getException(ctx);
        defer qjs.freeValue(ctx, exc);
        const msg = qjs.toCString(ctx, exc);
        if (msg) |m| {
            defer qjs.freeCString(ctx, m);
            const span = std.mem.span(s: {
                break :s m;
            });
            sendErrorToParent(span);
            std.debug.print("queueMicrotask error: {s}\n", .{span});
        }
        return qjs.JS_UNDEFINED;
    }
    return ret;
}

fn wQueueMicrotask(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    if (argc < 1 or qjs.isFunction(ctx, argv[0]) == 0) {
        _ = qjs.throwTypeError(ctx, "queueMicrotask requires a function argument");
        return qjs.JS_EXCEPTION;
    }
    if (qjs.enqueueJob(ctx, wMicrotaskJob, 1, argv) != 0) return qjs.JS_EXCEPTION;
    return qjs.JS_UNDEFINED;
}

fn wPerformanceNow(ctx: ?*qjs.Context, this_val: qjs.Value, argc: c_int, argv: [*c]qjs.Value) callconv(.c) qjs.Value {
    _ = this_val;
    _ = argc;
    _ = argv;
    const io = std.Io.Threaded.global_single_threaded.io();
    const now_ns = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    if (tls_perf_origin == 0) tls_perf_origin = now_ns;
    const ms: f64 = @as(f64, @floatFromInt(now_ns - tls_perf_origin)) / 1e6;
    return qjs.newFloat64(ctx, ms);
}

// ── Worker event loop ──
//
// Single thread: block in poll() (never in xev), then pump xev with
// .no_wait. Blocking only in poll means terminate() → join() is bounded
// by POLL_QUANTUM_MS no matter how far out worker timers are scheduled.
// Exit condition: EOF on the pipe (parent closed its write end via
// terminate()). There is deliberately no idle-exit: the worker lives
// until terminate(), so late postMessage calls still get delivered.

fn runWorkerLoop(ctx: *qjs.Context, loop: *xev.Loop, port: *const port_mod.MessagePort) void {
    // A4 FIX: drain queued frames per wake (was 1 frame per poll — N queued
    // frames cost N polls + N xev ticks), capped at 64 per wake so a message
    // flood can't starve timers/microtasks. EOF still breaks out (parent
    // closed its write end via terminate()).
    outer: while (true) {
        if (port.pollReadable(POLL_QUANTUM_MS)) {
            var budget: usize = 64;
            while (budget > 0) {
                const fr = port.recvFrameBlocking() catch break :outer; // EOF → shutdown
                deliverToWorker(ctx, fr);
                budget -= 1;
                if (budget == 0) break;
                if (!port.pollReadable(0)) break;
            }
        }
        loop.run(.no_wait) catch {};
        pubsub_api.drainWorker(ctx);
        microtasks.pumpMicrotasks(ctx);
    }
}

fn deliverToWorker(ctx: *qjs.Context, fr: port_mod.Frame) void {
    if (fr.ftype != port_mod.FRAME_MESSAGE) return; // parent never sends errors in v1
    const data = serialize.parse(ctx, fr.payload) catch return;
    const event = qjs.newObject(ctx);
    _ = qjs.definePropertyValueStr(ctx, event, "data", data, qjs.PROP_C_W_E);
    defer qjs.freeValue(ctx, event);
    const global = qjs.getGlobalObject(ctx);
    defer qjs.freeValue(ctx, global);
    const handler = qjs.getPropertyStr(ctx, global, "onmessage");
    defer qjs.freeValue(ctx, handler);
    if (qjs.isFunction(ctx, handler) == 0) return;
    var args = [_]qjs.Value{event};
    interrupt.enterJs(tls_slot, interrupt.monotonicNowMs());
    const ret = qjs.call(ctx, handler, global, 1, &args[0]);
    interrupt.leaveJs(tls_slot);
    if (qjs.isException(ret) != 0) {
        const exc = qjs.getException(ctx);
        defer qjs.freeValue(ctx, exc);
        const m = qjs.toCString(ctx, exc);
        if (m) |s| {
            defer qjs.freeCString(ctx, s);
            const span = std.mem.span(s);
            sendErrorToParent(span);
            std.debug.print("[worker] onmessage error: {s}\n", .{span});
        }
    } else qjs.freeValue(ctx, ret);
}

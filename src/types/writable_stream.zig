const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const rs = @import("readable_stream.zig");
const web_events = @import("../api/web_events.zig");

pub const MAX_WRITABLES: usize = 512;

pub const WritableState = enum(u8) {
    free = 0,
    writable = 1,
    closed = 2,
    errored = 3,
};

pub const SinkKind = enum(u8) {
    js_sink = 0,
    js_transform = 1,
    native_sink = 2,
};

pub const NativeWriteFn = *const fn (
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    chunk: c.Value,
) bool;

pub const NativeCloseFn = *const fn (
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    is_abort: bool,
) bool;

// Dense SoA columns — all zero-initialized in .bss (0 RSS until used).
var wt_state: [MAX_WRITABLES]WritableState = @splat(.free);
var wt_gen: [MAX_WRITABLES]u16 = @splat(0);
var wt_locked: [MAX_WRITABLES]bool = @splat(false);
var wt_kind: [MAX_WRITABLES]SinkKind = @splat(.js_sink);
var wt_readable_slot: [MAX_WRITABLES]u16 = @splat(0);
var wt_readable_gen: [MAX_WRITABLES]u16 = @splat(0);

inline fn readableHandle(idx: u16) rs.StreamHandle {
    return .{ .slot = wt_readable_slot[idx], .gen = wt_readable_gen[idx] };
}

// Cold JS callback / native hook columns (only read/written when slot is live).
var wt_write_fn: [MAX_WRITABLES]c.Value = undefined;
var wt_close_fn: [MAX_WRITABLES]c.Value = undefined;
var wt_abort_fn: [MAX_WRITABLES]c.Value = undefined;
var wt_sink_obj: [MAX_WRITABLES]c.Value = undefined;
var wt_error: [MAX_WRITABLES]c.Value = undefined;
var wt_closed_promise: [MAX_WRITABLES]c.Value = undefined;
var wt_closed_resolve: [MAX_WRITABLES]c.Value = undefined;
var wt_closed_reject: [MAX_WRITABLES]c.Value = undefined;
var wt_owner_stream: [MAX_WRITABLES]c.Value = undefined;
var wt_native_write: [MAX_WRITABLES]?NativeWriteFn = @splat(null);
var wt_native_close: [MAX_WRITABLES]?NativeCloseFn = @splat(null);
var wt_native_ctx: [MAX_WRITABLES]?*anyopaque = @splat(null);
var wt_in_write: [MAX_WRITABLES]u16 = @splat(0);
var wt_deferred_close: [MAX_WRITABLES]u8 = @splat(0); // 0=none, 1=close, 2=abort
var wt_finalized: [MAX_WRITABLES]bool = @splat(false);

var wt_free: [MAX_WRITABLES]u16 = undefined;
var wt_free_count: usize = 0;
var initialized: bool = false;

var writable_class_id: c.ClassID = 0;
var writer_class_id: c.ClassID = 0;
var writable_ctrl_class_id: c.ClassID = 0;
var transform_class_id: c.ClassID = 0;
var tf_controller_class_id: c.ClassID = 0;

fn isMyClass(ctx: ?*c.Context, rt: ?*c.Runtime, id: c.ClassID, expected: []const u8) bool {
    if (id == 0 or !c.isRegisteredClass(rt, id)) return false;
    const atom = c.getClassName(rt, id);
    defer c.freeAtom(ctx, atom);
    const name = c.atomToCString(ctx, atom) orelse return false;
    defer c.freeCString(ctx, name);
    return std.mem.eql(u8, std.mem.span(name), expected);
}

inline fn packHandle(slot: u16, gen: u16) ?*anyopaque {
    const raw = (@as(usize, gen) << 16) | @as(usize, slot);
    return @ptrFromInt(raw + 1);
}

inline fn unpackHandle(ptr: ?*anyopaque) struct { slot: u16, gen: u16 } {
    const raw = @intFromPtr(ptr) - 1;
    return .{
        .slot = @truncate(raw),
        .gen = @truncate(raw >> 16),
    };
}

fn liveSlot(ctx: ?*c.Context, this_val: c.Value, class_id: c.ClassID) ?u16 {
    if (class_id == 0) return null;
    const ptr = c.getOpaque2(ctx, this_val, class_id) orelse return null;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_WRITABLES) return null;
    if (wt_state[h.slot] == .free) return null;
    if (wt_gen[h.slot] != h.gen) return null;
    return h.slot;
}

pub fn init() void {
    if (initialized) return;
    initialized = true;
    for (0..MAX_WRITABLES) |i| {
        wt_free[i] = @intCast(i);
        wt_state[i] = .free;
        wt_gen[i] = 1;
        wt_locked[i] = false;
        wt_kind[i] = .js_sink;
        wt_readable_slot[i] = 0;
        wt_readable_gen[i] = 0;
        wt_write_fn[i] = c.JS_UNDEFINED;
        wt_close_fn[i] = c.JS_UNDEFINED;
        wt_abort_fn[i] = c.JS_UNDEFINED;
        wt_sink_obj[i] = c.JS_UNDEFINED;
        wt_error[i] = c.JS_UNDEFINED;
        wt_closed_promise[i] = c.JS_UNDEFINED;
        wt_closed_resolve[i] = c.JS_UNDEFINED;
        wt_closed_reject[i] = c.JS_UNDEFINED;
        wt_owner_stream[i] = c.JS_UNDEFINED;
        wt_native_write[i] = null;
        wt_native_close[i] = null;
        wt_native_ctx[i] = null;
        wt_in_write[i] = 0;
        wt_deferred_close[i] = 0;
        wt_finalized[i] = false;
    }
    wt_free_count = MAX_WRITABLES;
    checkPoolInvariants();
}

pub fn checkPoolInvariants() void {
    if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
    if (!initialized) return;
    assert(wt_free_count <= MAX_WRITABLES);
    var seen: [MAX_WRITABLES]bool = @splat(false);
    for (wt_free[0..wt_free_count]) |slot| {
        assert(slot < MAX_WRITABLES);
        assert(!seen[slot]);
        assert(wt_state[slot] == .free);
        seen[slot] = true;
    }
}

fn allocSlot() ?u16 {
    init();
    if (wt_free_count == 0) return null;
    wt_free_count -= 1;
    const idx = wt_free[wt_free_count];
    wt_state[idx] = .writable;
    wt_locked[idx] = false;
    wt_kind[idx] = .js_sink;
    wt_readable_slot[idx] = 0;
    wt_readable_gen[idx] = 0;
    wt_write_fn[idx] = c.JS_UNDEFINED;
    wt_close_fn[idx] = c.JS_UNDEFINED;
    wt_abort_fn[idx] = c.JS_UNDEFINED;
    wt_sink_obj[idx] = c.JS_UNDEFINED;
    wt_error[idx] = c.JS_UNDEFINED;
    wt_closed_promise[idx] = c.JS_UNDEFINED;
    wt_closed_resolve[idx] = c.JS_UNDEFINED;
    wt_closed_reject[idx] = c.JS_UNDEFINED;
    wt_owner_stream[idx] = c.JS_UNDEFINED;
    wt_native_write[idx] = null;
    wt_native_close[i_fix(idx)] = null;
    wt_native_ctx[idx] = null;
    wt_in_write[idx] = 0;
    wt_deferred_close[idx] = 0;
    wt_finalized[idx] = false;
    checkPoolInvariants();
    return idx;
}

inline fn i_fix(idx: u16) u16 {
    return idx;
}

fn releaseSlot(rt: ?*c.Runtime, idx: u16) void {
    assert(idx < MAX_WRITABLES);
    if (wt_state[idx] == .free) return;
    if (rt) |r| {
        c.freeValueRT(r, wt_write_fn[idx]);
        c.freeValueRT(r, wt_close_fn[idx]);
        c.freeValueRT(r, wt_abort_fn[idx]);
        c.freeValueRT(r, wt_sink_obj[idx]);
        c.freeValueRT(r, wt_error[idx]);
        c.freeValueRT(r, wt_closed_promise[idx]);
        c.freeValueRT(r, wt_closed_resolve[idx]);
        c.freeValueRT(r, wt_closed_reject[idx]);
        c.freeValueRT(r, wt_owner_stream[idx]);
    }
    wt_write_fn[idx] = c.JS_UNDEFINED;
    wt_close_fn[idx] = c.JS_UNDEFINED;
    wt_abort_fn[idx] = c.JS_UNDEFINED;
    wt_sink_obj[idx] = c.JS_UNDEFINED;
    wt_error[idx] = c.JS_UNDEFINED;
    wt_closed_promise[idx] = c.JS_UNDEFINED;
    wt_closed_resolve[idx] = c.JS_UNDEFINED;
    wt_closed_reject[idx] = c.JS_UNDEFINED;
    wt_owner_stream[idx] = c.JS_UNDEFINED;
    wt_native_write[idx] = null;
    wt_native_close[idx] = null;
    wt_native_ctx[idx] = null;
    wt_in_write[idx] = 0;
    wt_deferred_close[idx] = 0;
    wt_finalized[idx] = false;
    wt_state[idx] = .free;
    wt_gen[idx] +%= 1;
    if (wt_gen[idx] == 0) wt_gen[idx] = 1;
    if (wt_free_count < MAX_WRITABLES) {
        wt_free[wt_free_count] = idx;
        wt_free_count += 1;
    }
    checkPoolInvariants();
}

pub fn getWritableSlot(ctx: ?*c.Context, val: c.Value) ?u16 {
    if (c.isObject(val) == 0) return null;
    return liveSlot(ctx, val, writable_class_id);
}

pub fn isLocked(slot: u16) bool {
    if (slot >= MAX_WRITABLES) return true;
    return wt_locked[slot];
}

pub fn setLocked(slot: u16, locked: bool) void {
    if (slot < MAX_WRITABLES) wt_locked[slot] = locked;
}

/// Create a native-backed WritableStream JS object (used by CompressionStream/DecompressionStream).
pub fn createNativeWritable(
    ctx: ?*c.Context,
    write_fn: NativeWriteFn,
    close_fn: NativeCloseFn,
    native_ctx: ?*anyopaque,
    readable_slot: u16,
) ?c.Value {
    setupClasses(ctx);
    const idx = allocSlot() orelse return null;
    wt_kind[idx] = .native_sink;
    wt_readable_slot[idx] = readable_slot;
    wt_readable_gen[idx] = rs.handleOf(readable_slot).gen;
    wt_native_write[idx] = write_fn;
    wt_native_close[idx] = close_fn;
    wt_native_ctx[idx] = native_ctx;

    const obj = c.newObjectClass(ctx, @intCast(writable_class_id));
    c.setOpaque(obj, packHandle(idx, wt_gen[idx]));
    return obj;
}

fn resolvedPromise(ctx: ?*c.Context) c.Value {
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const p = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    var undef = c.JS_UNDEFINED;
    _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &undef);
    return p;
}

fn rejectedPendingException(ctx: ?*c.Context) c.Value {
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const p = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    var exc = c.getException(ctx);
    defer c.freeValue(ctx, exc);
    _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &exc);
    return p;
}

fn rejectedMsg(ctx: ?*c.Context, msg: []const u8) c.Value {
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const p = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    var err_val = c.newError(ctx);
    const mval = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.setPropertyStr(ctx, err_val, "message", mval);
    _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &err_val);
    c.freeValue(ctx, err_val);
    return p;
}

fn settleWriterClosed(ctx: ?*c.Context, idx: u16, resolved: bool, val: c.Value) void {
    assert(idx < MAX_WRITABLES);
    const c_ctx = ctx orelse return;
    if (c.isUndefined(wt_closed_promise[idx]) != 0) return;
    if (resolved) {
        var undef = c.JS_UNDEFINED;
        _ = c.call(c_ctx, wt_closed_resolve[idx], c.JS_UNDEFINED, 1, &undef);
    } else {
        var arg = val;
        _ = c.call(c_ctx, wt_closed_reject[idx], c.JS_UNDEFINED, 1, &arg);
    }
    c.freeValue(c_ctx, wt_closed_resolve[idx]);
    c.freeValue(c_ctx, wt_closed_reject[idx]);
    wt_closed_resolve[idx] = c.JS_UNDEFINED;
    wt_closed_reject[idx] = c.JS_UNDEFINED;
}

fn failNativeSink(ctx: ?*c.Context, idx: u16) void {
    assert(idx < MAX_WRITABLES);
    wt_state[idx] = .errored;
    const c_ctx = ctx orelse return;
    const exc = if (c.hasException(c_ctx))
        c.getException(c_ctx)
    else blk: {
        _ = c.throwTypeError(c_ctx, "Native stream sink failed");
        break :blk c.getException(c_ctx);
    };
    if (c.isUndefined(wt_error[idx]) == 0) c.freeValue(c_ctx, wt_error[idx]);
    wt_error[idx] = c.dupValue(c_ctx, exc);
    settleWriterClosed(c_ctx, idx, false, wt_error[idx]);
    rs.errorStreamChecked(c_ctx, readableHandle(idx), exc);
    _ = c.throw(c_ctx, exc);
}

pub fn writeChunkSync(ctx: ?*c.Context, idx: u16, chunk: c.Value) bool {
    assert(idx < MAX_WRITABLES);
    if (wt_state[idx] != .writable) {
        _ = c.throwTypeError(ctx, "WritableStream is closed or errored");
        return false;
    }
    switch (wt_kind[idx]) {
        .native_sink => {
            const wfn = wt_native_write[idx] orelse {
                failNativeSink(ctx, idx);
                return false;
            };
            const native_ctx = wt_native_ctx[idx] orelse {
                failNativeSink(ctx, idx);
                return false;
            };
            // Defer any reentrant close/abort/finalize until write hook returns
            // so native_ctx and the slot cannot be freed while on the stack.
            wt_in_write[idx] += 1;
            const ok = wfn(ctx, native_ctx, readableHandle(idx), chunk);
            assert(wt_in_write[idx] > 0);
            wt_in_write[idx] -= 1;

            if (wt_in_write[idx] == 0) {
                const was_finalized = wt_finalized[idx];
                if (wt_deferred_close[idx] != 0) {
                    const def_mode = wt_deferred_close[idx];
                    wt_deferred_close[idx] = 0;
                    if (wt_native_close[idx]) |cfn| {
                        if (wt_native_ctx[idx]) |nctx| {
                            wt_native_ctx[idx] = null;
                            const is_abort = def_mode == 2 or !ok or was_finalized;
                            const pass_ctx = if (ok and !was_finalized) ctx else null;
                            _ = cfn(pass_ctx, nctx, readableHandle(idx), is_abort);
                        }
                    }
                }
                if (was_finalized) {
                    wt_finalized[idx] = false;
                    releaseSlot(if (ctx) |cc| c.getRuntime(cc) else null, idx);
                    if (!ok) {
                        if (ctx) |cc| {
                            if (!c.hasException(cc)) {
                                _ = c.throwTypeError(cc, "Native stream sink failed");
                            }
                        }
                        return false;
                    }
                    return true;
                }
            }
            if (!ok) {
                failNativeSink(ctx, idx);
                return false;
            }
            return true;
        },
        .js_sink => {
            var ok = true;
            if (c.isFunction(ctx, wt_write_fn[idx]) != 0) {
                wt_in_write[idx] += 1;
                var args = [_]c.Value{chunk};
                const res = c.call(ctx, wt_write_fn[idx], wt_sink_obj[idx], 1, &args);
                assert(wt_in_write[idx] > 0);
                wt_in_write[idx] -= 1;
                if (c.isException(res) != 0) {
                    wt_state[idx] = .errored;
                    ok = false;
                } else {
                    c.freeValue(ctx, res);
                }
            }
            if (wt_in_write[idx] == 0 and wt_finalized[idx]) {
                wt_finalized[idx] = false;
                releaseSlot(if (ctx) |cc| c.getRuntime(cc) else null, idx);
            }
            return ok;
        },
        .js_transform => {
            var ok = true;
            if (c.isFunction(ctx, wt_write_fn[idx]) != 0) {
                const ctrl = c.newObjectClass(ctx, @intCast(tf_controller_class_id));
                c.setOpaque(ctrl, packHandle(idx, wt_gen[idx]));
                defer c.freeValue(ctx, ctrl);
                wt_in_write[idx] += 1;
                var args = [_]c.Value{ chunk, ctrl };
                const res = c.call(ctx, wt_write_fn[idx], wt_sink_obj[idx], 2, &args);
                assert(wt_in_write[idx] > 0);
                wt_in_write[idx] -= 1;
                if (c.isException(res) != 0) {
                    wt_state[idx] = .errored;
                    ok = false;
                } else {
                    c.freeValue(ctx, res);
                }
            } else {
                _ = rs.pushChunkChecked(ctx, readableHandle(idx), chunk);
            }
            if (wt_in_write[idx] == 0 and wt_finalized[idx]) {
                wt_finalized[idx] = false;
                releaseSlot(if (ctx) |cc| c.getRuntime(cc) else null, idx);
            }
            return ok;
        },
    }
}

pub fn closeSlotSync(ctx: ?*c.Context, idx: u16) bool {
    assert(idx < MAX_WRITABLES);
    if (wt_state[idx] == .errored) {
        _ = c.throwTypeError(ctx, "WritableStream is errored");
        return false;
    }
    if (wt_state[idx] != .writable) return true;
    wt_state[idx] = .closed;
    switch (wt_kind[idx]) {
        .native_sink => {
            if (wt_in_write[idx] > 0) {
                if (wt_deferred_close[idx] == 0) wt_deferred_close[idx] = 1;
                settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
                return true;
            }
            const cfn = wt_native_close[idx] orelse {
                settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
                return true;
            };
            const nctx = wt_native_ctx[idx] orelse {
                settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
                return true;
            };
            wt_native_ctx[idx] = null;
            if (!cfn(ctx, nctx, readableHandle(idx), false)) {
                failNativeSink(ctx, idx);
                return false;
            }
            settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
            return true;
        },
        .js_sink => {
            if (c.isFunction(ctx, wt_close_fn[idx]) != 0) {
                const res = c.call(ctx, wt_close_fn[idx], wt_sink_obj[idx], 0, null);
                if (c.isException(res) != 0) return false;
                c.freeValue(ctx, res);
            }
            settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
            return true;
        },
        .js_transform => {
            if (c.isFunction(ctx, wt_close_fn[idx]) != 0) {
                const ctrl = c.newObjectClass(ctx, @intCast(tf_controller_class_id));
                c.setOpaque(ctrl, packHandle(idx, wt_gen[idx]));
                defer c.freeValue(ctx, ctrl);
                var args = [_]c.Value{ctrl};
                const res = c.call(ctx, wt_close_fn[idx], wt_sink_obj[idx], 1, &args);
                if (c.isException(res) != 0) return false;
                c.freeValue(ctx, res);
            }
            rs.closeStreamChecked(ctx, readableHandle(idx));
            settleWriterClosed(ctx, idx, true, c.JS_UNDEFINED);
            return true;
        },
    }
}

fn abortSlotSync(ctx: ?*c.Context, idx: u16, reason: c.Value) bool {
    assert(idx < MAX_WRITABLES);
    if (wt_state[idx] == .closed or wt_state[idx] == .errored) return true;
    wt_state[idx] = .errored;
    switch (wt_kind[idx]) {
        .native_sink => {
            if (wt_in_write[idx] > 0) {
                wt_deferred_close[idx] = 2;
                return true;
            }
            const cfn = wt_native_close[idx] orelse return true;
            const nctx = wt_native_ctx[idx] orelse return true;
            wt_native_ctx[idx] = null;
            return cfn(ctx, nctx, readableHandle(idx), true);
        },
        .js_sink => {
            if (c.isFunction(ctx, wt_abort_fn[idx]) != 0) {
                var args = [_]c.Value{reason};
                const res = c.call(ctx, wt_abort_fn[idx], wt_sink_obj[idx], 1, &args);
                if (c.isException(res) != 0) return false;
                c.freeValue(ctx, res);
            }
            return true;
        },
        .js_transform => {
            rs.closeStreamChecked(ctx, readableHandle(idx));
            return true;
        },
    }
}

// ── JS Callbacks ────────────────────────────────────────────────────────────

fn writableGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, writable_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_WRITABLES) return;
    if (wt_state[h.slot] == .free or wt_gen[h.slot] != h.gen) return;
    c.markValue(rt, wt_write_fn[h.slot], mark_func);
    c.markValue(rt, wt_close_fn[h.slot], mark_func);
    c.markValue(rt, wt_abort_fn[h.slot], mark_func);
    c.markValue(rt, wt_sink_obj[h.slot], mark_func);
    c.markValue(rt, wt_error[h.slot], mark_func);
    c.markValue(rt, wt_closed_promise[h.slot], mark_func);
    c.markValue(rt, wt_closed_resolve[h.slot], mark_func);
    c.markValue(rt, wt_closed_reject[h.slot], mark_func);
}

fn writableFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, writable_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_WRITABLES) return;
    if (wt_gen[h.slot] != h.gen) return;
    if (wt_in_write[h.slot] > 0) {
        // Defer teardown and slot release until writeChunkSync unwinds.
        wt_finalized[h.slot] = true;
        if (wt_kind[h.slot] == .native_sink) wt_deferred_close[h.slot] = 2;
        return;
    }
    if (wt_kind[h.slot] == .native_sink) {
        if (wt_native_ctx[h.slot]) |nctx| {
            wt_native_ctx[h.slot] = null;
            if (wt_native_close[h.slot]) |cfn| {
                _ = cfn(null, nctx, readableHandle(h.slot), true);
            }
        }
    }
    releaseSlot(rt, h.slot);
}

fn writerGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, writer_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_WRITABLES) return;
    if (wt_state[h.slot] == .free or wt_gen[h.slot] != h.gen) return;
    c.markValue(rt, wt_owner_stream[h.slot], mark_func);
}

fn writerFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, writer_class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_WRITABLES) return;
    if (wt_state[h.slot] == .free or wt_gen[h.slot] != h.gen) return;
    const owner = wt_owner_stream[h.slot];
    wt_owner_stream[h.slot] = c.JS_UNDEFINED;
    if (rt) |r| c.freeValueRT(r, owner);
}

fn writableConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    setupClasses(ctx);
    const idx = allocSlot() orelse return c.throwRangeError(ctx, "WritableStream limit exceeded");
    wt_kind[idx] = .js_sink;

    if (argc > 0 and c.isObject(argv[0]) != 0) {
        wt_sink_obj[idx] = c.dupValue(ctx, argv[0]);
        const wfn = c.getPropertyStr(ctx, argv[0], "write");
        if (c.isFunction(ctx, wfn) != 0) wt_write_fn[idx] = wfn else c.freeValue(ctx, wfn);
        const cfn = c.getPropertyStr(ctx, argv[0], "close");
        if (c.isFunction(ctx, cfn) != 0) wt_close_fn[idx] = cfn else c.freeValue(ctx, cfn);
        const afn = c.getPropertyStr(ctx, argv[0], "abort");
        if (c.isFunction(ctx, afn) != 0) wt_abort_fn[idx] = afn else c.freeValue(ctx, afn);
    }

    const obj = c.newObjectClass(ctx, @intCast(writable_class_id));
    c.setOpaque(obj, packHandle(idx, wt_gen[idx]));
    return obj;
}

fn writableLockedGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writable_class_id) orelse return c.JS_FALSE;
    return if (wt_locked[idx]) c.JS_TRUE else c.JS_FALSE;
}

fn writableGetWriter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writable_class_id) orelse {
        return c.throwTypeError(ctx, "Invalid WritableStream");
    };
    if (wt_locked[idx]) {
        return c.throwTypeError(ctx, "WritableStream is locked");
    }
    wt_locked[idx] = true;
    wt_owner_stream[idx] = c.dupValue(ctx, this_val);
    const writer = c.newObjectClass(ctx, @intCast(writer_class_id));
    c.setOpaque(writer, packHandle(idx, wt_gen[idx]));
    return writer;
}

fn writableAbort(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writable_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStream");
    };
    const reason = if (argc > 0) argv[0] else c.JS_UNDEFINED;
    if (!abortSlotSync(ctx, idx, reason)) return rejectedPendingException(ctx);
    return resolvedPromise(ctx);
}

fn writableClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writable_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStream");
    };
    if (wt_locked[idx]) return rejectedMsg(ctx, "WritableStream is locked");
    if (!closeSlotSync(ctx, idx)) return rejectedPendingException(ctx);
    return resolvedPromise(ctx);
}

fn writerReadyGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStreamDefaultWriter");
    };
    if (wt_state[idx] == .errored) {
        if (c.isUndefined(wt_error[idx]) == 0) {
            var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
            const p = c.newPromiseCapability(ctx, &cap);
            defer c.freeValue(ctx, cap[0]);
            defer c.freeValue(ctx, cap[1]);
            var err_arg = wt_error[idx];
            _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &err_arg);
            return p;
        }
        return rejectedMsg(ctx, "WritableStream is errored");
    }
    return resolvedPromise(ctx);
}

fn writerDesiredSizeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse return c.JS_NULL;
    return switch (wt_state[idx]) {
        .writable => c.newInt32(ctx, 1),
        .closed => c.newInt32(ctx, 0),
        .errored, .free => c.JS_NULL,
    };
}

fn writerCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) return c.throwTypeError(ctx, "WritableStreamDefaultWriter requires 'new'");
    if (argc < 1) return c.throwTypeError(ctx, "WritableStreamDefaultWriter requires a WritableStream");
    const idx = liveSlot(ctx, argv[0], writable_class_id) orelse return c.throwTypeError(ctx, "Invalid WritableStream");
    if (wt_locked[idx]) return c.throwTypeError(ctx, "WritableStream is locked");
    wt_locked[idx] = true;
    wt_owner_stream[idx] = c.dupValue(ctx, argv[0]);
    const obj = c.newObjectClass(ctx, writer_class_id);
    c.setOpaque(obj, packHandle(idx, wt_gen[idx]));
    return obj;
}

fn illegalWsCtor(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.throwTypeError(ctx, "Illegal constructor");
}

fn wCtrlError(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writable_ctrl_class_id) orelse return c.JS_UNDEFINED;
    const reason = if (argc > 0) argv[0] else c.newError(ctx);
    defer if (argc == 0) c.freeValue(ctx, reason);
    _ = abortSlotSync(ctx, idx, reason);
    return c.JS_UNDEFINED;
}

fn tfControllerDesiredSizeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, tf_controller_class_id) orelse return c.JS_NULL;
    const r = readableHandle(idx);
    if (!rs.isLive(r) or rs.st_state[r.slot] != .readable) return c.newInt32(ctx, 0);
    return c.newInt32(ctx, @as(i32, rs.QCAP) - @as(i32, rs.st_len[r.slot]));
}

fn tfControllerError(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, tf_controller_class_id) orelse return c.JS_UNDEFINED;
    const reason = if (argc > 0) argv[0] else c.newError(ctx);
    defer if (argc == 0) c.freeValue(ctx, reason);
    rs.errorStreamChecked(ctx, readableHandle(idx), reason);
    return c.JS_UNDEFINED;
}

fn writerClosedGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStreamDefaultWriter");
    };
    if (wt_state[idx] == .closed) return resolvedPromise(ctx);
    if (wt_state[idx] == .errored) {
        if (c.isUndefined(wt_error[idx]) == 0) {
            var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
            const p = c.newPromiseCapability(ctx, &cap);
            defer c.freeValue(ctx, cap[0]);
            defer c.freeValue(ctx, cap[1]);
            var err_arg = wt_error[idx];
            _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &err_arg);
            return p;
        }
        return rejectedMsg(ctx, "WritableStream is errored");
    }
    if (c.isUndefined(wt_closed_promise[idx]) != 0) {
        var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
        wt_closed_promise[idx] = c.newPromiseCapability(ctx, &cap);
        wt_closed_resolve[idx] = cap[0];
        wt_closed_reject[idx] = cap[1];
    }
    return c.dupValue(ctx, wt_closed_promise[idx]);
}

fn writerWrite(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStreamDefaultWriter");
    };
    const chunk = if (argc > 0) argv[0] else c.JS_UNDEFINED;
    if (!writeChunkSync(ctx, idx, chunk)) return rejectedPendingException(ctx);
    return resolvedPromise(ctx);
}

fn writerClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStreamDefaultWriter");
    };
    if (!closeSlotSync(ctx, idx)) return rejectedPendingException(ctx);
    return resolvedPromise(ctx);
}

fn writerAbort(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse {
        return rejectedMsg(ctx, "Invalid WritableStreamDefaultWriter");
    };
    const reason = if (argc > 0) argv[0] else c.JS_UNDEFINED;
    if (!abortSlotSync(ctx, idx, reason)) return rejectedPendingException(ctx);
    return resolvedPromise(ctx);
}

fn writerReleaseLock(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, writer_class_id) orelse return c.JS_UNDEFINED;
    wt_locked[idx] = false;
    c.setOpaque(this_val, null);
    const owner = wt_owner_stream[idx];
    wt_owner_stream[idx] = c.JS_UNDEFINED;
    c.freeValue(ctx, owner);
    return c.JS_UNDEFINED;
}

fn tfControllerEnqueue(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, tf_controller_class_id) orelse return c.JS_UNDEFINED;
    if (argc > 0) {
        _ = rs.pushChunkChecked(ctx, readableHandle(idx), argv[0]);
    }
    return c.JS_UNDEFINED;
}

fn tfControllerTerminate(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, tf_controller_class_id) orelse return c.JS_UNDEFINED;
    rs.closeStreamChecked(ctx, readableHandle(idx));
    return c.JS_UNDEFINED;
}

fn transformConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    setupClasses(ctx);
    const r_slot = rs.createStream(ctx, .native_push) orelse {
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    };
    const w_slot = allocSlot() orelse {
        rs.closeStream(ctx, r_slot);
        return c.throwRangeError(ctx, "WritableStream limit exceeded");
    };

    wt_kind[w_slot] = .js_transform;
    wt_readable_slot[w_slot] = r_slot;
    wt_readable_gen[w_slot] = rs.handleOf(r_slot).gen;

    if (argc > 0 and c.isObject(argv[0]) != 0) {
        wt_sink_obj[w_slot] = c.dupValue(ctx, argv[0]);
        const tfn = c.getPropertyStr(ctx, argv[0], "transform");
        if (c.isFunction(ctx, tfn) != 0) wt_write_fn[w_slot] = tfn else c.freeValue(ctx, tfn);
        const ffn = c.getPropertyStr(ctx, argv[0], "flush");
        if (c.isFunction(ctx, ffn) != 0) wt_close_fn[w_slot] = ffn else c.freeValue(ctx, ffn);
    }

    const r_obj = rs.createJsStream(ctx, r_slot);
    const w_obj = c.newObjectClass(ctx, @intCast(writable_class_id));
    c.setOpaque(w_obj, packHandle(w_slot, wt_gen[w_slot]));

    const tf = c.newObjectClass(ctx, @intCast(transform_class_id));
    _ = c.definePropertyValueStr(ctx, tf, "readable", r_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, tf, "writable", w_obj, c.PROP_C_W_E);
    return tf;
}

fn setupClasses(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (isMyClass(ctx, rt, writable_class_id, "WritableStream")) {
        const existing = c.getClassProto(ctx, writer_class_id);
        defer c.freeValue(ctx, existing);
        if (c.isObject(existing) != 0) return;
    } else {
        writable_class_id = 0;
        writer_class_id = 0;
        writable_ctrl_class_id = 0;
        transform_class_id = 0;
        tf_controller_class_id = 0;
        _ = c.newClassID(rt, &writable_class_id);
        _ = c.newClassID(rt, &writer_class_id);
        _ = c.newClassID(rt, &writable_ctrl_class_id);
        _ = c.newClassID(rt, &transform_class_id);
        _ = c.newClassID(rt, &tf_controller_class_id);

        const wdef: c.ClassDef = .{
            .class_name = "WritableStream",
            .finalizer = writableFinalizer,
            .gc_mark = writableGcMark,
        };
        _ = c.newClass(rt, writable_class_id, &wdef);

        const wrdef: c.ClassDef = .{
            .class_name = "WritableStreamDefaultWriter",
            .finalizer = writerFinalizer,
            .gc_mark = writerGcMark,
        };
        _ = c.newClass(rt, writer_class_id, &wrdef);

        const wcdef: c.ClassDef = .{ .class_name = "WritableStreamDefaultController" };
        _ = c.newClass(rt, writable_ctrl_class_id, &wcdef);

        const tfdef: c.ClassDef = .{ .class_name = "TransformStream" };
        _ = c.newClass(rt, transform_class_id, &tfdef);

        const tcdef: c.ClassDef = .{ .class_name = "TransformStreamDefaultController" };
        _ = c.newClass(rt, tf_controller_class_id, &tcdef);
    }

    const wproto = c.newObject(ctx);
    defer c.freeValue(ctx, wproto);
    _ = c.definePropertyValueStr(ctx, wproto, "getWriter", c.newCFunction(ctx, writableGetWriter, "getWriter", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, wproto, "abort", c.newCFunction(ctx, writableAbort, "abort", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, wproto, "close", c.newCFunction(ctx, writableClose, "close", 0), c.PROP_C_W_E);
    const locked_atom = c.newAtom(ctx, "locked");
    defer c.freeAtom(ctx, locked_atom);
    _ = c.definePropertyGetSet(ctx, wproto, locked_atom, c.newCFunction(ctx, writableLockedGetter, "locked", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, wproto, "WritableStream");
    c.setClassProto(ctx, writable_class_id, c.dupValue(ctx, wproto));

    const wrproto = c.newObject(ctx);
    defer c.freeValue(ctx, wrproto);
    _ = c.definePropertyValueStr(ctx, wrproto, "write", c.newCFunction(ctx, writerWrite, "write", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, wrproto, "close", c.newCFunction(ctx, writerClose, "close", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, wrproto, "abort", c.newCFunction(ctx, writerAbort, "abort", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, wrproto, "releaseLock", c.newCFunction(ctx, writerReleaseLock, "releaseLock", 0), c.PROP_C_W_E);
    const wclosed_atom = c.newAtom(ctx, "closed");
    defer c.freeAtom(ctx, wclosed_atom);
    _ = c.definePropertyGetSet(ctx, wrproto, wclosed_atom, c.newCFunction(ctx, writerClosedGetter, "get closed", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    const wready_atom = c.newAtom(ctx, "ready");
    defer c.freeAtom(ctx, wready_atom);
    _ = c.definePropertyGetSet(ctx, wrproto, wready_atom, c.newCFunction(ctx, writerReadyGetter, "get ready", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    const wds_atom = c.newAtom(ctx, "desiredSize");
    defer c.freeAtom(ctx, wds_atom);
    _ = c.definePropertyGetSet(ctx, wrproto, wds_atom, c.newCFunction(ctx, writerDesiredSizeGetter, "get desiredSize", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, wrproto, "WritableStreamDefaultWriter");
    c.setClassProto(ctx, writer_class_id, c.dupValue(ctx, wrproto));

    const wcproto = c.newObject(ctx);
    defer c.freeValue(ctx, wcproto);
    _ = c.definePropertyValueStr(ctx, wcproto, "error", c.newCFunction(ctx, wCtrlError, "error", 1), c.PROP_C_W_E);
    web_events.setToStringTag(ctx, wcproto, "WritableStreamDefaultController");
    c.setClassProto(ctx, writable_ctrl_class_id, c.dupValue(ctx, wcproto));

    const tfproto = c.newObject(ctx);
    defer c.freeValue(ctx, tfproto);
    web_events.setToStringTag(ctx, tfproto, "TransformStream");
    c.setClassProto(ctx, transform_class_id, c.dupValue(ctx, tfproto));

    const tcproto = c.newObject(ctx);
    defer c.freeValue(ctx, tcproto);
    _ = c.definePropertyValueStr(ctx, tcproto, "enqueue", c.newCFunction(ctx, tfControllerEnqueue, "enqueue", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, tcproto, "terminate", c.newCFunction(ctx, tfControllerTerminate, "terminate", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, tcproto, "error", c.newCFunction(ctx, tfControllerError, "error", 1), c.PROP_C_W_E);
    _ = c.definePropertyGetSet(ctx, tcproto, wds_atom, c.newCFunction(ctx, tfControllerDesiredSizeGetter, "get desiredSize", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, tcproto, "TransformStreamDefaultController");
    c.setClassProto(ctx, tf_controller_class_id, c.dupValue(ctx, tcproto));
}

pub fn setup(ctx: ?*c.Context) void {
    init();
    setupClasses(ctx);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const w_proto = c.getClassProto(ctx, writable_class_id);
    defer c.freeValue(ctx, w_proto);
    const w_ctor = c.newCFunction2(ctx, writableConstructor, "WritableStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, w_ctor, w_proto);
    _ = c.definePropertyValueStr(ctx, global, "WritableStream", w_ctor, c.PROP_C_W_E);

    const wr_proto = c.getClassProto(ctx, writer_class_id);
    defer c.freeValue(ctx, wr_proto);
    const wr_ctor = c.newCFunction2(ctx, writerCtor, "WritableStreamDefaultWriter", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, wr_ctor, wr_proto);
    _ = c.definePropertyValueStr(ctx, global, "WritableStreamDefaultWriter", wr_ctor, c.PROP_C_W_E);

    const wc_proto = c.getClassProto(ctx, writable_ctrl_class_id);
    defer c.freeValue(ctx, wc_proto);
    const wc_ctor = c.newCFunction2(ctx, illegalWsCtor, "WritableStreamDefaultController", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, wc_ctor, wc_proto);
    _ = c.definePropertyValueStr(ctx, global, "WritableStreamDefaultController", wc_ctor, c.PROP_C_W_E);

    const tf_proto = c.getClassProto(ctx, transform_class_id);
    defer c.freeValue(ctx, tf_proto);
    const tf_ctor = c.newCFunction2(ctx, transformConstructor, "TransformStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, tf_ctor, tf_proto);
    _ = c.definePropertyValueStr(ctx, global, "TransformStream", tf_ctor, c.PROP_C_W_E);

    const tc_proto = c.getClassProto(ctx, tf_controller_class_id);
    defer c.freeValue(ctx, tc_proto);
    const tc_ctor = c.newCFunction2(ctx, illegalWsCtor, "TransformStreamDefaultController", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, tc_ctor, tc_proto);
    _ = c.definePropertyValueStr(ctx, global, "TransformStreamDefaultController", tc_ctor, c.PROP_C_W_E);

    const qs_js =
        \\(() => {
        \\  function CountQueuingStrategy(init) {
        \\    if (!init || init.highWaterMark === undefined) throw new TypeError('highWaterMark required');
        \\    this.highWaterMark = Number(init.highWaterMark);
        \\  }
        \\  CountQueuingStrategy.prototype.size = function() { return 1; };
        \\  function ByteLengthQueuingStrategy(init) {
        \\    if (!init || init.highWaterMark === undefined) throw new TypeError('highWaterMark required');
        \\    this.highWaterMark = Number(init.highWaterMark);
        \\  }
        \\  ByteLengthQueuingStrategy.prototype.size = function(chunk) { return chunk.byteLength; };
        \\  globalThis.CountQueuingStrategy = CountQueuingStrategy;
        \\  globalThis.ByteLengthQueuingStrategy = ByteLengthQueuingStrategy;
        \\})();
    ;
    const qs_res = c.eval(ctx, qs_js.ptr, qs_js.len, "<qs>", c.EVAL_TYPE_GLOBAL);
    c.freeValue(ctx, qs_res);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "writable_stream: WritableStream and TransformStream lifecycle" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\var out = '';
        \\var ws = new WritableStream({ write(c) { out += c; }, close() { out += '!'; } });
        \\var wr = ws.getWriter();
        \\wr.write('a'); wr.write('b'); wr.close();
        \\out;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("ab!", std.mem.span(s));
}

test "writable_stream: lock/release, abort, flush, pipeTo and pipeThrough" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    setup(ctx);

    const js =
        \\let log = [];
        \\const r = new ReadableStream({ start(c) { c.enqueue('x'); c.enqueue('y'); c.close(); } });
        \\const t = new TransformStream({
        \\  transform(ch, ctrl) { ctrl.enqueue(ch.toUpperCase()); },
        \\  flush(ctrl) { ctrl.enqueue('!'); }
        \\});
        \\const w = new WritableStream({
        \\  write(ch) { log.push(ch); },
        \\  close() { log.push('DONE'); }
        \\});
        \\const wr = w.getWriter();
        \\const wasLocked = w.locked;
        \\let doubleLock = false;
        \\try { w.getWriter(); } catch (e) { doubleLock = true; }
        \\wr.releaseLock();
        \\const unlockedAfter = !w.locked;
        \\r.pipeThrough(t).pipeTo(w);
        \\
        \\let aborted = false;
        \\const w2 = new WritableStream({ abort(reason) { aborted = (reason === 'stop'); } });
        \\w2.abort('stop');
        \\let w3Aborted = false;
        \\const w3 = new WritableStream({ abort(r) { w3Aborted = (r === 'wr_stop'); } });
        \\w3.getWriter().abort('wr_stop');
        \\
        \\// Error / closed / released-writer / passthrough / terminate paths
        \\const wErrs = [];
        \\WritableStream.prototype.close.call({}).catch(() => wErrs.push('w_inv_close'));
        \\const wLock = new WritableStream({});
        \\const wl = wLock.getWriter();
        \\wLock.close().catch(() => wErrs.push('w_lock_close'));
        \\wl.releaseLock();
        \\wl.write('x').catch(() => wErrs.push('wr_rel_w'));
        \\wl.close().catch(() => wErrs.push('wr_rel_c'));
        \\wl.abort('x').catch(() => wErrs.push('wr_rel_a'));
        \\wLock.close().then(() => {});
        \\const wThrow = new WritableStream({ write() { throw new Error('werr'); } });
        \\wThrow.getWriter().write('x').catch(() => wErrs.push('w_throw'));
        \\const tPass = new TransformStream();
        \\const tpw = tPass.writable.getWriter();
        \\tpw.write('pass');
        \\tpw.close();
        \\const tTerm = new TransformStream({
        \\  transform(ch, ctrl) { ctrl.terminate(); throw new Error('terr'); }
        \\});
        \\tTerm.writable.getWriter().write('x').catch(() => wErrs.push('t_throw'));
        \\
        \\// writer.closed pending->close, already closed, errored, invalid
        \\const wCl1 = new WritableStream({});
        \\const wr1 = wCl1.getWriter();
        \\wr1.closed.then(() => wErrs.push('wcl1'));
        \\wr1.closed.then(() => wErrs.push('wcl1_dup'));
        \\wr1.close();
        \\wr1.closed.then(() => wErrs.push('wcl1_done'));
        \\wr1.releaseLock();
        \\wr1.closed.catch(() => wErrs.push('wcl_inv'));
        \\try { WritableStream.prototype.getWriter.call({}); } catch { wErrs.push('w_inv_gw'); }
        \\WritableStream.prototype.abort.call({}).catch(() => wErrs.push('w_inv_ab'));
        \\const wErrDef = new WritableStream({});
        \\const wrErr = wErrDef.getWriter();
        \\wrErr.abort('boom_err');
        \\wrErr.closed.catch((e) => wErrs.push('wcl_err=' + e));
        \\const wErrSettle = new WritableStream({});
        \\const wrSettle = wErrSettle.getWriter();
        \\wrSettle.closed.catch((e) => wErrs.push('wcl_settle=' + e));
        \\wrSettle.abort('settle_err');
        \\const wErrUndef = new WritableStream({ write() { throw 'x'; } });
        \\const wrErrU = wErrUndef.getWriter();
        \\wrErrU.write('x').catch(() => {});
        \\wrErrU.closed.catch(() => wErrs.push('wcl_erru'));
        \\`${wasLocked}:${doubleLock}:${unlockedAfter}:${aborted}:${w3Aborted}:${log.join(',')}`;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("true:true:true:true:true:X,Y,!,DONE", std.mem.span(s));
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}
    const check_errs = "wErrs.join(',')";
    const eres = c.eval(ctx, check_errs.ptr, check_errs.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, eres);
    const es = c.toCString(ctx, eres).?;
    defer c.freeCString(ctx, es);
    const got = std.mem.span(es);
    try std.testing.expect(std.mem.indexOf(u8, got, "w_inv_close") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "wcl1") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "wcl1_done") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "wcl_inv") != null);

    // Native sink: failNativeSink (without JS exception -> 274, 278, 258, 499-504), null close_hook (345), GC while writable (429-430)
    const Hooks = struct {
        fn failWrite(_: ?*c.Context, _: ?*anyopaque, _: rs.StreamHandle, _: c.Value) bool {
            return false;
        }
        fn okWrite(_: ?*c.Context, _: ?*anyopaque, _: rs.StreamHandle, _: c.Value) bool {
            return true;
        }
        fn okClose(_: ?*c.Context, _: ?*anyopaque, r_handle: rs.StreamHandle, _: bool) bool {
            _ = r_handle;
            return true;
        }
    };
    const r1 = rs.createStream(ctx, .native_push).?;
    const nw1 = createNativeWritable(ctx, &Hooks.failWrite, &Hooks.okClose, null, r1).?;
    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    _ = c.setPropertyStr(ctx, g, "__nw1", nw1);
    _ = c.setPropertyStr(ctx, g, "__rs1", rs.createJsStream(ctx, r1));
    const r2 = rs.createStream(ctx, .native_push).?;
    const nw2 = createNativeWritable(ctx, &Hooks.okWrite, &Hooks.okClose, null, r2).?;
    _ = c.setPropertyStr(ctx, g, "__nw2", nw2);
    _ = c.setPropertyStr(ctx, g, "__rs2", rs.createJsStream(ctx, r2));
    const r3 = rs.createStream(ctx, .native_push).?;
    const nw3 = createNativeWritable(ctx, &Hooks.okWrite, &Hooks.okClose, null, r3).?;
    _ = c.setPropertyStr(ctx, g, "__nw3", nw3);
    _ = c.setPropertyStr(ctx, g, "__rs3", rs.createJsStream(ctx, r3));
    const njs =
        \\(() => {
        \\  const wr1 = __nw1.getWriter();
        \\  wr1.closed.catch(() => {});
        \\  wr1.write('a').catch(() => {});
        \\  wr1.closed.catch(() => {});
        \\  const wr2 = __nw2.getWriter();
        \\  wr2.closed.then(() => {});
        \\  wr2.write('x').catch(() => {});
        \\  wr2.close();
        \\  __nw1 = null; __nw2 = null; __nw3 = null;
        \\  __rs1 = null; __rs2 = null; __rs3 = null;
        \\})();
    ;
    const nres = c.eval(ctx, njs.ptr, njs.len, "<native_ws>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, nres);
    while (c.executePendingJob(rt, &pctx) > 0) {}
    c.runGC(rt);

    // Reentrant close/abort during active native write hits deferred close paths
    const ReentHooks = struct {
        var ctx_ref: ?*c.Context = null;
        fn closeOnWrite(_: ?*c.Context, _: ?*anyopaque, _: rs.StreamHandle, _: c.Value) bool {
            const cx = ctx_ref orelse return true;
            const r = c.eval(cx, "globalThis.__rw.close()", 22, "<rc>", c.EVAL_TYPE_GLOBAL);
            c.freeValue(cx, r);
            return true;
        }
        fn abortOnWrite(_: ?*c.Context, _: ?*anyopaque, _: rs.StreamHandle, _: c.Value) bool {
            const cx = ctx_ref orelse return true;
            const r = c.eval(cx, "globalThis.__aw.abort('x')", 26, "<ra>", c.EVAL_TYPE_GLOBAL);
            c.freeValue(cx, r);
            return true;
        }
        fn dummyClose(_: ?*c.Context, _: ?*anyopaque, _: rs.StreamHandle, _: bool) bool {
            return true;
        }
    };
    ReentHooks.ctx_ref = ctx;
    var dummy_c: u8 = 1;
    var dummy_a: u8 = 2;
    const rr1 = rs.createStream(ctx, .native_push).?;
    const rnw1 = createNativeWritable(ctx, &ReentHooks.closeOnWrite, &ReentHooks.dummyClose, &dummy_c, rr1).?;
    const rr2 = rs.createStream(ctx, .native_push).?;
    const rnw2 = createNativeWritable(ctx, &ReentHooks.abortOnWrite, &ReentHooks.dummyClose, &dummy_a, rr2).?;
    _ = c.setPropertyStr(ctx, g, "__rnw1", rnw1);
    _ = c.setPropertyStr(ctx, g, "__rrs1", rs.createJsStream(ctx, rr1));
    _ = c.setPropertyStr(ctx, g, "__rnw2", rnw2);
    _ = c.setPropertyStr(ctx, g, "__rrs2", rs.createJsStream(ctx, rr2));
    const reent_js =
        \\(() => {
        \\  globalThis.__rw = __rnw1.getWriter();
        \\  globalThis.__rw.closed.catch(() => {});
        \\  globalThis.__rw.write('a').catch(() => {});
        \\  globalThis.__aw = __rnw2.getWriter();
        \\  globalThis.__aw.closed.catch(() => {});
        \\  globalThis.__aw.write('b').catch(() => {});
        \\  globalThis.__rw = null; globalThis.__aw = null;
        \\  __rnw1 = null; __rnw2 = null; __rrs1 = null; __rrs2 = null;
        \\})();
    ;
    const reent_res = c.eval(ctx, reent_js.ptr, reent_js.len, "<reent_ws>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, reent_res);
    while (c.executePendingJob(rt, &pctx) > 0) {}
    c.runGC(rt);
}

test "writable_stream: WebIDL globals, toStringTag, writer.ready, and writer.desiredSize" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    setup(ctx);

    const js =
        \\globalThis.__p2_ws = "pending";
        \\(async () => {
        \\  const w = new WritableStream({});
        \\  if (Object.prototype.toString.call(w) !== "[object WritableStream]") return "ws-tag";
        \\  const wr = new WritableStreamDefaultWriter(w);
        \\  if (!(wr instanceof WritableStreamDefaultWriter)) return "wr-inst";
        \\  if (Object.prototype.toString.call(wr) !== "[object WritableStreamDefaultWriter]") return "wr-tag";
        \\  if (wr.desiredSize !== 1) return "ds-open";
        \\  await wr.ready;
        \\  await wr.close();
        \\  if (wr.desiredSize !== 0) return "ds-closed";
        \\  wr.releaseLock();
        \\  if (wr.desiredSize !== null) return "ds-rel";
        \\
        \\  const tf = new TransformStream();
        \\  if (Object.prototype.toString.call(tf) !== "[object TransformStream]") return "tf-tag";
        \\  let ill = 0;
        \\  try { new WritableStreamDefaultController(); } catch (e) { if (e instanceof TypeError) ill++; }
        \\  try { new TransformStreamDefaultController(); } catch (e) { if (e instanceof TypeError) ill++; }
        \\  if (ill !== 2) return "ill:" + ill;
        \\
        \\  // Active writer retains its parent WritableStream until releaseLock().
        \\  if (new WritableStream({}).getWriter().desiredSize !== 1) return "temp-writer";
        \\  if (new WritableStreamDefaultWriter(new WritableStream({})).desiredSize !== 1) return "temp-ctor";
        \\  let wrote = "";
        \\  const tw = new WritableStream({ write(v) { wrote += v; } }).getWriter();
        \\  await tw.write("x");
        \\  tw.releaseLock();
        \\  if (wrote !== "x") return "temp-write:" + wrote;
        \\  const cyc = new WritableStream({});
        \\  cyc._w = cyc.getWriter();
        \\  return "ok";
        \\})().then(v => { globalThis.__p2_ws = v; }, e => { globalThis.__p2_ws = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<p2_ws>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const rv = c.getPropertyStr(ctx, g, "__p2_ws");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

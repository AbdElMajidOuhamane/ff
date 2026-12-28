const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const interrupt = @import("../engine/interrupt.zig");
const ws = @import("writable_stream.zig");
const web_events = @import("../api/web_events.zig");

const gpa = std.heap.smp_allocator;

pub const MAX_STREAMS = 1024;
pub const QCAP = 8; // queue capacity per stream
pub const MAX_PENDING_READERS = 4;

pub const StreamState = enum(u8) {
    free = 0,
    readable = 1,
    closed = 2,
    errored = 3,
};

pub const SourceType = enum(u8) {
    none = 0,
    js_pull = 1,
    native_push = 2,
};

// Hot columns (accessed per chunk push/pull)
pub var st_state: [MAX_STREAMS]StreamState = @splat(.free);
pub var st_gen: [MAX_STREAMS]u16 = @splat(0);
pub var st_head: [MAX_STREAMS]u8 = @splat(0);
pub var st_len: [MAX_STREAMS]u8 = @splat(0);
pub var st_queue: [MAX_STREAMS][QCAP]c.Value = undefined;

// Reader FIFO per stream
pub const PendingReader = struct {
    resolve: c.Value,
    reject: c.Value,
};

pub var st_readers: [MAX_STREAMS][MAX_PENDING_READERS]PendingReader = undefined;
pub var st_r_head: [MAX_STREAMS]u8 = @splat(0);
pub var st_r_len: [MAX_STREAMS]u8 = @splat(0);
pub var st_error: [MAX_STREAMS]c.Value = undefined;
pub var st_closed_promise: [MAX_STREAMS]c.Value = undefined;
pub var st_closed_resolve: [MAX_STREAMS]c.Value = undefined;
pub var st_closed_reject: [MAX_STREAMS]c.Value = undefined;
var st_owner_stream: [MAX_STREAMS]c.Value = undefined;
pub var st_locked: [MAX_STREAMS]bool = @splat(false);
pub var st_pull_fn: [MAX_STREAMS]c.Value = undefined;
pub var st_http_conn: [MAX_STREAMS]?u16 = @splat(null);
pub var st_h2_stream_id: [MAX_STREAMS]i32 = @splat(0);
pub var on_stream_ready: ?*const fn (conn_id: u16) void = null;

// Cold columns
pub var st_source: [MAX_STREAMS]SourceType = @splat(.none);
pub var st_is_byte: [MAX_STREAMS]bool = @splat(false);
pub var st_auto_alloc_size: [MAX_STREAMS]usize = @splat(0);
pub var st_byte_buf: [MAX_STREAMS]std.ArrayList(u8) = @splat(.empty);
pub var st_byte_off: [MAX_STREAMS]usize = @splat(0);
var st_byob_view: [MAX_STREAMS]c.Value = undefined;
var st_byob_result_view: [MAX_STREAMS]c.Value = undefined;
var st_byob_responded: [MAX_STREAMS]bool = @splat(false);
const BYTE_QUEUE_TARGET: i32 = 64 * 1024;
var st_free: [MAX_STREAMS]u16 = undefined;
var st_free_count: usize = 0;
var initialized: bool = false;

var stream_class_id: c.ClassID = 0;
var reader_class_id: c.ClassID = 0;
var controller_class_id: c.ClassID = 0;
var byob_reader_class_id: c.ClassID = 0;
var byte_controller_class_id: c.ClassID = 0;
var byob_request_class_id: c.ClassID = 0;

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
    const ptr = c.getOpaque2(ctx, this_val, class_id) orelse return null;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_STREAMS) return null;
    if (st_state[h.slot] == .free) return null;
    if (st_gen[h.slot] != h.gen) return null;
    return h.slot;
}

pub fn init() void {
    if (initialized) return;
    initialized = true;
    for (0..MAX_STREAMS) |i| {
        st_free[i] = @intCast(i);
        st_state[i] = .free;
        st_gen[i] = 1;
        st_head[i] = 0;
        st_len[i] = 0;
        st_r_head[i] = 0;
        st_r_len[i] = 0;
        st_error[i] = c.JS_UNDEFINED;
        st_owner_stream[i] = c.JS_UNDEFINED;
        st_locked[i] = false;
        st_pull_fn[i] = c.JS_UNDEFINED;
        st_http_conn[i] = null;
        st_h2_stream_id[i] = 0;
    }
    st_free_count = MAX_STREAMS;
    checkPoolInvariants();
}

pub fn checkPoolInvariants() void {
    if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
    if (!initialized) return;
    std.debug.assert(st_free_count <= MAX_STREAMS);
    var seen: [MAX_STREAMS]bool = @splat(false);
    for (st_free[0..st_free_count]) |slot| {
        std.debug.assert(slot < MAX_STREAMS);
        std.debug.assert(!seen[slot]);
        std.debug.assert(st_state[slot] == .free);
        seen[slot] = true;
    }
}

pub fn createStream(ctx: ?*c.Context, src_type: SourceType) ?u16 {
    init();
    if (st_free_count == 0) return null;
    st_free_count -= 1;
    const idx = st_free[st_free_count];
    st_state[idx] = .readable;
    st_head[idx] = 0;
    st_len[idx] = 0;
    st_r_head[idx] = 0;
    st_r_len[idx] = 0;
    st_error[idx] = c.JS_UNDEFINED;
    st_closed_promise[idx] = c.JS_UNDEFINED;
    st_closed_resolve[idx] = c.JS_UNDEFINED;
    st_closed_reject[idx] = c.JS_UNDEFINED;
    st_owner_stream[idx] = c.JS_UNDEFINED;
    st_locked[idx] = false;
    st_pull_fn[idx] = c.JS_UNDEFINED;
    st_http_conn[idx] = null;
    st_h2_stream_id[idx] = 0;
    st_source[idx] = src_type;
    st_is_byte[idx] = false;
    st_auto_alloc_size[idx] = 0;
    st_byte_buf[idx] = .empty;
    st_byte_off[idx] = 0;
    st_byob_view[idx] = c.JS_UNDEFINED;
    st_byob_result_view[idx] = c.JS_UNDEFINED;
    st_byob_responded[idx] = false;
    _ = ctx;
    checkPoolInvariants();
    return idx;
}

fn settleReaderClosed(ctx: ?*c.Context, idx: u16, resolved: bool, val: c.Value) void {
    if (idx >= MAX_STREAMS) return;
    const c_ctx = ctx orelse return;
    if (c.isUndefined(st_closed_promise[idx]) != 0) return;
    if (resolved) {
        var undef = c.JS_UNDEFINED;
        _ = c.call(c_ctx, st_closed_resolve[idx], c.JS_UNDEFINED, 1, &undef);
    } else {
        var arg = val;
        _ = c.call(c_ctx, st_closed_reject[idx], c.JS_UNDEFINED, 1, &arg);
    }
    c.freeValue(c_ctx, st_closed_resolve[idx]);
    c.freeValue(c_ctx, st_closed_reject[idx]);
    st_closed_resolve[idx] = c.JS_UNDEFINED;
    st_closed_reject[idx] = c.JS_UNDEFINED;
}

pub const StreamHandle = struct {
    slot: u16,
    gen: u16,
};

pub fn handleOf(idx: u16) StreamHandle {
    if (idx >= MAX_STREAMS or st_state[idx] == .free) return .{ .slot = idx, .gen = 0 };
    return .{ .slot = idx, .gen = st_gen[idx] };
}

pub fn isLive(h: StreamHandle) bool {
    return h.slot < MAX_STREAMS and st_state[h.slot] != .free and h.gen != 0 and st_gen[h.slot] == h.gen;
}

pub fn closeStreamChecked(ctx: ?*c.Context, h: StreamHandle) void {
    if (!isLive(h)) return;
    closeStream(ctx, h.slot);
}

pub fn errorStreamChecked(ctx: ?*c.Context, h: StreamHandle, err_val: c.Value) void {
    if (!isLive(h)) return;
    errorStream(ctx, h.slot, err_val);
}

pub fn pushChunkChecked(ctx: ?*c.Context, h: StreamHandle, val: c.Value) bool {
    if (!isLive(h)) return true; // Paired readable was collected; drop chunk safely.
    return pushChunk(ctx, h.slot, val);
}

pub fn closeStream(ctx: ?*c.Context, idx: u16) void {
    if (idx >= MAX_STREAMS or st_state[idx] == .free) return;
    st_state[idx] = .closed;
    if (st_len[idx] == 0) {
        settleReaderClosed(ctx, idx, true, c.JS_UNDEFINED);
    }

    // If readers are waiting and queue is empty, resolve all with { done: true }
    if (st_len[idx] == 0) {
        while (st_r_len[idx] > 0) {
            const pr = st_readers[idx][st_r_head[idx]];
            st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
            st_r_len[idx] -= 1;
            defer c.freeValue(ctx, pr.resolve);
            defer c.freeValue(ctx, pr.reject);

            const res_obj = c.newObject(ctx);
            _ = c.definePropertyValueStr(ctx, res_obj, "value", c.JS_UNDEFINED, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, res_obj, "done", c.JS_TRUE, c.PROP_C_W_E);
            var argv = [_]c.Value{res_obj};
            _ = c.call(ctx, pr.resolve, c.JS_UNDEFINED, 1, &argv);
            c.freeValue(ctx, res_obj);
        }
    }
    if (st_http_conn[idx]) |conn_id| {
        if (on_stream_ready) |cb| cb(conn_id);
    }
}

pub fn errorStream(ctx: ?*c.Context, idx: u16, err_val: c.Value) void {
    if (idx >= MAX_STREAMS or st_state[idx] == .free or st_state[idx] == .errored) return;
    if (c.isUndefined(st_error[idx]) == 0) {
        c.freeValue(ctx, st_error[idx]);
    }
    st_error[idx] = c.dupValue(ctx, err_val);
    st_state[idx] = .errored;
    settleReaderClosed(ctx, idx, false, st_error[idx]);

    while (st_r_len[idx] > 0) {
        const pr = st_readers[idx][st_r_head[idx]];
        st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
        st_r_len[idx] -= 1;
        defer c.freeValue(ctx, pr.resolve);
        defer c.freeValue(ctx, pr.reject);

        var r_argv = [_]c.Value{st_error[idx]};
        _ = c.call(ctx, pr.reject, c.JS_UNDEFINED, 1, &r_argv);
    }
    if (st_http_conn[idx]) |conn_id| {
        if (on_stream_ready) |cb| cb(conn_id);
    }
}

pub fn pushChunk(ctx: ?*c.Context, idx: u16, val: c.Value) bool {
    if (idx >= MAX_STREAMS or st_state[idx] != .readable) return false;

    // Check if any reader is waiting in FIFO
    if (st_r_len[idx] > 0) {
        const pr = st_readers[idx][st_r_head[idx]];
        st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
        st_r_len[idx] -= 1;
        defer c.freeValue(ctx, pr.resolve);
        defer c.freeValue(ctx, pr.reject);

        const res_obj = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, res_obj, "value", c.dupValue(ctx, val), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, res_obj, "done", c.JS_FALSE, c.PROP_C_W_E);
        var argv = [_]c.Value{res_obj};
        _ = c.call(ctx, pr.resolve, c.JS_UNDEFINED, 1, &argv);
        c.freeValue(ctx, res_obj);
        return true;
    }

    if (st_len[idx] >= QCAP) return false; // backpressure: queue full
    const slot = (st_head[idx] + st_len[idx]) % QCAP;
    st_queue[idx][slot] = c.dupValue(ctx, val);
    st_len[idx] += 1;
    if (st_http_conn[idx]) |conn_id| {
        if (on_stream_ready) |cb| cb(conn_id);
    }
    return true;
}

pub fn popChunk(idx: u16) ?c.Value {
    if (idx >= MAX_STREAMS or st_len[idx] == 0) return null;
    const val = st_queue[idx][st_head[idx]];
    st_head[idx] = (st_head[idx] + 1) % QCAP;
    st_len[idx] -= 1;
    return val;
}

fn streamGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, stream_class_id) orelse return;
    const h = unpackHandle(ptr);
    const idx = h.slot;
    if (idx >= MAX_STREAMS or st_state[idx] == .free or st_gen[idx] != h.gen) return;
    c.markValue(rt, st_pull_fn[idx], mark_func);
    c.markValue(rt, st_error[idx], mark_func);
    c.markValue(rt, st_byob_view[idx], mark_func);
    c.markValue(rt, st_byob_result_view[idx], mark_func);
    c.markValue(rt, st_closed_promise[idx], mark_func);
    c.markValue(rt, st_closed_resolve[idx], mark_func);
    c.markValue(rt, st_closed_reject[idx], mark_func);
    var i: usize = 0;
    while (i < st_len[idx]) : (i += 1) {
        const slot = (st_head[idx] + i) % QCAP;
        c.markValue(rt, st_queue[idx][slot], mark_func);
    }
    var r: usize = 0;
    while (r < st_r_len[idx]) : (r += 1) {
        const r_slot = (st_r_head[idx] + r) % MAX_PENDING_READERS;
        c.markValue(rt, st_readers[idx][r_slot].resolve, mark_func);
        c.markValue(rt, st_readers[idx][r_slot].reject, mark_func);
    }
}

fn streamFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const opaque_ptr = c.getOpaque(val, stream_class_id);
    if (opaque_ptr) |ptr| {
        const h = unpackHandle(ptr);
        const idx = h.slot;
        if (idx < MAX_STREAMS and st_state[idx] != .free and st_gen[idx] == h.gen) {
            while (st_len[idx] > 0) {
                const item = popChunk(idx) orelse break;
                c.freeValueRT(rt, item);
            }
            while (st_r_len[idx] > 0) {
                const pr = st_readers[idx][st_r_head[idx]];
                st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
                st_r_len[idx] -= 1;
                c.freeValueRT(rt, pr.resolve);
                c.freeValueRT(rt, pr.reject);
            }
            if (c.isUndefined(st_error[idx]) == 0) {
                c.freeValueRT(rt, st_error[idx]);
                st_error[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_closed_promise[idx]) == 0) {
                c.freeValueRT(rt, st_closed_promise[idx]);
                st_closed_promise[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_closed_resolve[idx]) == 0) {
                c.freeValueRT(rt, st_closed_resolve[idx]);
                st_closed_resolve[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_closed_reject[idx]) == 0) {
                c.freeValueRT(rt, st_closed_reject[idx]);
                st_closed_reject[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_owner_stream[idx]) == 0) {
                c.freeValueRT(rt, st_owner_stream[idx]);
                st_owner_stream[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_pull_fn[idx]) == 0) {
                c.freeValueRT(rt, st_pull_fn[idx]);
                st_pull_fn[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_byob_view[idx]) == 0) {
                c.freeValueRT(rt, st_byob_view[idx]);
                st_byob_view[idx] = c.JS_UNDEFINED;
            }
            if (c.isUndefined(st_byob_result_view[idx]) == 0) {
                c.freeValueRT(rt, st_byob_result_view[idx]);
                st_byob_result_view[idx] = c.JS_UNDEFINED;
            }
            st_byte_buf[idx].deinit(gpa);
            st_byte_buf[idx] = .empty;
            st_byte_off[idx] = 0;
            st_is_byte[idx] = false;
            st_auto_alloc_size[idx] = 0;
            st_byob_responded[idx] = false;
            st_http_conn[idx] = null;
            st_h2_stream_id[idx] = 0;
            st_locked[idx] = false;
            st_state[idx] = .free;
            st_gen[idx] +%= 1;
            if (st_gen[idx] == 0) st_gen[idx] = 1;
            st_free[st_free_count] = idx;
            st_free_count += 1;
            checkPoolInvariants();
        }
    }
}

fn readerGcMarkImpl(rt: ?*c.Runtime, val: c.Value, class_id: c.ClassID, mark_func: ?*const c.MarkFunc) void {
    const ptr = c.getOpaque(val, class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_STREAMS) return;
    if (st_state[h.slot] == .free or st_gen[h.slot] != h.gen) return;
    c.markValue(rt, st_owner_stream[h.slot], mark_func);
}

fn readerFinalizerImpl(rt: ?*c.Runtime, val: c.Value, class_id: c.ClassID) void {
    const ptr = c.getOpaque(val, class_id) orelse return;
    const h = unpackHandle(ptr);
    if (h.slot >= MAX_STREAMS) return;
    if (st_state[h.slot] == .free or st_gen[h.slot] != h.gen) return;
    const owner = st_owner_stream[h.slot];
    st_owner_stream[h.slot] = c.JS_UNDEFINED;
    c.freeValueRT(rt, owner);
}

fn readerGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    readerGcMarkImpl(rt, val, reader_class_id, mark_func);
}

fn readerFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    readerFinalizerImpl(rt, val, reader_class_id);
}

fn byobReaderGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    readerGcMarkImpl(rt, val, byob_reader_class_id, mark_func);
}

fn byobReaderFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    readerFinalizerImpl(rt, val, byob_reader_class_id);
}

pub fn maybePull(ctx: ?*c.Context, idx: u16) void {
    if (idx >= MAX_STREAMS or st_state[idx] != .readable) return;
    if (st_len[idx] > 0 or c.isUndefined(st_pull_fn[idx]) != 0) return;
    if (st_is_byte[idx] and st_byte_buf[idx].items.len > st_byte_off[idx]) return;
    const c_ctx = ctx orelse return;
    const ctrl_cls = if (st_is_byte[idx]) byte_controller_class_id else controller_class_id;
    const ctrl = c.newObjectClass(c_ctx, ctrl_cls);
    _ = c.setOpaque(ctrl, packHandle(idx, st_gen[idx]));
    defer c.freeValue(c_ctx, ctrl);
    var pull_args = [_]c.Value{ctrl};
    const rt_idx = interrupt.getRuntimeIdx(c.getRuntime(c_ctx)) orelse 0;
    interrupt.enterJs(rt_idx, interrupt.monotonicNowMs());
    defer interrupt.leaveJs(rt_idx);
    const p_res = c.call(c_ctx, st_pull_fn[idx], c.JS_UNDEFINED, 1, &pull_args);
    if (c.isException(p_res) != 0) {
        const exc = c.getException(c_ctx);
        var err_argv = [_]c.Value{exc};
        _ = controllerErrorCallbackImpl(c_ctx, idx, 1, &err_argv);
        c.freeValue(c_ctx, exc);
    }
    c.freeValue(c_ctx, p_res);
}

const ViewInfo = struct {
    ptr: [*]u8,
    byte_offset: usize,
    byte_length: usize,
    bpe: usize,
    is_dataview: bool,
    buf_val: c.Value,

    fn deinit(self: ViewInfo, ctx: ?*c.Context) void {
        c.freeValue(ctx, self.buf_val);
    }
};

fn isDataView(ctx: ?*c.Context, val: c.Value) bool {
    if (c.isObject(val) == 0) return false;
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const dv_ctor = c.getPropertyStr(ctx, global, "DataView");
    defer c.freeValue(ctx, dv_ctor);
    if (c.isUndefined(dv_ctor) != 0) return false;
    return c.isInstanceOf(ctx, val, dv_ctor) > 0;
}

fn extractViewInfo(ctx: ?*c.Context, val: c.Value) ?ViewInfo {
    if (c.isObject(val) == 0) return null;
    var bo: usize = 0;
    var bl: usize = 0;
    var bpe: usize = 0;
    const ta_buf = c.getTypedArrayBuffer(ctx, val, &bo, &bl, &bpe);
    if (c.isException(ta_buf) == 0) {
        var ab_len: usize = 0;
        const p = c.getArrayBuffer(ctx, &ab_len, ta_buf) orelse {
            c.freeValue(ctx, ta_buf);
            return null;
        };
        if (bo > ab_len or bl > ab_len - bo) {
            c.freeValue(ctx, ta_buf);
            return null;
        }
        return .{
            .ptr = p + bo,
            .byte_offset = bo,
            .byte_length = bl,
            .bpe = if (bpe == 0) 1 else bpe,
            .is_dataview = false,
            .buf_val = ta_buf,
        };
    }
    c.freeValue(ctx, c.getException(ctx));

    if (isDataView(ctx, val)) {
        const inner_buf = c.getPropertyStr(ctx, val, "buffer");
        const off_v = c.getPropertyStr(ctx, val, "byteOffset");
        const len_v = c.getPropertyStr(ctx, val, "byteLength");
        defer c.freeValue(ctx, off_v);
        defer c.freeValue(ctx, len_v);
        var dv_off: i64 = 0;
        var dv_len: i64 = 0;
        if (c.toInt64(ctx, &dv_off, off_v) == 0 and c.toInt64(ctx, &dv_len, len_v) == 0 and dv_off >= 0 and dv_len >= 0) {
            var ab_len: usize = 0;
            if (c.getArrayBuffer(ctx, &ab_len, inner_buf)) |p| {
                const o: usize = @intCast(dv_off);
                const l: usize = @intCast(dv_len);
                if (o <= ab_len and l <= ab_len - o) {
                    return .{
                        .ptr = p + o,
                        .byte_offset = o,
                        .byte_length = l,
                        .bpe = 1,
                        .is_dataview = true,
                        .buf_val = inner_buf,
                    };
                }
            }
        }
        c.freeValue(ctx, inner_buf);
    }
    return null;
}

fn makeViewSlice(ctx: ?*c.Context, orig_view: c.Value, info: ViewInfo, byte_len: usize) c.Value {
    assert(byte_len <= info.byte_length);
    const ctor = c.getPropertyStr(ctx, orig_view, "constructor");
    defer c.freeValue(ctx, ctor);
    if (c.isFunction(ctx, ctor) != 0) {
        const off_v = c.newInt64(ctx, @intCast(info.byte_offset));
        const len_v = c.newInt64(ctx, @intCast(if (info.is_dataview) byte_len else byte_len / info.bpe));
        defer c.freeValue(ctx, off_v);
        defer c.freeValue(ctx, len_v);
        var args = [_]c.Value{ info.buf_val, off_v, len_v };
        const res = c.callConstructor(ctx, ctor, 3, &args);
        if (c.isException(res) == 0) return res;
        c.freeValue(ctx, c.getException(ctx));
    }
    return c.newUint8ArrayCopy(ctx, info.ptr, byte_len);
}

fn takeQueuedBytes(ctx: ?*c.Context, idx: u16, max_bytes: ?usize) ?c.Value {
    const avail = st_byte_buf[idx].items.len - st_byte_off[idx];
    if (avail == 0) return null;
    const take = if (max_bytes) |mb| @min(avail, mb) else avail;
    const src = st_byte_buf[idx].items[st_byte_off[idx]..][0..take];
    const out = c.newUint8ArrayCopy(ctx, src.ptr, take);
    st_byte_off[idx] += take;
    if (st_byte_off[idx] >= st_byte_buf[idx].items.len) {
        st_byte_buf[idx].clearRetainingCapacity();
        st_byte_off[idx] = 0;
    }
    return out;
}

fn resolveWithChunk(ctx: ?*c.Context, resolve_fn: c.Value, val: c.Value) void {
    const res_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, res_obj, "value", c.dupValue(ctx, val), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res_obj, "done", c.JS_FALSE, c.PROP_C_W_E);
    var r_argv = [_]c.Value{res_obj};
    _ = c.call(ctx, resolve_fn, c.JS_UNDEFINED, 1, &r_argv);
    c.freeValue(ctx, res_obj);
}

fn resolveDone(ctx: ?*c.Context, resolve_fn: c.Value) void {
    const res_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, res_obj, "value", c.JS_UNDEFINED, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res_obj, "done", c.JS_TRUE, c.PROP_C_W_E);
    var r_argv = [_]c.Value{res_obj};
    _ = c.call(ctx, resolve_fn, c.JS_UNDEFINED, 1, &r_argv);
    c.freeValue(ctx, res_obj);
}

fn rejectWithVal(ctx: ?*c.Context, reject_fn: c.Value, err_val: c.Value) void {
    var r_argv = [_]c.Value{err_val};
    _ = c.call(ctx, reject_fn, c.JS_UNDEFINED, 1, &r_argv);
}

fn clearActiveByob(ctx: ?*c.Context, idx: u16) void {
    if (c.isUndefined(st_byob_view[idx]) == 0) {
        c.freeValue(ctx, st_byob_view[idx]);
        st_byob_view[idx] = c.JS_UNDEFINED;
    }
    if (c.isUndefined(st_byob_result_view[idx]) == 0) {
        c.freeValue(ctx, st_byob_result_view[idx]);
        st_byob_result_view[idx] = c.JS_UNDEFINED;
    }
    st_byob_responded[idx] = false;
}

fn readerReadCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveSlot(ctx, this_val, reader_class_id) orelse {
        return c.throwTypeError(ctx, "Stream is closed, released, or invalid");
    };

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) return promise;

    // For byte streams with autoAllocateChunkSize, prepare an auto-allocated view for pull().
    if (st_is_byte[idx] and st_byte_buf[idx].items.len <= st_byte_off[idx] and st_auto_alloc_size[idx] > 0 and c.isUndefined(st_pull_fn[idx]) == 0) {
        const auto_buf = c.newArrayBufferCopy(ctx, "", 0);
        c.freeValue(ctx, auto_buf);
        const global = c.getGlobalObject(ctx);
        const u8_ctor = c.getPropertyStr(ctx, global, "Uint8Array");
        c.freeValue(ctx, global);
        const sz_v = c.newInt64(ctx, @intCast(st_auto_alloc_size[idx]));
        var uargs = [_]c.Value{sz_v};
        const auto_view = c.callConstructor(ctx, u8_ctor, 1, &uargs);
        c.freeValue(ctx, sz_v);
        c.freeValue(ctx, u8_ctor);
        if (c.isException(auto_view) == 0) {
            clearActiveByob(ctx, idx);
            st_byob_view[idx] = auto_view;
            maybePull(ctx, idx);
            if (st_byob_responded[idx] and c.isUndefined(st_byob_result_view[idx]) == 0) {
                const rv = st_byob_result_view[idx];
                st_byob_result_view[idx] = c.JS_UNDEFINED;
                defer c.freeValue(ctx, rv);
                clearActiveByob(ctx, idx);
                defer c.freeValue(ctx, resolving_funcs[0]);
                defer c.freeValue(ctx, resolving_funcs[1]);
                resolveWithChunk(ctx, resolving_funcs[0], rv);
                return promise;
            }
            clearActiveByob(ctx, idx);
        } else {
            c.freeValue(ctx, c.getException(ctx));
            maybePull(ctx, idx);
        }
    } else {
        // If queue is empty and pull callback exists, invoke pull(controller)
        maybePull(ctx, idx);
    }

    // If stream is in errored state, reject immediately
    if (st_state[idx] == .errored) {
        defer c.freeValue(ctx, resolving_funcs[0]);
        defer c.freeValue(ctx, resolving_funcs[1]);
        const err = if (c.isUndefined(st_error[idx]) == 0) st_error[idx] else c.newError(ctx);
        rejectWithVal(ctx, resolving_funcs[1], err);
        if (c.isUndefined(st_error[idx]) != 0) c.freeValue(ctx, err);
        return promise;
    }

    // Byte stream queued bytes
    if (st_is_byte[idx] and st_byte_buf[idx].items.len > st_byte_off[idx]) {
        defer c.freeValue(ctx, resolving_funcs[0]);
        defer c.freeValue(ctx, resolving_funcs[1]);
        const val = takeQueuedBytes(ctx, idx, null).?;
        defer c.freeValue(ctx, val);
        resolveWithChunk(ctx, resolving_funcs[0], val);
        return promise;
    }

    // If items are in queue, resolve immediately
    if (st_len[idx] > 0) {
        defer c.freeValue(ctx, resolving_funcs[1]);
        const val = popChunk(idx).?;
        defer c.freeValue(ctx, val); // popChunk transferred queue ref to us
        resolveWithChunk(ctx, resolving_funcs[0], val);
        c.freeValue(ctx, resolving_funcs[0]);
        return promise;
    }

    // If stream is closed and empty, resolve with { done: true }
    if (st_state[idx] == .closed) {
        if (st_len[idx] == 0) settleReaderClosed(ctx, idx, true, c.JS_UNDEFINED);
        defer c.freeValue(ctx, resolving_funcs[1]);
        resolveDone(ctx, resolving_funcs[0]);
        c.freeValue(ctx, resolving_funcs[0]);
        return promise;
    }

    // Otherwise enqueue into pending reader FIFO
    if (st_r_len[idx] < MAX_PENDING_READERS) {
        const r_slot = (st_r_head[idx] + st_r_len[idx]) % MAX_PENDING_READERS;
        st_readers[idx][r_slot] = .{
            .resolve = resolving_funcs[0],
            .reject = resolving_funcs[1],
        };
        st_r_len[idx] += 1;
    } else {
        c.freeValue(ctx, promise);
        c.freeValue(ctx, resolving_funcs[0]);
        c.freeValue(ctx, resolving_funcs[1]);
        return c.throwTypeError(ctx, "Max concurrent reads exceeded");
    }

    return promise;
}

fn byobReaderReadCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byob_reader_class_id) orelse {
        return c.throwTypeError(ctx, "BYOB reader is closed, released, or invalid");
    };
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;

    if (argc < 1) {
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        _ = c.throwTypeError(ctx, "BYOB read requires an ArrayBufferView argument");
        const exc = c.getException(ctx);
        defer c.freeValue(ctx, exc);
        rejectWithVal(ctx, cap[1], exc);
        return promise;
    }
    const info = extractViewInfo(ctx, argv[0]) orelse {
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        _ = c.throwTypeError(ctx, "BYOB read argument must be a valid ArrayBufferView");
        const exc = c.getException(ctx);
        defer c.freeValue(ctx, exc);
        rejectWithVal(ctx, cap[1], exc);
        return promise;
    };
    defer info.deinit(ctx);
    if (info.byte_length == 0) {
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        _ = c.throwTypeError(ctx, "BYOB read view must have byteLength > 0");
        const exc = c.getException(ctx);
        defer c.freeValue(ctx, exc);
        rejectWithVal(ctx, cap[1], exc);
        return promise;
    }

    // Drain already-queued bytes honoring exact view.byteLength.
    const avail = st_byte_buf[idx].items.len - st_byte_off[idx];
    if (avail > 0) {
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        const n = @min(info.byte_length, avail);
        @memcpy(info.ptr[0..n], st_byte_buf[idx].items[st_byte_off[idx]..][0..n]);
        st_byte_off[idx] += n;
        if (st_byte_off[idx] >= st_byte_buf[idx].items.len) {
            st_byte_buf[idx].clearRetainingCapacity();
            st_byte_off[idx] = 0;
        }
        const out_view = makeViewSlice(ctx, argv[0], info, n);
        defer c.freeValue(ctx, out_view);
        resolveWithChunk(ctx, cap[0], out_view);
        return promise;
    }

    // Otherwise expose byobRequest and call pull(controller).
    clearActiveByob(ctx, idx);
    st_byob_view[idx] = c.dupValue(ctx, argv[0]);
    maybePull(ctx, idx);

    if (st_state[idx] == .errored) {
        clearActiveByob(ctx, idx);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        const err = if (c.isUndefined(st_error[idx]) == 0) st_error[idx] else c.newError(ctx);
        rejectWithVal(ctx, cap[1], err);
        if (c.isUndefined(st_error[idx]) != 0) c.freeValue(ctx, err);
        return promise;
    }

    if (st_byob_responded[idx] and c.isUndefined(st_byob_result_view[idx]) == 0) {
        const rv = st_byob_result_view[idx];
        st_byob_result_view[idx] = c.JS_UNDEFINED;
        defer c.freeValue(ctx, rv);
        clearActiveByob(ctx, idx);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        resolveWithChunk(ctx, cap[0], rv);
        return promise;
    }
    clearActiveByob(ctx, idx);

    const post_avail = st_byte_buf[idx].items.len - st_byte_off[idx];
    if (post_avail > 0) {
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        const n = @min(info.byte_length, post_avail);
        @memcpy(info.ptr[0..n], st_byte_buf[idx].items[st_byte_off[idx]..][0..n]);
        st_byte_off[idx] += n;
        if (st_byte_off[idx] >= st_byte_buf[idx].items.len) {
            st_byte_buf[idx].clearRetainingCapacity();
            st_byte_off[idx] = 0;
        }
        const out_view = makeViewSlice(ctx, argv[0], info, n);
        defer c.freeValue(ctx, out_view);
        resolveWithChunk(ctx, cap[0], out_view);
        return promise;
    }

    if (st_state[idx] == .closed) {
        settleReaderClosed(ctx, idx, true, c.JS_UNDEFINED);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        resolveDone(ctx, cap[0]);
        return promise;
    }

    if (st_r_len[idx] < MAX_PENDING_READERS) {
        const r_slot = (st_r_head[idx] + st_r_len[idx]) % MAX_PENDING_READERS;
        st_readers[idx][r_slot] = .{ .resolve = cap[0], .reject = cap[1] };
        st_r_len[idx] += 1;
    } else {
        c.freeValue(ctx, promise);
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        return c.throwTypeError(ctx, "Max concurrent reads exceeded");
    }
    return promise;
}

fn streamGetReaderCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, stream_class_id) orelse {
        return c.throwTypeError(ctx, "Stream is closed or invalid");
    };
    var want_byob = false;
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isObject(argv[0]) == 0) return c.throwTypeError(ctx, "getReader options must be an object");
        const mode_v = c.getPropertyStr(ctx, argv[0], "mode");
        defer c.freeValue(ctx, mode_v);
        if (c.isUndefined(mode_v) == 0) {
            var mlen: usize = 0;
            const ms = c.toCStringLen(ctx, &mlen, mode_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, ms);
            if (std.mem.eql(u8, ms[0..mlen], "byob")) {
                want_byob = true;
            } else {
                return c.throwTypeError(ctx, "Invalid reader mode");
            }
        }
    }
    if (want_byob and !st_is_byte[idx]) {
        return c.throwTypeError(ctx, "BYOB reader can only be acquired for a byte ReadableStream");
    }
    if (st_locked[idx]) {
        return c.throwTypeError(ctx, "ReadableStream is already locked by a reader");
    }
    st_locked[idx] = true;
    st_owner_stream[idx] = c.dupValue(ctx, this_val);
    const cls = if (want_byob) byob_reader_class_id else reader_class_id;
    const reader_obj = c.newObjectClass(ctx, cls);
    _ = c.setOpaque(reader_obj, packHandle(idx, st_gen[idx]));
    return reader_obj;
}

fn streamLockedGetter(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveSlot(ctx, this_val, stream_class_id) orelse return c.JS_FALSE;
    return if (st_locked[idx]) c.JS_TRUE else c.JS_FALSE;
}

fn streamCancelCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveSlot(ctx, this_val, stream_class_id) orelse {
        return c.throwTypeError(ctx, "Stream is closed or invalid");
    };
    if (st_locked[idx]) {
        return c.throwTypeError(ctx, "Cannot cancel a locked stream");
    }
    closeStream(ctx, idx);
    while (st_len[idx] > 0) {
        const item = popChunk(idx) orelse break;
        c.freeValue(ctx, item);
    }
    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, resolving_funcs[1]);
    defer c.freeValue(ctx, resolving_funcs[0]);
    var r_argv = [_]c.Value{c.JS_UNDEFINED};
    _ = c.call(ctx, resolving_funcs[0], c.JS_UNDEFINED, 1, &r_argv);
    return promise;
}

fn liveAnyReaderSlot(ctx: ?*c.Context, this_val: c.Value) ?u16 {
    return liveSlot(ctx, this_val, reader_class_id) orelse liveSlot(ctx, this_val, byob_reader_class_id);
}

fn readerClosedGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveAnyReaderSlot(ctx, this_val) orelse {
        var cap: [2]c.Value = undefined;
        const p = c.newPromiseCapability(ctx, &cap);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        var msg = c.newStringLen(ctx, "Invalid reader", 14);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return p;
    };
    if (st_state[idx] == .closed and st_len[idx] == 0) {
        var cap: [2]c.Value = undefined;
        const p = c.newPromiseCapability(ctx, &cap);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        var undef = c.JS_UNDEFINED;
        _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &undef);
        return p;
    }
    if (st_state[idx] == .errored) {
        var cap: [2]c.Value = undefined;
        const p = c.newPromiseCapability(ctx, &cap);
        defer c.freeValue(ctx, cap[0]);
        defer c.freeValue(ctx, cap[1]);
        const err = if (c.isUndefined(st_error[idx]) == 0) st_error[idx] else c.newError(ctx);
        var arg = err;
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &arg);
        if (c.isUndefined(st_error[idx]) != 0) c.freeValue(ctx, err);
        return p;
    }
    if (c.isUndefined(st_closed_promise[idx]) != 0) {
        var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
        st_closed_promise[idx] = c.newPromiseCapability(ctx, &cap);
        st_closed_resolve[idx] = cap[0];
        st_closed_reject[idx] = cap[1];
    }
    return c.dupValue(ctx, st_closed_promise[idx]);
}

fn readerReleaseLockCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveAnyReaderSlot(ctx, this_val) orelse {
        return c.throwTypeError(ctx, "Reader is closed or already released");
    };
    if (st_r_len[idx] > 0) {
        return c.throwTypeError(ctx, "Cannot release lock with pending reads");
    }
    st_locked[idx] = false;
    _ = c.setOpaque(this_val, null);
    const owner = st_owner_stream[idx];
    st_owner_stream[idx] = c.JS_UNDEFINED;
    c.freeValue(ctx, owner);
    return c.JS_UNDEFINED;
}

fn readerCancelCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveAnyReaderSlot(ctx, this_val) orelse {
        return c.throwTypeError(ctx, "Reader is closed or already released");
    };
    closeStream(ctx, idx);
    while (st_len[idx] > 0) {
        const item = popChunk(idx) orelse break;
        c.freeValue(ctx, item);
    }
    st_byte_buf[idx].clearRetainingCapacity();
    st_byte_off[idx] = 0;
    st_locked[idx] = false;
    _ = c.setOpaque(this_val, null);
    const owner = st_owner_stream[idx];
    st_owner_stream[idx] = c.JS_UNDEFINED;
    c.freeValue(ctx, owner);

    var resolving_funcs: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &resolving_funcs);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, resolving_funcs[1]);
    defer c.freeValue(ctx, resolving_funcs[0]);
    var r_argv = [_]c.Value{c.JS_UNDEFINED};
    _ = c.call(ctx, resolving_funcs[0], c.JS_UNDEFINED, 1, &r_argv);
    return promise;
}

fn controllerEnqueueCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, controller_class_id) orelse return c.throwTypeError(ctx, "Controller is closed or invalid");
    if (argc < 1) return c.JS_UNDEFINED;
    if (!pushChunk(ctx, idx, argv[0])) {
        return c.throwTypeError(ctx, "Stream queue full or stream not readable");
    }
    return c.JS_UNDEFINED;
}

fn controllerCloseCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveSlot(ctx, this_val, controller_class_id) orelse return c.throwTypeError(ctx, "Controller is closed or invalid");
    closeStream(ctx, idx);
    return c.JS_UNDEFINED;
}

fn controllerErrorCallbackImpl(ctx: ?*c.Context, idx: u16, argc: c_int, argv: [*c]c.Value) c.Value {
    const err_val = if (argc > 0) argv[0] else c.newError(ctx);
    if (c.isUndefined(st_error[idx]) == 0) {
        c.freeValue(ctx, st_error[idx]);
    }
    st_error[idx] = c.dupValue(ctx, err_val);
    st_state[idx] = .errored;
    settleReaderClosed(ctx, idx, false, st_error[idx]);

    // Reject all pending readers
    while (st_r_len[idx] > 0) {
        const pr = st_readers[idx][st_r_head[idx]];
        st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
        st_r_len[idx] -= 1;
        defer c.freeValue(ctx, pr.resolve);
        defer c.freeValue(ctx, pr.reject);

        var r_argv = [_]c.Value{st_error[idx]};
        _ = c.call(ctx, pr.reject, c.JS_UNDEFINED, 1, &r_argv);
    }
    return c.JS_UNDEFINED;
}

fn controllerErrorCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, controller_class_id) orelse
        (liveSlot(ctx, this_val, byte_controller_class_id) orelse return c.throwTypeError(ctx, "Controller is closed or invalid"));
    return controllerErrorCallbackImpl(ctx, idx, argc, argv);
}

fn byteControllerEnqueueCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byte_controller_class_id) orelse return c.throwTypeError(ctx, "Controller is closed or invalid");
    if (st_state[idx] != .readable) return c.throwTypeError(ctx, "Stream is not readable");
    if (argc < 1) return c.throwTypeError(ctx, "enqueue requires an ArrayBufferView");
    const info = extractViewInfo(ctx, argv[0]) orelse return c.throwTypeError(ctx, "Byte stream enqueue requires an ArrayBufferView");
    defer info.deinit(ctx);
    if (info.byte_length == 0) return c.JS_UNDEFINED;

    // If a BYOB request is active, fill it first and buffer any remainder.
    var src = info.ptr[0..info.byte_length];
    if (!st_byob_responded[idx] and c.isUndefined(st_byob_view[idx]) == 0) {
        if (extractViewInfo(ctx, st_byob_view[idx])) |dst_info| {
            defer dst_info.deinit(ctx);
            const n = @min(dst_info.byte_length, src.len);
            @memcpy(dst_info.ptr[0..n], src[0..n]);
            if (c.isUndefined(st_byob_result_view[idx]) == 0) c.freeValue(ctx, st_byob_result_view[idx]);
            st_byob_result_view[idx] = makeViewSlice(ctx, st_byob_view[idx], dst_info, n);
            st_byob_responded[idx] = true;
            src = src[n..];
        }
    }
    if (src.len > 0) {
        st_byte_buf[idx].appendSlice(gpa, src) catch return c.throwOutOfMemory(ctx);
    }
    // Fulfill waiting default readers immediately if any.
    while (st_r_len[idx] > 0 and st_byte_buf[idx].items.len > st_byte_off[idx]) {
        const pr = st_readers[idx][st_r_head[idx]];
        st_r_head[idx] = (st_r_head[idx] + 1) % MAX_PENDING_READERS;
        st_r_len[idx] -= 1;
        defer c.freeValue(ctx, pr.resolve);
        defer c.freeValue(ctx, pr.reject);
        const chunk = takeQueuedBytes(ctx, idx, null).?;
        defer c.freeValue(ctx, chunk);
        resolveWithChunk(ctx, pr.resolve, chunk);
    }
    return c.JS_UNDEFINED;
}

fn byteControllerCloseCallback(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byte_controller_class_id) orelse return c.throwTypeError(ctx, "Controller is closed or invalid");
    closeStream(ctx, idx);
    return c.JS_UNDEFINED;
}

fn byteControllerDesiredSizeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byte_controller_class_id) orelse return c.JS_NULL;
    if (st_state[idx] == .errored) return c.JS_NULL;
    if (st_state[idx] == .closed) return c.newInt32(ctx, 0);
    const queued: i64 = @intCast(st_byte_buf[idx].items.len - st_byte_off[idx]);
    return c.newInt32(ctx, @intCast(@max(@as(i64, 0), @as(i64, BYTE_QUEUE_TARGET) - queued)));
}

fn byteControllerByobRequestGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byte_controller_class_id) orelse return c.JS_NULL;
    if (c.isUndefined(st_byob_view[idx]) != 0 or st_byob_responded[idx]) return c.JS_NULL;
    const req = c.newObjectClass(ctx, byob_request_class_id);
    _ = c.setOpaque(req, packHandle(idx, st_gen[idx]));
    return req;
}

fn byobRequestViewGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byob_request_class_id) orelse return c.JS_NULL;
    if (c.isUndefined(st_byob_view[idx]) != 0) return c.JS_NULL;
    return c.dupValue(ctx, st_byob_view[idx]);
}

fn byobRequestRespondCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byob_request_class_id) orelse return c.throwTypeError(ctx, "Invalid BYOB request");
    if (c.isUndefined(st_byob_view[idx]) != 0 or st_byob_responded[idx]) {
        return c.throwTypeError(ctx, "BYOB request already responded");
    }
    var n_i: i64 = 0;
    if (argc < 1 or c.toInt64(ctx, &n_i, argv[0]) != 0 or n_i < 0) {
        return c.throwTypeError(ctx, "respond() requires a non-negative integer");
    }
    const info = extractViewInfo(ctx, st_byob_view[idx]) orelse return c.throwTypeError(ctx, "BYOB view detached");
    defer info.deinit(ctx);
    const n: usize = @intCast(n_i);
    if (n > info.byte_length) return c.throwRangeError(ctx, "bytesWritten exceeds view byteLength");
    if (n == 0 and st_state[idx] == .readable) return c.throwTypeError(ctx, "bytesWritten must be > 0 while stream is readable");
    if (c.isUndefined(st_byob_result_view[idx]) == 0) c.freeValue(ctx, st_byob_result_view[idx]);
    st_byob_result_view[idx] = makeViewSlice(ctx, st_byob_view[idx], info, n);
    st_byob_responded[idx] = true;
    return c.JS_UNDEFINED;
}

fn byobRequestRespondWithNewViewCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const idx = liveSlot(ctx, this_val, byob_request_class_id) orelse return c.throwTypeError(ctx, "Invalid BYOB request");
    if (c.isUndefined(st_byob_view[idx]) != 0 or st_byob_responded[idx]) {
        return c.throwTypeError(ctx, "BYOB request already responded");
    }
    if (argc < 1) return c.throwTypeError(ctx, "respondWithNewView requires an ArrayBufferView");
    const info = extractViewInfo(ctx, argv[0]) orelse return c.throwTypeError(ctx, "respondWithNewView requires a valid ArrayBufferView");
    info.deinit(ctx);
    if (c.isUndefined(st_byob_result_view[idx]) == 0) c.freeValue(ctx, st_byob_result_view[idx]);
    st_byob_result_view[idx] = c.dupValue(ctx, argv[0]);
    st_byob_responded[idx] = true;
    return c.JS_UNDEFINED;
}

fn illegalCtor(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.throwTypeError(ctx, "Illegal constructor");
}

fn defaultReaderCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) return c.throwTypeError(ctx, "ReadableStreamDefaultReader requires 'new'");
    if (argc < 1) return c.throwTypeError(ctx, "ReadableStreamDefaultReader requires a ReadableStream");
    const idx = liveSlot(ctx, argv[0], stream_class_id) orelse return c.throwTypeError(ctx, "Invalid ReadableStream");
    if (st_locked[idx]) return c.throwTypeError(ctx, "ReadableStream is already locked");
    st_locked[idx] = true;
    st_owner_stream[idx] = c.dupValue(ctx, argv[0]);
    const obj = c.newObjectClass(ctx, reader_class_id);
    _ = c.setOpaque(obj, packHandle(idx, st_gen[idx]));
    return obj;
}

fn byobReaderCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) return c.throwTypeError(ctx, "ReadableStreamBYOBReader requires 'new'");
    if (argc < 1) return c.throwTypeError(ctx, "ReadableStreamBYOBReader requires a byte ReadableStream");
    const idx = liveSlot(ctx, argv[0], stream_class_id) orelse return c.throwTypeError(ctx, "Invalid ReadableStream");
    if (!st_is_byte[idx]) return c.throwTypeError(ctx, "BYOB reader requires a byte ReadableStream");
    if (st_locked[idx]) return c.throwTypeError(ctx, "ReadableStream is already locked");
    st_locked[idx] = true;
    st_owner_stream[idx] = c.dupValue(ctx, argv[0]);
    const obj = c.newObjectClass(ctx, byob_reader_class_id);
    _ = c.setOpaque(obj, packHandle(idx, st_gen[idx]));
    return obj;
}

fn controllerDesiredSizeGetter(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const idx = liveSlot(ctx, this_val, controller_class_id) orelse return c.JS_NULL;
    if (st_state[idx] != .readable) return c.newInt32(ctx, 0);
    const sz: i32 = @as(i32, QCAP) - @as(i32, st_len[idx]);
    return c.newInt32(ctx, sz);
}

fn streamConstructor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = new_target;
    var is_byte = false;
    var auto_alloc: usize = 0;

    if (argc > 0 and c.isObject(argv[0]) != 0) {
        const type_v = c.getPropertyStr(ctx, argv[0], "type");
        defer c.freeValue(ctx, type_v);
        if (c.isUndefined(type_v) == 0) {
            var tlen: usize = 0;
            const ts = c.toCStringLen(ctx, &tlen, type_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, ts);
            if (std.mem.eql(u8, ts[0..tlen], "bytes")) {
                is_byte = true;
            } else {
                return c.throwTypeError(ctx, "Invalid ReadableStream type");
            }
        }
        if (is_byte) {
            const aa_v = c.getPropertyStr(ctx, argv[0], "autoAllocateChunkSize");
            defer c.freeValue(ctx, aa_v);
            if (c.isUndefined(aa_v) == 0) {
                var aa: i64 = 0;
                if (c.toInt64(ctx, &aa, aa_v) != 0 or aa <= 0) {
                    return c.throwTypeError(ctx, "autoAllocateChunkSize must be a positive integer");
                }
                auto_alloc = @intCast(aa);
            }
        }
    }

    const idx = createStream(ctx, .js_pull) orelse {
        return c.throwTypeError(ctx, "Max ReadableStreams exceeded");
    };
    st_is_byte[idx] = is_byte;
    st_auto_alloc_size[idx] = auto_alloc;

    const obj = c.newObjectClass(ctx, stream_class_id);
    _ = c.setOpaque(obj, packHandle(idx, st_gen[idx]));

    if (argc > 0 and c.isObject(argv[0]) != 0) {
        const pull_fn = c.getPropertyStr(ctx, argv[0], "pull");
        if (c.isFunction(ctx, pull_fn) != 0) {
            st_pull_fn[idx] = pull_fn;
        } else {
            c.freeValue(ctx, pull_fn);
        }

        const start_fn = c.getPropertyStr(ctx, argv[0], "start");
        defer c.freeValue(ctx, start_fn);
        if (c.isFunction(ctx, start_fn) != 0) {
            const ctrl_cls = if (is_byte) byte_controller_class_id else controller_class_id;
            const ctrl = c.newObjectClass(ctx, ctrl_cls);
            _ = c.setOpaque(ctrl, packHandle(idx, st_gen[idx]));
            var start_args = [_]c.Value{ctrl};
            const res = c.call(ctx, start_fn, argv[0], 1, &start_args);
            c.freeValue(ctx, res);
            c.freeValue(ctx, ctrl);
        }
    }

    return obj;
}

pub fn isStream(ctx: ?*c.Context, val: c.Value) bool {
    if (c.isObject(val) == 0) return false;
    return c.getOpaque2(ctx, val, stream_class_id) != null;
}

pub fn getStreamSlot(ctx: ?*c.Context, val: c.Value) ?u16 {
    return liveSlot(ctx, val, stream_class_id);
}

pub fn setHttpConn(idx: u16, conn_id: ?u16) void {
    if (idx < MAX_STREAMS) {
        st_http_conn[idx] = conn_id;
        st_h2_stream_id[idx] = 0;
    }
}

pub fn setH2Stream(idx: u16, conn_id: ?u16, stream_id: i32) void {
    if (idx < MAX_STREAMS) {
        st_http_conn[idx] = conn_id;
        st_h2_stream_id[idx] = stream_id;
    }
}

/// Atomically lock and bind a ReadableStream to a single HTTP/1.1 or HTTP/2 response.
/// Returns false if the stream is invalid, already locked by a reader, or bound to another response.
pub fn acquireHttpStream(idx: u16, conn_id: u16, h2_stream_id: i32) bool {
    if (idx >= MAX_STREAMS) return false;
    if (st_state[idx] == .free) return false;
    if (st_locked[idx]) return false;
    if (st_http_conn[idx] != null) return false;
    st_locked[idx] = true;
    st_http_conn[idx] = conn_id;
    st_h2_stream_id[idx] = h2_stream_id;
    return true;
}

/// Release an HTTP/1.1 or HTTP/2 stream binding iff generation and owner match.
pub fn releaseHttpStream(idx: u16, gen: u16, conn_id: u16) void {
    if (idx >= MAX_STREAMS) return;
    if (st_gen[idx] != gen) return;
    if (st_http_conn[idx]) |owner| {
        if (owner == conn_id) {
            st_http_conn[idx] = null;
            st_h2_stream_id[idx] = 0;
            st_locked[idx] = false;
        }
    }
}

pub fn createJsStream(ctx: ?*c.Context, idx: u16) c.Value {
    const obj = c.newObjectClass(ctx, stream_class_id);
    _ = c.setOpaque(obj, packHandle(idx, st_gen[idx]));
    return obj;
}

fn streamPipeToCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const promise = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);

    const r_slot = liveSlot(ctx, this_val, stream_class_id) orelse {
        var msg = c.newStringLen(ctx, "Invalid ReadableStream", 22);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return promise;
    };
    if (st_locked[r_slot]) {
        var msg = c.newStringLen(ctx, "ReadableStream is locked", 24);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return promise;
    }
    if (argc < 1) {
        var msg = c.newStringLen(ctx, "pipeTo requires a WritableStream", 32);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return promise;
    }
    const w_slot = ws.getWritableSlot(ctx, argv[0]) orelse {
        var msg = c.newStringLen(ctx, "Invalid WritableStream", 22);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return promise;
    };
    if (ws.isLocked(w_slot)) {
        var msg = c.newStringLen(ctx, "WritableStream is locked", 24);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &msg);
        c.freeValue(ctx, msg);
        return promise;
    }

    st_locked[r_slot] = true;
    ws.setLocked(w_slot, true);
    defer {
        st_locked[r_slot] = false;
        ws.setLocked(w_slot, false);
    }

    // Drain available chunks directly in Zig without per-chunk Promise/microtask churn.
    var guard: usize = 0;
    while (guard < 1_000_000) : (guard += 1) {
        maybePull(ctx, r_slot);
        if (popChunk(r_slot)) |chunk| {
            defer c.freeValue(ctx, chunk);
            if (!ws.writeChunkSync(ctx, w_slot, chunk)) {
                var exc = c.getException(ctx);
                _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &exc);
                c.freeValue(ctx, exc);
                return promise;
            }
            continue;
        }
        break;
    }

    if (st_state[r_slot] == .closed or st_len[r_slot] == 0) {
        if (!ws.closeSlotSync(ctx, w_slot)) {
            var exc = c.getException(ctx);
            _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &exc);
            c.freeValue(ctx, exc);
            return promise;
        }
    }

    var undef = c.JS_UNDEFINED;
    _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &undef);
    return promise;
}

fn streamPipeThroughCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isObject(argv[0]) == 0) {
        return c.throwTypeError(ctx, "pipeThrough requires a TransformStream");
    }
    const writable = c.getPropertyStr(ctx, argv[0], "writable");
    defer c.freeValue(ctx, writable);
    const readable = c.getPropertyStr(ctx, argv[0], "readable");
    if (c.isUndefined(writable) != 0 or c.isUndefined(readable) != 0) {
        c.freeValue(ctx, readable);
        return c.throwTypeError(ctx, "pipeThrough requires { readable, writable }");
    }
    var args = [_]c.Value{writable};
    const p = streamPipeToCallback(ctx, this_val, 1, &args);
    defer c.freeValue(ctx, p);
    // Mark internal pipeTo promise as handled so transform errors surface via `readable`
    // without triggering an unhandled promise rejection.
    const catch_fn = c.getPropertyStr(ctx, p, "catch");
    if (c.isFunction(ctx, catch_fn) != 0) {
        const noop = c.newCFunction(ctx, pipeThroughNoop, "noop", 0);
        var cargs = [_]c.Value{noop};
        const handled = c.call(ctx, catch_fn, p, 1, &cargs);
        c.freeValue(ctx, handled);
        c.freeValue(ctx, noop);
    }
    c.freeValue(ctx, catch_fn);
    return readable;
}

fn pipeThroughNoop(_: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.JS_UNDEFINED;
}

pub fn setup(ctx: *c.Context) void {
    init();
    const rt = c.getRuntime(ctx);

    if (!isMyClass(ctx, rt, stream_class_id, "ReadableStream")) {
        stream_class_id = 0;
        reader_class_id = 0;
        controller_class_id = 0;
        byob_reader_class_id = 0;
        byte_controller_class_id = 0;
        byob_request_class_id = 0;
        _ = c.newClassID(rt, &stream_class_id);
        _ = c.newClassID(rt, &reader_class_id);
        _ = c.newClassID(rt, &controller_class_id);
        _ = c.newClassID(rt, &byob_reader_class_id);
        _ = c.newClassID(rt, &byte_controller_class_id);
        _ = c.newClassID(rt, &byob_request_class_id);

        const class_def: c.ClassDef = .{
            .class_name = "ReadableStream",
            .finalizer = streamFinalizer,
            .gc_mark = streamGcMark,
            .call = null,
            .exotic = null,
        };
        _ = c.newClass(rt, stream_class_id, &class_def);

        const reader_def: c.ClassDef = .{
            .class_name = "ReadableStreamDefaultReader",
            .finalizer = readerFinalizer,
            .gc_mark = readerGcMark,
        };
        _ = c.newClass(rt, reader_class_id, &reader_def);

        const ctrl_def: c.ClassDef = .{ .class_name = "ReadableStreamDefaultController" };
        _ = c.newClass(rt, controller_class_id, &ctrl_def);

        const byob_r_def: c.ClassDef = .{
            .class_name = "ReadableStreamBYOBReader",
            .finalizer = byobReaderFinalizer,
            .gc_mark = byobReaderGcMark,
        };
        _ = c.newClass(rt, byob_reader_class_id, &byob_r_def);

        const byte_c_def: c.ClassDef = .{ .class_name = "ReadableByteStreamController" };
        _ = c.newClass(rt, byte_controller_class_id, &byte_c_def);

        const byob_req_def: c.ClassDef = .{ .class_name = "ReadableStreamBYOBRequest" };
        _ = c.newClass(rt, byob_request_class_id, &byob_req_def);
    }

    const proto = c.newObject(ctx);
    defer c.freeValue(ctx, proto);
    const get_reader_fn = c.newCFunction(ctx, streamGetReaderCallback, "getReader", 0);
    _ = c.definePropertyValueStr(ctx, proto, "getReader", get_reader_fn, c.PROP_C_W_E);
    const cancel_fn = c.newCFunction(ctx, streamCancelCallback, "cancel", 1);
    _ = c.definePropertyValueStr(ctx, proto, "cancel", cancel_fn, c.PROP_C_W_E);
    const pipe_to_fn = c.newCFunction(ctx, streamPipeToCallback, "pipeTo", 1);
    _ = c.definePropertyValueStr(ctx, proto, "pipeTo", pipe_to_fn, c.PROP_C_W_E);
    const pipe_through_fn = c.newCFunction(ctx, streamPipeThroughCallback, "pipeThrough", 1);
    _ = c.definePropertyValueStr(ctx, proto, "pipeThrough", pipe_through_fn, c.PROP_C_W_E);
    const locked_atom = c.newAtom(ctx, "locked");
    defer c.freeAtom(ctx, locked_atom);
    _ = c.definePropertyGetSet(ctx, proto, locked_atom, c.newCFunction(ctx, streamLockedGetter, "locked", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, proto, "ReadableStream");
    c.setClassProto(ctx, stream_class_id, c.dupValue(ctx, proto));

    const reader_proto = c.newObject(ctx);
    defer c.freeValue(ctx, reader_proto);
    _ = c.definePropertyValueStr(ctx, reader_proto, "read", c.newCFunction(ctx, readerReadCallback, "read", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, reader_proto, "releaseLock", c.newCFunction(ctx, readerReleaseLockCallback, "releaseLock", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, reader_proto, "cancel", c.newCFunction(ctx, readerCancelCallback, "cancel", 1), c.PROP_C_W_E);
    const rclosed_atom = c.newAtom(ctx, "closed");
    defer c.freeAtom(ctx, rclosed_atom);
    _ = c.definePropertyGetSet(ctx, reader_proto, rclosed_atom, c.newCFunction(ctx, readerClosedGetter, "get closed", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, reader_proto, "ReadableStreamDefaultReader");
    c.setClassProto(ctx, reader_class_id, c.dupValue(ctx, reader_proto));

    const ctrl_proto = c.newObject(ctx);
    defer c.freeValue(ctx, ctrl_proto);
    _ = c.definePropertyValueStr(ctx, ctrl_proto, "enqueue", c.newCFunction(ctx, controllerEnqueueCallback, "enqueue", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ctrl_proto, "close", c.newCFunction(ctx, controllerCloseCallback, "close", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ctrl_proto, "error", c.newCFunction(ctx, controllerErrorCallback, "error", 1), c.PROP_C_W_E);
    const ds_atom = c.newAtom(ctx, "desiredSize");
    defer c.freeAtom(ctx, ds_atom);
    _ = c.definePropertyGetSet(ctx, ctrl_proto, ds_atom, c.newCFunction(ctx, controllerDesiredSizeGetter, "desiredSize", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, ctrl_proto, "ReadableStreamDefaultController");
    c.setClassProto(ctx, controller_class_id, c.dupValue(ctx, ctrl_proto));

    const byob_r_proto = c.newObject(ctx);
    defer c.freeValue(ctx, byob_r_proto);
    _ = c.definePropertyValueStr(ctx, byob_r_proto, "read", c.newCFunction(ctx, byobReaderReadCallback, "read", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, byob_r_proto, "releaseLock", c.newCFunction(ctx, readerReleaseLockCallback, "releaseLock", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, byob_r_proto, "cancel", c.newCFunction(ctx, readerCancelCallback, "cancel", 1), c.PROP_C_W_E);
    _ = c.definePropertyGetSet(ctx, byob_r_proto, rclosed_atom, c.newCFunction(ctx, readerClosedGetter, "get closed", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, byob_r_proto, "ReadableStreamBYOBReader");
    c.setClassProto(ctx, byob_reader_class_id, c.dupValue(ctx, byob_r_proto));

    const byte_c_proto = c.newObject(ctx);
    defer c.freeValue(ctx, byte_c_proto);
    _ = c.definePropertyValueStr(ctx, byte_c_proto, "enqueue", c.newCFunction(ctx, byteControllerEnqueueCallback, "enqueue", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, byte_c_proto, "close", c.newCFunction(ctx, byteControllerCloseCallback, "close", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, byte_c_proto, "error", c.newCFunction(ctx, controllerErrorCallback, "error", 1), c.PROP_C_W_E);
    _ = c.definePropertyGetSet(ctx, byte_c_proto, ds_atom, c.newCFunction(ctx, byteControllerDesiredSizeGetter, "get desiredSize", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    const br_atom = c.newAtom(ctx, "byobRequest");
    defer c.freeAtom(ctx, br_atom);
    _ = c.definePropertyGetSet(ctx, byte_c_proto, br_atom, c.newCFunction(ctx, byteControllerByobRequestGetter, "get byobRequest", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, byte_c_proto, "ReadableByteStreamController");
    c.setClassProto(ctx, byte_controller_class_id, c.dupValue(ctx, byte_c_proto));

    const byob_req_proto = c.newObject(ctx);
    defer c.freeValue(ctx, byob_req_proto);
    const view_atom = c.newAtom(ctx, "view");
    defer c.freeAtom(ctx, view_atom);
    _ = c.definePropertyGetSet(ctx, byob_req_proto, view_atom, c.newCFunction(ctx, byobRequestViewGetter, "get view", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    _ = c.definePropertyValueStr(ctx, byob_req_proto, "respond", c.newCFunction(ctx, byobRequestRespondCallback, "respond", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, byob_req_proto, "respondWithNewView", c.newCFunction(ctx, byobRequestRespondWithNewViewCallback, "respondWithNewView", 1), c.PROP_C_W_E);
    web_events.setToStringTag(ctx, byob_req_proto, "ReadableStreamBYOBRequest");
    c.setClassProto(ctx, byob_request_class_id, c.dupValue(ctx, byob_req_proto));

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const ctor = c.newCFunction2(ctx, streamConstructor, "ReadableStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableStream", ctor, c.PROP_C_W_E);

    const r_ctor = c.newCFunction2(ctx, defaultReaderCtor, "ReadableStreamDefaultReader", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, r_ctor, reader_proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableStreamDefaultReader", r_ctor, c.PROP_C_W_E);

    const c_ctor = c.newCFunction2(ctx, illegalCtor, "ReadableStreamDefaultController", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, c_ctor, ctrl_proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableStreamDefaultController", c_ctor, c.PROP_C_W_E);

    const br_ctor = c.newCFunction2(ctx, byobReaderCtor, "ReadableStreamBYOBReader", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, br_ctor, byob_r_proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableStreamBYOBReader", br_ctor, c.PROP_C_W_E);

    const bc_ctor = c.newCFunction2(ctx, illegalCtor, "ReadableByteStreamController", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, bc_ctor, byte_c_proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableByteStreamController", bc_ctor, c.PROP_C_W_E);

    const breq_ctor = c.newCFunction2(ctx, illegalCtor, "ReadableStreamBYOBRequest", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, breq_ctor, byob_req_proto);
    _ = c.definePropertyValueStr(ctx, global, "ReadableStreamBYOBRequest", breq_ctor, c.PROP_C_W_E);

    const ext_js =
        \\(() => {
        \\  const p = ReadableStream.prototype;
        \\  ReadableStream.from = function(iterable) {
        \\    if (iterable == null) throw new TypeError("ReadableStream.from requires an iterable");
        \\    const asyncIter = iterable[Symbol.asyncIterator];
        \\    const syncIter = iterable[Symbol.iterator];
        \\    const iter = typeof asyncIter === "function" ? asyncIter.call(iterable)
        \\      : (typeof syncIter === "function" ? syncIter.call(iterable) : null);
        \\    if (!iter) throw new TypeError("ReadableStream.from argument is not iterable");
        \\    return new ReadableStream({
        \\      pull(ctrl) {
        \\        return Promise.resolve(iter.next()).then(res => {
        \\          if (res.done) ctrl.close();
        \\          else ctrl.enqueue(res.value);
        \\        }, err => ctrl.error(err));
        \\      },
        \\      cancel(reason) {
        \\        if (typeof iter.return === "function") return iter.return(reason);
        \\      }
        \\    });
        \\  };
        \\  p.values = function() {
        \\    const self = this;
        \\    const r = self.getReader();
        \\    return {
        \\      next() { void self; return r.read().then(v => { if (v.done) r.releaseLock(); return v; }, e => { r.releaseLock(); throw e; }); },
        \\      return() { void self; r.releaseLock(); return Promise.resolve({ done: true, value: undefined }); },
        \\      [Symbol.asyncIterator]() { return this; }
        \\    };
        \\  };
        \\  p[Symbol.asyncIterator] = p.values;
        \\  p.tee = function() {
        \\    const self = this;
        \\    const reader = self.getReader();
        \\    let c1, c2, closed = false, reading = false;
        \\    function pull() {
        \\      void self;
        \\      if (reading || closed) return;
        \\      reading = true;
        \\      reader.read().then(r => {
        \\        reading = false;
        \\        if (r.done) { if (!closed) { closed = true; c1.close(); c2.close(); } return; }
        \\        c1.enqueue(r.value);
        \\        c2.enqueue(r.value);
        \\        pull();
        \\      }, e => {
        \\        reading = false;
        \\        if (!closed) { closed = true; c1.error(e); c2.error(e); }
        \\      });
        \\    }
        \\    return [
        \\      new ReadableStream({ start(c) { c1 = c; }, pull, cancel() { void self; if (!closed) { closed = true; return reader.cancel(); } } }),
        \\      new ReadableStream({ start(c) { c2 = c; }, pull, cancel() { void self; if (!closed) { closed = true; return reader.cancel(); } } }),
        \\    ];
        \\  };
        \\})();
    ;
    const ext_res = c.eval(ctx, ext_js.ptr, ext_js.len, "<rs-ext>", c.EVAL_TYPE_GLOBAL);
    c.freeValue(ctx, ext_res);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "readable_stream: pull, cancel, lock, error, pending readers, pipeTo/pipeThrough" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);
    setup(ctx);
    ws.setup(ctx);

    const js =
        \\const out = [];
        \\let pullStep = 0;
        \\const sPull = new ReadableStream({
        \\  pull(ctrl) {
        \\    if (pullStep === 0) {
        \\      out.push('ds=' + ctrl.desiredSize);
        \\      ctrl.enqueue('p1');
        \\      pullStep++;
        \\    } else {
        \\      ctrl.close();
        \\      out.push('ds_closed=' + ctrl.desiredSize);
        \\    }
        \\  }
        \\});
        \\const r1 = sPull.getReader();
        \\r1.read().then(v => out.push('r1=' + v.value));
        \\r1.read().then(v => out.push('r1_done=' + v.done));
        \\
        \\// Throwing pull triggers error state and rejects read
        \\const sErrPull = new ReadableStream({ pull() { throw new Error('pull_boom'); } });
        \\sErrPull.getReader().read().catch(e => out.push('pull_err=' + e.message));
        \\
        \\// Locked, releaseLock, cancel
        \\const sLock = new ReadableStream({ start(c) { c.enqueue('a'); c.enqueue('b'); } });
        \\const rl = sLock.getReader();
        \\out.push('locked=' + sLock.locked);
        \\try { sLock.getReader(); } catch (e) { out.push('dbl_lock'); }
        \\try { sLock.cancel(); } catch (e) { out.push('cancel_locked'); }
        \\rl.releaseLock();
        \\out.push('unlocked=' + !sLock.locked);
        \\try { rl.read(); } catch (e) { out.push('rel_read'); }
        \\try { rl.releaseLock(); } catch (e) { out.push('rel_rel'); }
        \\try { rl.cancel(); } catch (e) { out.push('rel_can'); }
        \\sLock.cancel();
        \\
        \\// Reader cancel + release with pending read
        \\let pendCtrl = null;
        \\const sPend = new ReadableStream({ start(c) { pendCtrl = c; } });
        \\const rp = sPend.getReader();
        \\rp.read().catch(e => out.push('pend_err=' + e));
        \\try { rp.releaseLock(); } catch (e) { out.push('rel_pend'); }
        \\pendCtrl.error('boom');
        \\rp.read().catch(e => out.push('after_err=' + e));
        \\
        \\const sCan = new ReadableStream({ start(c) { c.enqueue(1); } });
        \\sCan.getReader().cancel();
        \\
        \\// Pending read resolved when controller.close() is called
        \\let closeCtrl = null;
        \\const sClosePend = new ReadableStream({ start(c) { closeCtrl = c; } });
        \\sClosePend.getReader().read().then(v => out.push('closed_pend=' + v.done));
        \\closeCtrl.close();
        \\
        \\// Exceed MAX_PENDING_READERS
        \\const sMany = new ReadableStream({});
        \\const rm = sMany.getReader();
        \\try { for (let i = 0; i < 32; i++) rm.read(); } catch (e) { out.push('max_reads'); }
        \\
        \\// Streams left for finalizer cleanup (queued chunks + pull_fn + error)
        \\const sGc = new ReadableStream({ start(c) { c.enqueue('gc1'); }, pull() {} });
        \\
        \\// pipeTo / pipeThrough error paths
        \\ReadableStream.prototype.pipeTo.call({}).catch(() => out.push('pt_inv'));
        \\const sPt = new ReadableStream({ start(c) { c.enqueue(1); } });
        \\const rPt = sPt.getReader();
        \\sPt.pipeTo(new WritableStream({})).catch(() => out.push('pt_rlock'));
        \\rPt.releaseLock();
        \\sPt.pipeTo().catch(() => out.push('pt_noarg'));
        \\sPt.pipeTo({}).catch(() => out.push('pt_badw'));
        \\const wLocked = new WritableStream({});
        \\wLocked.getWriter();
        \\sPt.pipeTo(wLocked).catch(() => out.push('pt_wlock'));
        \\sPt.pipeTo(new WritableStream({ write() { throw new Error('wfail'); } })).catch(() => out.push('pt_wfail'));
        \\const sPt2 = new ReadableStream({ start(c) { c.close(); } });
        \\sPt2.pipeTo(new WritableStream({ close() { throw new Error('cfail'); } })).catch(() => out.push('pt_cfail'));
        \\try { sPt2.pipeThrough(); } catch (e) { out.push('pth_noarg'); }
        \\try { sPt2.pipeThrough({}); } catch (e) { out.push('pth_bad'); }
        \\
        \\// reader.closed in pending->close, pending->error, already closed, already errored, invalid
        \\const sCl1 = new ReadableStream({ start(c) { c.enqueue('a'); } });
        \\const rCl1 = sCl1.getReader();
        \\rCl1.closed.then(() => out.push('rcl1'));
        \\rCl1.read().then(() => rCl1.cancel());
        \\const sCl2 = new ReadableStream({ start(c) { c.close(); } });
        \\sCl2.getReader().closed.then(() => out.push('rcl2'));
        \\const sCl3 = new ReadableStream({ start(c) { c.error('r3_err'); } });
        \\sCl3.getReader().closed.catch((e) => out.push('rcl3=' + e));
        \\let cl4Ctrl = null;
        \\const sCl4 = new ReadableStream({ start(c) { cl4Ctrl = c; } });
        \\sCl4.getReader().closed.catch((e) => out.push('rcl4=' + e));
        \\cl4Ctrl.error('r4_err');
        \\const sClRel = new ReadableStream({});
        \\const rClRel = sClRel.getReader();
        \\rClRel.releaseLock();
        \\rClRel.closed.catch(() => out.push('rcl_inv'));
        \\sClRel.pipeThrough({ writable: new WritableStream({ write() { throw new Error('tf'); } }), readable: new ReadableStream({}) });
        \\let pendCtrl2 = null;
        \\const sPendErr2 = new ReadableStream({ start(c) { pendCtrl2 = c; } });
        \\const rPendErr2 = sPendErr2.getReader();
        \\rPendErr2.read().catch((e) => out.push('pend_r=' + e));
        \\pendCtrl2.error('pend_boom');
        \\// Leave an open stream with closed promise so finalizer frees resolve/reject
        \\(() => {
        \\  const sGc = new ReadableStream({});
        \\  sGc.getReader().closed.catch(() => {});
        \\})();
        \\try { ReadableStream.prototype.getReader.call({}); } catch {}
        \\try { ReadableStream.prototype.cancel.call({}); } catch {}
        \\let cl5Ctrl = null;
        \\const sCl5 = new ReadableStream({ start(c) { cl5Ctrl = c; } });
        \\const rCl5 = sCl5.getReader();
        \\rCl5.closed.then(() => out.push('rcl5a'));
        \\rCl5.closed.then(() => out.push('rcl5b'));
        \\cl5Ctrl.close();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    try std.testing.expect(c.isException(res) == 0);
    c.freeValue(ctx, res);

    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const check = "out.join(',')";
    const cres = c.eval(ctx, check.ptr, check.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, cres);
    const cs = c.toCString(ctx, cres).?;
    defer c.freeCString(ctx, cs);
    const got = std.mem.span(cs);
    try std.testing.expect(std.mem.indexOf(u8, got, "rcl2") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "rcl3=r3_err") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "rcl4=r4_err") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "rcl_inv") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "pt_cfail") != null);

    // Native errorStream with pending reader + second errorStream replacing st_error
    const eslot = createStream(ctx, .native_push).?;
    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    _ = c.setPropertyStr(ctx, g, "__rsErr", createJsStream(ctx, eslot));
    const ejs = "const __rse = __rsErr.getReader(); __rse.read().catch(() => {});";
    const eres = c.eval(ctx, ejs.ptr, ejs.len, "<rserr>", c.EVAL_TYPE_GLOBAL);
    c.freeValue(ctx, eres);
    const e1 = c.newStringLen(ctx, "e1", 2);
    errorStream(ctx, eslot, e1);
    c.freeValue(ctx, e1);
    _ = c.setPropertyStr(ctx, g, "__rsErr", c.JS_NULL);
    while (c.executePendingJob(rt, &pctx) > 0) {}
    c.runGC(rt);
}

test "readable_stream: WebIDL globals, toStringTag, from(), and BYOB byte streams" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\globalThis.__p2_rs = "pending";
        \\(async () => {
        \\  const def = new ReadableStream({ start(c) { c.enqueue(new Uint8Array([1, 2, 3, 4])); c.close(); } });
        \\  if (Object.prototype.toString.call(def) !== "[object ReadableStream]") return "rs-tag";
        \\  const dr = def.getReader();
        \\  if (!(dr instanceof ReadableStreamDefaultReader)) return "dr-inst";
        \\  if (Object.prototype.toString.call(dr) !== "[object ReadableStreamDefaultReader]") return "dr-tag";
        \\  dr.releaseLock();
        \\
        \\  // BYOB reader rejected on non-byte stream
        \\  let nonByteThrew = false;
        \\  try { def.getReader({ mode: "byob" }); } catch (e) { nonByteThrew = e instanceof TypeError; }
        \\  if (!nonByteThrew) return "nonbyte";
        \\
        \\  // Byte stream with BYOB reader honoring exact view length
        \\  const bs = new ReadableStream({
        \\    type: "bytes",
        \\    start(c) {
        \\      if (!(c instanceof ReadableByteStreamController)) throw new Error("bc-inst");
        \\      c.enqueue(new Uint8Array([10, 20, 30, 40]));
        \\      c.close();
        \\    }
        \\  });
        \\  const br = bs.getReader({ mode: "byob" });
        \\  if (!(br instanceof ReadableStreamBYOBReader)) return "br-inst";
        \\  if (Object.prototype.toString.call(br) !== "[object ReadableStreamBYOBReader]") return "br-tag";
        \\  const r1 = await br.read(new Uint8Array(2));
        \\  if (r1.done || r1.value.byteLength !== 2 || r1.value[0] !== 10 || r1.value[1] !== 20) return "r1";
        \\  const r2 = await br.read(new Uint8Array(4));
        \\  if (r2.done || r2.value.byteLength !== 2 || r2.value[0] !== 30 || r2.value[1] !== 40) return "r2";
        \\  const r3 = await br.read(new Uint8Array(2));
        \\  if (!r3.done) return "r3";
        \\
        \\  // BYOB pull + byobRequest.respond()
        \\  let reqOk = false;
        \\  const bpull = new ReadableStream({
        \\    type: "bytes",
        \\    pull(c) {
        \\      const req = c.byobRequest;
        \\      if (req instanceof ReadableStreamBYOBRequest && req.view.byteLength === 3) {
        \\        req.view[0] = 7; req.view[1] = 8; req.respond(2);
        \\        reqOk = true;
        \\      }
        \\      c.close();
        \\    }
        \\  });
        \\  const br2 = new ReadableStreamBYOBReader(bpull);
        \\  const rp = await br2.read(new Uint8Array(3));
        \\  if (!reqOk || rp.value.byteLength !== 2 || rp.value[0] !== 7 || rp.value[1] !== 8) return "bpull";
        \\
        \\  // autoAllocateChunkSize with default reader
        \\  const auto = new ReadableStream({
        \\    type: "bytes",
        \\    autoAllocateChunkSize: 4,
        \\    pull(c) {
        \\      c.byobRequest.view.set([5, 6]);
        \\      c.byobRequest.respond(2);
        \\      c.close();
        \\    }
        \\  });
        \\  const ar = await auto.getReader().read();
        \\  if (ar.value.byteLength !== 2 || ar.value[0] !== 5 || ar.value[1] !== 6) return "auto";
        \\
        \\  // ReadableStream.from() sync + async iterable
        \\  const sFrom = ReadableStream.from([1, 2, 3]);
        \\  const items = [];
        \\  const fr = sFrom.getReader();
        \\  while (true) {
        \\    const x = await fr.read();
        \\    if (x.done) break;
        \\    items.push(x.value);
        \\  }
        \\  if (items.join(",") !== "1,2,3") return "from:" + items.join(",");
        \\
        \\  // Illegal constructors
        \\  let ill = 0;
        \\  try { new ReadableStreamDefaultController(); } catch (e) { if (e instanceof TypeError) ill++; }
        \\  try { new ReadableByteStreamController(); } catch (e) { if (e instanceof TypeError) ill++; }
        \\  try { new ReadableStreamBYOBRequest(); } catch (e) { if (e instanceof TypeError) ill++; }
        \\  if (ill !== 3) return "ill:" + ill;
        \\
        \\  // Active default and BYOB readers retain their parent ReadableStream until releaseLock()/cancel().
        \\  const tr = await new ReadableStream({ start(c) { c.enqueue("ok"); c.close(); } }).getReader().read();
        \\  if (tr.done || tr.value !== "ok") return "temp-dr";
        \\  const tb = await new ReadableStream({ type: "bytes", start(c) { c.enqueue(new Uint8Array([7, 8])); c.close(); } }).getReader({ mode: "byob" }).read(new Uint8Array(2));
        \\  if (tb.done || tb.value.byteLength !== 2 || tb.value[0] !== 7 || tb.value[1] !== 8) return "temp-br";
        \\  const cyc = new ReadableStream({});
        \\  cyc._r = cyc.getReader();
        \\
        \\  return "ok";
        \\})().then(v => { globalThis.__p2_rs = v; }, e => { globalThis.__p2_rs = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<p2_rs>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const rv = c.getPropertyStr(ctx, g, "__p2_rs");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

test "readable_stream: BYOB edge cases, async from(), tee/values, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\globalThis.__rs_edge = "pending";
        \\(async () => {
        \\  // ReadableStream.from() async iterable + early cancel calling return()
        \\  let retCalled = false;
        \\  const asyncSrc = {
        \\    i: 0,
        \\    [Symbol.asyncIterator]() { return this; },
        \\    async next() { return this.i < 3 ? { value: ++this.i, done: false } : { done: true }; },
        \\    return() { retCalled = true; return Promise.resolve({ done: true }); }
        \\  };
        \\  const sa = ReadableStream.from(asyncSrc);
        \\  const ra = sa.getReader();
        \\  const first = await ra.read();
        \\  if (first.value !== 1) return "async-from-1";
        \\  await ra.cancel();
        \\  // from() errors
        \\  let fErrs = 0;
        \\  try { ReadableStream.from(null); } catch (e) { if (e instanceof TypeError) fErrs++; }
        \\  try { ReadableStream.from(42); } catch (e) { if (e instanceof TypeError) fErrs++; }
        \\  if (fErrs !== 2) return "f-errs:" + fErrs;
        \\
        \\  // values() / for await early break + tee() normal + cancel + error
        \\  const sv = ReadableStream.from([10, 20, 30]);
        \\  const picked = [];
        \\  for await (const v of sv) { picked.push(v); if (v === 20) break; }
        \\  if (picked.join(",") !== "10,20") return "values";
        \\
        \\  const [t1, t2] = ReadableStream.from(["a", "b"]).tee();
        \\  const o1 = [], o2 = [];
        \\  for await (const v of t1) o1.push(v);
        \\  for await (const v of t2) o2.push(v);
        \\  if (o1.join(",") !== "a,b" || o2.join(",") !== "a,b") return "tee";
        \\
        \\  // Byte stream & BYOB edge cases
        \\  let bErrs = 0;
        \\  try { new ReadableStream({ type: "bogus" }); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { new ReadableStream({ type: "bytes", autoAllocateChunkSize: 0 }); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  const bs0 = new ReadableStream({ type: "bytes" });
        \\  try { bs0.getReader({ mode: "bogus" }); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { ReadableStreamDefaultReader(bs0); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { ReadableStreamBYOBReader(bs0); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { new ReadableStreamDefaultReader(); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { new ReadableStreamBYOBReader(); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  try { new ReadableStreamBYOBReader(new ReadableStream({})); } catch (e) { if (e instanceof TypeError) bErrs++; }
        \\  if (bErrs !== 8) return "b-errs:" + bErrs;
        \\
        \\  // respondWithNewView + invalid respond(0), respond(999), double respond
        \\  let reqErrs = 0;
        \\  const bNew = new ReadableStream({
        \\    type: "bytes",
        \\    pull(ctrl) {
        \\      if (ctrl.desiredSize <= 0) throw new Error("ds");
        \\      const req = ctrl.byobRequest;
        \\      try { req.respond(0); } catch (e) { if (e instanceof TypeError) reqErrs++; }
        \\      try { req.respond(999); } catch (e) { if (e instanceof RangeError) reqErrs++; }
        \\      req.respondWithNewView(new Uint8Array([9]));
        \\      try { req.respond(1); } catch (e) { if (e instanceof TypeError) reqErrs++; }
        \\      ctrl.enqueue(new Uint8Array([])); // 0-length no-op
        \\      ctrl.close();
        \\    }
        \\  });
        \\  const br = bNew.getReader({ mode: "byob" });
        \\  let brErrs = 0;
        \\  try { await br.read(); } catch (e) { if (e instanceof TypeError) brErrs++; }
        \\  try { await br.read(123); } catch (e) { if (e instanceof TypeError) brErrs++; }
        \\  try { await br.read(new Uint8Array(0)); } catch (e) { if (e instanceof TypeError) brErrs++; }
        \\  const rnw = await br.read(new Uint8Array(4));
        \\  if (rnw.value[0] !== 9 || reqErrs !== 3 || brErrs !== 3) return "byob-edge:" + reqErrs + ":" + brErrs;
        \\
        \\  // byteController.enqueue non-view + desiredSize closed/errored
        \\  let bcRef;
        \\  const bErr = new ReadableStream({
        \\    type: "bytes",
        \\    start(ctrl) { bcRef = ctrl; }
        \\  });
        \\  let enqBad = false;
        \\  try { bcRef.enqueue("not-a-view"); } catch (e) { enqBad = e instanceof TypeError; }
        \\  bcRef.error("boom");
        \\  if (bcRef.desiredSize !== null || !enqBad) return "bc-err";
        \\  let enqAfter = false;
        \\  try { bcRef.enqueue(new Uint8Array([1])); } catch (e) { enqAfter = e instanceof TypeError; }
        \\  if (!enqAfter) return "bc-enq-after";
        \\
        \\  // BYOB reader read on errored stream rejects + closed promise rejects
        \\  const be = bErr.getReader({ mode: "byob" });
        \\  let rRej = false;
        \\  try { await be.read(new Uint8Array(2)); } catch (e) { rRej = e === "boom"; }
        \\  let cRej = false;
        \\  try { await be.closed; } catch (e) { cRej = e === "boom"; }
        \\  if (!rRej || !cRej) return "byob-rej";
        \\
        \\  // Byte stream pull() that enqueues directly fulfills waiting BYOB request
        \\  const bPullEnq = new ReadableStream({
        \\    type: "bytes",
        \\    pull(ctrl) { ctrl.enqueue(new Uint8Array([42, 43, 44])); ctrl.close(); }
        \\  });
        \\  const bpe = await bPullEnq.getReader({ mode: "byob" }).read(new Uint8Array(2));
        \\  if (bpe.value.byteLength !== 2 || bpe.value[0] !== 42 || bpe.value[1] !== 43) return "bpull-enq";
        \\
        \\  // Invalid reader closed / cancel
        \\  const relR = new ReadableStream({}).getReader();
        \\  relR.releaseLock();
        \\  let invClosed = false;
        \\  try { await relR.closed; } catch (_) { invClosed = true; }
        \\  if (!invClosed) return "inv-closed";
        \\
        \\  // Acquire lock twice via constructor
        \\  const sL = new ReadableStream({});
        \\  const lr = new ReadableStreamDefaultReader(sL);
        \\  let dblCtor = false;
        \\  try { new ReadableStreamDefaultReader(sL); } catch (e) { dblCtor = e instanceof TypeError; }
        \\  lr.releaseLock();
        \\  if (!dblCtor) return "dbl-ctor";
        \\
        \\  return "ok";
        \\})().then(v => { globalThis.__rs_edge = v; }, e => { globalThis.__rs_edge = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<rs_edge>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const rv = c.getPropertyStr(ctx, g, "__rs_edge");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

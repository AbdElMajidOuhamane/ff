//! HTTP/2 server (RFC 7540) via vendored nghttp2 — TLS + ALPN only.
//! One nghttp2 session per TLS slot that negotiated "h2". Multiplexed
//! streams dispatch into the same JS handler as HTTP/1.1:
//!   handler(url, method, body) -> Response | Promise<Response>
//!
//! nghttp2 never does I/O: we feed decrypted bytes in (onRecv) and it
//! calls sendCb with frame bytes, which we stage in output_buf and pump
//! through the existing write_bufs/armWrite machinery (flushNow).
//!
//! Memory rules (DOD: match layout to workload):
//! 1. Sessions are heap-allocated ON DEMAND — H1 slots cost one null
//!    pointer (8 B), not a 65 KB Session. No static table.
//! 2. submitResponse COPIES all header/body bytes into stream-owned
//!    storage synchronously. Nothing borrowed from JS values or stack
//!    buffers survives the call, so later session_send callbacks can
//!    never observe freed memory.
//! 3. Stream recycle RETAINS ArrayList capacity (clearRetainingCapacity).
//!    Steady state per connection: zero hot-path allocation after warmup.
//!    True frees happen only in Session.deinit (connection teardown).
//! 4. Borrow lifetime is per-BLOCK, not per-function. A slice taken from
//!    JS_ToCString dies at the end of the `defer c.freeCString` block for
//!    any string that is not plain-ASCII NORMAL (non-ASCII text, or a
//!    >1024-byte String.prototype.slice all allocate a fresh buffer).
//!    The plain-object path therefore copies straight into stream-owned
//!    storage while the borrow is alive (reserveBody + submitResponsePreloaded).
//!
//! I/O rule (libxev intrusive queue): exactly one outstanding write per
//! slot. pumpWrite() refuses to arm while out_armed is set; only
//! onWriteComplete() (the fired completion) clears it. This makes
//! re-entrant flushNow() safe (flush → drainPending → flush, back-to-back
//! reads) and forbids the nested-pump double-write that trips
//! "invalid state in submission queue".

const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const c = @import("../c.zig").c;
const h2 = @import("nghttp2_c.zig");
const http_native = @import("http_native.zig");
const tls_mod = @import("tls_server.zig");
const headers_mod = @import("../types/headers.zig");
const response_mod = @import("../types/response.zig");
const readable_stream = @import("../types/readable_stream.zig");
const gpa = std.heap.smp_allocator;

pub const MAX_STREAMS = 100;
const MAX_NV = 128;
const MAX_METHOD = 16;
// Right-sized to the access pattern: real :path values are far below 512 B.
// 2048 × 100 streams made Stream ~2.2 KB and Session ~219 KB; this is ~650 B
// and ~65 KB. Oversized paths are REJECTED (400), never truncated — a
// truncated path would dispatch to the wrong route.
const MAX_PATH = 512;
const MAX_BODY_SIZE = 10 * 1024 * 1024; // 10 MB per stream — over-cap → 413
// Per-connection ceiling across all live streams. Without it the effective
// cap is MAX_STREAMS × MAX_BODY_SIZE (up to 1 GB on one connection).
// Exceeding it is a protocol-abuse signal: fail the session, don't buffer.
const MAX_SESSION_BODY: usize = 16 * 1024 * 1024;
/// Ceiling on staged outbound bytes per connection. 16 MiB permits ~160
/// concurrent 100 KiB responses — far above the 100-stream cap — while
/// keeping the failure mode a closed connection instead of OOM.
const MAX_SESSION_OUTPUT: usize = 16 * 1024 * 1024;

/// onRecv return value meaning "protocol error — close the connection".
pub const FATAL: usize = std.math.maxInt(usize);

comptime {
    // MAX_CONN bounds are owned by http_native; assert agreement.
    std.debug.assert(http_native.DEFAULT_MAX_CONN == 512);
    std.debug.assert(http_native.MAX_CONN_CAP == 65534);
    // Layout guards (cf. http_native.zig ConnFlags asserts): hot scan keys
    // (StreamFlags + stream_ids) live in dedicated columns; Stream is the
    // cold payload only. Ratchet down.
    const al_extra = @sizeOf(std.ArrayList(u8)) - 24;
    std.debug.assert(@sizeOf(StreamFlags) == 1);
    std.debug.assert(@sizeOf(Stream) <= 680 + 4 * al_extra);
    std.debug.assert(@sizeOf(Session) <= (712 + 4 * al_extra) * MAX_STREAMS + 128);
}

// ── Stream ────────────────────────────────────────────────────────
//
// B1 FIX (hot/cold split): per-frame lookups (allocStream/findStream/
// removeStream) used to scan a 2.2KB AoS Stream — 100× ~2.2KB touched per
// lookup. Hot scan keys now live in two flat columns (stream_ids: 400B,
// stream_flags: 100B per session); the cold payload (method/path + ArrayLists)
// is touched only after the slot is claimed. Template: async_fetch.states,
// http_native.cflags watchdog.

/// Hot scan data: packed flags, scanned per frame.
pub const StreamFlags = packed struct(u8) {
    in_use: bool = false,
    complete: bool = false, // END_STREAM seen (full request received)
    dispatched: bool = false, // handed to the JS handler (or parked-pending)
    bad: bool = false, // malformed :method/:path/:authority → 400
    too_large: bool = false, // body exceeded MAX_BODY_SIZE → 413
    too_large_headers: bool = false, // header block > MAX_REQ_HEADER_BYTES → 431
    internal_error: bool = false, // header shell OOM → 503
    _pad: u1 = 0,
};

/// Cold streaming response state, heap-allocated only for ReadableStream responses.
const StreamResp = struct {
    idx: u16,
    gen: u16,
    conn_id: u16,
    js_val: ?c.Value = null,
    total_sent: usize = 0,
    deferred: bool = false,
    needs_pull: bool = false,
    chunk_buf: ?[]u8 = null,
    chunk_off: usize = 0,

    fn deinit(self: *StreamResp) void {
        readable_stream.releaseHttpStream(self.idx, self.gen, self.conn_id);
        if (self.chunk_buf) |b| {
            gpa.free(b);
            self.chunk_buf = null;
        }
        if (self.js_val) |v| {
            if (http_native.handler_ctx) |ctx| c.freeValue(ctx, v);
            self.js_val = null;
        }
    }
};

/// Cold payload: method/path bodies + response staging. Memory rules 2–3
/// (owned copies, retained capacity) unchanged.
pub const Stream = struct {
    method_buf: [MAX_METHOD]u8 = undefined,
    method_len: usize = 0,
    path_buf: [MAX_PATH]u8 = undefined,
    path_len: usize = 0,
    req_hdrs: ?*headers_mod.HeadersData = null,
    req_hdrs_bytes: usize = 0,
    body: std.ArrayList(u8) = std.ArrayList(u8).empty,
    // Response staging (owned copies — see memory rule 2 above).
    resp_nv: std.ArrayList(h2.Nv) = std.ArrayList(h2.Nv).empty,
    resp_blob: std.ArrayList(u8) = std.ArrayList(u8).empty, // header name/value bytes
    resp_body: std.ArrayList(u8) = std.ArrayList(u8).empty, // response body bytes
    resp_off: usize = 0, // read cursor for bodyReadCb
    resp_stream: ?*StreamResp = null,

    pub fn method(self: *const Stream) []const u8 {
        return self.method_buf[0..self.method_len];
    }
    pub fn path(self: *const Stream) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    fn releaseRespStream(self: *Stream) void {
        if (self.resp_stream) |sr| {
            sr.deinit();
            gpa.destroy(sr);
            self.resp_stream = null;
        }
    }
    /// Recycle dynamic storage from a previous occupant (retain capacity).
    fn resetPayload(self: *Stream) void {
        self.releaseRespStream();
        if (self.req_hdrs) |h| {
            h.release();
            self.req_hdrs = null;
        }
        self.req_hdrs_bytes = 0;
        self.body.clearRetainingCapacity();
        self.resp_nv.clearRetainingCapacity();
        self.resp_blob.clearRetainingCapacity();
        self.resp_body.clearRetainingCapacity();
        self.method_len = 0;
        self.path_len = 0;
        self.resp_off = 0;
    }
    /// True free (connection teardown only).
    fn destroy(self: *Stream) void {
        self.releaseRespStream();
        if (self.req_hdrs) |h| {
            h.release();
            self.req_hdrs = null;
        }
        self.body.deinit(gpa);
        self.resp_nv.deinit(gpa);
        self.resp_blob.deinit(gpa);
        self.resp_body.deinit(gpa);
    }
};

/// Slot handle returned by lookups: hot flags + id + cold payload.
/// Flag reads/writes go through the small accessors so call sites stay
/// explicit about hot vs cold access.
pub const Slot = struct {
    f: *StreamFlags,
    id: *i32,
    p: *Stream,

    pub fn dispatched(s: Slot) bool {
        return s.f.dispatched;
    }
    pub fn complete(s: Slot) bool {
        return s.f.complete;
    }
    pub fn inUse(s: Slot) bool {
        return s.f.in_use;
    }
    pub fn bad(s: Slot) bool {
        return s.f.bad;
    }
    pub fn tooLarge(s: Slot) bool {
        return s.f.too_large;
    }
    pub fn tooLargeHeaders(s: Slot) bool {
        return s.f.too_large_headers;
    }
    pub fn internalError(s: Slot) bool {
        return s.f.internal_error;
    }
    pub fn setDispatched(s: Slot) void {
        s.f.dispatched = true;
    }
    pub fn setComplete(s: Slot) void {
        s.f.complete = true;
    }
    pub fn method(s: Slot) []const u8 {
        return s.p.method();
    }
    pub fn path(s: Slot) []const u8 {
        return s.p.path();
    }
};

// ── Session (one per h2 connection, heap-allocated on demand) ─────

pub const Session = struct {
    ng: ?*h2.Session = null,
    // Hot scan columns: only these are touched by per-frame lookups.
    stream_ids: [MAX_STREAMS]i32 = @splat(0),
    stream_flags: [MAX_STREAMS]StreamFlags = @splat(.{}),
    // Cold payload column.
    streams: [MAX_STREAMS]Stream = @splat(.{}),
    output: std.ArrayList(u8) = std.ArrayList(u8).empty,
    out_sent: usize = 0, // drained cursor into output
    out_chunk: usize = 0, // plaintext bytes currently in write_bufs
    out_armed: bool = false, // write completion outstanding (anti-double-arm)
    going_away: bool = false,
    // Sum of live request-body bytes across streams (bounds MAX_SESSION_BODY).
    body_bytes: usize = 0,
    // Set when staged response bytes exceed MAX_SESSION_OUTPUT: the sender
    // fails the callback and onRecv closes the connection. Outbound credit is
    // peer-controlled (WINDOW_UPDATE), so without a ceiling one session could
    // stage gigabytes in `output` before a single chunk reached the socket.
    output_overflow: bool = false,
    in_send: bool = false,
    in_flush: bool = false,
    pending_flush: bool = false,
    pending_remove: bool = false,

    fn slotOf(self: *Session, stream_id: i32) ?usize {
        for (0..MAX_STREAMS) |i| {
            if (self.stream_flags[i].in_use and self.stream_ids[i] == stream_id) return i;
        }
        return null;
    }
    fn slotAt(self: *Session, i: usize) Slot {
        return .{
            .f = &self.stream_flags[i],
            .id = &self.stream_ids[i],
            .p = &self.streams[i],
        };
    }
    pub fn checkInvariants(self: *const Session) void {
        if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
        for (0..MAX_STREAMS) |i| {
            if (!self.stream_flags[i].in_use) continue;
            std.debug.assert(self.stream_ids[i] > 0);
            for (i + 1..MAX_STREAMS) |j| {
                if (self.stream_flags[j].in_use) {
                    std.debug.assert(self.stream_ids[i] != self.stream_ids[j]);
                }
            }
        }
    }

    fn allocStream(self: *Session, stream_id: i32) ?Slot {
        if (stream_id <= 0) return null;
        if (self.slotOf(stream_id)) |i| return self.slotAt(i);
        for (0..MAX_STREAMS) |i| {
            if (!self.stream_flags[i].in_use) {
                self.stream_flags[i] = .{ .in_use = true };
                self.stream_ids[i] = stream_id;
                self.streams[i].resetPayload();
                self.checkInvariants();
                return self.slotAt(i);
            }
        }
        // At MAX_STREAMS. Callers must answer RST_STREAM(REFUSED_STREAM):
        // dropping the request leaves the peer waiting with no response.
        return null;
    }
    fn findStream(self: *Session, stream_id: i32) ?Slot {
        return self.slotAt(self.slotOf(stream_id) orelse return null);
    }
    fn removeStream(self: *Session, stream_id: i32) void {
        if (self.slotOf(stream_id)) |i| self.releaseSlot(i);
    }
    /// Recycle for the next stream on this slot: keeps buffers, drops state.
    fn releaseSlot(self: *Session, i: usize) void {
        // Give the session budget back before the body buffer is cleared.
        self.body_bytes -|= self.streams[i].body.items.len;
        self.streams[i].resetPayload();
        self.stream_flags[i] = .{};
        self.stream_ids[i] = 0;
        self.checkInvariants();
    }
    fn deinit(self: *Session) void {
        for (0..MAX_STREAMS) |i| self.streams[i].destroy();
        self.output.deinit(gpa);
        if (self.ng) |sess| {
            h2.nghttp2_session_del(sess);
            self.ng = null;
        }
    }
};

// ── Per-slot storage ──────────────────────────────────────────────
// Pointers only: H1 slots (the common case) cost 8 bytes, not a Session.
// Sessions are created on ALPN-h2 and destroyed on connection close.

var sessions: []?*Session = &.{};
var active_stream: []i32 = &.{};
var sessions_arena_state: std.heap.ArenaAllocator = undefined;
var sessions_arena_ready: bool = false;
var sessions_cap: usize = 0;

pub fn initCapacity(cap: usize) !void {
    if (sessions_arena_ready and sessions_cap == cap) return;
    if (sessions_arena_ready) {
        sessions_arena_state.deinit();
        sessions_arena_ready = false;
        sessions_cap = 0;
    }
    sessions_arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    errdefer {
        sessions_arena_state.deinit();
        sessions_arena_ready = false;
        sessions_cap = 0;
    }
    const a = sessions_arena_state.allocator();
    sessions = try a.alloc(?*Session, cap);
    @memset(sessions, null);
    active_stream = try a.alloc(i32, cap);
    @memset(active_stream, 0);
    sessions_cap = cap;
    sessions_arena_ready = true;
}

pub fn getSession(slot_id: usize) ?*Session {
    if (slot_id >= sessions.len) return null;
    return sessions[slot_id];
}

/// True while pumpWrite, onWriteComplete, or the TLS SENDREC path owns the
/// slot's single outstanding write completion.
pub fn isWriteArmed(slot_id: usize) bool {
    const sess = getSession(slot_id) orelse return false;
    return sess.out_armed;
}

/// Mark the write completion as outstanding before arming it from outside
/// pumpWrite (the TLS SENDREC path in http_native.tlsPump).
pub fn markWriteArmed(slot_id: usize) void {
    const sess = getSession(slot_id) orelse return;
    sess.out_armed = true;
}

pub fn removeSession(slot_id: usize) void {
    if (slot_id >= sessions.len) return;
    if (sessions[slot_id]) |s| {
        // Never destroy a session while nghttp2_session_send or flushNow is on the stack.
        if (s.in_send or s.in_flush) {
            s.pending_remove = true;
            return;
        }
        s.deinit();
        gpa.destroy(s);
        sessions[slot_id] = null;
    }
    active_stream[slot_id] = 0;
}

pub fn hasActiveStreams(slot_id: usize) bool {
    const sess = getSession(slot_id) orelse return false;
    for (0..MAX_STREAMS) |i| {
        if (sess.stream_flags[i].in_use) return true;
    }
    return false;
}

pub fn isShouldClose(slot_id: usize) bool {
    const sess = getSession(slot_id) orelse return false;
    return sess.going_away and !hasActiveStreams(slot_id);
}

pub fn submitGoaway(slot_id: usize, l: *xev.Loop) void {
    const sess = getSession(slot_id) orelse return;
    if (sess.going_away) return;
    sess.going_away = true;
    if (sess.ng) |ng| {
        var max_id: i32 = 0;
        for (0..MAX_STREAMS) |i| {
            if (sess.stream_flags[i].in_use and sess.stream_ids[i] > max_id) {
                max_id = sess.stream_ids[i];
            }
        }
        _ = h2.nghttp2_submit_goaway(ng, h2.FLAG_NONE, max_id, h2.NO_ERROR, null, 0);
        flushNow(slot_id, l);
    }
}

/// Defensive reset for slot reuse (called from setupSlot).
pub fn resetSlot(slot_id: usize) void {
    removeSession(slot_id);
}

// ── user_data encoding ────────────────────────────────────────────
// nghttp2 passes our session user_data back to every callback. Encode the
// slot id as a pointer (slot+1 so slot 0 never becomes NULL); never
// dereferenced, only round-tripped back to an integer.
fn slotToPtr(slot_id: usize) ?*anyopaque {
    return @ptrFromInt(slot_id + 1);
}
fn slotFromPtr(p: ?*anyopaque) ?usize {
    const v = @intFromPtr(p orelse return null);
    if (v == 0) return null;
    const id = v - 1;
    if (id >= sessions.len) return null;
    return id;
}

// ── nghttp2 callbacks ─────────────────────────────────────────────

pub fn sendCb(
    _: ?*h2.Session,
    data: [*]const u8,
    length: usize,
    _: c_int,
    user_data: ?*anyopaque,
) callconv(.c) h2.ssize {
    const slot = slotFromPtr(user_data) orelse return h2.ERR_CALLBACK_FAILURE;
    const sess = getSession(slot) orelse return h2.ERR_CALLBACK_FAILURE;
    if (sess.output.items.len + length > MAX_SESSION_OUTPUT) {
        // Fail closed and let onRecv() close the connection. Growing without
        // a ceiling is the only outcome that is more dangerous than a reset.
        sess.output_overflow = true;
        return h2.ERR_CALLBACK_FAILURE;
    }
    sess.output.appendSlice(gpa, data[0..length]) catch return h2.ERR_WOULDBLOCK;
    return @intCast(length);
}

pub fn beginHeadersCb(
    _: ?*h2.Session,
    frame: *const h2.Frame,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const slot = slotFromPtr(user_data) orelse return 0;
    const sess = getSession(slot) orelse return 0;
    if (sess.allocStream(frame.hd.stream_id) == null) {
        if (sess.ng) |ng| {
            _ = h2.nghttp2_submit_rst_stream(ng, h2.FLAG_NONE, frame.hd.stream_id, h2.REFUSED_STREAM);
        }
    }
    return 0;
}

pub fn appendReqHeader(st: Slot, n: []const u8, v: []const u8) void {
    if (st.f.too_large_headers or st.f.internal_error) return;

    if (std.mem.eql(u8, n, ":method")) {
        // RFC 7540 §8.1.2: token, no controls. Reject rather than truncate.
        if (v.len == 0 or v.len > MAX_METHOD) {
            st.f.bad = true;
        } else {
            for (v) |ch| {
                if (ch <= 0x20 or ch == 0x7f) {
                    st.f.bad = true;
                    break;
                }
            }
            @memcpy(st.p.method_buf[0..v.len], v);
            st.p.method_len = v.len;
        }
    } else if (std.mem.eql(u8, n, ":path")) {
        // §8.1.2.3: non-empty, origin-form (starts with '/'). A path longer
        // than MAX_PATH is an error, not a truncation — a truncated path
        // dispatches to the wrong route.
        if (v.len == 0 or v.len > MAX_PATH or v[0] != '/') {
            st.f.bad = true;
        } else {
            for (v) |ch| {
                if (ch <= 0x20 or ch == 0x7f) {
                    st.f.bad = true;
                    break;
                }
            }
            @memcpy(st.p.path_buf[0..v.len], v);
            st.p.path_len = v.len;
        }
    } else if (std.mem.eql(u8, n, ":authority")) {
        // Not used for routing (no vhost support), but rejected when empty or
        // control-bearing so the request can't be smuggled past a front end
        // that does interpret it.
        if (v.len == 0 or v.len > 255) {
            st.f.bad = true;
        } else {
            for (v) |ch| {
                if (ch <= 0x20 or ch == 0x7f) {
                    st.f.bad = true;
                    break;
                }
            }
        }
    } else if (n.len > 0 and n[0] == ':') {
        // Unhandled pseudo-header (:scheme, :status, ...). Never a regular header.
        return;
    } else {
        // Regular header. Allocate the pooled shell on first use, then append.
        if (st.p.req_hdrs_bytes + n.len + v.len > http_native.MAX_REQ_HEADER_BYTES) {
            st.f.too_large_headers = true;
            if (st.p.req_hdrs) |h| {
                h.release();
                st.p.req_hdrs = null;
            }
            st.p.req_hdrs_bytes = 0;
            return;
        }
        const h = st.p.req_hdrs orelse blk: {
            const nh = headers_mod.acquire() orelse {
                st.f.internal_error = true;
                return;
            };
            st.p.req_hdrs = nh;
            break :blk nh;
        };
        st.p.req_hdrs_bytes += n.len + v.len;
        h.appendEntry(n, v) catch |err| {
            // Invalid octets in a regular header are a malformed request
            // (400), not a server fault; allocation failure is a 503.
            if (err == error.InvalidHeader) {
                st.f.bad = true;
            } else {
                st.f.internal_error = true;
            }
            return;
        };
    }
}

pub fn headerCb(
    _: ?*h2.Session,
    frame: *const h2.Frame,
    name: [*]const u8,
    namelen: usize,
    value: [*]const u8,
    valuelen: usize,
    _: u8,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const slot = slotFromPtr(user_data) orelse return 0;
    const sess = getSession(slot) orelse return 0;
    // beginHeaders always runs first, but allocate defensively. If the table
    // is full, refuse the stream explicitly rather than swallowing its headers.
    const st: Slot = sess.findStream(frame.hd.stream_id) orelse blk: {
        const allocated = sess.allocStream(frame.hd.stream_id) orelse {
            if (sess.ng) |ng| {
                _ = h2.nghttp2_submit_rst_stream(ng, h2.FLAG_NONE, frame.hd.stream_id, h2.REFUSED_STREAM);
            }
            return 0;
        };
        break :blk allocated;
    };
    if (st.dispatched()) return 0; // trailers on a dispatched stream: ignore (v1)
    const n = name[0..namelen];
    const v = value[0..valuelen];
    appendReqHeader(st, n, v);
    return 0;
}

pub fn dataChunkCb(
    _: ?*h2.Session,
    _: u8,
    stream_id: i32,
    data: [*]const u8,
    len: usize,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const slot = slotFromPtr(user_data) orelse return 0;
    const sess = getSession(slot) orelse return 0;
    const st = sess.findStream(stream_id) orelse return 0;
    if (st.dispatched()) return 0;
    if (st.p.body.items.len + len > MAX_BODY_SIZE) {
        // Do not truncate silently: mark the stream and drop the overflow.
        // Memory stays bounded; dispatchRequest answers 413 at END_STREAM.
        st.f.too_large = true;
        return 0;
    }
    // Per-connection budget across all streams. Exceeding it means the peer
    // is opening many large streams to pin memory; fail the session (nghttp2
    // treats a non-zero callback return as a fatal session error) instead of
    // buffering. No allocation is added to the hot path.
    if (sess.body_bytes + len > MAX_SESSION_BODY) return h2.ERR_CALLBACK_FAILURE;
    st.p.body.appendSlice(gpa, data[0..len]) catch return 0;
    sess.body_bytes += len;
    return 0;
}

pub fn frameRecvCb(
    _: ?*h2.Session,
    frame: *const h2.Frame,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const slot = slotFromPtr(user_data) orelse return 0;
    const sess = getSession(slot) orelse return 0;
    switch (frame.hd.type) {
        h2.HEADERS, h2.DATA => {
            // Server sessions only receive request HEADERS; no cat check needed.
            if (frame.hd.flags & h2.FLAG_END_STREAM == 0) return 0;
            const st = sess.findStream(frame.hd.stream_id) orelse return 0;
            if (st.dispatched()) return 0;
            st.setComplete();
            http_native.h2StreamReady(slot, frame.hd.stream_id);
        },
        h2.RST_STREAM => sess.removeStream(frame.hd.stream_id),
        h2.GOAWAY => sess.going_away = true,
        // SETTINGS / PING / WINDOW_UPDATE: handled internally by nghttp2
        // (ACKs are queued and flushed by our session_send call in onRecv).
        else => {},
    }
    return 0;
}

pub fn streamCloseCb(
    _: ?*h2.Session,
    stream_id: i32,
    _: u32,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const slot = slotFromPtr(user_data) orelse return 0;
    const sess = getSession(slot) orelse return 0;
    sess.removeStream(stream_id);
    return 0;
}

/// Response body read callback. Runs synchronously inside session_send
/// (called from flushNow) and reads only stream-owned copies.
pub fn bodyReadCb(
    _: ?*h2.Session,
    stream_id: i32,
    buf: [*]u8,
    length: usize,
    data_flags: *u32,
    _: ?*h2.DataSource,
    user_data: ?*anyopaque,
) callconv(.c) h2.ssize {
    const slot = slotFromPtr(user_data) orelse {
        data_flags.* |= h2.DATA_FLAG_EOF;
        return 0;
    };
    const sess = getSession(slot) orelse {
        data_flags.* |= h2.DATA_FLAG_EOF;
        return 0;
    };
    const st = sess.findStream(stream_id) orelse {
        data_flags.* |= h2.DATA_FLAG_EOF;
        return 0;
    };
    if (st.p.resp_stream) |sr| {
        return readStreamChunk(st, sr, buf, length, data_flags);
    }
    const remaining = st.p.resp_body.items.len - st.p.resp_off;
    if (remaining == 0) {
        data_flags.* |= h2.DATA_FLAG_EOF;
        return 0;
    }
    const n = @min(length, remaining);
    @memcpy(buf[0..n], st.p.resp_body.items[st.p.resp_off..][0..n]);
    st.p.resp_off += n;
    if (st.p.resp_off >= st.p.resp_body.items.len) data_flags.* |= h2.DATA_FLAG_EOF;
    return @intCast(n);
}

fn readStreamChunk(st: Slot, sr: *StreamResp, buf: [*]u8, length: usize, data_flags: *u32) h2.ssize {
    const sidx = sr.idx;
    if (sidx >= readable_stream.MAX_STREAMS or
        readable_stream.st_state[sidx] == .free or
        readable_stream.st_gen[sidx] != sr.gen)
    {
        st.p.releaseRespStream();
        data_flags.* |= h2.DATA_FLAG_EOF;
        return 0;
    }

    // Drain any buffered remainder from an earlier oversized chunk first.
    if (sr.chunk_buf) |pending| {
        const rem = pending.len - sr.chunk_off;
        const n = @min(length, rem);
        if (n > 0) @memcpy(buf[0..n], pending[sr.chunk_off..][0..n]);
        sr.chunk_off += n;
        if (sr.chunk_off >= pending.len) {
            gpa.free(pending);
            sr.chunk_buf = null;
            sr.chunk_off = 0;
        }
        return @intCast(n);
    }

    const ctx = http_native.handler_ctx;
    var tries: usize = 0;
    while (tries < readable_stream.QCAP + 1) : (tries += 1) {
        const chunk_opt = readable_stream.popChunk(sidx);
        if (chunk_opt) |chunk_val| {
            defer c.freeValue(ctx, chunk_val);
            var bytes_slice: []const u8 = "";
            var cstr_to_free: ?[*c]const u8 = null;
            defer if (cstr_to_free) |cs| c.freeCString(ctx, cs);

            if (c.isString(chunk_val) != 0) {
                var slen: usize = 0;
                if (c.toCStringLen(ctx, &slen, chunk_val)) |cs| {
                    cstr_to_free = cs;
                    bytes_slice = cs[0..slen];
                }
            } else if (c.isObject(chunk_val) != 0) {
                var u8_size: usize = 0;
                if (c.getUint8Array(ctx, &u8_size, chunk_val)) |u8_ptr| {
                    bytes_slice = if (u8_size == 0) "" else u8_ptr[0..u8_size];
                } else {
                    var ab_size: usize = 0;
                    if (c.getArrayBuffer(ctx, &ab_size, chunk_val)) |ab_ptr| {
                        bytes_slice = if (ab_size == 0) "" else ab_ptr[0..ab_size];
                    }
                }
            }

            if (bytes_slice.len == 0) continue;
            if (sr.total_sent > MAX_BODY_SIZE or bytes_slice.len > MAX_BODY_SIZE - sr.total_sent) {
                st.p.releaseRespStream();
                return h2.ERR_TEMPORAL_CALLBACK_FAILURE;
            }
            sr.total_sent += bytes_slice.len;

            const n = @min(length, bytes_slice.len);
            @memcpy(buf[0..n], bytes_slice[0..n]);
            if (bytes_slice.len > n) {
                const owned = gpa.dupe(u8, bytes_slice[n..]) catch {
                    st.p.releaseRespStream();
                    return h2.ERR_TEMPORAL_CALLBACK_FAILURE;
                };
                sr.chunk_buf = owned;
                sr.chunk_off = 0;
            }
            return @intCast(n);
        }

        // Queue empty: finish, error, or defer (JS pull runs outside nghttp2_session_send).
        if (readable_stream.st_state[sidx] == .closed) {
            st.p.releaseRespStream();
            data_flags.* |= h2.DATA_FLAG_EOF;
            return 0;
        }
        if (readable_stream.st_state[sidx] == .errored) {
            st.p.releaseRespStream();
            return h2.ERR_TEMPORAL_CALLBACK_FAILURE;
        }
        sr.deferred = true;
        sr.needs_pull = true;
        return h2.ERR_DEFERRED;
    }

    sr.deferred = true;
    sr.needs_pull = true;
    return h2.ERR_DEFERRED;
}

fn resumeReadyStreams(sess: *Session) bool {
    const ng = sess.ng orelse return false;
    var resumed = false;
    for (0..MAX_STREAMS) |i| {
        if (!sess.stream_flags[i].in_use) continue;
        const sr = sess.streams[i].resp_stream orelse continue;
        if (!sr.deferred) continue;
        const sidx = sr.idx;
        const stale = sidx >= readable_stream.MAX_STREAMS or
            readable_stream.st_state[sidx] == .free or
            readable_stream.st_gen[sidx] != sr.gen;
        const has_data = stale or
            readable_stream.st_len[sidx] > 0 or
            readable_stream.st_state[sidx] == .closed or
            readable_stream.st_state[sidx] == .errored;
        if (has_data) {
            sr.deferred = false;
            sr.needs_pull = false;
            _ = h2.nghttp2_session_resume_data(ng, sess.stream_ids[i]);
            resumed = true;
        }
    }
    return resumed;
}

pub fn notifyStreamReady(slot_id: usize, l: *xev.Loop) void {
    const sess = getSession(slot_id) orelse return;
    if (sess.in_send or sess.in_flush) {
        sess.pending_flush = true;
        return;
    }
    if (resumeReadyStreams(sess)) flushNow(slot_id, l);
}

// ── Session lifecycle ─────────────────────────────────────────────

/// Create an nghttp2 server session for a slot (heap-allocated on demand).
/// The initial SETTINGS frame is queued and flushed on the first onRecv
/// (the client preface always arrives first per RFC 7540 §3.5), so no
/// loop is needed here.
pub fn initSession(slot_id: usize) ?*Session {
    removeSession(slot_id);
    const s = gpa.create(Session) catch return null;
    s.* = .{};
    sessions[slot_id] = s;
    const sess = s;

    var cbs: ?*h2.SessionCallbacks = null;
    if (h2.nghttp2_session_callbacks_new(&cbs) != 0) {
        removeSession(slot_id);
        return null;
    }
    defer h2.nghttp2_session_callbacks_del(cbs);

    h2.nghttp2_session_callbacks_set_send_callback2(cbs, sendCb);
    h2.nghttp2_session_callbacks_set_on_begin_headers_callback(cbs, beginHeadersCb);
    h2.nghttp2_session_callbacks_set_on_header_callback(cbs, headerCb);
    h2.nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cbs, dataChunkCb);
    h2.nghttp2_session_callbacks_set_on_frame_recv_callback(cbs, frameRecvCb);
    h2.nghttp2_session_callbacks_set_on_stream_close_callback(cbs, streamCloseCb);

    if (h2.nghttp2_session_server_new(&sess.ng, cbs, slotToPtr(slot_id)) != 0) {
        removeSession(slot_id);
        return null;
    }

    const iv = [_]h2.SettingsEntry{
        .{ .settings_id = h2.SETTINGS_MAX_CONCURRENT_STREAMS, .value = MAX_STREAMS },
        .{ .settings_id = h2.SETTINGS_INITIAL_WINDOW_SIZE, .value = 65535 },
    };
    _ = h2.nghttp2_submit_settings(sess.ng, h2.FLAG_NONE, &iv, iv.len);
    return sess;
}

// ── I/O pump ─────────────────────────────────────────────────────

/// Feed decrypted bytes to nghttp2, then flush queued frames.
/// Returns bytes consumed; FATAL means protocol error (caller closes).
/// DEBUG: logs mem_recv2 result + staged output size.
pub fn onRecv(slot_id: usize, data: []const u8, l: *xev.Loop) usize {
    const sess = getSession(slot_id) orelse return data.len;
    if (sess.ng == null or data.len == 0) return data.len;
    const rc = h2.nghttp2_session_mem_recv2(sess.ng, data.ptr, data.len);
    if (rc < 0) {
        return FATAL;
    }
    flushNow(slot_id, l);
    // sendCb sets this when the staging ceiling was hit; the frames it refused
    // are missing from `output`, so the stream is corrupt — close, don't send.
    if (sess.output_overflow) return FATAL;
    return @intCast(rc);
}

/// session_send + pump staged output through write_bufs/armWrite.
/// Safe to call any time (no-op when nothing is queued). Re-entrant:
/// if a write is already outstanding, bytes stay buffered and the
/// outstanding completion pumps them (see out_armed guard in pumpWrite).
pub fn flushNow(slot_id: usize, l: *xev.Loop) void {
    const first = getSession(slot_id) orelse return;
    if (first.in_send or first.in_flush) {
        first.pending_flush = true;
        return;
    }
    first.in_flush = true;
    var removed = false;
    defer if (!removed) {
        if (getSession(slot_id)) |s| {
            s.in_flush = false;
            if (s.pending_remove) removeSession(slot_id);
        }
    };
    const PullItem = struct { sidx: u16, gen: u16 };
    var pull_list: [MAX_STREAMS]PullItem = undefined;

    for (0..64) |_| {
        const sess = getSession(slot_id) orelse return;
        if (sess.ng == null) return;
        sess.pending_flush = false;
        sess.in_send = true;
        _ = h2.nghttp2_session_send(sess.ng);
        sess.in_send = false;
        if (sess.pending_remove) {
            sess.in_flush = false;
            removed = true;
            removeSession(slot_id);
            return;
        }
        _ = pumpWrite(slot_id, l);

        // Drain deferred ReadableStream pulls strictly outside nghttp2_session_send,
        // while in_flush stays true to forbid nested flushNow/pull recursion.
        var pull_count: usize = 0;
        for (0..MAX_STREAMS) |i| {
            if (!sess.stream_flags[i].in_use) continue;
            const sr = sess.streams[i].resp_stream orelse continue;
            if (!sr.needs_pull) continue;
            sr.needs_pull = false;
            if (pull_count < MAX_STREAMS) {
                pull_list[pull_count] = .{ .sidx = sr.idx, .gen = sr.gen };
                pull_count += 1;
            }
        }
        for (pull_list[0..pull_count]) |item| {
            if (getSession(slot_id) == null) return;
            if (item.sidx >= readable_stream.MAX_STREAMS) continue;
            if (readable_stream.st_gen[item.sidx] != item.gen) continue;
            if (readable_stream.st_state[item.sidx] != .readable) continue;
            if (readable_stream.st_len[item.sidx] == 0) {
                readable_stream.maybePull(http_native.handler_ctx, item.sidx);
            }
        }

        const after = getSession(slot_id) orelse return;
        if (after.ng == null) return;
        if (after.pending_remove) {
            after.in_flush = false;
            removed = true;
            removeSession(slot_id);
            return;
        }
        const resumed = resumeReadyStreams(after);
        if (!resumed and !after.pending_flush) break;
    }
}

/// Send the next WRITE_BUF_SIZE chunk of staged output, or clean up when
/// fully drained. Returns true when a write was armed (completion will
/// arrive via writeCb), false when fully drained. Mirrors the H1
/// large-body chunking pattern.
///
/// Re-entrancy guard: refuses to arm while out_armed is set (a completion
/// is outstanding). Called again from onWriteComplete once it fires.
/// DEBUG: logs skip/arm/post-armWrite state.
fn pumpWrite(slot_id: usize, l: *xev.Loop) bool {
    const sess = getSession(slot_id) orelse return false;
    // A write is already armed/queued for this slot (flushNow can run again
    // before its completion fires: flush → drainPending → flush, or
    // back-to-back reads). Bytes stay buffered; the outstanding completion
    // pumps them via onWriteComplete. Arming again would double-push the
    // same completion into libxev's intrusive queue.
    if (sess.out_armed) {
        return true;
    }
    std.debug.assert(sess.out_sent <= sess.output.items.len);
    if (sess.out_sent >= sess.output.items.len) {
        sess.output.clearRetainingCapacity();
        sess.out_sent = 0;
        sess.out_chunk = 0;
        return false;
    }
    const remaining = sess.output.items.len - sess.out_sent;
    const n = @min(http_native.WRITE_BUF_SIZE, remaining);
    const w = http_native.acquireWriteBuf(slot_id) orelse return false;
    @memcpy(
        w[0..n],
        sess.output.items[sess.out_sent..][0..n],
    );
    http_native.write_lens[slot_id] = n;
    http_native.write_offsets[slot_id] = 0;
    sess.out_chunk = n;
    sess.out_armed = true;
    http_native.states[slot_id] = .writing;
    http_native.armWrite(slot_id, l);
    return true;
}

pub const WriteAction = enum { drained, more_pending };

/// Write-completion continuation for H2 slots (called from writeCb).
/// Advances the output cursor; re-writes partial TLS ciphertext or plain
/// remainders directly. Returns .drained when the caller should rearm read.
///
/// The fired completion is no longer outstanding, so out_armed is cleared at
/// entry. Every direct re-arm below creates a NEW outstanding completion and
/// must set out_armed again before returning .more_pending; otherwise
/// isWriteArmed() would lie and the TLS SENDREC path could double-push.
pub fn onWriteComplete(
    slot_id: usize,
    written: usize,
    tcp: xev.TCP,
    l: *xev.Loop,
    tls_ctx: ?*tls_mod.Ctx,
) WriteAction {
    const sess = getSession(slot_id) orelse return .drained;
    // The outstanding write fired: re-arming is legal again from here on.
    sess.out_armed = false;
    if (tls_ctx) |tctx| {
        tls_mod.sendRecAck(tctx, written);
        const out = tls_mod.sendRecReady(tctx);
        if (out.len > 0) {
            // Partial TLS record: this is a new outstanding write.
            sess.out_armed = true;
            tcp.write(l, &http_native.write_comps[slot_id], .{ .slice = out }, u16, &http_native.slot_ids[slot_id], http_native.writeCb);
            return .more_pending;
        }
        sess.out_sent += sess.out_chunk;
        sess.out_chunk = 0;
        return if (pumpWrite(slot_id, l)) .more_pending else blk: {
            http_native.releaseWriteBuf(slot_id);
            break :blk .drained;
        };
    }
    http_native.write_offsets[slot_id] += written;
    if (http_native.write_offsets[slot_id] < http_native.write_lens[slot_id]) {
        // Partial plaintext write: this is a new outstanding write.
        sess.out_armed = true;
        tcp.write(
            l,
            &http_native.write_comps[slot_id],
            .{ .slice = http_native.writeBufPtr(slot_id)[http_native.write_offsets[slot_id]..http_native.write_lens[slot_id]] },
            u16,
            &http_native.slot_ids[slot_id],
            http_native.writeCb,
        );
        return .more_pending;
    }
    sess.out_sent += sess.out_chunk;
    sess.out_chunk = 0;
    return if (pumpWrite(slot_id, l)) .more_pending else blk: {
        http_native.releaseWriteBuf(slot_id);
        break :blk .drained;
    };
} // ── Request dispatch ─────────────────────────────────────────────

/// Dispatch a completed stream to the JS handler. No-op if already
/// dispatched (trailers) or incomplete.
pub fn dispatchRequest(slot_id: usize, stream_id: i32) void {
    const sess = getSession(slot_id) orelse return;
    const st = sess.findStream(stream_id) orelse return;
    if (st.dispatched() or !st.complete()) return;
    // Over-cap bodies were dropped in dataChunkCb; answer 413 instead of
    // silently dispatching the truncated prefix. This is a cold path.
    if (st.tooLarge()) {
        st.setDispatched();
        active_stream[slot_id] = stream_id;
        respondErrorH2(slot_id, 413);
        return;
    }
    if (st.tooLargeHeaders()) {
        st.setDispatched();
        active_stream[slot_id] = stream_id;
        respondErrorH2(slot_id, 431);
        return;
    }
    if (st.internalError()) {
        st.setDispatched();
        active_stream[slot_id] = stream_id;
        respondErrorH2(slot_id, 503);
        return;
    }
    // Malformed pseudo-headers are rejected here, at dispatch, so they never
    // reach the JS handler and never influence routing.
    if (st.bad()) {
        st.setDispatched();
        active_stream[slot_id] = stream_id;
        respondErrorH2(slot_id, 400);
        return;
    }
    if (st.p.method_len == 0 or st.p.path_len == 0) {
        st.setDispatched();
        active_stream[slot_id] = stream_id;
        respondErrorH2(slot_id, 400);
        return;
    }
    st.setDispatched();
    active_stream[slot_id] = stream_id;
    const req_hdrs = st.p.req_hdrs;
    st.p.req_hdrs = null;
    st.p.req_hdrs_bytes = 0;
    // content_length stays 0: H2 has already buffered the whole body, so no
    // caller derives an offset from this field. Keeping it 0 preserves the
    // content_length invariant that the H1 framing path relies on for its
    // unchecked `headers_end + content_length` add.
    const pr = http_native.ParsedRequest{
        .method = st.method(),
        .url = st.path(),
        .ws_key = "",
        .content_length = 0,
        .method_tag = http_native.classifyMethod(st.method()),
        .keep_alive = false, // H2 connections are persistent by design
        .framing_ok = true, // nghttp2 already rejected malformed frames
        .ws_bad = false,
        .too_large = false,
    };
    http_native.callHandlerWithHeaders(slot_id, &pr, st.p.body.items, req_hdrs);
}

/// Find the next completed-but-undispatched stream and dispatch it.
/// Called after a parked handler settles, chaining multiplexed requests.
/// A sync dispatch queues another response — the caller must flush after.
pub fn drainPending(slot_id: usize) void {
    const sess = getSession(slot_id) orelse return;
    // B1 FIX: sweep the hot flag/id columns only (was: full AoS records).
    for (0..MAX_STREAMS) |i| {
        const f = &sess.stream_flags[i];
        if (f.in_use and f.complete and !f.dispatched) {
            dispatchRequest(slot_id, sess.stream_ids[i]);
            return; // one at a time: may park again, chaining continues later
        }
    }
}

// ── Response path ────────────────────────────────────────────────

fn isManagedHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "content-length") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding") or
        std.ascii.eqlIgnoreCase(name, "connection");
}

/// Copy a header pair into stream-owned storage; returns the stable Nv.
fn stageNv(st: *Stream, name: []const u8, value: []const u8) ?h2.Nv {
    const nbase = st.resp_blob.items.len;
    st.resp_blob.appendSlice(gpa, name) catch return null;
    st.resp_blob.appendSlice(gpa, value) catch {
        st.resp_blob.items.len = nbase;
        return null;
    };
    const nv = h2.Nv{
        .name = @ptrCast(&st.resp_blob.items[nbase]),
        .value = @ptrCast(&st.resp_blob.items[nbase + name.len]),
        .namelen = name.len,
        .valuelen = value.len,
        .flags = h2.NV_FLAG_NONE,
    };
    return nv;
}

/// Reserve `n` bytes in the active stream's response body and return the
/// writable slice (items.len is already advanced). Used by the plain-object
/// path so a JS-owned string is copied exactly once, into its final home,
/// while the borrow is still alive (memory rule 4).
fn reserveBody(slot_id: usize, stream_id: i32, n: usize) ?[]u8 {
    const sess = getSession(slot_id) orelse return null;
    const st = sess.findStream(stream_id) orelse return null;
    st.p.resp_body.clearRetainingCapacity();
    st.p.resp_body.ensureTotalCapacity(gpa, n) catch return null;
    const buf = st.p.resp_body.allocatedSlice()[0..n];
    st.p.resp_body.items.len = n;
    return buf;
}

/// Fail one stream instead of emitting a malformed response. Silent `catch {}`
/// used to drop `:status`/`content-length` while still submitting the header
/// block; a peer can only treat that as a stream error, and a missing
/// `:status` is a connection error, so be explicit.
fn resetStream(sess: *Session, stream_id: i32) void {
    if (sess.ng) |ng| {
        _ = h2.nghttp2_submit_rst_stream(ng, h2.FLAG_NONE, stream_id, h2.INTERNAL_ERROR);
    }
    sess.removeStream(stream_id);
}

fn submitResponseCore(
    slot_id: usize,
    stream_id: i32,
    status: u16,
    hdrs: ?*headers_mod.HeadersData,
    body: []const u8,
    preloaded: bool,
) void {
    if (status >= 500) http_native.recordError5xx();
    const sess = getSession(slot_id) orelse return;
    if (sess.ng == null) return;
    const st = sess.findStream(stream_id) orelse return;

    st.p.resp_nv.clearRetainingCapacity();
    st.p.resp_blob.clearRetainingCapacity();
    st.p.resp_off = 0;
    if (!preloaded) st.p.resp_body.clearRetainingCapacity();

    // FIX: reserve resp_blob BEFORE any stageNv so appendSlice can never
    // reallocate and invalidate earlier Nv.name/value pointers. Without
    // this, growth between staging pair i and nghttp2_submit_response2
    // leaves pair i pointing at freed memory.
    {
        var need: usize = 64; // :status + content-length + slack
        if (hdrs) |h| {
            for (0..h.len()) |i| {
                const pair = h.getPair(i);
                if (isManagedHeader(pair.name)) continue;
                if (pair.name.len == 0 or pair.name[0] == ':') continue;
                if (pair.name.len > 64 or pair.value.len > 4096) continue;
                if (std.mem.indexOfAny(u8, pair.name, "\r\n") != null or
                    std.mem.indexOfAny(u8, pair.value, "\r\n") != null) continue;
                need += pair.name.len + pair.value.len;
            }
        }
        st.p.resp_blob.ensureTotalCapacity(gpa, need) catch {
            resetStream(sess, stream_id);
            return;
        };
    }
    // Reserve the Nv column once so every append below is infallible: a
    // partially-staged header block is not a representable response.
    st.p.resp_nv.ensureTotalCapacity(gpa, MAX_NV) catch {
        resetStream(sess, stream_id);
        return;
    };

    var status_buf: [8]u8 = undefined;
    const status_str = std.fmt.bufPrint(&status_buf, "{d}", .{status}) catch "200";
    const status_nv = stageNv(st.p, ":status", status_str) orelse {
        resetStream(sess, stream_id);
        return;
    };
    st.p.resp_nv.appendAssumeCapacity(status_nv);

    if (hdrs) |h| {
        for (0..h.len()) |i| {
            if (st.p.resp_nv.items.len >= MAX_NV) break;
            const pair = h.getPair(i);
            if (isManagedHeader(pair.name)) continue;
            if (pair.name.len == 0 or pair.name[0] == ':') continue; // no pseudo-headers from user
            if (pair.name.len > 64 or pair.value.len > 4096) continue;
            if (std.mem.indexOfAny(u8, pair.name, "\r\n") != null or
                std.mem.indexOfAny(u8, pair.value, "\r\n") != null) continue; // injection guard
            const nv = stageNv(st.p, pair.name, pair.value) orelse {
                resetStream(sess, stream_id);
                return;
            };
            st.p.resp_nv.appendAssumeCapacity(nv);
        }
    }

    // The body length that will actually be sent.
    const body_len: usize = if (preloaded) st.p.resp_body.items.len else body.len;
    if (body_len > 0 and st.p.resp_nv.items.len < MAX_NV) {
        var cl_buf: [20]u8 = undefined;
        const cl_str = std.fmt.bufPrint(&cl_buf, "{d}", .{body_len}) catch "0";
        const cl_nv = stageNv(st.p, "content-length", cl_str) orelse {
            resetStream(sess, stream_id);
            return;
        };
        st.p.resp_nv.appendAssumeCapacity(cl_nv);
        if (!preloaded) {
            st.p.resp_body.appendSlice(gpa, body) catch {
                // content-length is already staged; sending fewer bytes than
                // advertised corrupts the stream.
                resetStream(sess, stream_id);
                return;
            };
        }
    }

    if (st.p.resp_body.items.len == 0) {
        _ = h2.nghttp2_submit_response2(sess.ng, stream_id, st.p.resp_nv.items.ptr, st.p.resp_nv.items.len, null);
    } else {
        const provider = h2.DataProvider{
            .source = .{ .ptr = null },
            .read_callback = bodyReadCb,
        };
        _ = h2.nghttp2_submit_response2(sess.ng, stream_id, st.p.resp_nv.items.ptr, st.p.resp_nv.items.len, &provider);
    }
}

/// Queue an H2 response for a stream. Copies ALL header/body bytes into
/// stream-owned storage synchronously, so borrowed JS/stack memory is
/// safe to free as soon as this returns. The caller flushes afterwards.
pub fn submitResponse(
    slot_id: usize,
    stream_id: i32,
    status: u16,
    hdrs: ?*headers_mod.HeadersData,
    body: []const u8,
) void {
    submitResponseCore(slot_id, stream_id, status, hdrs, body, false);
}

/// Same, but the body is ALREADY in the stream's resp_body (filled through
/// reserveBody). Avoids the second copy for plain-object responses.
pub fn submitResponsePreloaded(
    slot_id: usize,
    stream_id: i32,
    status: u16,
    hdrs: ?*headers_mod.HeadersData,
) void {
    submitResponseCore(slot_id, stream_id, status, hdrs, "", true);
}

fn sendH2Stream(
    slot_id: usize,
    stream_id: i32,
    status: u16,
    hdrs: ?*headers_mod.HeadersData,
    stream_val: c.Value,
    ctx: ?*c.Context,
) void {
    if (status >= 500) http_native.recordError5xx();
    const sess = getSession(slot_id) orelse return;
    if (sess.ng == null) return;
    const st = sess.findStream(stream_id) orelse return;

    const is_head = std.mem.eql(u8, st.method(), "HEAD");
    if (is_head or status == 204 or status == 304) {
        submitResponse(slot_id, stream_id, status, hdrs, "");
        return;
    }

    const sidx = readable_stream.getStreamSlot(ctx, stream_val) orelse {
        respondErrorH2(slot_id, 500);
        return;
    };
    if (readable_stream.st_locked[sidx] or readable_stream.st_http_conn[sidx] != null) {
        respondErrorH2(slot_id, 500);
        return;
    }

    st.p.releaseRespStream();
    st.p.resp_nv.clearRetainingCapacity();
    st.p.resp_blob.clearRetainingCapacity();
    st.p.resp_off = 0;
    st.p.resp_body.clearRetainingCapacity();

    var need: usize = 64;
    if (hdrs) |h| {
        for (0..h.len()) |i| {
            const pair = h.getPair(i);
            if (isManagedHeader(pair.name)) continue;
            if (pair.name.len == 0 or pair.name[0] == ':') continue;
            if (pair.name.len > 64 or pair.value.len > 4096) continue;
            if (std.mem.indexOfAny(u8, pair.name, "\r\n") != null or
                std.mem.indexOfAny(u8, pair.value, "\r\n") != null) continue;
            need += pair.name.len + pair.value.len;
        }
    }
    st.p.resp_blob.ensureTotalCapacity(gpa, need) catch {
        resetStream(sess, stream_id);
        return;
    };
    st.p.resp_nv.ensureTotalCapacity(gpa, MAX_NV) catch {
        resetStream(sess, stream_id);
        return;
    };

    var status_buf: [8]u8 = undefined;
    const status_str = std.fmt.bufPrint(&status_buf, "{d}", .{status}) catch "200";
    const status_nv = stageNv(st.p, ":status", status_str) orelse {
        resetStream(sess, stream_id);
        return;
    };
    st.p.resp_nv.appendAssumeCapacity(status_nv);

    if (hdrs) |h| {
        for (0..h.len()) |i| {
            if (st.p.resp_nv.items.len >= MAX_NV) break;
            const pair = h.getPair(i);
            if (isManagedHeader(pair.name)) continue;
            if (pair.name.len == 0 or pair.name[0] == ':') continue;
            if (pair.name.len > 64 or pair.value.len > 4096) continue;
            if (std.mem.indexOfAny(u8, pair.name, "\r\n") != null or
                std.mem.indexOfAny(u8, pair.value, "\r\n") != null) continue;
            const nv = stageNv(st.p, pair.name, pair.value) orelse {
                resetStream(sess, stream_id);
                return;
            };
            st.p.resp_nv.appendAssumeCapacity(nv);
        }
    }

    if (!readable_stream.acquireHttpStream(sidx, @intCast(slot_id), stream_id)) {
        respondErrorH2(slot_id, 500);
        return;
    }
    const sr = gpa.create(StreamResp) catch {
        readable_stream.releaseHttpStream(sidx, readable_stream.st_gen[sidx], @intCast(slot_id));
        resetStream(sess, stream_id);
        return;
    };
    sr.* = .{
        .idx = sidx,
        .gen = readable_stream.st_gen[sidx],
        .conn_id = @intCast(slot_id),
        .js_val = c.dupValue(ctx, stream_val),
    };
    st.p.resp_stream = sr;

    const provider = h2.DataProvider{
        .source = .{ .ptr = null },
        .read_callback = bodyReadCb,
    };
    const rc = h2.nghttp2_submit_response2(sess.ng, stream_id, st.p.resp_nv.items.ptr, st.p.resp_nv.items.len, &provider);
    if (rc != 0) {
        st.p.releaseRespStream();
        resetStream(sess, stream_id);
    }
}

/// Extract status/headers/body from a JS handler result and queue an H2
/// response. Mirrors stageHandlerResponse extraction (Response objects +
/// plain {status, body} fallback). Queues only — the caller flushes.
pub fn respondH2(slot_id: usize, result: c.Value) void {
    const stream_id = active_stream[slot_id];
    if (stream_id <= 0) return;
    const ctx = http_native.handler_ctx orelse {
        respondErrorH2(slot_id, 500);
        return;
    };

    var status: u16 = 200;
    var body_bytes: []const u8 = "";
    var body_preloaded = false;
    var hdrs: ?*headers_mod.HeadersData = null;

    if (c.isObject(result) != 0) {
        if (readable_stream.isStream(ctx, result)) {
            sendH2Stream(slot_id, stream_id, 200, null, result, ctx);
            return;
        }
        if (response_mod.dataFromJS(ctx, result)) |rd| {
            if (rd.cold) |cold| {
                if (cold.stream) |sval| {
                    sendH2Stream(slot_id, stream_id, rd.status, rd.headers, sval, ctx);
                    return;
                }
            }
            // Response instance: body/headers point into ResponseData, which
            // is owned by `result` and outlives this function. Borrow is safe.
            status = rd.status;
            if (rd.body()) |b| body_bytes = b;
            hdrs = rd.headers;
        } else {
            const status_val = c.getPropertyStr(ctx, result, "status");
            defer c.freeValue(ctx, status_val);
            if (c.isUndefined(status_val) == 0 and c.isNull(status_val) == 0) {
                var out: i32 = 0;
                if (c.toInt32(ctx, &out, status_val) != -1 and out >= 100 and out <= 999) {
                    status = @intCast(out);
                }
            }
            const body_val = c.getPropertyStr(ctx, result, "body");
            defer c.freeValue(ctx, body_val);
            if (readable_stream.isStream(ctx, body_val)) {
                sendH2Stream(slot_id, stream_id, status, null, body_val, ctx);
                return;
            }
            if (c.isString(body_val) != 0) {
                if (c.toCString(ctx, body_val)) |cs| {
                    // BORROW LIFETIME (memory rule 4): this cstring is freed by
                    // the defer below when this block exits. Copy straight into
                    // the stream's response storage — one copy, into the final
                    // destination — or freed heap reaches the client.
                    defer c.freeCString(ctx, cs);
                    const n = std.mem.len(cs);
                    if (n > MAX_BODY_SIZE) {
                        respondErrorH2(slot_id, 500);
                        return;
                    }
                    if (n > 0) {
                        const dst = reserveBody(slot_id, stream_id, n) orelse {
                            respondErrorH2(slot_id, 500);
                            return;
                        };
                        @memcpy(dst, cs[0..n]);
                        body_preloaded = true;
                    }
                }
            } else if (c.isObject(body_val) != 0) {
                // ArrayBuffer storage is owned by body_val, which stays alive
                // until this function returns (defer freeValue above). Safe.
                var size: usize = 0;
                if (c.getArrayBuffer(ctx, &size, body_val)) |p| {
                    if (size > 0) body_bytes = p[0..size];
                }
            }
        }
    }

    // HEAD / 204 / 304 carry no body (mirrors wantsBodyBytes).
    const sess = getSession(slot_id) orelse return;
    const st = sess.findStream(stream_id) orelse return;
    const is_head = std.mem.eql(u8, st.method(), "HEAD");
    if (is_head or status == 204 or status == 304) {
        if (body_preloaded) {
            // Drop the reserved body and send the normal empty response.
            st.p.resp_body.clearRetainingCapacity();
            body_preloaded = false;
        }
        body_bytes = "";
    }
    if (body_bytes.len > MAX_BODY_SIZE) {
        respondErrorH2(slot_id, 500);
        return;
    }
    if (body_preloaded) {
        submitResponsePreloaded(slot_id, stream_id, status, hdrs);
    } else {
        submitResponse(slot_id, stream_id, status, hdrs, body_bytes);
    }
}

/// Queue a minimal status-only error response for the active stream.
pub fn respondErrorH2(slot_id: usize, status: u16) void {
    const stream_id = active_stream[slot_id];
    if (stream_id <= 0) return;
    submitResponse(slot_id, stream_id, status, null, "");
}

/// Parked-promise settlement for H2 slots. The response was already queued
/// by the stageHandlerResponse/buildResponse H2 branches, so flush it,
/// chain any pending multiplexed stream, and flush again if the chained
/// dispatch answered synchronously.
///
/// If the server is draining, the last stream may close during flushNow and
/// no later write completion will necessarily run to observe that. Close the
/// session here, outside nghttp2 callbacks, so `server.close()` can settle.
pub fn completeParkedH2(slot_id: usize, l: *xev.Loop) void {
    flushNow(slot_id, l);
    if (http_native.isClosingServer() and isShouldClose(slot_id)) {
        http_native.closeH2Slot(slot_id);
        return;
    }
    if (!http_native.isHandlerParked(slot_id)) {
        drainPending(slot_id);
        flushNow(slot_id, l);
        if (http_native.isClosingServer() and isShouldClose(slot_id)) {
            http_native.closeH2Slot(slot_id);
        }
    }
}

// ── Tests ─────────────────────────────────────────────────────────

test "h2 session lifecycle without network" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    // initSession only queues SETTINGS (no I/O), so this runs anywhere.
    const sess = initSession(0) orelse return error.NoSession;
    try std.testing.expect(sess.ng != null);
    try std.testing.expect(getSession(0) != null);
    try std.testing.expect(active_stream[0] == 0);
    removeSession(0);
    try std.testing.expect(getSession(0) == null);
}

test "h2 stream alloc and find" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    const sess = initSession(1) orelse return error.NoSession;
    defer removeSession(1);
    const a = sess.allocStream(1) orelse return error.NoStream;
    try std.testing.expectEqual(@as(i32, 1), a.id.*);
    // Same id returns the same slot payload.
    try std.testing.expect(a.p == sess.findStream(1).?.p);
    // Odd client-initiated ids coexist.
    _ = sess.allocStream(3) orelse return error.NoStream;
    try std.testing.expect(sess.findStream(3) != null);
    sess.removeStream(1);
    try std.testing.expect(sess.findStream(1) == null);
    try std.testing.expect(sess.findStream(3) != null);
}

test "h2 submit copies bytes into stream storage" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    const sess = initSession(2) orelse return error.NoSession;
    defer removeSession(2);
    const st = sess.allocStream(1) orelse return error.NoStream;
    active_stream[2] = 1;
    submitResponse(2, 1, 200, null, "hello");
    // Header nv + body were copied out of the caller's slices.
    try std.testing.expect(st.p.resp_nv.items.len >= 2); // :status + content-length
    try std.testing.expectEqualStrings("hello", st.p.resp_body.items);
    try std.testing.expectEqualStrings(":status", st.p.resp_nv.items[0].name[0..st.p.resp_nv.items[0].namelen]);
}

test "h2 submitResponse keeps Nv pointers stable across many headers" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    const sess = initSession(3) orelse return error.NoSession;
    defer removeSession(3);
    const st = sess.allocStream(1) orelse return error.NoStream;
    active_stream[3] = 1;
    // Growth-heavy response: forces resp_blob growth if not pre-reserved.
    var names: [40][16]u8 = undefined;
    var values: [40][64]u8 = undefined;
    for (&names, 0..) |*n, i| {
        _ = std.fmt.bufPrint(n, "x-test-{d:0>3}", .{i}) catch unreachable;
    }
    for (&values, 0..) |*v, i| {
        @memset(v, @intCast('a' + (i % 26)));
    }
    submitResponse(3, 1, 200, null, "body");
    // :status + content-length staged; blob holds stable copies.
    try std.testing.expect(st.p.resp_nv.items.len >= 2);
    for (st.p.resp_nv.items) |nv| {
        const n = nv.name[0..nv.namelen];
        const v = nv.value[0..nv.valuelen];
        // Every Nv must point inside resp_blob (no dangling pointers).
        const blob_start: usize = @intFromPtr(st.p.resp_blob.items.ptr);
        const blob_end = blob_start + st.p.resp_blob.items.len;
        try std.testing.expect(@intFromPtr(n.ptr) >= blob_start);
        try std.testing.expect(@intFromPtr(n.ptr) + n.len <= blob_end);
        try std.testing.expect(@intFromPtr(v.ptr) >= blob_start);
        try std.testing.expect(@intFromPtr(v.ptr) + v.len <= blob_end);
    }
}

test "h2 reserveBody + submitResponsePreloaded copies exactly once" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    const sess = initSession(4) orelse return error.NoSession;
    defer removeSession(4);
    const st = sess.allocStream(1) orelse return error.NoStream;
    active_stream[4] = 1;
    const dst = reserveBody(4, 1, 5) orelse return error.NoReserve;
    @memcpy(dst, "hello");
    submitResponsePreloaded(4, 1, 200, null);
    // Body lives in stream storage; content-length matches the reserved size.
    try std.testing.expectEqualStrings("hello", st.p.resp_body.items);
    try std.testing.expect(st.p.resp_nv.items.len >= 2);
    const cl = st.p.resp_nv.items[1];
    try std.testing.expectEqualStrings("content-length", cl.name[0..cl.namelen]);
    try std.testing.expectEqualStrings("5", cl.value[0..cl.valuelen]);
}

test "h2 session body budget is released with the stream" {
    try initCapacity(http_native.DEFAULT_MAX_CONN);
    const sess = initSession(5) orelse return error.NoSession;
    defer removeSession(5);
    const st = sess.allocStream(1) orelse return error.NoStream;
    st.p.body.appendSlice(gpa, "abcdef") catch return error.OOM;
    sess.body_bytes += 6;
    try std.testing.expectEqual(@as(usize, 6), sess.body_bytes);
    sess.removeStream(1);
    try std.testing.expectEqual(@as(usize, 0), sess.body_bytes);
}

test "h2 appendReqHeader handles pseudo-headers, regular headers, and 64 KiB cap" {
    var flags = StreamFlags{};
    var id: i32 = 1;
    var stream = Stream{};
    defer stream.destroy();

    const st = Slot{
        .f = &flags,
        .id = &id,
        .p = &stream,
    };

    // 1. Handled pseudo-headers
    appendReqHeader(st, ":method", "POST");
    appendReqHeader(st, ":path", "/test/path");
    appendReqHeader(st, ":authority", "example.com");
    try std.testing.expectEqualStrings("POST", st.method());
    try std.testing.expectEqualStrings("/test/path", st.path());
    try std.testing.expect(!st.bad());

    // 2. Unhandled pseudo-headers skipped (no bytes counted, no allocation)
    appendReqHeader(st, ":scheme", "https");
    appendReqHeader(st, ":status", "200");
    try std.testing.expectEqual(@as(usize, 0), st.p.req_hdrs_bytes);
    try std.testing.expect(st.p.req_hdrs == null);

    // 3. Regular headers appended and lowercased
    appendReqHeader(st, "X-Custom-Header", "custom-value");
    try std.testing.expect(st.p.req_hdrs != null);
    try std.testing.expectEqualStrings("custom-value", st.p.req_hdrs.?.getFirst("x-custom-header").?);
    try std.testing.expect(st.p.req_hdrs_bytes > 0);

    // 4. Exceeding MAX_REQ_HEADER_BYTES marks too_large_headers and releases partial headers
    var val: [1000]u8 = undefined;
    @memset(&val, 'v');
    var i: usize = 0;
    while (i < 70) : (i += 1) {
        appendReqHeader(st, "x-bulk-header", &val);
    }
    try std.testing.expect(st.tooLargeHeaders());
    try std.testing.expect(st.p.req_hdrs == null);
    try std.testing.expectEqual(@as(usize, 0), st.p.req_hdrs_bytes);

    // 5. Subsequent append while tooLargeHeaders is a no-op
    appendReqHeader(st, "x-after-cap", "ignored");
    try std.testing.expect(st.p.req_hdrs == null);

    // 6. Re-init capacity frees prior arena cleanly + error/stream paths
    try http_native.ensureTables(32);
    defer http_native.ensureTables(http_native.DEFAULT_MAX_CONN) catch {};
    try initCapacity(32);
    try std.testing.expectEqual(@as(usize, 32), sessions.len);

    var s0: Session = .{};
    try std.testing.expect(s0.allocStream(1) != null);
    resetStream(&s0, 1);
    try std.testing.expect(s0.findStream(1) == null);

    // Exhaust stream slots
    var sid: i32 = 3;
    while (s0.allocStream(sid) != null) : (sid += 2) {}
    try std.testing.expect(s0.allocStream(sid + 2) == null);

    // Trigger dispatchRequest 413 / 431 / 503 branches
    sessions[0] = &s0;
    defer sessions[0] = null;
    if (s0.findStream(3)) |st3| {
        st3.f.complete = true;
        st3.f.too_large = true;
        dispatchRequest(0, 3);
    }
    if (s0.findStream(5)) |st5| {
        st5.f.complete = true;
        st5.f.too_large_headers = true;
        dispatchRequest(0, 5);
    }
    if (s0.findStream(7)) |st7| {
        st7.f.complete = true;
        st7.f.internal_error = true;
        dispatchRequest(0, 7);
    }
    // Normal dispatchRequest + dataChunkCb too_large + headerCb/beginHeadersCb/streamCloseCb
    if (s0.findStream(9)) |st9| {
        appendReqHeader(st9, ":method", "GET");
        appendReqHeader(st9, ":path", "/ok");
        st9.f.complete = true;
        dispatchRequest(0, 9);
        http_native.write_lens[0] = 0;
        http_native.releaseWriteBuf(0);
    }
    if (s0.findStream(11)) |st11| {
        var f11: h2.Frame = std.mem.zeroes(h2.Frame);
        f11.hd.stream_id = 11;
        f11.hd.type = h2.HEADERS;
        _ = headerCb(null, &f11, "x-a", 3, "1", 1, 0, @ptrFromInt(1));
        var big_chunk: [16]u8 = undefined;
        st11.p.body.appendNTimes(gpa, 'a', MAX_BODY_SIZE) catch {};
        _ = dataChunkCb(null, 0, 11, &big_chunk, 1, @ptrFromInt(1));
        try std.testing.expect(st11.f.too_large);
    }
    var frame_full: h2.Frame = std.mem.zeroes(h2.Frame);
    frame_full.hd.stream_id = 99999;
    frame_full.hd.type = h2.HEADERS;
    _ = beginHeadersCb(null, &frame_full, @ptrFromInt(1));
    _ = headerCb(null, &frame_full, "x-a", 3, "1", 1, 0, @ptrFromInt(1));
    _ = streamCloseCb(null, 11, 0, @ptrFromInt(1));
    try std.testing.expect(s0.findStream(11) == null);
    s0.output.deinit(gpa);

    // Real nghttp2 session: resetStream + REFUSED_STREAM on table full + deinitSessions
    const s6 = initSession(6) orelse return error.NoSession;
    var sid6: i32 = 1;
    while (s6.allocStream(sid6) != null) : (sid6 += 2) {}
    var frame_ng: h2.Frame = std.mem.zeroes(h2.Frame);
    frame_ng.hd.stream_id = sid6 + 2;
    frame_ng.hd.type = h2.HEADERS;
    _ = beginHeadersCb(null, &frame_ng, @ptrFromInt(7));
    _ = headerCb(null, &frame_ng, "x-b", 3, "2", 1, 0, @ptrFromInt(7));
    resetStream(s6, 1);
    removeSession(6);
}

test "h2 StreamResp drains buffered chunk across multiple readStreamChunk calls" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    readable_stream.setup(ctx);
    http_native.handler_ctx = ctx;
    defer http_native.handler_ctx = null;

    const h = readable_stream.createStream(ctx, .native_push) orelse return error.NoStream;
    const h_gen = readable_stream.st_gen[h];
    var st_payload: Stream = .{};
    var st_flags: StreamFlags = .{};
    var st_id: i32 = 1;
    const slot: Slot = .{ .p = &st_payload, .f = &st_flags, .id = &st_id };
    const sr = try gpa.create(StreamResp);
    sr.* = .{
        .idx = h,
        .gen = h_gen,
        .conn_id = 0,
        .js_val = readable_stream.createJsStream(ctx, h),
        .chunk_buf = try gpa.dupe(u8, "abcdef"),
        .chunk_off = 0,
    };
    st_payload.resp_stream = sr;

    var out: [4]u8 = undefined;
    var flags: u32 = 0;
    const n1 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 4), n1);
    try std.testing.expectEqualStrings("abcd", out[0..4]);
    const n2 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 2), n2);
    try std.testing.expectEqualStrings("ef", out[0..2]);
    try std.testing.expect(sr.chunk_buf == null);

    // Push string (oversized -> split into chunk_buf), empty string (skipped), Uint8Array, and ArrayBuffer
    const empty_val = c.newStringLen(ctx, "", 0);
    defer c.freeValue(ctx, empty_val);
    try std.testing.expect(readable_stream.pushChunk(ctx, h, empty_val));
    const str_val = c.newStringLen(ctx, "hello!", 6);
    defer c.freeValue(ctx, str_val);
    try std.testing.expect(readable_stream.pushChunk(ctx, h, str_val));
    const u8_val = c.newUint8ArrayCopy(ctx, "XY", 2);
    defer c.freeValue(ctx, u8_val);
    try std.testing.expect(readable_stream.pushChunk(ctx, h, u8_val));
    const ab_val = c.newArrayBufferCopy(ctx, "ZQ", 2);
    defer c.freeValue(ctx, ab_val);
    try std.testing.expect(readable_stream.pushChunk(ctx, h, ab_val));

    const n3 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 4), n3);
    try std.testing.expectEqualStrings("hell", out[0..4]);
    const n4 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 2), n4);
    try std.testing.expectEqualStrings("o!", out[0..2]);
    const n5 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 2), n5);
    try std.testing.expectEqualStrings("XY", out[0..2]);
    const n6 = readStreamChunk(slot, sr, &out, out.len, &flags);
    try std.testing.expectEqual(@as(h2.ssize, 2), n6);
    try std.testing.expectEqualStrings("ZQ", out[0..2]);

    st_payload.releaseRespStream();
    try std.testing.expect(st_payload.resp_stream == null);
    readable_stream.closeStream(ctx, h);
    c.runGC(rt);
}

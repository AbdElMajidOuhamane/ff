//! Async RESP2 Redis client over libxev TCP + BearSSL TLS (`rediss://`).
//!
//! TigerStyle + Data-Oriented Design:
//! - Job freelist + per-job ArenaAllocator (.retain_with_limit = 32 KB): 0 gpa
//!   allocations on the hot path after warmup.
//! - Auto-pipelining: concurrent commands coalesce into a single conn's wqueue
//!   (up to MAX_INFLIGHT_PER_CONN = 64), and processBuffer drains all complete
//!   RESP2 replies in one pass using a reusable parse_arena.
//! - Explicit bounds on pool size, inflight depth, read/write buffer caps,
//!   and freelist length; packed u8 ConnFlags and enum(u8) ConnState.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const xev = @import("xev");
const c = @import("../c.zig").c;
const counting = @import("../util/counting_allocator.zig");
const resp2 = @import("resp2.zig");
const tls_client = @import("tls_client.zig");
const perm = @import("../security/permissions.zig");

var redis_counter: counting.CountingAllocator = .{ .base = std.heap.smp_allocator };
const gpa = if (builtin.mode == .debug)
    redis_counter.allocator()
else
    std.heap.smp_allocator;

pub const MAX_POOL_CONNS: usize = 16;
pub const DEFAULT_POOL_CONNS: usize = 4;
pub const MAX_INFLIGHT_PER_CONN: u16 = 64;
const WQUEUE_CAP_MAX: usize = 64 * 1024;
const RBUF_CAP_MAX: usize = 256 * 1024;
const RBUF_INIT_CAP: usize = 16 * 1024;
const ARENA_RETAIN_LIMIT: usize = 32 * 1024;
const PARSE_ARENA_RETAIN: usize = 16 * 1024;

const TLS_CLOSED: c_uint = tls_client.ST_CLOSED;
const TLS_ERR_UNSUPPORTED_VERSION: c_int = tls_client.ERR_UNSUPPORTED_VERSION;
const TLS_ERR_X509_EXPIRED: c_int = tls_client.ERR_X509_EXPIRED;
const TLS_ERR_X509_BAD_SERVER_NAME: c_int = tls_client.ERR_X509_BAD_SERVER_NAME;
const TLS_ERR_X509_NOT_TRUSTED: c_int = tls_client.ERR_X509_NOT_TRUSTED;

pub var pending: std.atomic.Value(u32) = .{ .raw = 0 };
pub var stat_submit: std.atomic.Value(u32) = .{ .raw = 0 };
pub var stat_job_reuse: std.atomic.Value(u32) = .{ .raw = 0 };
pub var stat_job_fresh: std.atomic.Value(u32) = .{ .raw = 0 };
pub var stat_pipeline_batch: std.atomic.Value(u32) = .{ .raw = 0 };
pub var stat_wait_enqueue: std.atomic.Value(u32) = .{ .raw = 0 };

var g_loop: ?*xev.Loop = null;
var g_ctx: ?*c.Context = null;

pub fn setLoop(l: *xev.Loop) void {
    g_loop = l;
}

pub fn setCtx(ctx: *c.Context) void {
    g_ctx = ctx;
}

pub const Config = struct {
    host: []u8,
    port: u16 = resp2.DEFAULT_PORT,
    username: ?[]u8 = null,
    password: ?[]u8 = null,
    db: u8 = 0,
    tls: bool = false,
    max_conns: usize = DEFAULT_POOL_CONNS,

    pub fn deinit(self: *Config) void {
        gpa.free(self.host);
        if (self.username) |u| gpa.free(u);
        if (self.password) |p| gpa.free(p);
        self.* = undefined;
    }
};

pub const ConnState = enum(u8) {
    disconnected,
    connecting,
    tls_handshake,
    auth,
    select_db,
    ready,
    dead,
};

pub const ConnFlags = packed struct(u8) {
    fd_open: bool = false,
    connect_armed: bool = false,
    read_armed: bool = false,
    write_armed: bool = false,
    tls_pumping: bool = false,
    tls_handshake_done: bool = false,
    in_process_buffer: bool = false,
    _pad: u1 = 0,
};

comptime {
    assert(@sizeOf(ConnFlags) == 1);
    assert(@sizeOf(ConnState) == 1);
}

pub const Job = struct {
    pool: *Pool,
    arena: std.heap.ArenaAllocator,
    encoded: []const u8 = "",
    expected_replies: u32 = 1,
    collected: u32 = 0,
    is_pipeline: bool = false,
    hgetall_obj: bool = false,
    pipeline_arr: c.Value = c.JS_UNDEFINED,
    resolve: c.Value = c.JS_UNDEFINED,
    reject: c.Value = c.JS_UNDEFINED,
    next: ?*Job = null,

    pub fn allocSlice(self: *Job, n: usize) ![]u8 {
        return self.arena.allocator().alloc(u8, n);
    }

    pub fn dupe(self: *Job, bytes: []const u8) ![]u8 {
        return self.arena.allocator().dupe(u8, bytes);
    }

    fn resetForPool(self: *Job, ctx: ?*c.Context) void {
        if (ctx) |c0| {
            if (c.isUndefined(self.resolve) == 0) c.freeValue(c0, self.resolve);
            if (c.isUndefined(self.reject) == 0) c.freeValue(c0, self.reject);
            if (c.isUndefined(self.pipeline_arr) == 0) c.freeValue(c0, self.pipeline_arr);
        }
        self.resolve = c.JS_UNDEFINED;
        self.reject = c.JS_UNDEFINED;
        self.pipeline_arr = c.JS_UNDEFINED;
        self.encoded = "";
        self.expected_replies = 1;
        self.collected = 0;
        self.is_pipeline = false;
        self.hgetall_obj = false;
        self.next = null;
        _ = self.arena.reset(.{ .retain_with_limit = ARENA_RETAIN_LIMIT });
    }

    fn destroy(self: *Job, ctx: ?*c.Context) void {
        self.resetForPool(ctx);
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Runtime-only teardown for GC finalizers: never invokes JS callbacks.
    fn destroyRT(self: *Job, rt: ?*c.Runtime) void {
        if (rt) |r| {
            if (c.isUndefined(self.resolve) == 0) c.freeValueRT(r, self.resolve);
            if (c.isUndefined(self.reject) == 0) c.freeValueRT(r, self.reject);
            if (c.isUndefined(self.pipeline_arr) == 0) c.freeValueRT(r, self.pipeline_arr);
        }
        self.resolve = c.JS_UNDEFINED;
        self.reject = c.JS_UNDEFINED;
        self.pipeline_arr = c.JS_UNDEFINED;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub const Conn = struct {
    pool: *Pool,
    tcp: xev.TCP,
    state: ConnState = .disconnected,
    flags: ConnFlags = .{},
    connect_comp: xev.Completion = .{},
    read_comp: xev.Completion = .{},
    write_comp: xev.Completion = .{},
    rbuf: std.ArrayListUnmanaged(u8) = .empty,
    wbuf: std.ArrayListUnmanaged(u8) = .empty,
    wqueue: std.ArrayListUnmanaged(u8) = .empty,
    woff: usize = 0,
    inflight_head: ?*Job = null,
    inflight_tail: ?*Job = null,
    inflight_count: u16 = 0,
    parse_arena: std.heap.ArenaAllocator,
    tls: ?*tls_client.TlsState = null,

    fn init(pool: *Pool, tcp: xev.TCP) Conn {
        return .{
            .pool = pool,
            .tcp = tcp,
            .parse_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    fn pushInflight(self: *Conn, job: *Job) void {
        assert(self.inflight_count < MAX_INFLIGHT_PER_CONN);
        job.next = null;
        if (self.inflight_tail) |tail| {
            tail.next = job;
            self.inflight_tail = job;
        } else {
            self.inflight_head = job;
            self.inflight_tail = job;
        }
        self.inflight_count += 1;
    }

    fn popInflight(self: *Conn) ?*Job {
        const head = self.inflight_head orelse return null;
        self.inflight_head = head.next;
        if (self.inflight_head == null) self.inflight_tail = null;
        head.next = null;
        assert(self.inflight_count > 0);
        self.inflight_count -= 1;
        return head;
    }

    fn isSafeToFree(self: *const Conn) bool {
        return !self.flags.connect_armed and !self.flags.read_armed and !self.flags.write_armed;
    }

    fn deinitResources(self: *Conn) void {
        if (self.flags.fd_open) {
            _ = std.c.close(self.tcp.fd);
            self.flags.fd_open = false;
        }
        if (self.tls) |st| {
            tls_client.deinitState(st);
            gpa.destroy(st);
            self.tls = null;
        }
        self.rbuf.deinit(gpa);
        self.wbuf.deinit(gpa);
        self.wqueue.deinit(gpa);
        self.parse_arena.deinit();
    }
};

pub const Pool = struct {
    config: Config,
    conns: std.ArrayListUnmanaged(*Conn) = .empty,
    wait_head: ?*Job = null,
    wait_tail: ?*Job = null,
    freelist_head: ?*Job = null,
    freelist_len: usize = 0,
    refs: u32 = 1,
    closed: bool = false,
    destroyed: bool = false,

    pub fn create(cfg: Config) !*Pool {
        assert(cfg.max_conns >= 1);
        assert(cfg.max_conns <= MAX_POOL_CONNS);
        const p = try gpa.create(Pool);
        p.* = .{ .config = cfg };
        return p;
    }

    pub fn retain(self: *Pool) void {
        assert(self.refs > 0);
        self.refs += 1;
    }

    fn maybeFree(self: *Pool) void {
        if (self.refs == 0 and self.conns.items.len == 0) {
            self.conns.deinit(gpa);
            self.config.deinit();
            gpa.destroy(self);
        }
    }

    pub fn release(self: *Pool) void {
        assert(self.refs > 0);
        self.refs -= 1;
        self.maybeFree();
    }

    pub fn acquireJob(self: *Pool) !*Job {
        if (self.freelist_head) |j| {
            self.freelist_head = j.next;
            self.freelist_len -= 1;
            j.next = null;
            _ = stat_job_reuse.fetchAdd(1, .monotonic);
            return j;
        }
        const j = try gpa.create(Job);
        j.* = .{
            .pool = self,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        _ = stat_job_fresh.fetchAdd(1, .monotonic);
        return j;
    }

    pub fn releaseJob(self: *Pool, job: *Job) void {
        const cap = self.config.max_conns * 4;
        if (!self.closed and !self.destroyed and self.freelist_len < cap) {
            job.resetForPool(g_ctx);
            job.next = self.freelist_head;
            self.freelist_head = job;
            self.freelist_len += 1;
            return;
        }
        job.destroy(g_ctx);
    }

    fn enqueueWait(self: *Pool, job: *Job) void {
        job.next = null;
        if (self.wait_tail) |tail| {
            tail.next = job;
            self.wait_tail = job;
        } else {
            self.wait_head = job;
            self.wait_tail = job;
        }
        _ = stat_wait_enqueue.fetchAdd(1, .monotonic);
    }

    fn popWait(self: *Pool) ?*Job {
        const head = self.wait_head orelse return null;
        self.wait_head = head.next;
        if (self.wait_head == null) self.wait_tail = null;
        head.next = null;
        return head;
    }

    pub fn submit(self: *Pool, job: *Job) void {
        assert(job.encoded.len > 0);
        assert(job.expected_replies >= 1);
        _ = stat_submit.fetchAdd(1, .monotonic);

        if (self.closed or self.destroyed) {
            rejectJob(job, "Redis client is closed");
            self.releaseJob(job);
            return;
        }

        _ = pending.fetchAdd(1, .acq_rel);

        if (self.pickReadyConn()) |conn| {
            dispatchToConn(conn, job);
            return;
        }

        self.enqueueWait(job);

        // Open a new connection if under pool cap and none is currently connecting.
        if (self.conns.items.len < self.config.max_conns) {
            self.startConn() catch |err| {
                const msg = switch (err) {
                    error.PermissionDenied => "PermissionDenied: network access denied",
                    error.DnsFailure => "DNS resolution failed",
                    error.NoLoop => "Event loop not initialized",
                    else => "failed to connect to Redis server",
                };
                self.failAllWaiting(msg);
            };
        }
    }

    pub fn warmConnect(self: *Pool) !void {
        if (self.closed or self.destroyed) return error.Closed;
        if (self.conns.items.len == 0) {
            try self.startConn();
        }
    }

    fn pickReadyConn(self: *Pool) ?*Conn {
        var best: ?*Conn = null;
        for (self.conns.items) |conn| {
            if (conn.state == .ready and conn.inflight_count < MAX_INFLIGHT_PER_CONN) {
                if (best == null or conn.inflight_count < best.?.inflight_count) {
                    best = conn;
                }
            }
        }
        return best;
    }

    fn startConn(self: *Pool) !void {
        const loop = g_loop orelse return error.NoLoop;
        if (perm.global().checkNet(self.config.host, self.config.port) == .denied) return error.PermissionDenied;
        const addr = try resolveHost(self.config.host, self.config.port);
        if (perm.global().checkResolvedIp(addr) == .denied) return error.PermissionDenied;
        const tcp = try xev.TCP.init(addr);
        const conn = try gpa.create(Conn);
        conn.* = Conn.init(self, tcp);
        conn.state = .connecting;
        conn.flags.fd_open = true;
        conn.flags.connect_armed = true;
        errdefer {
            _ = std.c.close(tcp.fd);
            conn.deinitResources();
            gpa.destroy(conn);
        }
        try self.conns.append(gpa, conn);
        tcp.connect(loop, &conn.connect_comp, addr, Conn, conn, connectCb);
    }

    fn failAllWaiting(self: *Pool, msg: []const u8) void {
        while (self.popWait()) |job| {
            _ = pending.fetchSub(1, .acq_rel);
            rejectJob(job, msg);
            self.releaseJob(job);
        }
    }

    pub fn close(self: *Pool) void {
        if (self.closed) return;
        self.closed = true;
        self.failAllWaiting("Redis client closed");

        var i: usize = self.conns.items.len;
        while (i > 0) {
            i -= 1;
            const conn = self.conns.items[i];
            failConn(conn, "Redis client closed");
        }
        while (self.freelist_head) |j| {
            self.freelist_head = j.next;
            self.freelist_len -= 1;
            j.destroy(g_ctx);
        }
    }

    pub fn destroy(self: *Pool) void {
        self.close();
        self.destroyed = true;
        self.release();
    }

    /// GC-finalizer teardown: marks the pool closed and frees native state
    /// without invoking any JS promise callbacks. Pipelines retain a ref so
    /// the Pool stays valid (and closed) until every pipeline is collected.
    pub fn destroyFromFinalizer(self: *Pool, rt: ?*c.Runtime) void {
        self.closed = true;
        self.destroyed = true;
        while (self.popWait()) |job| {
            _ = pending.fetchSub(1, .acq_rel);
            job.destroyRT(rt);
        }
        var i: usize = self.conns.items.len;
        while (i > 0) {
            i -= 1;
            const conn = self.conns.items[i];
            conn.state = .dead;
            while (conn.popInflight()) |job| {
                _ = pending.fetchSub(1, .acq_rel);
                job.destroyRT(rt);
            }
            if (conn.flags.fd_open) {
                _ = std.c.close(conn.tcp.fd);
                conn.flags.fd_open = false;
            }
            if (conn.isSafeToFree()) {
                _ = self.conns.swapRemove(i);
                conn.deinitResources();
                gpa.destroy(conn);
            }
        }
        while (self.freelist_head) |j| {
            self.freelist_head = j.next;
            self.freelist_len -= 1;
            j.destroyRT(rt);
        }
        self.release();
    }
};

fn removeConnFromPool(pool: *Pool, conn: *Conn) void {
    for (pool.conns.items, 0..) |item, idx| {
        if (item == conn) {
            _ = pool.conns.swapRemove(idx);
            break;
        }
    }
}

fn destroyConnIfSafe(conn: *Conn) void {
    if (!conn.isSafeToFree()) return;
    const pool = conn.pool;
    removeConnFromPool(pool, conn);
    conn.deinitResources();
    gpa.destroy(conn);
    pool.maybeFree();
}

fn dispatchToConn(conn: *Conn, job: *Job) void {
    assert(conn.state == .ready);
    assert(conn.inflight_count < MAX_INFLIGHT_PER_CONN);
    const loop = g_loop orelse {
        _ = pending.fetchSub(1, .acq_rel);
        rejectJob(job, "Event loop not initialized");
        conn.pool.releaseJob(job);
        return;
    };
    conn.wqueue.appendSlice(gpa, job.encoded) catch {
        _ = pending.fetchSub(1, .acq_rel);
        rejectJob(job, "out of memory");
        conn.pool.releaseJob(job);
        return;
    };
    conn.pushInflight(job);
    if (conn.inflight_count > 1) {
        _ = stat_pipeline_batch.fetchAdd(1, .monotonic);
    }
    if (conn.tls != null) {
        tlsPump(conn, loop);
    } else {
        armWrite(conn, loop);
        armRead(conn, loop);
    }
}

fn drainWaitingToConn(conn: *Conn) void {
    const pool = conn.pool;
    while (conn.state == .ready and conn.inflight_count < MAX_INFLIGHT_PER_CONN) {
        const job = pool.popWait() orelse break;
        dispatchToConn(conn, job);
    }
}

// ── Connection Handshake & Callbacks ─────────────────────────────────────────

fn connectCb(
    ud: ?*Conn,
    l: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    r: xev.ConnectError!void,
) xev.CallbackAction {
    const conn = ud orelse return .disarm;
    conn.flags.connect_armed = false;
    if (conn.state == .dead or conn.pool.closed) {
        conn.state = .dead;
        destroyConnIfSafe(conn);
        return .disarm;
    }
    _ = r catch {
        failConn(conn, "failed to connect to Redis server");
        return .disarm;
    };

    conn.rbuf.ensureTotalCapacity(gpa, RBUF_INIT_CAP) catch {
        failConn(conn, "out of memory");
        return .disarm;
    };

    if (conn.pool.config.tls) {
        if (!tls_client.available) {
            failConn(conn, "TLS is not available in this build");
            return .disarm;
        }
        startTls(conn, l);
        return .disarm;
    }

    beginAuthOrSelect(conn, l);
    return .disarm;
}

fn beginAuthOrSelect(conn: *Conn, l: *xev.Loop) void {
    const cfg = &conn.pool.config;
    if (cfg.password) |pw| {
        conn.state = .auth;
        if (cfg.username) |user| {
            resp2.encodeCommand(&conn.wqueue, gpa, &.{ "AUTH", user, pw }) catch {
                failConn(conn, "out of memory");
                return;
            };
        } else {
            resp2.encodeCommand(&conn.wqueue, gpa, &.{ "AUTH", pw }) catch {
                failConn(conn, "out of memory");
                return;
            };
        }
        if (conn.tls != null) tlsPump(conn, l) else {
            armWrite(conn, l);
            armRead(conn, l);
        }
        return;
    }
    if (cfg.db != 0) {
        sendSelectDb(conn, l);
        return;
    }
    conn.state = .ready;
    drainWaitingToConn(conn);
}

fn sendSelectDb(conn: *Conn, l: *xev.Loop) void {
    conn.state = .select_db;
    var db_buf: [8]u8 = undefined;
    const db_str = std.fmt.bufPrint(&db_buf, "{d}", .{conn.pool.config.db}) catch unreachable;
    resp2.encodeCommand(&conn.wqueue, gpa, &.{ "SELECT", db_str }) catch {
        failConn(conn, "out of memory");
        return;
    };
    if (conn.tls != null) tlsPump(conn, l) else {
        armWrite(conn, l);
        armRead(conn, l);
    }
}

fn armWrite(conn: *Conn, l: *xev.Loop) void {
    if (conn.flags.write_armed or conn.state == .dead) return;
    if (conn.tls) |st| {
        const out = tls_client.sendRecReady(st);
        if (out.len == 0) return;
        conn.flags.write_armed = true;
        conn.tcp.write(l, &conn.write_comp, .{ .slice = out }, Conn, conn, writeCb);
        return;
    }
    if (conn.woff >= conn.wbuf.items.len) {
        conn.wbuf.clearRetainingCapacity();
        conn.woff = 0;
        if (conn.wqueue.items.len == 0) return;
        std.mem.swap(std.ArrayListUnmanaged(u8), &conn.wbuf, &conn.wqueue);
    }
    const slice = conn.wbuf.items[conn.woff..];
    conn.flags.write_armed = true;
    conn.tcp.write(l, &conn.write_comp, .{ .slice = slice }, Conn, conn, writeCb);
}

fn armRead(conn: *Conn, l: *xev.Loop) void {
    if (conn.flags.read_armed or conn.flags.in_process_buffer or conn.state == .dead) return;
    if (conn.tls) |st| {
        const space = tls_client.recvRecSpace(st);
        if (space.len == 0) return;
        conn.flags.read_armed = true;
        conn.tcp.read(l, &conn.read_comp, .{ .slice = space }, Conn, conn, readCb);
        return;
    }
    const start = conn.rbuf.items.len;
    if (conn.rbuf.capacity - start < 4096) {
        const next_cap = @min(RBUF_CAP_MAX, @max(RBUF_INIT_CAP, conn.rbuf.capacity * 2));
        if (next_cap > conn.rbuf.capacity) {
            conn.rbuf.ensureTotalCapacity(gpa, next_cap) catch {
                failConn(conn, "out of memory");
                return;
            };
        }
    }
    const space = conn.rbuf.items.ptr[start..conn.rbuf.capacity];
    if (space.len == 0) {
        failConn(conn, "read buffer full");
        return;
    }
    conn.flags.read_armed = true;
    conn.tcp.read(l, &conn.read_comp, .{ .slice = space }, Conn, conn, readCb);
}

fn writeCb(
    ud: ?*Conn,
    l: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const conn = ud orelse return .disarm;
    conn.flags.write_armed = false;
    if (conn.state == .dead) {
        destroyConnIfSafe(conn);
        return .disarm;
    }
    const n = r catch {
        failConn(conn, "write failed");
        return .disarm;
    };
    if (conn.tls) |st| {
        tls_client.sendRecAck(st, n);
        tlsPump(conn, l);
        return .disarm;
    }
    conn.woff += n;
    if (conn.woff >= conn.wbuf.items.len) {
        conn.wbuf.clearRetainingCapacity();
        if (conn.wbuf.capacity > WQUEUE_CAP_MAX) {
            conn.wbuf.shrinkAndFree(gpa, 0);
        }
        conn.woff = 0;
        if (conn.wqueue.items.len > 0) armWrite(conn, l);
        if (conn.state != .disconnected) armRead(conn, l);
    } else {
        armWrite(conn, l);
    }
    return .disarm;
}

fn readCb(
    ud: ?*Conn,
    l: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    _: xev.ReadBuffer,
    r: xev.ReadError!usize,
) xev.CallbackAction {
    const conn = ud orelse return .disarm;
    conn.flags.read_armed = false;
    if (conn.state == .dead) {
        destroyConnIfSafe(conn);
        return .disarm;
    }
    const n = r catch {
        failConn(conn, "read failed");
        return .disarm;
    };
    if (n == 0) {
        failConn(conn, "connection closed by server");
        return .disarm;
    }
    if (conn.tls) |st| {
        tls_client.recvRecAck(st, n);
        tlsPump(conn, l);
        return .disarm;
    }
    conn.rbuf.items.len += n;
    processBuffer(conn, l);
    return .disarm;
}

// ── BoringSSL TLS Pump ───────────────────────────────────────────────────────

fn startTls(conn: *Conn, l: *xev.Loop) void {
    const st = gpa.create(tls_client.TlsState) catch {
        failConn(conn, "out of memory");
        return;
    };
    if (!tls_client.initState(st, conn.pool.config.host)) {
        gpa.destroy(st);
        failConn(conn, "TLS init failed");
        return;
    }
    conn.tls = st;
    conn.state = .tls_handshake;
    tlsPump(conn, l);
}

fn tlsPump(conn: *Conn, l: *xev.Loop) void {
    const st = conn.tls orelse return;
    if (conn.flags.tls_pumping) return;
    if (conn.flags.write_armed) return;
    conn.flags.tls_pumping = true;
    defer conn.flags.tls_pumping = false;

    if ((tls_client.curState(st) & TLS_CLOSED) != 0) {
        if (tls_client.handshakeDone(st)) {
            failConn(conn, "TLS connection closed by server");
            return;
        }
        const code = tls_client.lastError(st);
        var buf: [96]u8 = undefined;
        const msg: []const u8 = switch (code) {
            TLS_ERR_X509_NOT_TRUSTED => "TLS: server certificate is not trusted",
            TLS_ERR_X509_BAD_SERVER_NAME => "TLS: server certificate does not match hostname",
            TLS_ERR_X509_EXPIRED => "TLS: server certificate has expired",
            TLS_ERR_UNSUPPORTED_VERSION => "TLS: no protocol version in common",
            else => std.fmt.bufPrint(&buf, "TLS handshake failed (tls error {d})", .{code}) catch "TLS handshake failed",
        };
        failConn(conn, msg);
        return;
    }

    for (0..4096) |_| {
        const app = tls_client.recvAppReady(st);
        if (app.len == 0) break;
        if (conn.rbuf.items.len + app.len > RBUF_CAP_MAX) {
            failConn(conn, "read buffer full");
            return;
        }
        conn.rbuf.appendSlice(gpa, app) catch {
            failConn(conn, "out of memory");
            return;
        };
        tls_client.recvAppAck(st, app.len);
        processBuffer(conn, l);
        if (conn.state == .dead) return;
    } else {
        failConn(conn, "tls drain limit");
        return;
    }

    if (conn.state == .tls_handshake and tls_client.handshakeDone(st)) {
        conn.flags.tls_handshake_done = true;
        beginAuthOrSelect(conn, l);
        if (conn.state == .dead) return;
    }

    var out = tls_client.sendRecReady(st);
    if (out.len == 0 and conn.flags.tls_handshake_done and conn.woff < conn.wqueue.items.len) {
        while (conn.woff < conn.wqueue.items.len) {
            const fed = tls_client.sendAppFeed(st, conn.wqueue.items[conn.woff..]);
            if (fed == 0) break;
            conn.woff += fed;
        }
        if (conn.woff >= conn.wqueue.items.len) {
            conn.wqueue.clearRetainingCapacity();
            if (conn.wqueue.capacity > WQUEUE_CAP_MAX) {
                conn.wqueue.shrinkAndFree(gpa, 0);
            }
            conn.woff = 0;
        }
        tls_client.flush(st);
        out = tls_client.sendRecReady(st);
    }

    if (out.len > 0) armWrite(conn, l);
    if (!conn.flags.read_armed and tls_client.recvRecSpace(st).len > 0) armRead(conn, l);
}

// ── RESP2 Frame Processing & JS Settlement ───────────────────────────────────

fn processBuffer(conn: *Conn, l: *xev.Loop) void {
    conn.flags.in_process_buffer = true;
    var offset: usize = 0;
    while (offset < conn.rbuf.items.len) {
        _ = conn.parse_arena.reset(.{ .retain_with_limit = PARSE_ARENA_RETAIN });
        const outcome = resp2.parseFrame(conn.rbuf.items[offset..], conn.parse_arena.allocator()) catch {
            conn.flags.in_process_buffer = false;
            failConn(conn, "RESP2 protocol error");
            return;
        };
        switch (outcome) {
            .incomplete => break,
            .complete => |frame| {
                offset += frame.consumed;
                handleReply(conn, l, frame.value);
                if (conn.state == .dead) {
                    conn.flags.in_process_buffer = false;
                    return;
                }
            },
        }
    }

    if (offset > 0) {
        const rem = conn.rbuf.items.len - offset;
        if (rem > 0) {
            std.mem.copyForwards(u8, conn.rbuf.items[0..rem], conn.rbuf.items[offset..]);
        }
        conn.rbuf.items.len = rem;
    }

    conn.flags.in_process_buffer = false;
    if (conn.state != .dead and (conn.inflight_count > 0 or conn.state == .auth or conn.state == .select_db)) {
        armRead(conn, l);
    }
}

fn handleReply(conn: *Conn, l: *xev.Loop, val: resp2.RespValue) void {
    switch (conn.state) {
        .auth => {
            if (val == .err) {
                failConn(conn, val.err);
                return;
            }
            if (conn.pool.config.db != 0) {
                sendSelectDb(conn, l);
                return;
            }
            conn.state = .ready;
            drainWaitingToConn(conn);
        },
        .select_db => {
            if (val == .err) {
                failConn(conn, val.err);
                return;
            }
            conn.state = .ready;
            drainWaitingToConn(conn);
        },
        .ready => {
            const job = conn.inflight_head orelse return;
            const ctx = g_ctx orelse {
                _ = conn.popInflight();
                _ = pending.fetchSub(1, .acq_rel);
                conn.pool.releaseJob(job);
                return;
            };

            if (!job.is_pipeline) {
                _ = conn.popInflight();
                _ = pending.fetchSub(1, .acq_rel);
                if (val == .err) {
                    rejectJob(job, val.err);
                } else if (job.hgetall_obj and val == .array) {
                    const obj = flatArrayToObject(ctx, val.array);
                    resolveJobValue(job, obj);
                    c.freeValue(ctx, obj);
                } else {
                    const js_val = respToJs(ctx, val);
                    resolveJobValue(job, js_val);
                    c.freeValue(ctx, js_val);
                }
                conn.pool.releaseJob(job);
                drainWaitingToConn(conn);
                return;
            }

            // Pipeline job: collect expected_replies into pipeline_arr.
            if (c.isUndefined(job.pipeline_arr) != 0) {
                job.pipeline_arr = c.newArray(ctx);
            }
            const js_elem = if (val == .err)
                makeJsError(ctx, val.err)
            else
                respToJs(ctx, val);
            _ = c.setPropertyUint32(ctx, job.pipeline_arr, job.collected, js_elem);
            job.collected += 1;

            if (job.collected >= job.expected_replies) {
                _ = conn.popInflight();
                _ = pending.fetchSub(1, .acq_rel);
                resolveJobValue(job, job.pipeline_arr);
                conn.pool.releaseJob(job);
                drainWaitingToConn(conn);
            }
        },
        else => {},
    }
}

fn failConn(conn: *Conn, msg: []const u8) void {
    if (conn.state == .dead) return;
    conn.state = .dead;
    if (conn.flags.fd_open) {
        _ = std.c.close(conn.tcp.fd);
        conn.flags.fd_open = false;
    }
    while (conn.popInflight()) |job| {
        _ = pending.fetchSub(1, .acq_rel);
        rejectJob(job, msg);
        conn.pool.releaseJob(job);
    }
    // If no other live/connecting connections remain, fail waiting jobs too.
    var has_other = false;
    for (conn.pool.conns.items) |other| {
        if (other != conn and other.state != .dead) {
            has_other = true;
            break;
        }
    }
    if (!has_other) {
        conn.pool.failAllWaiting(msg);
    }
    destroyConnIfSafe(conn);
}

fn makeJsError(ctx: ?*c.Context, msg: []const u8) c.Value {
    const err_obj = c.newError(ctx);
    const msg_val = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.setPropertyStr(ctx, err_obj, "message", msg_val);
    return err_obj;
}

fn resolveJobValue(job: *Job, val: c.Value) void {
    const ctx = g_ctx orelse return;
    if (c.isUndefined(job.resolve) != 0) return;
    var args = [_]c.Value{val};
    const ret = c.call(ctx, job.resolve, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
}

fn rejectJob(job: *Job, msg: []const u8) void {
    const ctx = g_ctx orelse return;
    if (c.isUndefined(job.reject) != 0) return;
    const err_obj = makeJsError(ctx, msg);
    var args = [_]c.Value{err_obj};
    const ret = c.call(ctx, job.reject, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
    c.freeValue(ctx, err_obj);
}

fn flatArrayToObject(ctx: ?*c.Context, items: []const resp2.RespValue) c.Value {
    const obj = c.newObject(ctx);
    var i: usize = 0;
    while (i + 1 < items.len) : (i += 2) {
        const key_slice: []const u8 = switch (items[i]) {
            .bulk_string => |s| s,
            .simple_string => |s| s,
            else => continue,
        };
        const key_z = gpa.dupeSentinel(u8, key_slice, 0) catch continue;
        defer gpa.free(key_z);
        const val = respToJs(ctx, items[i + 1]);
        _ = c.setPropertyStr(ctx, obj, key_z.ptr, val);
    }
    return obj;
}

fn respToJs(ctx: ?*c.Context, val: resp2.RespValue) c.Value {
    return switch (val) {
        .simple_string => |s| c.newStringLen(ctx, s.ptr, s.len),
        .bulk_string => |s| c.newStringLen(ctx, s.ptr, s.len),
        .integer => |n| if (n >= -9007199254740991 and n <= 9007199254740991)
            c.newInt64(ctx, n)
        else
            c.newBigInt64(ctx, n),
        .null_val => c.JS_NULL,
        .err => |e| makeJsError(ctx, e),
        .array => |arr| blk: {
            const js_arr = c.newArray(ctx);
            for (arr, 0..) |elem, idx| {
                _ = c.setPropertyUint32(ctx, js_arr, @intCast(idx), respToJs(ctx, elem));
            }
            break :blk js_arr;
        },
    };
}

fn resolveHost(host: []const u8, port: u16) !std.Io.net.IpAddress {
    if (std.Io.net.IpAddress.parse(host, port)) |ip| return ip else |_| {}
    var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.posix.AF.UNSPEC;
    hints.socktype = std.posix.SOCK.STREAM;
    hints.protocol = std.posix.IPPROTO.TCP;
    var port_buf: [8]u8 = undefined;
    const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{port});
    const port_z = try gpa.dupeSentinel(u8, port_str, 0);
    defer gpa.free(port_z);
    const host_z = try gpa.dupeSentinel(u8, host, 0);
    defer gpa.free(host_z);
    var res: ?*std.c.addrinfo = null;
    const eai = std.c.getaddrinfo(host_z.ptr, port_z.ptr, &hints, &res);
    if (@backingInt(eai) != 0) return error.DnsFailure;
    defer if (res) |r| std.c.freeaddrinfo(r);
    var cur: ?*std.c.addrinfo = res;
    while (cur) |info| : (cur = info.next) {
        const sa = info.addr orelse continue;
        if (info.family == std.posix.AF.INET) {
            const sin: *const std.c.sockaddr.in = @ptrCast(@alignCast(sa));
            const bytes: [4]u8 = @bitCast(sin.addr);
            return .{ .ip4 = .{ .bytes = bytes, .port = std.mem.bigToNative(u16, sin.port) } };
        }
    }
    cur = res;
    while (cur) |info| : (cur = info.next) {
        const sa = info.addr orelse continue;
        if (info.family == std.posix.AF.INET6) {
            const sin6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(sa));
            return .{ .ip6 = .{ .bytes = sin6.addr, .port = std.mem.bigToNative(u16, sin6.port) } };
        }
    }
    return error.DnsFailure;
}

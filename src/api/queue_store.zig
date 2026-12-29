const std = @import("std");
const assert = std.debug.assert;
const sqlite_c = @import("sqlite_c");
const perm = @import("../security/permissions.zig");
const safe_open = @import("../security/safe_open.zig");
const sqlite_api = @import("sqlite.zig");

// ── TigerStyle Compile-Time Limits ───────────────────────────────────────

pub const MAX_NAME_BYTES: u32 = 128;
pub const MAX_PAYLOAD_BYTES: u32 = 1 * 1024 * 1024; // 1 MiB
pub const MAX_IDEMPOTENCY_KEY_BYTES: u32 = 128;
pub const MAX_ERROR_BYTES: u32 = 1024;
pub const MAX_RETRIES_HARD: u32 = 100;
pub const MAX_CONSUMERS_PER_QUEUE: u32 = 32;
pub const MAX_CONCURRENCY: u32 = 16;
pub const MAX_LIST_LIMIT: u32 = 1000;

pub const MIN_POLL_INTERVAL_MS: u64 = 5;
pub const MAX_POLL_INTERVAL_MS: u64 = 60_000;
pub const DEFAULT_POLL_INTERVAL_MS: u64 = 100;

pub const DEFAULT_MAX_RETRIES: u32 = 3;
pub const DEFAULT_BASE_BACKOFF_MS: u64 = 1000;
pub const MAX_BASE_BACKOFF_MS: u64 = 3_600_000;
pub const DEFAULT_MAX_BACKOFF_MS: u64 = 60_000;
pub const MAX_MAX_BACKOFF_MS: u64 = 86_400_000;

pub const MIN_VISIBILITY_TIMEOUT_MS: u64 = 100;
pub const DEFAULT_VISIBILITY_TIMEOUT_MS: u64 = 30_000;
pub const MAX_VISIBILITY_TIMEOUT_MS: u64 = 86_400_000;

comptime {
    assert(MAX_NAME_BYTES > 0);
    assert(MAX_PAYLOAD_BYTES > 0);
    assert(MAX_IDEMPOTENCY_KEY_BYTES > 0);
    assert(MAX_ERROR_BYTES > 0);
    assert(MAX_RETRIES_HARD > 0);
    assert(MAX_CONSUMERS_PER_QUEUE > 0);
    assert(MAX_CONCURRENCY > 0);
    assert(MAX_LIST_LIMIT > 0);
    assert(MIN_POLL_INTERVAL_MS <= DEFAULT_POLL_INTERVAL_MS);
    assert(DEFAULT_POLL_INTERVAL_MS <= MAX_POLL_INTERVAL_MS);
    assert(DEFAULT_MAX_RETRIES <= MAX_RETRIES_HARD);
    assert(DEFAULT_BASE_BACKOFF_MS >= 1);
    assert(DEFAULT_BASE_BACKOFF_MS <= MAX_BASE_BACKOFF_MS);
    assert(DEFAULT_MAX_BACKOFF_MS >= DEFAULT_BASE_BACKOFF_MS);
    assert(DEFAULT_MAX_BACKOFF_MS <= MAX_MAX_BACKOFF_MS);
    assert(MIN_VISIBILITY_TIMEOUT_MS <= DEFAULT_VISIBILITY_TIMEOUT_MS);
    assert(DEFAULT_VISIBILITY_TIMEOUT_MS <= MAX_VISIBILITY_TIMEOUT_MS);
}

// ── Pure Exponential Backoff ─────────────────────────────────────────────

pub fn computeBackoffMs(attempts: u32, base_ms: u64, max_ms: u64) u64 {
    assert(attempts >= 1);
    assert(base_ms >= 1);
    assert(max_ms >= base_ms);

    const shift = attempts - 1;
    const out: u64 = if (shift >= 63)
        max_ms
    else blk: {
        const mult = @as(u64, 1) << @intCast(shift);
        const prod = std.math.mul(u64, base_ms, mult) catch max_ms;
        break :blk @min(prod, max_ms);
    };
    assert(out >= base_ms);
    assert(out <= max_ms);
    return out;
}

// ── Types ────────────────────────────────────────────────────────────────

pub const JobStatus = enum {
    pending,
    running,
    completed,
    dead,

    pub fn toStr(self: JobStatus) []const u8 {
        return switch (self) {
            .pending => "pending",
            .running => "running",
            .completed => "completed",
            .dead => "dead",
        };
    }

    pub fn fromStr(s: []const u8) ?JobStatus {
        if (std.mem.eql(u8, s, "pending")) return .pending;
        if (std.mem.eql(u8, s, "running")) return .running;
        if (std.mem.eql(u8, s, "completed")) return .completed;
        if (std.mem.eql(u8, s, "dead")) return .dead;
        return null;
    }
};

pub const OpenOptions = struct {
    default_max_retries: u32 = DEFAULT_MAX_RETRIES,
    base_backoff_ms: u64 = DEFAULT_BASE_BACKOFF_MS,
    max_backoff_ms: u64 = DEFAULT_MAX_BACKOFF_MS,
    visibility_timeout_ms: u64 = DEFAULT_VISIBILITY_TIMEOUT_MS,
    poll_interval_ms: u64 = DEFAULT_POLL_INTERVAL_MS,
};

pub const EnqueueOptions = struct {
    delay_ms: i64 = 0,
    max_retries: ?u32 = null,
    priority: i32 = 0,
    idempotency_key: ?[]const u8 = null,
};

pub const JobRecord = struct {
    id: i64,
    name: []u8,
    payload: []u8,
    status: JobStatus,
    priority: i32,
    attempts: u32,
    max_retries: u32,
    run_at: i64,
    created_at: i64,
    updated_at: i64,
    last_error: ?[]u8,

    pub fn deinit(self: *JobRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.payload);
        if (self.last_error) |e| allocator.free(e);
    }
};

pub const FailOutcome = union(enum) {
    retry_at: i64,
    dead,
    not_running,
};

pub const QueueStats = struct {
    pending: u64 = 0,
    running: u64 = 0,
    completed: u64 = 0,
    dead: u64 = 0,
    total: u64 = 0,
};

// ── SQLite Helpers ───────────────────────────────────────────────────────

fn sqliteFree(p: ?*anyopaque) callconv(.c) void {
    std.c.free(p);
}

fn bindOwnedText(stmt: *sqlite_c.sqlite3_stmt, index: c_int, s: []const u8) !void {
    if (s.len == 0) {
        if (sqlite_c.sqlite3_bind_text(stmt, index, "", 0, null) != sqlite_c.SQLITE_OK) return error.BindFailed;
        return;
    }
    const raw = std.c.malloc(s.len) orelse return error.OutOfMemory;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..s.len], s);
    if (sqlite_c.sqlite3_bind_text(stmt, index, dst, @intCast(s.len), sqliteFree) != sqlite_c.SQLITE_OK) {
        return error.BindFailed;
    }
}

fn execSimple(db: *sqlite_c.sqlite3, sql: [*:0]const u8) !void {
    var err: [*c]u8 = null;
    const rc = sqlite_c.sqlite3_exec(db, sql, null, null, &err);
    if (err != null) sqlite_c.sqlite3_free(@ptrCast(err));
    if (rc != sqlite_c.SQLITE_OK) return error.SqlFailed;
}

fn colTextDupe(allocator: std.mem.Allocator, stmt: *sqlite_c.sqlite3_stmt, col: c_int) ![]u8 {
    const ptr = sqlite_c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(sqlite_c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return try allocator.alloc(u8, 0);
    return try allocator.dupe(u8, ptr[0..len]);
}

fn colTextSlice(stmt: *sqlite_c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr = sqlite_c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(sqlite_c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return "";
    return ptr[0..len];
}

const SCHEMA_SQL: [*:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS ff_queue_jobs (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  name TEXT NOT NULL,
    \\  payload TEXT NOT NULL,
    \\  status TEXT NOT NULL,
    \\  priority INTEGER NOT NULL DEFAULT 0,
    \\  attempts INTEGER NOT NULL DEFAULT 0,
    \\  max_retries INTEGER NOT NULL DEFAULT 3,
    \\  run_at INTEGER NOT NULL,
    \\  lease_until INTEGER NOT NULL DEFAULT 0,
    \\  created_at INTEGER NOT NULL,
    \\  updated_at INTEGER NOT NULL,
    \\  last_error TEXT,
    \\  idempotency_key TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_ff_queue_due
    \\  ON ff_queue_jobs (name, status, run_at, priority DESC, id ASC);
    \\CREATE INDEX IF NOT EXISTS idx_ff_queue_lease
    \\  ON ff_queue_jobs (status, lease_until);
    \\CREATE UNIQUE INDEX IF NOT EXISTS idx_ff_queue_idem
    \\  ON ff_queue_jobs (name, idempotency_key) WHERE idempotency_key IS NOT NULL;
;

// ── QueueStore ───────────────────────────────────────────────────────────

const StmtId = enum {
    select_idem,
    insert_job,
    select_expired_leases,
    update_dead_lease,
    update_retry_lease,
    select_next_due,
    update_claim,
    update_complete,
    select_fail_meta,
    update_fail_dead,
    update_fail_retry,
    select_job_by_id,
    stats_all,
    stats_by_name,
    list_dead_all,
    list_dead_by_name,
    retry_dead,
    purge_all,
    purge_by_name,
};

const STMT_COUNT = @typeInfo(StmtId).@"enum".field_names.len;

pub const QueueStore = struct {
    allocator: std.mem.Allocator,
    db: ?*sqlite_c.sqlite3,
    opts: OpenOptions,
    stmts: [STMT_COUNT]?*sqlite_c.sqlite3_stmt = @splat(null),
    closed: bool = false,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, opts: OpenOptions) !QueueStore {
        return openImpl(allocator, path, opts, false);
    }

    /// Open a pre-canonicalized absolute path without re-resolving symlinks.
    pub fn openCanon(allocator: std.mem.Allocator, canon_path: []const u8, opts: OpenOptions) !QueueStore {
        return openImpl(allocator, canon_path, opts, true);
    }

    fn openImpl(allocator: std.mem.Allocator, path: []const u8, opts: OpenOptions, already_canon: bool) !QueueStore {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        if (opts.default_max_retries > MAX_RETRIES_HARD) return error.InvalidOptions;
        if (opts.base_backoff_ms < 1 or opts.base_backoff_ms > MAX_BASE_BACKOFF_MS) return error.InvalidOptions;
        if (opts.max_backoff_ms < opts.base_backoff_ms or opts.max_backoff_ms > MAX_MAX_BACKOFF_MS) return error.InvalidOptions;
        if (opts.visibility_timeout_ms < MIN_VISIBILITY_TIMEOUT_MS or opts.visibility_timeout_ms > MAX_VISIBILITY_TIMEOUT_MS) return error.InvalidOptions;
        if (opts.poll_interval_ms < MIN_POLL_INTERVAL_MS or opts.poll_interval_ms > MAX_POLL_INTERVAL_MS) return error.InvalidOptions;

        const is_memory = std.mem.eql(u8, path, ":memory:");
        var canon_buf: [perm.max_path]u8 = undefined;
        const open_path: []const u8 = if (is_memory) path else blk: {
            const canon = if (already_canon)
                path
            else
                perm.canonicalizeInput(path, &canon_buf) catch return error.OpenFailed;
            if (canon.len == 0 or canon[0] != '/') return error.InvalidPath;
            safe_open.verifyPathNoSymlinks(canon) catch return error.OpenFailed;
            break :blk canon;
        };

        const path_z = try allocator.allocSentinel(u8, open_path.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z, open_path);

        var db_opt: ?*sqlite_c.sqlite3 = null;
        const flags = sqlite_c.SQLITE_OPEN_READWRITE | sqlite_c.SQLITE_OPEN_CREATE | sqlite_c.SQLITE_OPEN_EXRESCODE;
        const vfs_name: ?[*:0]const u8 = if (is_memory) null else sqlite_api.registerSafeVfs();
        if (sqlite_c.sqlite3_open_v2(path_z.ptr, &db_opt, flags, if (vfs_name) |v| v else null) != sqlite_c.SQLITE_OK) {
            if (db_opt) |d| _ = sqlite_c.sqlite3_close_v2(d);
            return error.OpenFailed;
        }
        const db = db_opt.?;
        errdefer _ = sqlite_c.sqlite3_close_v2(db);

        _ = sqlite_c.sqlite3_busy_timeout(db, 5000);
        try execSimple(db, "PRAGMA journal_mode=WAL;");
        try execSimple(db, "PRAGMA synchronous=NORMAL;");
        try execSimple(db, SCHEMA_SQL);

        return .{
            .allocator = allocator,
            .db = db,
            .opts = opts,
            .closed = false,
        };
    }

    pub fn close(self: *QueueStore) void {
        if (self.closed) return;
        self.closed = true;
        for (&self.stmts) |*slot| {
            if (slot.*) |stmt| {
                _ = sqlite_c.sqlite3_finalize(stmt);
                slot.* = null;
            }
        }
        if (self.db) |d| {
            _ = sqlite_c.sqlite3_close_v2(d);
            self.db = null;
        }
    }

    pub fn deinit(self: *QueueStore) void {
        self.close();
    }

    fn requireDb(self: *const QueueStore) !*sqlite_c.sqlite3 {
        if (self.closed or self.db == null) return error.StoreClosed;
        return self.db.?;
    }

    fn validateName(name: []const u8) !void {
        if (name.len == 0 or name.len > MAX_NAME_BYTES) return error.InvalidName;
    }

    fn getStmt(self: *QueueStore, id: StmtId, sql: []const u8) !*sqlite_c.sqlite3_stmt {
        const db = try self.requireDb();
        const idx = @backingInt(id);
        if (self.stmts[idx]) |stmt| {
            _ = sqlite_c.sqlite3_reset(stmt);
            _ = sqlite_c.sqlite3_clear_bindings(stmt);
            return stmt;
        }
        var stmt: ?*sqlite_c.sqlite3_stmt = null;
        if (sqlite_c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != sqlite_c.SQLITE_OK) {
            return error.PrepareFailed;
        }
        self.stmts[idx] = stmt.?;
        return stmt.?;
    }

    fn finishStmt(stmt: *sqlite_c.sqlite3_stmt) void {
        _ = sqlite_c.sqlite3_reset(stmt);
        _ = sqlite_c.sqlite3_clear_bindings(stmt);
    }

    pub fn enqueueAt(
        self: *QueueStore,
        name: []const u8,
        payload: []const u8,
        opts: EnqueueOptions,
        now_ms: i64,
    ) !i64 {
        const db = try self.requireDb();
        try validateName(name);
        if (payload.len > MAX_PAYLOAD_BYTES) return error.PayloadTooLarge;
        if (opts.delay_ms < 0) return error.InvalidDelay;
        const max_retries = opts.max_retries orelse self.opts.default_max_retries;
        if (max_retries > MAX_RETRIES_HARD) return error.InvalidRetries;
        if (opts.idempotency_key) |ik| {
            if (ik.len == 0 or ik.len > MAX_IDEMPOTENCY_KEY_BYTES) return error.InvalidIdempotencyKey;
        }

        const run_at = std.math.add(i64, now_ms, opts.delay_ms) catch std.math.maxInt(i64);

        if (opts.idempotency_key) |ik| {
            const sql_sel = "SELECT id FROM ff_queue_jobs WHERE name = ?1 AND idempotency_key = ?2 LIMIT 1";
            const sel = try self.getStmt(.select_idem, sql_sel);
            defer finishStmt(sel);
            try bindOwnedText(sel, 1, name);
            try bindOwnedText(sel, 2, ik);
            if (sqlite_c.sqlite3_step(sel) == sqlite_c.SQLITE_ROW) {
                return sqlite_c.sqlite3_column_int64(sel, 0);
            }
        }

        const sql_ins =
            \\INSERT INTO ff_queue_jobs
            \\  (name, payload, status, priority, attempts, max_retries, run_at, lease_until, created_at, updated_at, idempotency_key)
            \\VALUES (?1, ?2, 'pending', ?3, 0, ?4, ?5, 0, ?6, ?6, ?7)
        ;
        const ins = try self.getStmt(.insert_job, sql_ins);
        defer finishStmt(ins);
        try bindOwnedText(ins, 1, name);
        try bindOwnedText(ins, 2, payload);
        if (sqlite_c.sqlite3_bind_int(ins, 3, opts.priority) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(ins, 4, max_retries) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(ins, 5, run_at) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(ins, 6, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (opts.idempotency_key) |ik| {
            try bindOwnedText(ins, 7, ik);
        } else {
            if (sqlite_c.sqlite3_bind_null(ins, 7) != sqlite_c.SQLITE_OK) return error.BindFailed;
        }

        const rc = sqlite_c.sqlite3_step(ins);
        if (rc != sqlite_c.SQLITE_DONE) return error.StepFailed;
        return sqlite_c.sqlite3_last_insert_rowid(db);
    }

    pub fn reclaimExpiredLeasesAt(self: *QueueStore, name: []const u8, now_ms: i64) !u32 {
        const db = try self.requireDb();
        try validateName(name);

        const ExpiredItem = struct { id: i64, attempts: u32, max_retries: u32 };
        var expired: std.ArrayListUnmanaged(ExpiredItem) = .empty;
        defer expired.deinit(self.allocator);

        const sql_sel =
            \\SELECT id, attempts, max_retries FROM ff_queue_jobs
            \\WHERE name = ?1 AND status = 'running' AND lease_until > 0 AND lease_until <= ?2
        ;
        const sel = try self.getStmt(.select_expired_leases, sql_sel);
        defer finishStmt(sel);
        try bindOwnedText(sel, 1, name);
        if (sqlite_c.sqlite3_bind_int64(sel, 2, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;

        for (0..1_000_000) |_| {
            const rc = sqlite_c.sqlite3_step(sel);
            if (rc == sqlite_c.SQLITE_ROW) {
                const id = sqlite_c.sqlite3_column_int64(sel, 0);
                const att: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(sel, 1)));
                const mr: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(sel, 2)));
                try expired.append(self.allocator, .{ .id = id, .attempts = att, .max_retries = mr });
            } else if (rc == sqlite_c.SQLITE_DONE) {
                break;
            } else {
                return error.StepFailed;
            }
        } else return error.StepFailed;

        var reclaimed: u32 = 0;
        for (expired.items) |item| {
            if (item.attempts > item.max_retries) {
                const sql_dead =
                    \\UPDATE ff_queue_jobs
                    \\SET status = 'dead', lease_until = 0, updated_at = ?1, last_error = 'lease expired'
                    \\WHERE id = ?2 AND status = 'running'
                ;
                const upd = try self.getStmt(.update_dead_lease, sql_dead);
                defer finishStmt(upd);
                if (sqlite_c.sqlite3_bind_int64(upd, 1, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
                if (sqlite_c.sqlite3_bind_int64(upd, 2, item.id) != sqlite_c.SQLITE_OK) return error.BindFailed;
                if (sqlite_c.sqlite3_step(upd) != sqlite_c.SQLITE_DONE) return error.StepFailed;
            } else {
                const att = @max(1, item.attempts);
                const backoff = computeBackoffMs(att, self.opts.base_backoff_ms, self.opts.max_backoff_ms);
                const next_run = std.math.add(i64, now_ms, @intCast(backoff)) catch std.math.maxInt(i64);
                const sql_retry =
                    \\UPDATE ff_queue_jobs
                    \\SET status = 'pending', run_at = ?1, lease_until = 0, updated_at = ?2, last_error = 'lease expired'
                    \\WHERE id = ?3 AND status = 'running'
                ;
                const upd = try self.getStmt(.update_retry_lease, sql_retry);
                defer finishStmt(upd);
                if (sqlite_c.sqlite3_bind_int64(upd, 1, next_run) != sqlite_c.SQLITE_OK) return error.BindFailed;
                if (sqlite_c.sqlite3_bind_int64(upd, 2, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
                if (sqlite_c.sqlite3_bind_int64(upd, 3, item.id) != sqlite_c.SQLITE_OK) return error.BindFailed;
                if (sqlite_c.sqlite3_step(upd) != sqlite_c.SQLITE_DONE) return error.StepFailed;
            }
            if (sqlite_c.sqlite3_changes(db) > 0) reclaimed += 1;
        }
        return reclaimed;
    }

    pub fn claimNextAt(self: *QueueStore, allocator: std.mem.Allocator, name: []const u8, now_ms: i64) !?JobRecord {
        const db = try self.requireDb();
        try validateName(name);

        try execSimple(db, "BEGIN IMMEDIATE;");
        errdefer execSimple(db, "ROLLBACK;") catch |err| {
            std.debug.print("queue_store: rollback failed: {s}\n", .{@errorName(err)});
        };

        _ = try self.reclaimExpiredLeasesAt(name, now_ms);

        const sql_sel =
            \\SELECT id, name, payload, priority, attempts, max_retries, run_at, created_at, last_error
            \\FROM ff_queue_jobs
            \\WHERE name = ?1 AND status = 'pending' AND run_at <= ?2
            \\ORDER BY priority DESC, run_at ASC, id ASC
            \\LIMIT 1
        ;
        const sel = try self.getStmt(.select_next_due, sql_sel);
        defer finishStmt(sel);
        try bindOwnedText(sel, 1, name);
        if (sqlite_c.sqlite3_bind_int64(sel, 2, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;

        const step_rc = sqlite_c.sqlite3_step(sel);
        if (step_rc == sqlite_c.SQLITE_DONE) {
            try execSimple(db, "COMMIT;");
            return null;
        }
        if (step_rc != sqlite_c.SQLITE_ROW) return error.StepFailed;

        const id = sqlite_c.sqlite3_column_int64(sel, 0);
        const jname = try colTextDupe(allocator, sel, 1);
        errdefer allocator.free(jname);
        const payload = try colTextDupe(allocator, sel, 2);
        errdefer allocator.free(payload);
        const priority: i32 = @intCast(sqlite_c.sqlite3_column_int(sel, 3));
        const attempts: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(sel, 4)));
        const max_retries: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(sel, 5)));
        const run_at = sqlite_c.sqlite3_column_int64(sel, 6);
        const created_at = sqlite_c.sqlite3_column_int64(sel, 7);
        const last_error: ?[]u8 = if (sqlite_c.sqlite3_column_type(sel, 8) == sqlite_c.SQLITE_NULL)
            null
        else
            try colTextDupe(allocator, sel, 8);
        errdefer if (last_error) |e| allocator.free(e);

        const lease_until = std.math.add(i64, now_ms, @intCast(self.opts.visibility_timeout_ms)) catch std.math.maxInt(i64);
        const sql_upd =
            \\UPDATE ff_queue_jobs
            \\SET status = 'running', attempts = attempts + 1, lease_until = ?1, updated_at = ?2
            \\WHERE id = ?3 AND status = 'pending'
        ;
        const upd = try self.getStmt(.update_claim, sql_upd);
        defer finishStmt(upd);
        if (sqlite_c.sqlite3_bind_int64(upd, 1, lease_until) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(upd, 2, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(upd, 3, id) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_step(upd) != sqlite_c.SQLITE_DONE) return error.StepFailed;

        try execSimple(db, "COMMIT;");

        return .{
            .id = id,
            .name = jname,
            .payload = payload,
            .status = .running,
            .priority = priority,
            .attempts = attempts + 1,
            .max_retries = max_retries,
            .run_at = run_at,
            .created_at = created_at,
            .updated_at = now_ms,
            .last_error = last_error,
        };
    }

    pub fn completeAt(self: *QueueStore, job_id: i64, now_ms: i64) !bool {
        const db = try self.requireDb();
        const sql =
            \\UPDATE ff_queue_jobs
            \\SET status = 'completed', lease_until = 0, updated_at = ?1
            \\WHERE id = ?2 AND status = 'running'
        ;
        const stmt = try self.getStmt(.update_complete, sql);
        defer finishStmt(stmt);
        if (sqlite_c.sqlite3_bind_int64(stmt, 1, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(stmt, 2, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_step(stmt) != sqlite_c.SQLITE_DONE) return error.StepFailed;
        return sqlite_c.sqlite3_changes(db) > 0;
    }

    pub fn failAt(self: *QueueStore, job_id: i64, err_msg: []const u8, now_ms: i64) !FailOutcome {
        _ = try self.requireDb();
        const truncated_err = if (err_msg.len > MAX_ERROR_BYTES) err_msg[0..MAX_ERROR_BYTES] else err_msg;

        const sql_sel = "SELECT attempts, max_retries FROM ff_queue_jobs WHERE id = ?1 AND status = 'running'";
        const sel = try self.getStmt(.select_fail_meta, sql_sel);
        defer finishStmt(sel);
        if (sqlite_c.sqlite3_bind_int64(sel, 1, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;

        const rc = sqlite_c.sqlite3_step(sel);
        if (rc == sqlite_c.SQLITE_DONE) return .not_running;
        if (rc != sqlite_c.SQLITE_ROW) return error.StepFailed;

        const attempts: u32 = @intCast(@max(1, sqlite_c.sqlite3_column_int64(sel, 0)));
        const max_retries: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(sel, 1)));

        if (attempts > max_retries) {
            const sql_dead =
                \\UPDATE ff_queue_jobs
                \\SET status = 'dead', lease_until = 0, updated_at = ?1, last_error = ?2
                \\WHERE id = ?3 AND status = 'running'
            ;
            const upd = try self.getStmt(.update_fail_dead, sql_dead);
            defer finishStmt(upd);
            if (sqlite_c.sqlite3_bind_int64(upd, 1, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
            try bindOwnedText(upd, 2, truncated_err);
            if (sqlite_c.sqlite3_bind_int64(upd, 3, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;
            if (sqlite_c.sqlite3_step(upd) != sqlite_c.SQLITE_DONE) return error.StepFailed;
            return .dead;
        }

        const backoff = computeBackoffMs(attempts, self.opts.base_backoff_ms, self.opts.max_backoff_ms);
        const next_run = std.math.add(i64, now_ms, @intCast(backoff)) catch std.math.maxInt(i64);
        const sql_retry =
            \\UPDATE ff_queue_jobs
            \\SET status = 'pending', run_at = ?1, lease_until = 0, updated_at = ?2, last_error = ?3
            \\WHERE id = ?4 AND status = 'running'
        ;
        const upd = try self.getStmt(.update_fail_retry, sql_retry);
        defer finishStmt(upd);
        if (sqlite_c.sqlite3_bind_int64(upd, 1, next_run) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(upd, 2, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
        try bindOwnedText(upd, 3, truncated_err);
        if (sqlite_c.sqlite3_bind_int64(upd, 4, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_step(upd) != sqlite_c.SQLITE_DONE) return error.StepFailed;
        return .{ .retry_at = next_run };
    }

    fn rowToJobRecord(allocator: std.mem.Allocator, stmt: *sqlite_c.sqlite3_stmt) !JobRecord {
        const id = sqlite_c.sqlite3_column_int64(stmt, 0);
        const name = try colTextDupe(allocator, stmt, 1);
        errdefer allocator.free(name);
        const payload = try colTextDupe(allocator, stmt, 2);
        errdefer allocator.free(payload);
        const status_str = colTextSlice(stmt, 3);
        const status = JobStatus.fromStr(status_str) orelse .pending;
        const priority: i32 = @intCast(sqlite_c.sqlite3_column_int(stmt, 4));
        const attempts: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(stmt, 5)));
        const max_retries: u32 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(stmt, 6)));
        const run_at = sqlite_c.sqlite3_column_int64(stmt, 7);
        const created_at = sqlite_c.sqlite3_column_int64(stmt, 8);
        const updated_at = sqlite_c.sqlite3_column_int64(stmt, 9);
        const last_error: ?[]u8 = if (sqlite_c.sqlite3_column_type(stmt, 10) == sqlite_c.SQLITE_NULL)
            null
        else
            try colTextDupe(allocator, stmt, 10);

        return .{
            .id = id,
            .name = name,
            .payload = payload,
            .status = status,
            .priority = priority,
            .attempts = attempts,
            .max_retries = max_retries,
            .run_at = run_at,
            .created_at = created_at,
            .updated_at = updated_at,
            .last_error = last_error,
        };
    }

    pub fn getJob(self: *QueueStore, allocator: std.mem.Allocator, job_id: i64) !?JobRecord {
        _ = try self.requireDb();
        const sql =
            \\SELECT id, name, payload, status, priority, attempts, max_retries, run_at, created_at, updated_at, last_error
            \\FROM ff_queue_jobs WHERE id = ?1
        ;
        const stmt = try self.getStmt(.select_job_by_id, sql);
        defer finishStmt(stmt);
        if (sqlite_c.sqlite3_bind_int64(stmt, 1, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;

        const rc = sqlite_c.sqlite3_step(stmt);
        if (rc == sqlite_c.SQLITE_DONE) return null;
        if (rc != sqlite_c.SQLITE_ROW) return error.StepFailed;
        return try rowToJobRecord(allocator, stmt);
    }

    pub fn stats(self: *QueueStore, name: ?[]const u8) !QueueStats {
        _ = try self.requireDb();
        if (name) |n| try validateName(n);

        const stmt = if (name != null)
            try self.getStmt(.stats_by_name, "SELECT status, COUNT(*) FROM ff_queue_jobs WHERE name = ?1 GROUP BY status")
        else
            try self.getStmt(.stats_all, "SELECT status, COUNT(*) FROM ff_queue_jobs GROUP BY status");
        defer finishStmt(stmt);
        if (name) |n| try bindOwnedText(stmt, 1, n);

        var st = QueueStats{};
        for (0..64) |_| {
            const rc = sqlite_c.sqlite3_step(stmt);
            if (rc == sqlite_c.SQLITE_ROW) {
                const s = colTextSlice(stmt, 0);
                const cnt: u64 = @intCast(@max(0, sqlite_c.sqlite3_column_int64(stmt, 1)));
                if (JobStatus.fromStr(s)) |st_enum| {
                    switch (st_enum) {
                        .pending => st.pending = cnt,
                        .running => st.running = cnt,
                        .completed => st.completed = cnt,
                        .dead => st.dead = cnt,
                    }
                    st.total += cnt;
                }
            } else if (rc == sqlite_c.SQLITE_DONE) {
                break;
            } else {
                return error.StepFailed;
            }
        } else return error.StepFailed;
        return st;
    }

    pub fn listDead(self: *QueueStore, allocator: std.mem.Allocator, name: ?[]const u8, limit: u32) ![]JobRecord {
        _ = try self.requireDb();
        if (name) |n| try validateName(n);
        const cap = @min(limit, MAX_LIST_LIMIT);
        if (cap == 0) return try allocator.alloc(JobRecord, 0);

        const stmt = if (name != null)
            try self.getStmt(.list_dead_by_name,
                \\SELECT id, name, payload, status, priority, attempts, max_retries, run_at, created_at, updated_at, last_error
                \\FROM ff_queue_jobs WHERE status = 'dead' AND name = ?1 ORDER BY updated_at DESC, id DESC LIMIT ?2
            )
        else
            try self.getStmt(.list_dead_all,
                \\SELECT id, name, payload, status, priority, attempts, max_retries, run_at, created_at, updated_at, last_error
                \\FROM ff_queue_jobs WHERE status = 'dead' ORDER BY updated_at DESC, id DESC LIMIT ?1
            );
        defer finishStmt(stmt);
        if (name) |n| {
            try bindOwnedText(stmt, 1, n);
            if (sqlite_c.sqlite3_bind_int64(stmt, 2, cap) != sqlite_c.SQLITE_OK) return error.BindFailed;
        } else {
            if (sqlite_c.sqlite3_bind_int64(stmt, 1, cap) != sqlite_c.SQLITE_OK) return error.BindFailed;
        }

        var list: std.ArrayListUnmanaged(JobRecord) = .empty;
        errdefer {
            for (list.items) |*item| item.deinit(allocator);
            list.deinit(allocator);
        }

        for (0..1_000_000) |_| {
            const rc = sqlite_c.sqlite3_step(stmt);
            if (rc == sqlite_c.SQLITE_ROW) {
                var rec = try rowToJobRecord(allocator, stmt);
                errdefer rec.deinit(allocator);
                try list.append(allocator, rec);
            } else if (rc == sqlite_c.SQLITE_DONE) {
                break;
            } else {
                return error.StepFailed;
            }
        } else return error.StepFailed;
        return try list.toOwnedSlice(allocator);
    }

    pub fn freeJobs(allocator: std.mem.Allocator, jobs: []JobRecord) void {
        for (jobs) |*j| j.deinit(allocator);
        allocator.free(jobs);
    }

    pub fn retryDeadAt(self: *QueueStore, job_id: i64, now_ms: i64) !bool {
        const db = try self.requireDb();
        const sql =
            \\UPDATE ff_queue_jobs
            \\SET status = 'pending', attempts = 0, run_at = ?1, lease_until = 0, updated_at = ?1, last_error = NULL
            \\WHERE id = ?2 AND status = 'dead'
        ;
        const stmt = try self.getStmt(.retry_dead, sql);
        defer finishStmt(stmt);
        if (sqlite_c.sqlite3_bind_int64(stmt, 1, now_ms) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_bind_int64(stmt, 2, job_id) != sqlite_c.SQLITE_OK) return error.BindFailed;
        if (sqlite_c.sqlite3_step(stmt) != sqlite_c.SQLITE_DONE) return error.StepFailed;
        return sqlite_c.sqlite3_changes(db) > 0;
    }

    pub fn purge(self: *QueueStore, status: JobStatus, name: ?[]const u8) !u64 {
        const db = try self.requireDb();
        if (name) |n| try validateName(n);

        const stmt = if (name != null)
            try self.getStmt(.purge_by_name, "DELETE FROM ff_queue_jobs WHERE status = ?1 AND name = ?2")
        else
            try self.getStmt(.purge_all, "DELETE FROM ff_queue_jobs WHERE status = ?1");
        defer finishStmt(stmt);
        try bindOwnedText(stmt, 1, status.toStr());
        if (name) |n| try bindOwnedText(stmt, 2, n);
        if (sqlite_c.sqlite3_step(stmt) != sqlite_c.SQLITE_DONE) return error.StepFailed;
        return @intCast(@max(0, sqlite_c.sqlite3_changes(db)));
    }
};

// ── Unit Tests ───────────────────────────────────────────────────────────

test "queue_store: computeBackoffMs exponential and capped" {
    try std.testing.expectEqual(@as(u64, 100), computeBackoffMs(1, 100, 1000));
    try std.testing.expectEqual(@as(u64, 200), computeBackoffMs(2, 100, 1000));
    try std.testing.expectEqual(@as(u64, 400), computeBackoffMs(3, 100, 1000));
    try std.testing.expectEqual(@as(u64, 800), computeBackoffMs(4, 100, 1000));
    try std.testing.expectEqual(@as(u64, 1000), computeBackoffMs(5, 100, 1000));
    try std.testing.expectEqual(@as(u64, 1000), computeBackoffMs(100, 100, 1000));
}

test "queue_store: enqueue, delay, priority, idempotency, retries, DLQ, and lease expiry" {
    var store = try QueueStore.open(std.testing.allocator, ":memory:", .{
        .default_max_retries = 2,
        .base_backoff_ms = 50,
        .max_backoff_ms = 200,
        .visibility_timeout_ms = 500,
    });
    defer store.deinit();

    // Idempotency key deduplicates.
    const id1 = try store.enqueueAt("email", "{\"to\":\"a\"}", .{ .priority = 1, .idempotency_key = "k1" }, 1000);
    const id1_dup = try store.enqueueAt("email", "{\"to\":\"a\"}", .{ .priority = 1, .idempotency_key = "k1" }, 1000);
    try std.testing.expectEqual(id1, id1_dup);

    // Higher priority job claimed first.
    const id2 = try store.enqueueAt("email", "{\"to\":\"b\"}", .{ .priority = 10 }, 1000);
    const id3 = try store.enqueueAt("email", "{\"to\":\"c\"}", .{ .delay_ms = 200 }, 1000);

    var j1 = (try store.claimNextAt(std.testing.allocator, "email", 1000)).?;
    defer j1.deinit(std.testing.allocator);
    try std.testing.expectEqual(id2, j1.id);
    try std.testing.expect(try store.completeAt(j1.id, 1010));

    // Fail id1 three times (attempts 1, 2 -> retry; attempt 3 > max_retries=2 -> dead).
    var a1 = (try store.claimNextAt(std.testing.allocator, "email", 1010)).?;
    defer a1.deinit(std.testing.allocator);
    try std.testing.expectEqual(id1, a1.id);
    const f1 = try store.failAt(a1.id, "err1", 1010);
    try std.testing.expectEqual(@as(i64, 1060), f1.retry_at); // 1010 + 50

    // Delayed job id3 not due at 1050, due at 1200.
    try std.testing.expect((try store.claimNextAt(std.testing.allocator, "email", 1050)) == null);

    var a2 = (try store.claimNextAt(std.testing.allocator, "email", 1060)).?;
    defer a2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), a2.attempts);
    const f2 = try store.failAt(a2.id, "err2", 1060);
    try std.testing.expectEqual(@as(i64, 1160), f2.retry_at); // 1060 + 100

    var a3 = (try store.claimNextAt(std.testing.allocator, "email", 1160)).?;
    defer a3.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), a3.attempts);
    const f3 = try store.failAt(a3.id, "fatal", 1160);
    try std.testing.expect(f3 == .dead);

    const dead = try store.listDead(std.testing.allocator, "email", 10);
    defer QueueStore.freeJobs(std.testing.allocator, dead);
    try std.testing.expectEqual(@as(usize, 1), dead.len);
    try std.testing.expectEqualStrings("fatal", dead[0].last_error.?);

    // Retry dead job.
    try std.testing.expect(try store.retryDeadAt(id1, 1170));
    var r1 = (try store.claimNextAt(std.testing.allocator, "email", 1170)).?;
    defer r1.deinit(std.testing.allocator);
    try std.testing.expectEqual(id1, r1.id);
    try std.testing.expectEqual(@as(u32, 1), r1.attempts);

    // Lease expiry on r1 at 1170 + 500 = 1670 moves it back to pending.
    // Meanwhile id3 is due at 1200.
    var j3 = (try store.claimNextAt(std.testing.allocator, "email", 1200)).?;
    defer j3.deinit(std.testing.allocator);
    try std.testing.expectEqual(id3, j3.id);
    try std.testing.expect(try store.completeAt(j3.id, 1210));

    // At 1700, r1's lease (1670) has expired and is reclaimed, then retry_at = 1700 + 50 = 1750.
    try std.testing.expect((try store.claimNextAt(std.testing.allocator, "email", 1700)) == null);
    var r1_again = (try store.claimNextAt(std.testing.allocator, "email", 1750)).?;
    defer r1_again.deinit(std.testing.allocator);
    try std.testing.expectEqual(id1, r1_again.id);
    try std.testing.expect(try store.completeAt(r1_again.id, 1760));

    const st = try store.stats("email");
    try std.testing.expectEqual(@as(u64, 3), st.completed);
    try std.testing.expectEqual(@as(u64, 0), st.dead);

    const purged = try store.purge(.completed, "email");
    try std.testing.expectEqual(@as(u64, 3), purged);
}

test "queue_store: on-disk SQLite persistence across reopen" {
    const path = "/tmp/ff-queue-unit-test.db";
    var path_z: [path.len + 1]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    _ = std.c.unlink(@ptrCast(&path_z));
    defer _ = std.c.unlink(@ptrCast(&path_z));

    var job_id: i64 = 0;
    {
        var store = try QueueStore.open(std.testing.allocator, path, .{});
        defer store.deinit();
        job_id = try store.enqueueAt("work", "{\"x\":99}", .{}, 5000);
    }
    {
        var store = try QueueStore.open(std.testing.allocator, path, .{});
        defer store.deinit();
        var job = (try store.claimNextAt(std.testing.allocator, "work", 5000)).?;
        defer job.deinit(std.testing.allocator);
        try std.testing.expectEqual(job_id, job.id);
        try std.testing.expectEqualStrings("{\"x\":99}", job.payload);
    }
}

test "queue_store: validation, lease-to-dead, global stats/listDead, and closed errors" {
    try std.testing.expectError(error.InvalidPath, QueueStore.open(std.testing.allocator, "", .{}));
    try std.testing.expectError(error.InvalidOptions, QueueStore.open(std.testing.allocator, ":memory:", .{ .default_max_retries = 101 }));
    try std.testing.expectError(error.InvalidOptions, QueueStore.open(std.testing.allocator, ":memory:", .{ .poll_interval_ms = 1 }));
    try std.testing.expectError(error.OpenFailed, QueueStore.open(std.testing.allocator, "/nonexistent_dir_xyz/q.db", .{}));

    var store = try QueueStore.open(std.testing.allocator, ":memory:", .{
        .default_max_retries = 0,
        .visibility_timeout_ms = 100,
    });
    defer store.deinit();

    try std.testing.expectError(error.InvalidName, store.enqueueAt("", "{}", .{}, 100));
    try std.testing.expectError(error.InvalidDelay, store.enqueueAt("q", "{}", .{ .delay_ms = -1 }, 100));
    try std.testing.expectError(error.InvalidRetries, store.enqueueAt("q", "{}", .{ .max_retries = 101 }, 100));
    try std.testing.expectError(error.InvalidIdempotencyKey, store.enqueueAt("q", "{}", .{ .idempotency_key = "" }, 100));

    const id1 = try store.enqueueAt("q1", "{\"a\":1}", .{}, 100);
    const id2 = try store.enqueueAt("q2", "{\"a\":2}", .{}, 100);
    try std.testing.expect((try store.getJob(std.testing.allocator, 99999)) == null);

    var g1 = (try store.getJob(std.testing.allocator, id1)).?;
    defer g1.deinit(std.testing.allocator);
    try std.testing.expect(g1.last_error == null);

    // Claim id1 (attempts=1 > max_retries=0), then let lease expire -> dead.
    var c1 = (try store.claimNextAt(std.testing.allocator, "q1", 100)).?;
    c1.deinit(std.testing.allocator);
    try std.testing.expect((try store.claimNextAt(std.testing.allocator, "q1", 250)) == null);

    var g1_dead = (try store.getJob(std.testing.allocator, id1)).?;
    defer g1_dead.deinit(std.testing.allocator);
    try std.testing.expectEqual(JobStatus.dead, g1_dead.status);
    try std.testing.expectEqualStrings("lease expired", g1_dead.last_error.?);

    // Global stats, listDead(null), listDead(limit=0), purge(.dead, null).
    const st_all = try store.stats(null);
    try std.testing.expectEqual(@as(u64, 1), st_all.dead);
    try std.testing.expectEqual(@as(u64, 1), st_all.pending);

    const d_zero = try store.listDead(std.testing.allocator, "q1", 0);
    QueueStore.freeJobs(std.testing.allocator, d_zero);
    const d_all = try store.listDead(std.testing.allocator, null, 10);
    defer QueueStore.freeJobs(std.testing.allocator, d_all);
    try std.testing.expectEqual(@as(usize, 1), d_all.len);

    try std.testing.expect(!(try store.completeAt(id2, 300)));
    try std.testing.expect((try store.failAt(id2, "x", 300)) == .not_running);
    try std.testing.expect(!(try store.retryDeadAt(id2, 300)));
    try std.testing.expectEqual(@as(u64, 1), try store.purge(.dead, null));

    store.close();
    store.close();
    try std.testing.expectError(error.StoreClosed, store.enqueueAt("q1", "{}", .{}, 300));
    try std.testing.expectError(error.StoreClosed, store.claimNextAt(std.testing.allocator, "q1", 300));
    try std.testing.expectError(error.StoreClosed, store.completeAt(id1, 300));
    try std.testing.expectError(error.StoreClosed, store.failAt(id1, "x", 300));
    try std.testing.expectError(error.StoreClosed, store.getJob(std.testing.allocator, id1));
    try std.testing.expectError(error.StoreClosed, store.stats(null));
    try std.testing.expectError(error.StoreClosed, store.listDead(std.testing.allocator, null, 10));
    try std.testing.expectError(error.StoreClosed, store.retryDeadAt(id1, 300));
    try std.testing.expectError(error.StoreClosed, store.purge(.completed, null));
}

test "queue_store: empty payload bind and FailingAllocator cleanup" {
    var store = try QueueStore.open(std.testing.allocator, ":memory:", .{});
    defer store.close();
    const id = try store.enqueueAt("empty", "", .{}, 100);
    try std.testing.expect(id > 0);
    var claimed = (try store.claimNextAt(std.testing.allocator, "empty", 100)).?;
    defer claimed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", claimed.payload);
    _ = try store.failAt(id, "", 101);
    _ = try store.enqueueAt("failq", "{\"a\":1}", .{ .max_retries = 0 }, 102);
    const id2 = try store.enqueueAt("failq2", "{\"b\":2}", .{ .max_retries = 0 }, 102);
    var c2 = (try store.claimNextAt(std.testing.allocator, "failq2", 102)).?;
    defer c2.deinit(std.testing.allocator);
    _ = try store.failAt(id2, "err-msg", 103);

    for (0..12) |fail_idx| {
        var fa_state = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        const fa = fa_state.allocator();
        if (store.getJob(fa, id2)) |j_opt| {
            if (j_opt) |j_val| {
                var j = j_val;
                j.deinit(fa);
            }
        } else |_| {}
        if (store.listDead(fa, null, 10)) |jobs| {
            QueueStore.freeJobs(fa, jobs);
        } else |_| {}
        if (store.claimNextAt(fa, "failq", 110)) |j_opt| {
            if (j_opt) |j_val| {
                var j = j_val;
                j.deinit(fa);
            }
        } else |_| {}
    }
}

test "queue_store: openCanon rejects symlink without re-resolving" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const base = "/tmp/ff_queue_canon_symlink_test";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var canon_base_buf: [perm.max_path]u8 = undefined;
    const canon_base = try perm.canonicalizeInput(base, &canon_base_buf);
    const target_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/target.qdb", .{canon_base});
    defer std.testing.allocator.free(target_path);
    const link_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/link.qdb", .{canon_base});
    defer std.testing.allocator.free(link_path);

    {
        var real_store = try QueueStore.openCanon(std.testing.allocator, target_path, .{});
        real_store.close();
    }
    try std.Io.Dir.cwd().symLink(io, target_path, link_path, .{});
    try std.testing.expectError(error.OpenFailed, QueueStore.openCanon(std.testing.allocator, link_path, .{}));
}

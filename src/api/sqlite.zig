const std = @import("std");
const c = @import("../c.zig").c;
const sqlite_c = @import("sqlite_c");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");
const safe_open = @import("../security/safe_open.zig");

// ── Symlink-rejecting SQLite VFS wrapper ─────────────────────────
// Rejects symlinks on main DB and sibling -wal/-shm/-journal paths before
// delegating to the default OS VFS.
pub const SAFE_VFS_NAME: [*:0]const u8 = "ff_safe_vfs";
var safe_vfs_mu: std.atomic.Mutex = .unlocked;
var safe_vfs_ready: bool = false;
var safe_vfs: sqlite_c.sqlite3_vfs = undefined;

fn baseVfsOf(vfs: [*c]sqlite_c.sqlite3_vfs) ?*sqlite_c.sqlite3_vfs {
    const p = vfs[0].pAppData orelse return null;
    return @ptrCast(@alignCast(p));
}

fn checkVfsPath(z_name: [*c]const u8) bool {
    if (z_name == null or z_name[0] == 0) return true;
    const name = std.mem.span(z_name);
    if (name.len == 0 or name[0] != '/') return true;
    safe_open.verifyPathNoSymlinks(name) catch return false;
    return true;
}

fn safeVfsOpen(
    vfs: [*c]sqlite_c.sqlite3_vfs,
    z_name: sqlite_c.sqlite3_filename,
    file: [*c]sqlite_c.sqlite3_file,
    flags: c_int,
    p_out_flags: [*c]c_int,
) callconv(.c) c_int {
    const base = baseVfsOf(vfs) orelse return sqlite_c.SQLITE_CANTOPEN;
    if (!checkVfsPath(z_name)) return sqlite_c.SQLITE_CANTOPEN;
    const open_fn = base.xOpen orelse return sqlite_c.SQLITE_CANTOPEN;
    return open_fn(base, z_name, file, flags, p_out_flags);
}

fn safeVfsDelete(
    vfs: [*c]sqlite_c.sqlite3_vfs,
    z_name: [*c]const u8,
    sync_dir: c_int,
) callconv(.c) c_int {
    const base = baseVfsOf(vfs) orelse return sqlite_c.SQLITE_IOERR_DELETE;
    if (!checkVfsPath(z_name)) return sqlite_c.SQLITE_IOERR_DELETE;
    const del_fn = base.xDelete orelse return sqlite_c.SQLITE_IOERR_DELETE;
    return del_fn(base, z_name, sync_dir);
}

fn safeVfsAccess(
    vfs: [*c]sqlite_c.sqlite3_vfs,
    z_name: [*c]const u8,
    flags: c_int,
    p_res_out: [*c]c_int,
) callconv(.c) c_int {
    const base = baseVfsOf(vfs) orelse return sqlite_c.SQLITE_IOERR_ACCESS;
    if (!checkVfsPath(z_name)) {
        if (p_res_out != null) p_res_out.* = 0;
        return sqlite_c.SQLITE_OK;
    }
    const acc_fn = base.xAccess orelse return sqlite_c.SQLITE_IOERR_ACCESS;
    return acc_fn(base, z_name, flags, p_res_out);
}

fn safeVfsFullPathname(
    vfs: [*c]sqlite_c.sqlite3_vfs,
    z_name: [*c]const u8,
    n_out: c_int,
    z_out: [*c]u8,
) callconv(.c) c_int {
    const base = baseVfsOf(vfs) orelse return sqlite_c.SQLITE_CANTOPEN;
    if (!checkVfsPath(z_name)) return sqlite_c.SQLITE_CANTOPEN;
    const fp_fn = base.xFullPathname orelse return sqlite_c.SQLITE_CANTOPEN;
    const rc = fp_fn(base, z_name, n_out, z_out);
    if (rc == sqlite_c.SQLITE_OK and z_out != null) {
        if (!checkVfsPath(z_out)) return sqlite_c.SQLITE_CANTOPEN;
    }
    return rc;
}

pub fn registerSafeVfs() ?[*:0]const u8 {
    while (!safe_vfs_mu.tryLock()) std.atomic.spinLoopHint();
    defer safe_vfs_mu.unlock();
    if (safe_vfs_ready) return SAFE_VFS_NAME;
    const base = sqlite_c.sqlite3_vfs_find(null) orelse return null;
    safe_vfs = base.*;
    safe_vfs.zName = SAFE_VFS_NAME;
    safe_vfs.pAppData = @ptrCast(base);
    safe_vfs.pNext = null;
    safe_vfs.xOpen = safeVfsOpen;
    safe_vfs.xDelete = safeVfsDelete;
    safe_vfs.xAccess = safeVfsAccess;
    safe_vfs.xFullPathname = safeVfsFullPathname;
    if (sqlite_c.sqlite3_vfs_register(&safe_vfs, 0) != sqlite_c.SQLITE_OK) return null;
    safe_vfs_ready = true;
    return SAFE_VFS_NAME;
}

const gpa = std.heap.smp_allocator;

var db_class_id: c.ClassID = 0;
var stmt_class_id: c.ClassID = 0;

fn sqliteFree(p: ?*anyopaque) callconv(.c) void {
    std.c.free(p);
}

fn bindOwnedText(stmt: *sqlite_c.sqlite3_stmt, index: c_int, ptr: [*]const u8, len: usize) !void {
    if (len == 0) {
        if (sqlite_c.sqlite3_bind_text(stmt, index, "", 0, null) != sqlite_c.SQLITE_OK) return error.BindFailed;
        return;
    }
    const raw = std.c.malloc(len) orelse return error.BindFailed;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..len], ptr[0..len]);
    if (sqlite_c.sqlite3_bind_text(stmt, index, dst, @intCast(len), sqliteFree) != sqlite_c.SQLITE_OK) {
        return error.BindFailed;
    }
}

fn bindOwnedBlob(stmt: *sqlite_c.sqlite3_stmt, index: c_int, ptr: [*]const u8, len: usize) !void {
    if (len == 0) {
        if (sqlite_c.sqlite3_bind_blob(stmt, index, "", 0, null) != sqlite_c.SQLITE_OK) return error.BindFailed;
        return;
    }
    const raw = std.c.malloc(len) orelse return error.BindFailed;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..len], ptr[0..len]);
    if (sqlite_c.sqlite3_bind_blob(stmt, index, raw, @intCast(len), sqliteFree) != sqlite_c.SQLITE_OK) {
        return error.BindFailed;
    }
}

// ── Helpers ──────────────────────────────────────────────────────

fn throwErr(ctx: ?*c.Context, msg: []const u8) void {
    const msg_val = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.throw(ctx, msg_val);
}

fn throwSqliteErr(ctx: ?*c.Context, db: ?*sqlite_c.sqlite3) void {
    const err_msg = sqlite_c.sqlite3_errmsg(db);
    if (err_msg != null) {
        const len = std.mem.span(err_msg).len;
        throwErr(ctx, err_msg[0..len]);
    } else {
        throwErr(ctx, "sqlite3 error");
    }
}

fn getDbOpaque(ctx: ?*c.Context, this_val: c.Value) ?*Db {
    const ptr = c.getOpaque2(ctx, this_val, db_class_id) orelse return null;
    const db: *Db = @ptrCast(@alignCast(ptr));
    if (db.closed) return null;
    return db;
}

// ── B2a: prepared-statement cache ─────────────────────────────────
// Repeat identical SQL reuses the prepared statement (reset + clear
// bindings) instead of prepare/finalize per call. FIFO eviction at CAP;
// a schema change (SQLITE_SCHEMA on step) evicts the stale entry so the
// next call reprepares. Per-Db map: statements are bound to their
// connection, so the cache lives on the Db wrapper (opaque), not global.
const STMT_CACHE_CAP: usize = 64;
const MAX_BIND_PARAMS: i32 = 32_766;
const STACK_BIND_PARAMS: usize = 16;
const SQLITE_SCHEMA: c_int = 17; // sqlite3.h; local so no binding dependency

const CachedStmt = struct {
    stmt: *sqlite_c.sqlite3_stmt,
    in_use: bool = false,
};

const Db = struct {
    handle: *sqlite_c.sqlite3,
    // Zig 0.16: managed hash maps are gone — unmanaged only (like ArrayList).
    cache: std.StringArrayHashMapUnmanaged(CachedStmt),
    active_ops: u32 = 0,
    closed: bool = false,
    is_memory: bool = true,
    canon_buf: [perm.max_path]u8 = undefined,
    canon_len: usize = 0,

    fn init(handle: *sqlite_c.sqlite3, canon_path: ?[]const u8) Db {
        var d: Db = .{ .handle = handle, .cache = .{}, .is_memory = canon_path == null };
        if (canon_path) |p| {
            const n = @min(p.len, d.canon_buf.len);
            @memcpy(d.canon_buf[0..n], p[0..n]);
            d.canon_len = n;
        }
        return d;
    }

    fn canonPath(self: *const Db) []const u8 {
        return self.canon_buf[0..self.canon_len];
    }

    fn enter(self: *Db) void {
        self.active_ops += 1;
    }

    fn leave(self: *Db) void {
        std.debug.assert(self.active_ops > 0);
        self.active_ops -= 1;
        if (self.active_ops == 0 and self.closed) destroyDb(self);
    }

    fn lookup(self: *Db, sql: []const u8) ?*sqlite_c.sqlite3_stmt {
        if (self.cache.getPtr(sql)) |entry| {
            // Do not alias/reset an active outer statement on recursive queries.
            if (entry.in_use) return null;
            entry.in_use = true;
            _ = sqlite_c.sqlite3_reset(entry.stmt);
            _ = sqlite_c.sqlite3_clear_bindings(entry.stmt);
            return entry.stmt;
        }
        return null;
    }

    fn insert(self: *Db, sql: []const u8, stmt: *sqlite_c.sqlite3_stmt) void {
        if (self.cache.contains(sql)) return; // Leave recursive duplicate uncached.
        if (self.cache.count() >= STMT_CACHE_CAP) {
            var evict_idx: ?usize = null;
            for (self.cache.values(), 0..) |entry, i| {
                if (!entry.in_use) {
                    evict_idx = i;
                    break;
                }
            }
            const idx = evict_idx orelse return; // All cached statements active: leave uncached.
            const old = self.cache.values()[idx];
            std.debug.assert(!old.in_use);
            const old_key = self.cache.keys()[idx];
            _ = sqlite_c.sqlite3_finalize(old.stmt);
            gpa.free(old_key);
            self.cache.orderedRemoveAt(idx);
        }
        const key = gpa.dupe(u8, sql) catch return; // OOM: leave stmt uncached
        self.cache.put(gpa, key, .{ .stmt = stmt, .in_use = true }) catch gpa.free(key);
    }

    fn containsVacuumInto(sql: []const u8) bool {
        // Case-insensitive token scan for `VACUUM ... INTO` (blocks `VACUUM INTO 'path'`).
        var i: usize = 0;
        var saw_vacuum = false;
        while (i < sql.len) {
            while (i < sql.len and !std.ascii.isAlphabetic(sql[i]) and sql[i] != '_') : (i += 1) {}
            const start = i;
            while (i < sql.len and (std.ascii.isAlphabetic(sql[i]) or sql[i] == '_')) : (i += 1) {}
            if (i > start) {
                const tok = sql[start..i];
                if (std.ascii.eqlIgnoreCase(tok, "vacuum")) {
                    saw_vacuum = true;
                } else if (saw_vacuum and std.ascii.eqlIgnoreCase(tok, "into")) {
                    return true;
                }
            }
        }
        return false;
    }

    /// Cached prepare: reset+cleared stmt, or freshly prepared + cached.
    /// Caller ends with finish() (reuse) — never finalize directly.
    fn prepare(self: *Db, sql: []const u8) !*sqlite_c.sqlite3_stmt {
        if (containsVacuumInto(sql)) return error.PrepareFailed;
        if (self.lookup(sql)) |stmt| return stmt;
        var n_stmt: ?*sqlite_c.sqlite3_stmt = null;
        const rc = sqlite_c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &n_stmt, null);
        if (rc != sqlite_c.SQLITE_OK) return error.PrepareFailed;
        const stmt = n_stmt.?;
        self.insert(sql, stmt);
        return stmt;
    }

    /// End-of-use: reset cached stmts for reuse, finalize uncached ones.
    fn finish(self: *Db, stmt: *sqlite_c.sqlite3_stmt) void {
        for (self.cache.values()) |*entry| {
            if (entry.stmt == stmt) {
                entry.in_use = false;
                _ = sqlite_c.sqlite3_reset(stmt);
                _ = sqlite_c.sqlite3_clear_bindings(stmt);
                return;
            }
        }
        _ = sqlite_c.sqlite3_finalize(stmt);
    }

    /// Forget one cached entry WITHOUT finalizing (schema-change path).
    /// The caller's deferred finish() then finalizes the now-uncached stmt.
    fn evictStmt(self: *Db, stmt: *sqlite_c.sqlite3_stmt) void {
        var idx: usize = 0;
        var it = self.cache.iterator();
        while (it.next()) |entry| : (idx += 1) {
            if (entry.value_ptr.stmt == stmt) {
                gpa.free(entry.key_ptr.*);
                self.cache.orderedRemoveAt(idx);
                return;
            }
        }
    }
};

fn destroyDb(d: *Db) void {
    var it = d.cache.iterator();
    while (it.next()) |entry| {
        _ = sqlite_c.sqlite3_finalize(entry.value_ptr.stmt);
        gpa.free(entry.key_ptr.*);
    }
    d.cache.deinit(gpa);
    _ = sqlite_c.sqlite3_close_v2(d.handle);
    gpa.destroy(d);
}

// Helper: run sqlite3_exec with a [*c]u8 errmsg out-param.
fn execSimple(db: ?*sqlite_c.sqlite3, sql: [*c]const u8) c_int {
    var err: [*c]u8 = null;
    const rc = sqlite_c.sqlite3_exec(db, sql, null, null, &err);
    if (err != null) sqlite_c.sqlite3_free(@ptrCast(err));
    return rc;
}

// ── JS value → SQLite bind (runtime type dispatch) ───────────────

fn jsValueToBind(
    ctx: ?*c.Context,
    stmt: *sqlite_c.sqlite3_stmt,
    index: c_int,
    val: c.Value,
) !void {
    const tag = c.getTag(val);

    if (tag == c.TAG_INT) {
        var i: i64 = 0;
        _ = c.toInt64(ctx, &i, val);
        const rc = sqlite_c.sqlite3_bind_int64(stmt, index, i);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    } else if (tag == c.TAG_FLOAT64) {
        var f: f64 = 0;
        _ = c.toFloat64(ctx, &f, val);
        const rc = sqlite_c.sqlite3_bind_double(stmt, index, f);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    } else if (c.isString(val) != 0) {
        var len: usize = 0;
        const ptr = c.toCStringLen(ctx, &len, val) orelse return error.BindFailed;
        defer c.freeCString(ctx, ptr);
        try bindOwnedText(stmt, index, ptr, len);
    } else if (c.isNull(val) != 0) {
        const rc = sqlite_c.sqlite3_bind_null(stmt, index);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    } else if (c.isBool(val) != 0) {
        const b = c.toBool(ctx, val);
        const rc = sqlite_c.sqlite3_bind_int64(stmt, index, if (b != 0) 1 else 0);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    } else if (c.isObject(val) != 0) {
        // Check for ArrayBuffer / Uint8Array (blob binding).
        var ab_size: usize = 0;
        if (c.getArrayBuffer(ctx, &ab_size, val)) |ab_ptr| {
            try bindOwnedBlob(stmt, index, @ptrCast(ab_ptr), ab_size);
            return;
        }
        if (c.hasException(ctx)) {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
        }
        var u8_size: usize = 0;
        if (c.getUint8Array(ctx, &u8_size, val)) |u8_ptr| {
            try bindOwnedBlob(stmt, index, @ptrCast(u8_ptr), u8_size);
            return;
        }
        if (c.hasException(ctx)) {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
        }
        const rc = sqlite_c.sqlite3_bind_null(stmt, index);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    } else {
        const rc = sqlite_c.sqlite3_bind_null(stmt, index);
        if (rc != sqlite_c.SQLITE_OK) return error.BindFailed;
    }
}

const CollectedParams = struct {
    vals: []c.Value = &.{},
    names: [][]u8 = &.{},
    vals_heap: ?[]c.Value = null,
    names_heap: ?[][]u8 = null,
    is_named: bool = false,

    fn deinit(self: *CollectedParams, ctx: ?*c.Context) void {
        for (self.vals) |v| c.freeValue(ctx, v);
        if (self.vals_heap) |mem| gpa.free(mem);
        for (self.names) |n| gpa.free(n);
        if (self.names_heap) |mem| gpa.free(mem);
        self.* = .{};
    }
};

fn isPositionalParams(ctx: ?*c.Context, params_val: c.Value) !bool {
    if (c.isArray(ctx, params_val) != 0) return true;
    if (c.isObject(params_val) == 0 or c.isNull(params_val) != 0) return true;
    const len_atom = c.newAtom(ctx, "length");
    defer c.freeAtom(ctx, len_atom);
    const has_len = c.hasProperty(ctx, params_val, len_atom);
    if (has_len < 0) return error.JsException;
    if (has_len == 0) return false;
    const len_val = c.getProperty(ctx, params_val, len_atom);
    if (c.isException(len_val) != 0) return error.JsException;
    defer c.freeValue(ctx, len_val);
    return c.isNumber(len_val) != 0;
}

fn collectJsParams(
    ctx: ?*c.Context,
    params_val: c.Value,
    stack_buf: *[STACK_BIND_PARAMS]c.Value,
) !CollectedParams {
    var result: CollectedParams = .{};
    errdefer result.deinit(ctx);

    if (c.isUndefined(params_val) != 0 or c.isNull(params_val) != 0) {
        return result;
    }

    if (try isPositionalParams(ctx, params_val)) {
        const len_val = c.getPropertyStr(ctx, params_val, "length");
        if (c.isException(len_val) != 0) return error.JsException;
        defer c.freeValue(ctx, len_val);

        var arr_len: i32 = 0;
        if (c.toInt32(ctx, &arr_len, len_val) != 0) return error.JsException;
        if (arr_len < 0 or arr_len > MAX_BIND_PARAMS) return error.BindFailed;

        const count: usize = @intCast(arr_len);
        const out: []c.Value = if (count <= STACK_BIND_PARAMS)
            stack_buf[0..count]
        else blk: {
            const mem = gpa.alloc(c.Value, count) catch return error.OutOfMemory;
            result.vals_heap = mem;
            break :blk mem;
        };

        var filled: usize = 0;
        while (filled < count) : (filled += 1) {
            const elem = c.getPropertyUint32(ctx, params_val, @intCast(filled));
            if (c.isException(elem) != 0) {
                result.vals = out[0..filled];
                return error.JsException;
            }
            out[filled] = elem;
        }
        result.vals = out;
        result.is_named = false;
        return result;
    }

    // Named parameters dictionary: { id: 1 }, { ":id": 1 }, { "$id": 1 }, { "@id": 1 }.
    var ptab: [*c]c.PropertyEnum = null;
    var plen: u32 = 0;
    if (c.getOwnPropertyNames(ctx, &ptab, &plen, params_val, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) != 0) {
        return error.JsException;
    }
    defer c.freePropertyEnum(ctx, ptab, plen);
    if (plen > MAX_BIND_PARAMS) return error.BindFailed;
    const count: usize = plen;
    if (count == 0) {
        result.is_named = true;
        return result;
    }

    const vals: []c.Value = if (count <= STACK_BIND_PARAMS)
        stack_buf[0..count]
    else blk: {
        const mem = gpa.alloc(c.Value, count) catch return error.OutOfMemory;
        result.vals_heap = mem;
        break :blk mem;
    };
    const names = gpa.alloc([]u8, count) catch {
        if (result.vals_heap) |mem| {
            gpa.free(mem);
            result.vals_heap = null;
        }
        return error.OutOfMemory;
    };
    result.names_heap = names;

    var filled: usize = 0;
    while (filled < count) : (filled += 1) {
        const atom = ptab[filled].atom;
        var nlen: usize = 0;
        const ncstr = c.atomToCStringLen(ctx, &nlen, atom) orelse {
            result.vals = vals[0..filled];
            result.names = names[0..filled];
            return error.JsException;
        };
        defer c.freeCString(ctx, ncstr);
        const name_dup = gpa.dupe(u8, ncstr[0..nlen]) catch {
            result.vals = vals[0..filled];
            result.names = names[0..filled];
            return error.OutOfMemory;
        };
        const prop_val = c.getProperty(ctx, params_val, atom);
        if (c.isException(prop_val) != 0) {
            gpa.free(name_dup);
            result.vals = vals[0..filled];
            result.names = names[0..filled];
            return error.JsException;
        }
        names[filled] = name_dup;
        vals[filled] = prop_val;
    }
    result.vals = vals;
    result.names = names;
    result.is_named = true;
    return result;
}

fn bindNamedParam(
    ctx: ?*c.Context,
    stmt: *sqlite_c.sqlite3_stmt,
    name: []const u8,
    val: c.Value,
) !void {
    if (name.len == 0 or name.len > 255) return;
    var zbuf: [257]u8 = undefined;
    @memcpy(zbuf[0..name.len], name);
    zbuf[name.len] = 0;
    const exact_idx = sqlite_c.sqlite3_bind_parameter_index(stmt, @ptrCast(&zbuf));
    if (exact_idx > 0) {
        try jsValueToBind(ctx, stmt, exact_idx, val);
        return;
    }
    if (name[0] == ':' or name[0] == '$' or name[0] == '@') return;
    const prefixes = [_]u8{ ':', '$', '@' };
    @memcpy(zbuf[1 .. 1 + name.len], name);
    zbuf[1 + name.len] = 0;
    for (prefixes) |pref| {
        zbuf[0] = pref;
        const idx = sqlite_c.sqlite3_bind_parameter_index(stmt, @ptrCast(&zbuf));
        if (idx > 0) {
            try jsValueToBind(ctx, stmt, idx, val);
        }
    }
}

fn bindCollectedParams(
    ctx: ?*c.Context,
    stmt: *sqlite_c.sqlite3_stmt,
    params: *const CollectedParams,
) !void {
    if (!params.is_named) {
        for (params.vals, 0..) |elem, i| {
            try jsValueToBind(ctx, stmt, @intCast(i + 1), elem); // SQLite uses 1-based index.
        }
        return;
    }
    for (params.names, params.vals) |name, elem| {
        try bindNamedParam(ctx, stmt, name, elem);
    }
}

// ── SQLite column → JS value ─────────────────────────────────────

fn sqliteColumnToJs(
    ctx: ?*c.Context,
    stmt: *sqlite_c.sqlite3_stmt,
    col: c_int,
) c.Value {
    const col_type = sqlite_c.sqlite3_column_type(stmt, col);
    switch (col_type) {
        sqlite_c.SQLITE_INTEGER => {
            const v = sqlite_c.sqlite3_column_int64(stmt, col);
            return c.newInt64(ctx, v);
        },
        sqlite_c.SQLITE_FLOAT => {
            const v = sqlite_c.sqlite3_column_double(stmt, col);
            return c.newFloat64(ctx, v);
        },
        sqlite_c.SQLITE_TEXT => {
            const ptr = sqlite_c.sqlite3_column_text(stmt, col);
            const len = sqlite_c.sqlite3_column_bytes(stmt, col);
            if (ptr != null) return c.newStringLen(ctx, ptr, @intCast(len));
            return c.JS_NULL;
        },
        sqlite_c.SQLITE_BLOB => {
            const ptr = sqlite_c.sqlite3_column_blob(stmt, col);
            const len = sqlite_c.sqlite3_column_bytes(stmt, col);
            if (ptr != null) return c.newArrayBufferCopy(ctx, @ptrCast(ptr), @intCast(len));
            return c.JS_NULL;
        },
        sqlite_c.SQLITE_NULL => return c.JS_NULL,
        else => return c.JS_NULL,
    }
}

// B2b FIX (+ atom precompute): resolve column names AND their JS atoms ONCE
// per result set (was: sqlite3_column_name per cell per row — O(rows×cols)
// C calls — then setPropertyStr re-atomized per cell — O(rows×cols) atoms).
// sqlite3_column_name returns NUL-terminated (or NULL), so JS_NewAtom needs
// no strlen. One small heap alloc per query; caller frees atoms + slice via
// freeColumnNames before return. // ◀ FIX-2
const ColName = struct { // ◀ FIX-2
    name: ?[*:0]const u8, // ◀ FIX-2
    atom: c.Atom = 0, // ◀ FIX-2 (0 = JS_ATOM_NULL: null name or newAtom OOM)
}; // ◀ FIX-2

fn columnNamesAlloc(ctx: ?*c.Context, stmt: *sqlite_c.sqlite3_stmt) ?[]ColName { // ◀ FIX-2
    const n = sqlite_c.sqlite3_column_count(stmt);
    const count: usize = @intCast(@max(n, 0));
    const out = gpa.alloc(ColName, count) catch return null;
    for (0..count) |i| {
        const name_ptr = sqlite_c.sqlite3_column_name(stmt, @intCast(i));
        var atom: c.Atom = 0;
        if (name_ptr) |np| atom = c.newAtom(ctx, np);
        out[i] = .{ .name = name_ptr, .atom = atom };
    }
    return out;
}

fn freeColumnNames(ctx: ?*c.Context, cols: []ColName) void { // ◀ FIX-2
    for (cols) |col| if (col.atom != 0) c.freeAtom(ctx, col.atom); // ◀ FIX-2
    gpa.free(cols); // ◀ FIX-2
} // ◀ FIX-2

fn buildRowObject(
    ctx: ?*c.Context,
    stmt: *sqlite_c.sqlite3_stmt,
    cols: []const ColName, // ◀ FIX-2 (was: names: []const ?[*:0]const u8)
) !c.Value {
    const obj = c.newObject(ctx);
    for (cols, 0..) |col, i| {
        if (col.name == null) continue;
        const val = sqliteColumnToJs(ctx, stmt, @intCast(i));
        // Define own data property so Object.prototype setters cannot run while stepping stmt.
        if (col.atom != 0) {
            _ = c.definePropertyValue(ctx, obj, col.atom, val, c.PROP_C_W_E);
        } else {
            _ = c.definePropertyValueStr(ctx, obj, col.name.?, val, c.PROP_C_W_E);
        }
    }
    return obj;
}

fn checkDbPerm(ctx: ?*c.Context, db: *const Db, need_write: bool) bool {
    if (db.is_memory) return true;
    const p = db.canonPath();
    if (perm.global().checkPathCanon(.read, p) == .denied) {
        _ = deny.throw(ctx, "Database", .read, p);
        return false;
    }
    if (need_write and perm.global().checkPathCanon(.write, p) == .denied) {
        _ = deny.throw(ctx, "Database", .write, p);
        return false;
    }
    return true;
}

// ── JS callback: db.exec(sql, params?) ───────────────────────────

fn jsExec(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "exec requires a SQL string");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "exec: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    var sql_len: usize = 0;
    const sql_ptr = c.toCStringLen(ctx, &sql_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, sql_ptr);
    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 2)
        collectJsParams(ctx, argv[1], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = db.prepare(sql_ptr[0..sql_len]) catch {
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    };
    defer db.finish(stmt);
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;

    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (db.closed) return c.throwTypeError(ctx, "database is closed");
    }

    for (0..10_000_000) |_| {
        const rc = sqlite_c.sqlite3_step(stmt);
        if (rc == sqlite_c.SQLITE_DONE) break;
        if (rc == sqlite_c.SQLITE_ROW) continue;
        if (rc == SQLITE_SCHEMA) db.evictStmt(stmt);
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    } else {
        return c.throwRangeError(ctx, "sqlite: step limit exceeded");
    }

    return c.JS_UNDEFINED;
}

// ── JS callback: db.row(sql, params?) ────────────────────────────

fn jsRow(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "row requires a SQL string");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "row: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    var sql_len: usize = 0;
    const sql_ptr = c.toCStringLen(ctx, &sql_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, sql_ptr);
    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 2)
        collectJsParams(ctx, argv[1], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = db.prepare(sql_ptr[0..sql_len]) catch {
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    };
    defer db.finish(stmt);
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;

    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (db.closed) return c.throwTypeError(ctx, "database is closed");
    }

    const cols = columnNamesAlloc(ctx, stmt) orelse return c.throwOutOfMemory(ctx); // ◀ FIX-2
    defer freeColumnNames(ctx, cols); // ◀ FIX-2 (was: defer gpa.free(names))

    const rc = sqlite_c.sqlite3_step(stmt);
    if (rc == sqlite_c.SQLITE_ROW) {
        return buildRowObject(ctx, stmt, cols) catch { // ◀ FIX-2
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
    }
    if (rc != sqlite_c.SQLITE_DONE) {
        if (rc == SQLITE_SCHEMA) db.evictStmt(stmt);
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    }
    return c.JS_NULL;
}

// ── JS callback: db.rows(sql, params?) ───────────────────────────

fn jsRows(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "rows requires a SQL string");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "rows: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    var sql_len: usize = 0;
    const sql_ptr = c.toCStringLen(ctx, &sql_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, sql_ptr);
    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 2)
        collectJsParams(ctx, argv[1], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = db.prepare(sql_ptr[0..sql_len]) catch {
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    };
    defer db.finish(stmt);
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;

    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (db.closed) return c.throwTypeError(ctx, "database is closed");
    }

    const cols = columnNamesAlloc(ctx, stmt) orelse return c.throwOutOfMemory(ctx); // ◀ FIX-2
    defer freeColumnNames(ctx, cols); // ◀ FIX-2 (was: defer gpa.free(names))

    const arr = c.newArray(ctx);
    var idx: u32 = 0;

    for (0..10_000_000) |_| {
        const rc = sqlite_c.sqlite3_step(stmt);
        if (rc == sqlite_c.SQLITE_DONE) break;
        if (rc != sqlite_c.SQLITE_ROW) {
            if (rc == SQLITE_SCHEMA) db.evictStmt(stmt);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
        const row_obj = buildRowObject(ctx, stmt, cols) catch { // ◀ FIX-2
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        _ = c.setPropertyUint32(ctx, arr, idx, row_obj);
        idx += 1;
    } else {
        c.freeValue(ctx, arr);
        return c.throwRangeError(ctx, "sqlite: step limit exceeded");
    }

    return arr;
}

// ── Explicit Prepared Statement (db.prepare / stmt.finalize) ─────

const StmtObj = struct {
    db_obj: c.Value,
    stmt: ?*sqlite_c.sqlite3_stmt,
    finalized: bool = false,
    in_use: bool = false,
};

fn getStmtDb(ctx: ?*c.Context, s: *const StmtObj) ?*Db {
    return getDbOpaque(ctx, s.db_obj);
}

fn stmtMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    if (c.getOpaque(val, stmt_class_id)) |ptr| {
        const s: *StmtObj = @ptrCast(@alignCast(ptr));
        c.markValue(rt, s.db_obj, mark_func);
    }
}

fn stmtFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    if (c.getOpaque(val, stmt_class_id)) |ptr| {
        const s: *StmtObj = @ptrCast(@alignCast(ptr));
        if (s.stmt) |st| {
            _ = sqlite_c.sqlite3_finalize(st);
            s.stmt = null;
        }
        c.freeValueRT(rt, s.db_obj);
        gpa.destroy(s);
    }
}

fn getStmtObj(ctx: ?*c.Context, this_val: c.Value) ?*StmtObj {
    const ptr = c.getOpaque2(ctx, this_val, stmt_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn stmtFinishUse(s: *StmtObj) void {
    std.debug.assert(s.in_use);
    s.in_use = false;
    if (s.finalized) {
        if (s.stmt) |st| {
            _ = sqlite_c.sqlite3_finalize(st);
            s.stmt = null;
        }
    } else if (s.stmt) |st| {
        _ = sqlite_c.sqlite3_reset(st);
        _ = sqlite_c.sqlite3_clear_bindings(st);
    }
}

fn jsPrepare(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "prepare requires a SQL string");
    const db = getDbOpaque(ctx, this_val) orelse return c.throwTypeError(ctx, "prepare: invalid database");
    db.enter();
    defer db.leave();

    var sql_len: usize = 0;
    const sql_ptr = c.toCStringLen(ctx, &sql_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, sql_ptr);
    if (db.closed) return c.throwTypeError(ctx, "database is closed");
    const sql = sql_ptr[0..sql_len];
    if (Db.containsVacuumInto(sql)) return c.throwTypeError(ctx, "VACUUM INTO is disallowed");

    var raw_stmt: ?*sqlite_c.sqlite3_stmt = null;
    const rc = sqlite_c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &raw_stmt, null);
    if (rc != sqlite_c.SQLITE_OK or raw_stmt == null) {
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    }

    const wrap = gpa.create(StmtObj) catch {
        _ = sqlite_c.sqlite3_finalize(raw_stmt.?);
        return c.throwOutOfMemory(ctx);
    };
    wrap.* = .{
        .db_obj = c.dupValue(ctx, this_val),
        .stmt = raw_stmt.?,
    };
    const obj = c.newObjectClass(ctx, stmt_class_id);
    if (c.isException(obj) != 0) {
        _ = sqlite_c.sqlite3_finalize(raw_stmt.?);
        c.freeValue(ctx, wrap.db_obj);
        gpa.destroy(wrap);
        return obj;
    }
    c.setOpaque(obj, @ptrCast(wrap));
    return obj;
}

fn jsStmtRun(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const s = getStmtObj(ctx, this_val) orelse return c.throwTypeError(ctx, "run: invalid statement");
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    const db = getStmtDb(ctx, s) orelse return c.throwTypeError(ctx, "database is closed");
    if (s.in_use) return c.throwTypeError(ctx, "statement is already in use");
    db.enter();
    defer db.leave();
    s.in_use = true;
    defer stmtFinishUse(s);

    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 1)
        collectJsParams(ctx, argv[0], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = s.stmt.?;
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;
    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (s.finalized or db.closed) return c.throwTypeError(ctx, "statement or database closed");
    }

    for (0..10_000_000) |_| {
        const rc = sqlite_c.sqlite3_step(stmt);
        if (rc == sqlite_c.SQLITE_DONE) break;
        if (rc == sqlite_c.SQLITE_ROW) continue;
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    } else {
        return c.throwRangeError(ctx, "sqlite: step limit exceeded");
    }

    const res = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, res, "changes", c.newInt32(ctx, sqlite_c.sqlite3_changes(db.handle)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res, "lastInsertRowid", c.newInt64(ctx, sqlite_c.sqlite3_last_insert_rowid(db.handle)), c.PROP_C_W_E);
    return res;
}

fn jsStmtGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const s = getStmtObj(ctx, this_val) orelse return c.throwTypeError(ctx, "get: invalid statement");
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    const db = getStmtDb(ctx, s) orelse return c.throwTypeError(ctx, "database is closed");
    if (s.in_use) return c.throwTypeError(ctx, "statement is already in use");
    db.enter();
    defer db.leave();
    s.in_use = true;
    defer stmtFinishUse(s);

    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 1)
        collectJsParams(ctx, argv[0], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = s.stmt.?;
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;
    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (s.finalized or db.closed) return c.throwTypeError(ctx, "statement or database closed");
    }

    const cols = columnNamesAlloc(ctx, stmt) orelse return c.throwOutOfMemory(ctx);
    defer freeColumnNames(ctx, cols);

    const rc = sqlite_c.sqlite3_step(stmt);
    if (rc == sqlite_c.SQLITE_ROW) {
        return buildRowObject(ctx, stmt, cols) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
    }
    if (rc != sqlite_c.SQLITE_DONE) {
        throwSqliteErr(ctx, db.handle);
        return c.JS_EXCEPTION;
    }
    return c.JS_NULL;
}

fn jsStmtAll(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const s = getStmtObj(ctx, this_val) orelse return c.throwTypeError(ctx, "all: invalid statement");
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    const db = getStmtDb(ctx, s) orelse return c.throwTypeError(ctx, "database is closed");
    if (s.in_use) return c.throwTypeError(ctx, "statement is already in use");
    db.enter();
    defer db.leave();
    s.in_use = true;
    defer stmtFinishUse(s);

    var p_stack: [STACK_BIND_PARAMS]c.Value = undefined;
    var params: CollectedParams = if (argc >= 1)
        collectJsParams(ctx, argv[0], &p_stack) catch |err| {
            if (err == error.JsException) return c.JS_EXCEPTION;
            if (err == error.OutOfMemory) return c.throwOutOfMemory(ctx);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
    else
        .{};
    defer params.deinit(ctx);
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    if (db.closed) return c.throwTypeError(ctx, "database is closed");

    const stmt = s.stmt.?;
    if (!checkDbPerm(ctx, db, sqlite_c.sqlite3_stmt_readonly(stmt) == 0)) return c.JS_EXCEPTION;
    if (params.vals.len > 0) {
        bindCollectedParams(ctx, stmt, &params) catch {
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        if (s.finalized or db.closed) return c.throwTypeError(ctx, "statement or database closed");
    }

    const cols = columnNamesAlloc(ctx, stmt) orelse return c.throwOutOfMemory(ctx);
    defer freeColumnNames(ctx, cols);

    const arr = c.newArray(ctx);
    var idx: u32 = 0;
    for (0..10_000_000) |_| {
        const rc = sqlite_c.sqlite3_step(stmt);
        if (rc == sqlite_c.SQLITE_DONE) break;
        if (rc != sqlite_c.SQLITE_ROW) {
            c.freeValue(ctx, arr);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        }
        const row_obj = buildRowObject(ctx, stmt, cols) catch {
            c.freeValue(ctx, arr);
            throwSqliteErr(ctx, db.handle);
            return c.JS_EXCEPTION;
        };
        _ = c.setPropertyUint32(ctx, arr, idx, row_obj);
        idx += 1;
    } else {
        c.freeValue(ctx, arr);
        return c.throwRangeError(ctx, "sqlite: step limit exceeded");
    }
    return arr;
}

fn jsStmtColumns(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const s = getStmtObj(ctx, this_val) orelse return c.throwTypeError(ctx, "columns: invalid statement");
    if (s.finalized or s.stmt == null) return c.throwTypeError(ctx, "statement is finalized");
    const db = getStmtDb(ctx, s) orelse return c.throwTypeError(ctx, "database is closed");
    _ = db;
    const stmt = s.stmt.?;
    const n = sqlite_c.sqlite3_column_count(stmt);
    const arr = c.newArray(ctx);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const name_ptr = sqlite_c.sqlite3_column_name(stmt, i);
        const val = if (name_ptr) |np| c.newStringLen(ctx, np, std.mem.len(np)) else c.JS_NULL;
        _ = c.setPropertyUint32(ctx, arr, @intCast(i), val);
    }
    return arr;
}

fn jsStmtFinalize(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const s = getStmtObj(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (s.finalized) return c.JS_UNDEFINED;
    s.finalized = true;
    if (!s.in_use) {
        if (s.stmt) |st| {
            _ = sqlite_c.sqlite3_finalize(st);
            s.stmt = null;
        }
    }
    return c.JS_UNDEFINED;
}

// ── JS callback: db.close() ──────────────────────────────────────

fn jsClose(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "close: invalid database");
        return c.JS_EXCEPTION;
    };

    db.closed = true;
    c.setOpaque(this_val, null);
    if (db.active_ops == 0) destroyDb(db);
    return c.JS_UNDEFINED;
}

// ── JS callback: db.changes() ────────────────────────────────────

fn jsChanges(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;

    const db = getDbOpaque(ctx, this_val) orelse return c.newInt32(ctx, 0);
    const changes = sqlite_c.sqlite3_changes(db.handle);
    return c.newInt32(ctx, changes);
}

// ── JS callback: db.lastInsertRowId() ────────────────────────────

fn jsLastInsertRowId(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;

    const db = getDbOpaque(ctx, this_val) orelse return c.newInt64(ctx, 0);
    const rowid = sqlite_c.sqlite3_last_insert_rowid(db.handle);
    return c.newInt64(ctx, rowid);
}

// ── JS callback: db.busyTimeout(ms) ──────────────────────────────

fn jsBusyTimeout(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "busyTimeout requires a millisecond argument");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "busyTimeout: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    var ms: i64 = 0;
    if (c.toInt64(ctx, &ms, argv[0]) != 0) return c.JS_EXCEPTION;
    if (db.closed) return c.throwTypeError(ctx, "database is closed");
    const clamped: c_int = @intCast(std.math.clamp(ms, 0, std.math.maxInt(c_int)));
    _ = sqlite_c.sqlite3_busy_timeout(db.handle, clamped);
    return c.JS_UNDEFINED;
}

// ── JS callback: db.transaction(fn) ──────────────────────────────

fn jsTransaction(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isFunction(ctx, argv[0]) == 0) {
        _ = c.throwTypeError(ctx, "transaction requires a function argument");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "transaction: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    {
        var err: [*c]u8 = null;
        _ = sqlite_c.sqlite3_exec(db.handle, "BEGIN", null, null, &err);
        if (err != null) {
            const len = std.mem.span(err).len;
            throwErr(ctx, err[0..len]);
            sqlite_c.sqlite3_free(@ptrCast(err));
            return c.JS_EXCEPTION;
        }
    }

    const ret = c.call(ctx, argv[0], this_val, 0, null);
    if (db.closed) {
        if (c.isException(ret) != 0) return ret;
        c.freeValue(ctx, ret);
        return c.throwTypeError(ctx, "database is closed");
    }

    if (c.isException(ret) != 0) {
        var err: [*c]u8 = null;
        _ = sqlite_c.sqlite3_exec(db.handle, "ROLLBACK", null, null, &err);
        if (err != null) sqlite_c.sqlite3_free(@ptrCast(err));
        return ret;
    }

    {
        var err: [*c]u8 = null;
        _ = sqlite_c.sqlite3_exec(db.handle, "COMMIT", null, null, &err);
        if (err != null) {
            const len = std.mem.span(err).len;
            throwErr(ctx, err[0..len]);
            sqlite_c.sqlite3_free(@ptrCast(err));
            c.freeValue(ctx, ret);
            return c.JS_EXCEPTION;
        }
    }

    return ret;
}

// ── JS callback: db.execNoArgs(sql) ──────────────────────────────

fn jsExecNoArgs(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "execNoArgs requires a SQL string");
        return c.JS_EXCEPTION;
    }

    const db = getDbOpaque(ctx, this_val) orelse {
        _ = c.throwTypeError(ctx, "execNoArgs: invalid database");
        return c.JS_EXCEPTION;
    };
    db.enter();
    defer db.leave();

    var sql_len: usize = 0;
    const sql_ptr = c.toCStringLen(ctx, &sql_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, sql_ptr);
    if (db.closed) return c.throwTypeError(ctx, "database is closed");
    if (!checkDbPerm(ctx, db, true)) return c.JS_EXCEPTION;

    // B2c FIX: toCStringLen's buffer is already NUL-terminated — the old
    // allocSentinel copy existed only to terminate. Pass through directly.
    var err: [*c]u8 = null;
    defer if (err != null) sqlite_c.sqlite3_free(err);
    const rc = sqlite_c.sqlite3_exec(db.handle, sql_ptr, null, null, &err);
    if (rc != sqlite_c.SQLITE_OK) {
        if (err != null) {
            const len = std.mem.span(err).len;
            throwErr(ctx, err[0..len]);
        } else {
            throwSqliteErr(ctx, db.handle);
        }
        return c.JS_EXCEPTION;
    }
    return c.JS_UNDEFINED;
}

// ── Database finalizer ───────────────────────────────────────────

fn dbFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    const ptr = c.getOpaque(val, db_class_id);
    if (ptr != null) {
        const d: *Db = @ptrCast(@alignCast(ptr));
        d.closed = true;
        if (d.active_ops == 0) destroyDb(d);
    }
}

fn sqliteAuthorizer(
    _: ?*anyopaque,
    action: c_int,
    arg1: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
) callconv(.c) c_int {
    if (action == sqlite_c.SQLITE_ATTACH or action == sqlite_c.SQLITE_DETACH) {
        return sqlite_c.SQLITE_DENY;
    }
    if (action == sqlite_c.SQLITE_FUNCTION and arg1 != null) {
        const fn_name = std.mem.span(arg1);
        if (std.ascii.eqlIgnoreCase(fn_name, "load_extension")) {
            return sqlite_c.SQLITE_DENY;
        }
    }
    if (action == sqlite_c.SQLITE_PRAGMA and arg1 != null) {
        const pragma_name = std.mem.span(arg1);
        if (std.ascii.eqlIgnoreCase(pragma_name, "temp_store_directory") or
            std.ascii.eqlIgnoreCase(pragma_name, "data_store_directory") or
            std.ascii.eqlIgnoreCase(pragma_name, "temp_store"))
        {
            return sqlite_c.SQLITE_DENY;
        }
    }
    return sqlite_c.SQLITE_OK;
}

// ── Constructor: Database.open(path) ─────────────────────────────

fn jsOpen(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;

    if (argc < 1) {
        _ = c.throwTypeError(ctx, "Database.open requires a file path");
        return c.JS_EXCEPTION;
    }

    var path_len: usize = 0;
    const path_ptr = c.toCStringLen(ctx, &path_len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, path_ptr);
    const path = path_ptr[0..path_len];

    if (std.mem.indexOfScalar(u8, path, 0) != null) {
        _ = c.throwTypeError(ctx, "Database.open: path contains a NUL byte");
        return c.JS_EXCEPTION;
    }
    if (path.len == 0) {
        _ = c.throwTypeError(ctx, "Database.open: empty path");
        return c.JS_EXCEPTION;
    }
    if (std.mem.startsWith(u8, path, "file:")) {
        _ = c.throwTypeError(ctx, "Database.open: URI filenames are not supported");
        return c.JS_EXCEPTION;
    }
    const is_memory = std.mem.eql(u8, path, ":memory:");
    var canon_buf: [perm.max_path]u8 = undefined;
    const open_path: []const u8 = if (is_memory) path else blk: {
        const canon = perm.canonicalizeInput(path, &canon_buf) catch |err| {
            if (perm.global().checkPath(.read, path) == .denied)
                return deny.throw(ctx, "Database.open", .read, path);
            if (perm.global().checkPath(.write, path) == .denied)
                return deny.throw(ctx, "Database.open", .write, path);
            throwErr(ctx, @errorName(err));
            return c.JS_EXCEPTION;
        };
        if (perm.global().checkPath(.read, canon) == .denied)
            return deny.throw(ctx, "Database.open", .read, canon);
        if (perm.global().checkPath(.write, canon) == .denied)
            return deny.throw(ctx, "Database.open", .write, canon);

        // WAL/-shm siblings are written by SQLite directly, so the containing
        // directory must be writable too, not just the database file.
        const parent = std.fs.path.dirname(canon) orelse "/";
        if (perm.global().checkPath(.write, parent) == .denied)
            return deny.throw(ctx, "Database.open", .write, parent);

        safe_open.verifyPathNoSymlinks(canon) catch |err| {
            throwErr(ctx, @errorName(err));
            return c.JS_EXCEPTION;
        };
        break :blk canon;
    };

    const path_z = gpa.allocSentinel(u8, open_path.len, 0) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(path_z);
    @memcpy(path_z[0..open_path.len], open_path);

    var db: ?*sqlite_c.sqlite3 = null;
    const flags = sqlite_c.SQLITE_OPEN_READWRITE | sqlite_c.SQLITE_OPEN_CREATE | sqlite_c.SQLITE_OPEN_EXRESCODE;
    const vfs_name: ?[*:0]const u8 = if (is_memory) null else registerSafeVfs();
    const rc = sqlite_c.sqlite3_open_v2(path_z.ptr, &db, flags, if (vfs_name) |v| v else null);
    if (rc != sqlite_c.SQLITE_OK) {
        if (db) |d| {
            throwSqliteErr(ctx, d);
            _ = sqlite_c.sqlite3_close_v2(d);
        } else {
            throwErr(ctx, "failed to open database");
        }
        return c.JS_EXCEPTION;
    }

    // B2a: wrap the raw handle so the statement cache dies with the Db.
    const wrap = gpa.create(Db) catch {
        _ = sqlite_c.sqlite3_close_v2(db);
        return c.throwOutOfMemory(ctx);
    };
    wrap.* = Db.init(db.?, if (is_memory) null else open_path);
    const obj = c.newObjectClass(ctx, db_class_id);
    c.setOpaque(obj, @ptrCast(wrap));

    if (is_memory) {
        _ = execSimple(db, "PRAGMA temp_store=MEMORY");
    }
    _ = sqlite_c.sqlite3_limit(db, sqlite_c.SQLITE_LIMIT_ATTACHED, 0);
    _ = sqlite_c.sqlite3_db_config(db, sqlite_c.SQLITE_DBCONFIG_DEFENSIVE, @as(c_int, 1), @as(?*c_int, null));
    _ = sqlite_c.sqlite3_set_authorizer(db, sqliteAuthorizer, null);

    _ = execSimple(db, "PRAGMA journal_mode=WAL");
    _ = sqlite_c.sqlite3_busy_timeout(db, 5000);

    return obj;
}

// ── setup(ctx) ───────────────────────────────────────────────────

pub fn setup(ctx: *c.Context) void {
    {
        var db_def = c.ClassDef{
            .class_name = "Database",
            .finalizer = dbFinalizer,
        };
        _ = c.newClassID(c.getRuntime(ctx), &db_class_id);
        _ = c.newClass(c.getRuntime(ctx), db_class_id, &db_def);

        const proto = c.newObject(ctx);
        const exec_fn = c.newCFunction(ctx, jsExec, "exec", 2);
        _ = c.definePropertyValueStr(ctx, proto, "exec", exec_fn, c.PROP_C_W_E);

        const exec_no_args_fn = c.newCFunction(ctx, jsExecNoArgs, "execNoArgs", 1);
        _ = c.definePropertyValueStr(ctx, proto, "execNoArgs", exec_no_args_fn, c.PROP_C_W_E);

        const row_fn = c.newCFunction(ctx, jsRow, "row", 2);
        _ = c.definePropertyValueStr(ctx, proto, "row", row_fn, c.PROP_C_W_E);

        const rows_fn = c.newCFunction(ctx, jsRows, "rows", 2);
        _ = c.definePropertyValueStr(ctx, proto, "rows", rows_fn, c.PROP_C_W_E);

        const close_fn = c.newCFunction(ctx, jsClose, "close", 0);
        _ = c.definePropertyValueStr(ctx, proto, "close", close_fn, c.PROP_C_W_E);

        const changes_fn = c.newCFunction(ctx, jsChanges, "changes", 0);
        _ = c.definePropertyValueStr(ctx, proto, "changes", changes_fn, c.PROP_C_W_E);

        const last_insert_fn = c.newCFunction(ctx, jsLastInsertRowId, "lastInsertRowId", 0);
        _ = c.definePropertyValueStr(ctx, proto, "lastInsertRowId", last_insert_fn, c.PROP_C_W_E);

        const busy_timeout_fn = c.newCFunction(ctx, jsBusyTimeout, "busyTimeout", 1);
        _ = c.definePropertyValueStr(ctx, proto, "busyTimeout", busy_timeout_fn, c.PROP_C_W_E);

        const transaction_fn = c.newCFunction(ctx, jsTransaction, "transaction", 1);
        _ = c.definePropertyValueStr(ctx, proto, "transaction", transaction_fn, c.PROP_C_W_E);

        const prepare_fn = c.newCFunction(ctx, jsPrepare, "prepare", 1);
        _ = c.definePropertyValueStr(ctx, proto, "prepare", prepare_fn, c.PROP_C_W_E);

        c.setClassProto(ctx, db_class_id, proto);
    }

    {
        var stmt_def = c.ClassDef{
            .class_name = "Statement",
            .finalizer = stmtFinalizer,
            .gc_mark = stmtMark,
        };
        _ = c.newClassID(c.getRuntime(ctx), &stmt_class_id);
        _ = c.newClass(c.getRuntime(ctx), stmt_class_id, &stmt_def);

        const s_proto = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, s_proto, "run", c.newCFunction(ctx, jsStmtRun, "run", 1), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, s_proto, "get", c.newCFunction(ctx, jsStmtGet, "get", 1), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, s_proto, "all", c.newCFunction(ctx, jsStmtAll, "all", 1), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, s_proto, "columns", c.newCFunction(ctx, jsStmtColumns, "columns", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, s_proto, "finalize", c.newCFunction(ctx, jsStmtFinalize, "finalize", 0), c.PROP_C_W_E);
        c.setClassProto(ctx, stmt_class_id, s_proto);
    }

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const db_static = c.newObject(ctx);
    const open_fn = c.newCFunction(ctx, jsOpen, "open", 1);
    _ = c.definePropertyValueStr(ctx, db_static, "open", open_fn, c.PROP_C_W_E);

    _ = c.definePropertyValueStr(ctx, global, "Database", db_static, c.PROP_C_W_E);
}

test "sqlite blocks ATTACH DATABASE and VACUUM INTO on :memory:" {
    var db: ?*sqlite_c.sqlite3 = null;
    try std.testing.expectEqual(sqlite_c.SQLITE_OK, sqlite_c.sqlite3_open_v2(":memory:", &db, sqlite_c.SQLITE_OPEN_READWRITE | sqlite_c.SQLITE_OPEN_CREATE, null));
    defer _ = sqlite_c.sqlite3_close_v2(db);

    _ = sqlite_c.sqlite3_limit(db, sqlite_c.SQLITE_LIMIT_ATTACHED, 0);
    _ = sqlite_c.sqlite3_set_authorizer(db, sqliteAuthorizer, null);

    var wrap = Db.init(db.?, null);
    defer {
        for (wrap.cache.keys(), wrap.cache.values()) |k, entry| {
            gpa.free(k);
            _ = sqlite_c.sqlite3_finalize(entry.stmt);
        }
        wrap.cache.deinit(gpa);
    }

    try std.testing.expectError(error.PrepareFailed, wrap.prepare("ATTACH DATABASE '/tmp/ff-should-not-exist.db' AS x"));
    try std.testing.expectError(error.PrepareFailed, wrap.prepare("VACUUM INTO '/tmp/ff-should-not-exist.db'"));
}

test "ff_safe_vfs opens regular files and rejects symlinks" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const base = "/tmp/ff_safe_vfs_test";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var canon_buf: [perm.max_path]u8 = undefined;
    const canon_base = try perm.canonicalizeInput(base, &canon_buf);
    const db_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/ok.db", .{canon_base}, 0);
    defer std.testing.allocator.free(db_path);
    const link_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/link.db", .{canon_base}, 0);
    defer std.testing.allocator.free(link_path);

    const vfs_name = registerSafeVfs() orelse return error.VfsRegisterFailed;
    const flags = sqlite_c.SQLITE_OPEN_READWRITE | sqlite_c.SQLITE_OPEN_CREATE | sqlite_c.SQLITE_OPEN_EXRESCODE;
    var db: ?*sqlite_c.sqlite3 = null;
    try std.testing.expectEqual(sqlite_c.SQLITE_OK, sqlite_c.sqlite3_open_v2(db_path.ptr, &db, flags, vfs_name));
    try std.testing.expectEqual(sqlite_c.SQLITE_OK, sqlite_c.sqlite3_close_v2(db));

    try std.Io.Dir.cwd().symLink(io, db_path, link_path, .{});
    var link_db: ?*sqlite_c.sqlite3 = null;
    const rc = sqlite_c.sqlite3_open_v2(link_path.ptr, &link_db, flags, vfs_name);
    if (link_db) |d| _ = sqlite_c.sqlite3_close_v2(d);
    try std.testing.expect(rc != sqlite_c.SQLITE_OK);
}

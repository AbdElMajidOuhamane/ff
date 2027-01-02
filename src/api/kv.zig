const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");
const kv_store = @import("kv_store.zig");

const KvStore = kv_store.KvStore;
const ValueTag = kv_store.ValueTag;
const SyncMode = kv_store.SyncMode;
const BatchOp = kv_store.BatchOp;
const ListOptions = kv_store.ListOptions;

const gpa = std.heap.smp_allocator;

var kv_class_id: c.ClassID = 0;
var kv_class_registered: bool = false;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn throwKvErr(ctx: ?*c.Context, err: anyerror) c.Value {
    return switch (err) {
        error.StoreClosed => c.throwTypeError(ctx, "KV store is closed"),
        error.InvalidKey => c.throwTypeError(ctx, "KV key must be 1..1024 UTF-8 bytes"),
        error.ValueTooLarge => c.throwRangeError(ctx, "KV value exceeds 1 MiB limit"),
        error.InvalidTtl => c.throwRangeError(ctx, "KV ttlMs must be >= 0"),
        error.StoreFull => c.throwRangeError(ctx, "KV store reached maxEntries limit"),
        error.BatchTooLarge => c.throwRangeError(ctx, "KV batch exceeds 256 operations"),
        error.TypeMismatch => c.throwTypeError(ctx, "KV key is not an integer counter"),
        error.Overflow => c.throwRangeError(ctx, "KV counter overflow"),
        error.CorruptHeader, error.CorruptRecord => c.throwInternalError(ctx, "KV file is corrupt"),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        else => blk: {
            const msg = @errorName(err);
            const mv = c.newStringLen(ctx, msg.ptr, msg.len);
            break :blk c.throw(ctx, mv);
        },
    };
}

const KvWrap = struct {
    store: KvStore,
    is_memory: bool = true,
    canon_buf: [perm.max_path]u8 = undefined,
    canon_len: usize = 0,

    fn canonPath(self: *const KvWrap) []const u8 {
        return self.canon_buf[0..self.canon_len];
    }
};

fn getWrapOpaque(ctx: ?*c.Context, this_val: c.Value) ?*KvWrap {
    const ptr = c.getOpaque2(ctx, this_val, kv_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn checkKvPerm(ctx: ?*c.Context, wrap: *const KvWrap, need_write: bool) bool {
    if (wrap.is_memory) return true;
    const p = wrap.canonPath();
    if (need_write) {
        if (perm.global().checkPathCanon(.write, p) == .denied) {
            _ = deny.throw(ctx, "KV", .write, p);
            return false;
        }
    } else {
        if (perm.global().checkPathCanon(.read, p) == .denied) {
            _ = deny.throw(ctx, "KV", .read, p);
            return false;
        }
    }
    return true;
}

fn kvFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    const ptr = c.getOpaque(val, kv_class_id) orelse return;
    const wrap: *KvWrap = @ptrCast(@alignCast(ptr));
    wrap.store.deinit();
    gpa.destroy(wrap);
}

// Extract TypedArray / ArrayBuffer slice if `v` is binary.
fn extractBinary(ctx: ?*c.Context, v: c.Value) ?[]const u8 {
    var off: usize = 0;
    var len: usize = 0;
    var bpe: usize = 0;
    const ab = c.getTypedArrayBuffer(ctx, v, &off, &len, &bpe);
    if (c.isException(ab) == 0) {
        defer c.freeValue(ctx, ab);
        var sz: usize = 0;
        const base = c.getArrayBuffer(ctx, &sz, ab) orelse {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
            return null;
        };
        const ptr: [*]const u8 = @ptrFromInt(@intFromPtr(base) + off);
        return ptr[0..len];
    }
    c.freeValue(ctx, c.getException(ctx));

    var sz: usize = 0;
    const base = c.getArrayBuffer(ctx, &sz, v) orelse {
        c.freeValue(ctx, c.getException(ctx));
        return null;
    };
    const ptr: [*]const u8 = @ptrCast(base);
    return ptr[0..sz];
}

const EncodedValue = struct {
    tag: ValueTag,
    bytes: []const u8,
    owned: ?[]u8 = null,
    cstr: ?[*c]const u8 = null,

    fn deinit(self: *EncodedValue, ctx: ?*c.Context) void {
        if (self.owned) |o| gpa.free(o);
        if (self.cstr) |cs| c.freeCString(ctx, cs);
    }
};

fn encodeJsValue(ctx: ?*c.Context, val: c.Value) !EncodedValue {
    if (c.isUndefined(val) != 0 or c.isSymbol(val) != 0 or c.isFunction(ctx, val) != 0) {
        return error.UnsupportedValue;
    }

    if (c.isString(val) != 0) {
        var len: usize = 0;
        const ptr = c.toCStringLen(ctx, &len, val) orelse return error.JsException;
        return .{ .tag = .string, .bytes = ptr[0..len], .cstr = ptr };
    }

    if (extractBinary(ctx, val)) |bin| {
        const copy = try gpa.dupe(u8, bin);
        return .{ .tag = .bytes, .bytes = copy, .owned = copy };
    }

    const json_val = c.jsonStringify(ctx, val, c.JS_UNDEFINED, c.JS_UNDEFINED);
    if (c.isException(json_val) != 0) return error.JsException;
    defer c.freeValue(ctx, json_val);
    if (c.isUndefined(json_val) != 0) return error.UnsupportedValue;

    var jlen: usize = 0;
    const jptr = c.toCStringLen(ctx, &jlen, json_val) orelse return error.JsException;
    return .{ .tag = .json, .bytes = jptr[0..jlen], .cstr = jptr };
}

fn decodeJsValue(ctx: ?*c.Context, tag: ValueTag, bytes: []const u8) c.Value {
    switch (tag) {
        .string => return c.newStringLen(ctx, bytes.ptr, bytes.len),
        .bytes => {
            if (bytes.len == 0) return c.newUint8ArrayCopy(ctx, "", 0);
            return c.newUint8ArrayCopy(ctx, bytes.ptr, bytes.len);
        },
        .int64 => {
            if (bytes.len != 8) return c.JS_UNDEFINED;
            const n = std.mem.readInt(i64, bytes[0..8], .little);
            if (n >= -9007199254740991 and n <= 9007199254740991) {
                return c.newInt64(ctx, n);
            }
            return c.newBigInt64(ctx, n);
        },
        .json => {
            const z = gpa.allocSentinel(u8, bytes.len, 0) catch return c.throwOutOfMemory(ctx);
            defer gpa.free(z);
            @memcpy(z, bytes);
            return c.parseJSON(ctx, z.ptr, bytes.len, "<kv>");
        },
    }
}

fn buildEntryObject(
    ctx: ?*c.Context,
    key: []const u8,
    tag: ValueTag,
    val_bytes: []const u8,
    version: u64,
    expires_at_ms: i64,
    include_value: bool,
) c.Value {
    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;

    _ = c.definePropertyValueStr(ctx, obj, "key", c.newStringLen(ctx, key.ptr, key.len), c.PROP_C_W_E);
    if (include_value) {
        const js_v = decodeJsValue(ctx, tag, val_bytes);
        if (c.isException(js_v) != 0) {
            c.freeValue(ctx, obj);
            return c.JS_EXCEPTION;
        }
        _ = c.definePropertyValueStr(ctx, obj, "value", js_v, c.PROP_C_W_E);
    }
    _ = c.definePropertyValueStr(ctx, obj, "version", c.newInt64(ctx, @intCast(version)), c.PROP_C_W_E);
    const exp_val = if (expires_at_ms > 0) c.newInt64(ctx, expires_at_ms) else c.JS_NULL;
    _ = c.definePropertyValueStr(ctx, obj, "expiresAt", exp_val, c.PROP_C_W_E);
    return obj;
}

fn parseTtlMs(ctx: ?*c.Context, opts: c.Value) !i64 {
    if (c.isUndefined(opts) != 0 or c.isNull(opts) != 0) return 0;
    if (c.isObject(opts) == 0) return error.InvalidOptions;
    const ttl_v = c.getPropertyStr(ctx, opts, "ttlMs");
    defer c.freeValue(ctx, ttl_v);
    if (c.isUndefined(ttl_v) != 0 or c.isNull(ttl_v) != 0) return 0;
    var ttl: i64 = 0;
    if (c.toInt64(ctx, &ttl, ttl_v) != 0 or ttl < 0) return error.InvalidTtl;
    return ttl;
}

// ── Static Constructor: KV.open(path?, options?) ─────────────────────────

fn jsKvOpen(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var path_owned: ?[]u8 = null;
    defer if (path_owned) |p| gpa.free(p);

    var path: []const u8 = ":memory:";
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.open: path must be a string");
        var plen: usize = 0;
        const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, pptr);
        const s = pptr[0..plen];
        if (s.len == 0) return c.throwTypeError(ctx, "KV.open: empty path");
        if (std.mem.indexOfScalar(u8, s, 0) != null) return c.throwTypeError(ctx, "KV.open: path contains a NUL byte");
        if (std.mem.startsWith(u8, s, "file:")) return c.throwTypeError(ctx, "KV.open: URI filenames are not supported");
        path_owned = gpa.dupe(u8, s) catch return c.throwOutOfMemory(ctx);
        path = path_owned.?;
    }

    var opts: kv_store.OpenOptions = .{};
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isObject(argv[1]) == 0) return c.throwTypeError(ctx, "KV.open: options must be an object");

        const me_v = c.getPropertyStr(ctx, argv[1], "maxEntries");
        defer c.freeValue(ctx, me_v);
        if (c.isUndefined(me_v) == 0) {
            var me: i64 = 0;
            if (c.toInt64(ctx, &me, me_v) != 0 or me < 1 or me > kv_store.MAX_ENTRIES_HARD) {
                return c.throwRangeError(ctx, "KV.open: maxEntries must be between 1 and 1048576");
            }
            opts.max_entries = @intCast(me);
        }

        const sync_v = c.getPropertyStr(ctx, argv[1], "sync");
        defer c.freeValue(ctx, sync_v);
        if (c.isUndefined(sync_v) == 0) {
            var slen: usize = 0;
            const sptr = c.toCStringLen(ctx, &slen, sync_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, sptr);
            const s = sptr[0..slen];
            if (std.mem.eql(u8, s, "full")) {
                opts.sync_mode = .full;
            } else if (std.mem.eql(u8, s, "none")) {
                opts.sync_mode = .none;
            } else {
                return c.throwTypeError(ctx, "KV.open: sync must be 'full' or 'none'");
            }
        }

        const ac_v = c.getPropertyStr(ctx, argv[1], "autoCompact");
        defer c.freeValue(ctx, ac_v);
        if (c.isUndefined(ac_v) == 0) {
            opts.auto_compact = c.toBool(ctx, ac_v) > 0;
        }
    }

    const is_memory = std.mem.eql(u8, path, ":memory:");
    var canon_buf: [perm.max_path]u8 = undefined;
    const open_path: []const u8 = if (is_memory) path else blk: {
        const canon = perm.canonicalizeInput(path, &canon_buf) catch |err| {
            if (perm.global().checkPath(.read, path) == .denied)
                return deny.throw(ctx, "KV.open", .read, path);
            if (perm.global().checkPath(.write, path) == .denied)
                return deny.throw(ctx, "KV.open", .write, path);
            return throwKvErr(ctx, err);
        };
        if (perm.global().checkPathCanon(.read, canon) == .denied)
            return deny.throw(ctx, "KV.open", .read, canon);
        if (perm.global().checkPathCanon(.write, canon) == .denied)
            return deny.throw(ctx, "KV.open", .write, canon);
        const parent = std.fs.path.dirname(canon) orelse "/";
        if (perm.global().checkPathCanon(.write, parent) == .denied)
            return deny.throw(ctx, "KV.open", .write, parent);
        break :blk canon;
    };

    const wrap = gpa.create(KvWrap) catch return c.throwOutOfMemory(ctx);
    wrap.* = .{
        .store = (if (is_memory)
            KvStore.openMemory(gpa, opts)
        else
            KvStore.openFileCanonAt(gpa, open_path, opts, nowMs())) catch |err| {
            gpa.destroy(wrap);
            return throwKvErr(ctx, err);
        },
        .is_memory = is_memory,
    };
    if (!is_memory) {
        const n = @min(open_path.len, wrap.canon_buf.len);
        @memcpy(wrap.canon_buf[0..n], open_path[0..n]);
        wrap.canon_len = n;
    }

    const obj = c.newObjectClass(ctx, kv_class_id);
    if (c.isException(obj) != 0) {
        wrap.store.deinit();
        gpa.destroy(wrap);
        return obj;
    }
    c.setOpaque(obj, wrap);
    return obj;
}

// ── Prototype Methods ────────────────────────────────────────────────────

fn jsKvGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.get(key) requires a string key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const entry = (store.getAt(kptr[0..klen], nowMs()) catch |err| return throwKvErr(ctx, err)) orelse return c.JS_UNDEFINED;
    return decodeJsValue(ctx, entry.tag, entry.value);
}

fn jsKvGetEntry(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.getEntry(key) requires a string key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const entry = (store.getAt(kptr[0..klen], nowMs()) catch |err| return throwKvErr(ctx, err)) orelse return c.JS_UNDEFINED;
    return buildEntryObject(ctx, entry.key, entry.tag, entry.value, entry.version, entry.expires_at_ms, true);
}

fn jsKvSet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 2 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.set(key, value, options?) requires a string key and value");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const ttl_ms = (if (argc >= 3) parseTtlMs(ctx, argv[2]) else 0) catch |err| switch (err) {
        error.InvalidTtl => return c.throwRangeError(ctx, "KV.set: ttlMs must be >= 0"),
        else => return c.throwTypeError(ctx, "KV.set: options must be an object"),
    };

    var enc = encodeJsValue(ctx, argv[1]) catch |err| switch (err) {
        error.UnsupportedValue => return c.throwTypeError(ctx, "KV.set: unsupported value type"),
        error.JsException => return c.JS_EXCEPTION,
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };
    defer enc.deinit(ctx);

    const ver = store.setAt(kptr[0..klen], enc.bytes, enc.tag, ttl_ms, nowMs()) catch |err| return throwKvErr(ctx, err);
    return c.newInt64(ctx, @intCast(ver));
}

fn jsKvHas(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.has(key) requires a string key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const ok = store.hasAt(kptr[0..klen], nowMs()) catch |err| return throwKvErr(ctx, err);
    return if (ok) c.JS_TRUE else c.JS_FALSE;
}

fn jsKvDelete(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.delete(key) requires a string key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const deleted = store.deleteAt(kptr[0..klen], nowMs()) catch |err| return throwKvErr(ctx, err);
    return if (deleted) c.JS_TRUE else c.JS_FALSE;
}

fn jsKvIncr(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "KV.incr(key, delta?, options?) requires a string key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    var delta: i64 = 1;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
        if (c.toInt64(ctx, &delta, argv[1]) != 0) return c.throwTypeError(ctx, "KV.incr: delta must be an integer");
    }

    const ttl_ms = (if (argc >= 3) parseTtlMs(ctx, argv[2]) else 0) catch |err| switch (err) {
        error.InvalidTtl => return c.throwRangeError(ctx, "KV.incr: ttlMs must be >= 0"),
        else => return c.throwTypeError(ctx, "KV.incr: options must be an object"),
    };

    const next_val = store.incrAt(kptr[0..klen], delta, ttl_ms, nowMs()) catch |err| return throwKvErr(ctx, err);
    if (next_val >= -9007199254740991 and next_val <= 9007199254740991) {
        return c.newInt64(ctx, next_val);
    }
    return c.newBigInt64(ctx, next_val);
}

fn jsKvList(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    const store = &wrap.store;

    var opts: ListOptions = .{};
    var keys_only = false;
    var prefix_owned: ?[]u8 = null;
    var start_owned: ?[]u8 = null;
    var end_owned: ?[]u8 = null;
    defer {
        if (prefix_owned) |p| gpa.free(p);
        if (start_owned) |s| gpa.free(s);
        if (end_owned) |e| gpa.free(e);
    }

    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isObject(argv[0]) == 0) return c.throwTypeError(ctx, "KV.list: options must be an object");

        const pfx_v = c.getPropertyStr(ctx, argv[0], "prefix");
        defer c.freeValue(ctx, pfx_v);
        if (c.isUndefined(pfx_v) == 0 and c.isNull(pfx_v) == 0) {
            var len: usize = 0;
            const ptr = c.toCStringLen(ctx, &len, pfx_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, ptr);
            prefix_owned = gpa.dupe(u8, ptr[0..len]) catch return c.throwOutOfMemory(ctx);
            opts.prefix = prefix_owned;
        }

        const start_v = c.getPropertyStr(ctx, argv[0], "start");
        defer c.freeValue(ctx, start_v);
        if (c.isUndefined(start_v) == 0 and c.isNull(start_v) == 0) {
            var len: usize = 0;
            const ptr = c.toCStringLen(ctx, &len, start_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, ptr);
            start_owned = gpa.dupe(u8, ptr[0..len]) catch return c.throwOutOfMemory(ctx);
            opts.start = start_owned;
        }

        const end_v = c.getPropertyStr(ctx, argv[0], "end");
        defer c.freeValue(ctx, end_v);
        if (c.isUndefined(end_v) == 0 and c.isNull(end_v) == 0) {
            var len: usize = 0;
            const ptr = c.toCStringLen(ctx, &len, end_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, ptr);
            end_owned = gpa.dupe(u8, ptr[0..len]) catch return c.throwOutOfMemory(ctx);
            opts.end = end_owned;
        }

        const lim_v = c.getPropertyStr(ctx, argv[0], "limit");
        defer c.freeValue(ctx, lim_v);
        if (c.isUndefined(lim_v) == 0) {
            var lim: i64 = 0;
            if (c.toInt64(ctx, &lim, lim_v) != 0 or lim < 0) {
                return c.throwRangeError(ctx, "KV.list: limit must be >= 0");
            }
            opts.limit = @intCast(@min(lim, kv_store.MAX_LIST_LIMIT));
        }

        const rev_v = c.getPropertyStr(ctx, argv[0], "reverse");
        defer c.freeValue(ctx, rev_v);
        if (c.isUndefined(rev_v) == 0) opts.reverse = c.toBool(ctx, rev_v) > 0;

        const ko_v = c.getPropertyStr(ctx, argv[0], "keysOnly");
        defer c.freeValue(ctx, ko_v);
        if (c.isUndefined(ko_v) == 0) keys_only = c.toBool(ctx, ko_v) > 0;
    }

    const items = store.listAt(gpa, opts, nowMs()) catch |err| return throwKvErr(ctx, err);
    defer KvStore.freeListItems(gpa, items);

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;

    for (items, 0..) |item, i| {
        const entry_obj = buildEntryObject(ctx, item.key, item.tag, item.value, item.version, item.expires_at_ms, !keys_only);
        if (c.isException(entry_obj) != 0) {
            c.freeValue(ctx, arr);
            return c.JS_EXCEPTION;
        }
        _ = c.setPropertyUint32(ctx, arr, @intCast(i), entry_obj);
    }
    return arr;
}

fn jsKvBatch(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    if (argc < 1 or c.isArray(ctx, argv[0]) == 0) return c.throwTypeError(ctx, "KV.batch(ops) requires an array");

    const len_v = c.getPropertyStr(ctx, argv[0], "length");
    defer c.freeValue(ctx, len_v);
    var len_i64: i64 = 0;
    if (c.toInt64(ctx, &len_i64, len_v) != 0 or len_i64 < 0) return c.throwTypeError(ctx, "KV.batch: invalid array length");
    if (len_i64 > kv_store.MAX_BATCH_OPS) return c.throwRangeError(ctx, "KV.batch exceeds 256 operations");

    const n: usize = @intCast(len_i64);
    var ops_buf: [kv_store.MAX_BATCH_OPS]BatchOp = undefined;
    var owned_bufs: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned_bufs.items) |b| gpa.free(b);
        owned_bufs.deinit(gpa);
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = c.getPropertyUint32(ctx, argv[0], @intCast(i));
        defer c.freeValue(ctx, item);
        if (c.isObject(item) == 0) return c.throwTypeError(ctx, "KV.batch: each op must be an object");

        const type_v = c.getPropertyStr(ctx, item, "type");
        defer c.freeValue(ctx, type_v);
        if (c.isString(type_v) == 0) return c.throwTypeError(ctx, "KV.batch: op.type must be a string");
        var tlen: usize = 0;
        const tptr = c.toCStringLen(ctx, &tlen, type_v) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, tptr);
        const op_type = tptr[0..tlen];

        const key_v = c.getPropertyStr(ctx, item, "key");
        defer c.freeValue(ctx, key_v);
        if (c.isString(key_v) == 0) return c.throwTypeError(ctx, "KV.batch: op.key must be a string");
        var klen: usize = 0;
        const kptr = c.toCStringLen(ctx, &klen, key_v) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, kptr);
        const key_copy = gpa.dupe(u8, kptr[0..klen]) catch return c.throwOutOfMemory(ctx);
        owned_bufs.append(gpa, key_copy) catch {
            gpa.free(key_copy);
            return c.throwOutOfMemory(ctx);
        };

        if (std.mem.eql(u8, op_type, "check")) {
            const ver_v = c.getPropertyStr(ctx, item, "version");
            defer c.freeValue(ctx, ver_v);
            var ver: i64 = 0;
            if (c.toInt64(ctx, &ver, ver_v) != 0 or ver < 0) return c.throwTypeError(ctx, "KV.batch check: version must be >= 0");
            ops_buf[i] = .{ .check = .{ .key = key_copy, .expected_version = @intCast(ver) } };
        } else if (std.mem.eql(u8, op_type, "set")) {
            const val_v = c.getPropertyStr(ctx, item, "value");
            defer c.freeValue(ctx, val_v);
            var enc = encodeJsValue(ctx, val_v) catch |err| switch (err) {
                error.UnsupportedValue => return c.throwTypeError(ctx, "KV.batch set: unsupported value type"),
                error.JsException => return c.JS_EXCEPTION,
                error.OutOfMemory => return c.throwOutOfMemory(ctx),
            };
            defer enc.deinit(ctx);
            const val_copy = gpa.dupe(u8, enc.bytes) catch return c.throwOutOfMemory(ctx);
            owned_bufs.append(gpa, val_copy) catch {
                gpa.free(val_copy);
                return c.throwOutOfMemory(ctx);
            };
            const ttl_ms = parseTtlMs(ctx, item) catch |err| switch (err) {
                error.InvalidTtl => return c.throwRangeError(ctx, "KV.batch set: ttlMs must be >= 0"),
                else => return c.throwTypeError(ctx, "KV.batch set: invalid ttlMs"),
            };
            ops_buf[i] = .{ .set = .{ .key = key_copy, .value = val_copy, .tag = enc.tag, .ttl_ms = ttl_ms } };
        } else if (std.mem.eql(u8, op_type, "delete")) {
            ops_buf[i] = .{ .delete = .{ .key = key_copy } };
        } else if (std.mem.eql(u8, op_type, "incr")) {
            const dv = c.getPropertyStr(ctx, item, "delta");
            defer c.freeValue(ctx, dv);
            var delta: i64 = 1;
            if (c.isUndefined(dv) == 0) {
                if (c.toInt64(ctx, &delta, dv) != 0) return c.throwTypeError(ctx, "KV.batch incr: delta must be an integer");
            }
            const ttl_ms = parseTtlMs(ctx, item) catch |err| switch (err) {
                error.InvalidTtl => return c.throwRangeError(ctx, "KV.batch incr: ttlMs must be >= 0"),
                else => return c.throwTypeError(ctx, "KV.batch incr: invalid ttlMs"),
            };
            ops_buf[i] = .{ .incr = .{ .key = key_copy, .delta = delta, .ttl_ms = ttl_ms } };
        } else {
            return c.throwTypeError(ctx, "KV.batch: op.type must be check, set, delete, or incr");
        }
    }

    const res = store.batchAt(ops_buf[0..n], nowMs()) catch |err| return throwKvErr(ctx, err);
    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    _ = c.definePropertyValueStr(ctx, out, "ok", if (res.ok) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "version", c.newInt64(ctx, @intCast(res.version)), c.PROP_C_W_E);
    return out;
}

fn jsKvCompact(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    const cs = store.compactAt(nowMs()) catch |err| return throwKvErr(ctx, err);

    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    _ = c.definePropertyValueStr(ctx, out, "liveEntries", c.newInt64(ctx, cs.live_entries), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "bytesBefore", c.newInt64(ctx, @intCast(cs.bytes_before)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "bytesAfter", c.newInt64(ctx, @intCast(cs.bytes_after)), c.PROP_C_W_E);
    return out;
}

fn jsKvStats(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    const st = store.stats();

    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    _ = c.definePropertyValueStr(ctx, out, "entries", c.newInt64(ctx, st.entries), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "liveBytes", c.newInt64(ctx, @intCast(st.live_bytes)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "totalBytes", c.newInt64(ctx, @intCast(st.total_bytes)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "deadBytes", c.newInt64(ctx, @intCast(st.dead_bytes)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "version", c.newInt64(ctx, @intCast(st.version)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "closed", if (st.closed) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    return out;
}

fn jsKvClear(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkKvPerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    const store = &wrap.store;
    store.clearAt() catch |err| return throwKvErr(ctx, err);
    return c.JS_UNDEFINED;
}

fn jsKvClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    wrap.store.close();
    return c.JS_UNDEFINED;
}

// ── Setup ────────────────────────────────────────────────────────────────

pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    if (!kv_class_registered) {
        _ = c.newClassID(rt, &kv_class_id);
        kv_class_registered = true;
    }

    var kv_def = c.ClassDef{
        .class_name = "KV",
        .finalizer = kvFinalizer,
    };
    _ = c.newClass(rt, kv_class_id, &kv_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "get", c.newCFunction(ctx, jsKvGet, "get", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "getEntry", c.newCFunction(ctx, jsKvGetEntry, "getEntry", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "set", c.newCFunction(ctx, jsKvSet, "set", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "has", c.newCFunction(ctx, jsKvHas, "has", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "delete", c.newCFunction(ctx, jsKvDelete, "delete", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "incr", c.newCFunction(ctx, jsKvIncr, "incr", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "list", c.newCFunction(ctx, jsKvList, "list", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "batch", c.newCFunction(ctx, jsKvBatch, "batch", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "compact", c.newCFunction(ctx, jsKvCompact, "compact", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "stats", c.newCFunction(ctx, jsKvStats, "stats", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "clear", c.newCFunction(ctx, jsKvClear, "clear", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "close", c.newCFunction(ctx, jsKvClose, "close", 0), c.PROP_C_W_E);
    c.setClassProto(ctx, kv_class_id, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const kv_static = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, kv_static, "open", c.newCFunction(ctx, jsKvOpen, "open", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "KV", kv_static, c.PROP_C_W_E);
}

// ── Unit Tests ───────────────────────────────────────────────────────────

test "kv: QuickJS binding comprehensive round-trip and errors" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    setup(ctx);

    const script =
        \\(() => {
        \\  const db = KV.open(":memory:", { maxEntries: 32, sync: "none", autoCompact: false });
        \\  db.set("s", "hello", { ttlMs: 5000 });
        \\  db.set("u", new Uint8Array([1, 2, 3]).subarray(1));
        \\  db.set("e", new Uint8Array(0));
        \\  const ab = new ArrayBuffer(2); new Uint8Array(ab).set([7, 8]);
        \\  db.set("ab", ab);
        \\  db.set("j", { ok: true, n: 42 });
        \\  const ent = db.getEntry("s");
        \\  if (!ent || ent.value !== "hello" || ent.expiresAt === null) return false;
        \\  if (db.get("u").length !== 2 || db.get("e").length !== 0 || db.get("ab")[1] !== 8) return false;
        \\  if (db.get("j").n !== 42 || !db.has("j") || db.has("missing")) return false;
        \\  if (db.incr("cnt") !== 1 || db.incr("cnt", 4, { ttlMs: 5000 }) !== 5) return false;
        \\  const big1 = db.incr("big", 9007199254740992);
        \\  if (typeof big1 !== "bigint" || typeof db.get("big") !== "bigint") return false;
        \\  const l1 = db.list({ prefix: "s", start: "s", end: "z", limit: 5, reverse: true, keysOnly: true });
        \\  if (l1.length !== 1 || l1[0].value !== undefined) return false;
        \\  const bFail = db.batch([{ type: "check", key: "s", version: 999 }, { type: "delete", key: "s" }]);
        \\  if (bFail.ok !== false || !db.has("s")) return false;
        \\  const bOk = db.batch([
        \\    { type: "check", key: "s", version: ent.version },
        \\    { type: "set", key: "b1", value: "v1", ttlMs: 1000 },
        \\    { type: "incr", key: "cnt", delta: 2, ttlMs: 1000 },
        \\    { type: "delete", key: "u" },
        \\  ]);
        \\  if (!bOk.ok || db.get("cnt") !== 7 || db.has("u")) return false;
        \\  if (db.delete("b1") !== true || db.delete("b1") !== false) return false;
        \\  const cp = db.compact();
        \\  const st = db.stats();
        \\  if (cp.liveEntries !== st.entries || st.closed !== false) return false;
        \\  db.clear();
        \\  if (db.stats().entries !== 0) return false;
        \\  db.close();
        \\  const errs = [
        \\    () => KV.open(""),
        \\    () => KV.open("file:x"),
        \\    () => KV.open("a\0b"),
        \\    () => KV.open(123),
        \\    () => KV.open(":memory:", 123),
        \\    () => KV.open(":memory:", { maxEntries: 0 }),
        \\    () => KV.open(":memory:", { sync: "bad" }),
        \\    () => db.get("x"),
        \\    () => db.get(),
        \\    () => db.getEntry(),
        \\    () => db.has(),
        \\    () => db.delete(),
        \\    () => db.set("x", undefined),
        \\    () => db.set("x", "y", { ttlMs: -1 }),
        \\    () => db.set("x", "y", 123),
        \\    () => db.incr(),
        \\    () => db.incr("x", "bad"),
        \\    () => db.incr("x", 1, { ttlMs: -1 }),
        \\    () => db.list(123),
        \\    () => db.list({ limit: -1 }),
        \\    () => db.batch(123),
        \\    () => db.batch([123]),
        \\    () => db.batch([{ type: 123, key: "k" }]),
        \\    () => db.batch([{ type: "set", key: 123, value: "v" }]),
        \\    () => db.batch([{ type: "bogus", key: "k" }]),
        \\    () => db.batch([{ type: "check", key: "k", version: -1 }]),
        \\    () => db.batch([{ type: "set", key: "k", value: undefined }]),
        \\    () => db.batch([{ type: "incr", key: "k", delta: "x" }]),
        \\    () => db.compact(),
        \\    () => db.clear(),
        \\  ];
        \\  for (const fn of errs) {
        \\    let threw = false;
        \\    try { fn(); } catch (_) { threw = true; }
        \\    if (!threw) return false;
        \\  }
        \\  return true;
        \\})()
    ;
    const res = c.eval(ctx, script.ptr, script.len, "<kv-test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);

    const err_val = throwKvErr(ctx, error.Unexpected);
    try std.testing.expect(c.isException(err_val) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // File-backed open exercises canonicalize + permission check path
    const file_js =
        \\(() => {
        \\  try { const fk = KV.open("/tmp/ff-cov-kv-test.db"); fk.close(); return "opened"; }
        \\  catch (e) { return "denied"; }
        \\})()
    ;
    const fres = c.eval(ctx, file_js.ptr, file_js.len, "<kv-file>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, fres);
    try std.testing.expect(c.isException(fres) == 0);
    _ = std.c.unlink("/tmp/ff-cov-kv-test.db");
}

const std = @import("std");
const c = @import("../c.zig").c;

pub const MAX_COOKIE_HEADER_BYTES: usize = 16 * 1024;
pub const MAX_COOKIES_PER_HEADER: usize = 128;
pub const MAX_COOKIE_SERIALIZE_BYTES: usize = 8192;
pub const MAX_CACHE_ENTRIES: usize = 65_536;
pub const MAX_RATELIMIT_KEYS: usize = 65_536;

var cache_class_id: c.ClassID = 0;
var ratelimit_class_id: c.ClassID = 0;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn isValidCookieToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 256) return false;
    for (s) |ch| {
        if (ch <= 0x20 or ch >= 0x7f) return false;
        switch (ch) {
            '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn hasNoControlOrSemi(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f or ch == ';') return false;
    }
    return true;
}

fn jsCookiesParse(
    ctx: ?*c.Context,
    _: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    if (argc < 1 or c.isUndefined(argv[0]) != 0 or c.isNull(argv[0]) != 0) return out;

    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, ptr);
    if (len > MAX_COOKIE_HEADER_BYTES) {
        c.freeValue(ctx, out);
        return c.throwRangeError(ctx, "Cookie header exceeds maximum size");
    }

    const header = ptr[0..len];
    var it = std.mem.splitScalar(u8, header, ';');
    var count: usize = 0;
    while (it.next()) |raw_pair| {
        if (count >= MAX_COOKIES_PER_HEADER) break;
        const pair = std.mem.trim(u8, raw_pair, " \t\r\n");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const name = std.mem.trim(u8, pair[0..eq], " \t");
        if (name.len == 0) continue;
        var val = std.mem.trim(u8, pair[eq + 1 ..], " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }

        if (name.len > 256) continue;
        var key_buf: [257]u8 = undefined;
        @memcpy(key_buf[0..name.len], name);
        key_buf[name.len] = 0;
        const js_val = c.newStringLen(ctx, val.ptr, val.len);
        _ = c.definePropertyValueStr(ctx, out, @ptrCast(&key_buf), js_val, c.PROP_C_W_E);
        count += 1;
    }
    return out;
}

const CookieBuf = struct {
    data: [MAX_COOKIE_SERIALIZE_BYTES]u8 = undefined,
    len: usize = 0,

    fn append(self: *CookieBuf, s: []const u8) bool {
        std.debug.assert(self.len <= self.data.len);
        if (self.len + s.len > self.data.len) return false;
        @memcpy(self.data[self.len .. self.len + s.len], s);
        self.len += s.len;
        std.debug.assert(self.len <= self.data.len);
        return true;
    }
};

fn appendOptStr(
    ctx: ?*c.Context,
    opts: c.Value,
    prop: [*:0]const u8,
    prefix: []const u8,
    buf: *CookieBuf,
) bool {
    const v = c.getPropertyStr(ctx, opts, prop);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isNull(v) != 0) return true;
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, v) orelse return false;
    defer c.freeCString(ctx, ptr);
    const s = ptr[0..len];
    if (!hasNoControlOrSemi(s)) return false;
    return buf.append(prefix) and buf.append(s);
}

fn appendCookieOpts(ctx: ?*c.Context, opts: c.Value, buf: *CookieBuf) bool {
    const max_age_v = c.getPropertyStr(ctx, opts, "maxAge");
    defer c.freeValue(ctx, max_age_v);
    if (c.isUndefined(max_age_v) == 0 and c.isNull(max_age_v) == 0) {
        var age: i64 = 0;
        if (c.toInt64(ctx, &age, max_age_v) != 0) return false;
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "; Max-Age={d}", .{age}) catch return false;
        if (!buf.append(s)) return false;
    }
    if (!appendOptStr(ctx, opts, "domain", "; Domain=", buf)) return false;
    if (!appendOptStr(ctx, opts, "path", "; Path=", buf)) return false;

    const http_v = c.getPropertyStr(ctx, opts, "httpOnly");
    defer c.freeValue(ctx, http_v);
    if (c.toBool(ctx, http_v) > 0 and !buf.append("; HttpOnly")) return false;

    const sec_v = c.getPropertyStr(ctx, opts, "secure");
    defer c.freeValue(ctx, sec_v);
    if (c.toBool(ctx, sec_v) > 0 and !buf.append("; Secure")) return false;

    const ss_v = c.getPropertyStr(ctx, opts, "sameSite");
    defer c.freeValue(ctx, ss_v);
    if (c.isString(ss_v) != 0) {
        var slen: usize = 0;
        const sptr = c.toCStringLen(ctx, &slen, ss_v) orelse return false;
        defer c.freeCString(ctx, sptr);
        const ss = sptr[0..slen];
        if (std.ascii.eqlIgnoreCase(ss, "strict")) {
            if (!buf.append("; SameSite=Strict")) return false;
        } else if (std.ascii.eqlIgnoreCase(ss, "lax")) {
            if (!buf.append("; SameSite=Lax")) return false;
        } else if (std.ascii.eqlIgnoreCase(ss, "none")) {
            if (!buf.append("; SameSite=None")) return false;
        } else return false;
    }
    return true;
}

fn jsCookiesSerialize(
    ctx: ?*c.Context,
    _: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "cookies.serialize(name, value, opts?) requires name and value");
    var nlen: usize = 0;
    const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, nptr);
    const name = nptr[0..nlen];
    if (!isValidCookieToken(name)) return c.throwTypeError(ctx, "Invalid cookie name");

    var vlen: usize = 0;
    const vptr = c.toCStringLen(ctx, &vlen, argv[1]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, vptr);
    const val = vptr[0..vlen];
    if (!hasNoControlOrSemi(val)) return c.throwTypeError(ctx, "Invalid cookie value");

    var buf = CookieBuf{};
    if (!buf.append(name) or !buf.append("=") or !buf.append(val)) {
        return c.throwRangeError(ctx, "Serialized cookie exceeds maximum size");
    }
    if (argc >= 3 and c.isObject(argv[2]) != 0) {
        if (!appendCookieOpts(ctx, argv[2], &buf)) {
            return c.throwTypeError(ctx, "Invalid or oversized cookie option");
        }
    }
    return c.newStringLen(ctx, &buf.data, buf.len);
}

const CacheEntry = struct {
    key: []const u8,
    val: c.Value,
    expires_ms: i64,
    prev: ?*CacheEntry = null,
    next: ?*CacheEntry = null,
};

const CacheState = struct {
    map: std.StringHashMapUnmanaged(*CacheEntry) = .{},
    head: ?*CacheEntry = null,
    tail: ?*CacheEntry = null,
    max_size: usize = 1024,
    default_ttl_ms: i64 = 0,

    fn unlink(self: *CacheState, entry: *CacheEntry) void {
        if (entry.prev) |p| p.next = entry.next else self.head = entry.next;
        if (entry.next) |n| n.prev = entry.prev else self.tail = entry.prev;
        entry.prev = null;
        entry.next = null;
    }

    fn pushFront(self: *CacheState, entry: *CacheEntry) void {
        entry.prev = null;
        entry.next = self.head;
        if (self.head) |h| h.prev = entry else self.tail = entry;
        self.head = entry;
        std.debug.assert(self.head == entry);
        std.debug.assert(self.tail != null);
    }

    fn removeEntry(self: *CacheState, rt: ?*c.Runtime, entry: *CacheEntry) void {
        const gpa = std.heap.smp_allocator;
        _ = self.map.remove(entry.key);
        self.unlink(entry);
        c.freeValueRT(rt, entry.val);
        gpa.free(entry.key);
        gpa.destroy(entry);
        std.debug.assert(self.map.count() <= self.max_size);
    }
};

fn cacheGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, cache_class_id) orelse return;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    var cur = state.head;
    var steps: usize = 0;
    while (cur) |entry| : (steps += 1) {
        std.debug.assert(steps <= MAX_CACHE_ENTRIES);
        c.markValue(rt, entry.val, mark_func);
        cur = entry.next;
    }
}

fn cacheFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, cache_class_id) orelse return;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    const gpa = std.heap.smp_allocator;
    var cur = state.head;
    while (cur) |entry| {
        const nxt = entry.next;
        c.freeValueRT(rt, entry.val);
        gpa.free(entry.key);
        gpa.destroy(entry);
        cur = nxt;
    }
    state.map.deinit(gpa);
    gpa.destroy(state);
}

fn jsCacheConstructor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    var max_size: usize = 1024;
    var default_ttl_ms: i64 = 0;
    if (argc >= 1 and c.isObject(argv[0]) != 0) {
        const ms_v = c.getPropertyStr(ctx, argv[0], "maxSize");
        defer c.freeValue(ctx, ms_v);
        if (c.isUndefined(ms_v) == 0) {
            var ms: i64 = 0;
            if (c.toInt64(ctx, &ms, ms_v) != 0 or ms < 1 or ms > MAX_CACHE_ENTRIES) {
                return c.throwRangeError(ctx, "Cache maxSize must be between 1 and 65536");
            }
            max_size = @intCast(ms);
        }
        const ttl_v = c.getPropertyStr(ctx, argv[0], "defaultTtlMs");
        defer c.freeValue(ctx, ttl_v);
        if (c.isUndefined(ttl_v) == 0) {
            if (c.toInt64(ctx, &default_ttl_ms, ttl_v) != 0 or default_ttl_ms < 0) {
                return c.throwRangeError(ctx, "Cache defaultTtlMs must be >= 0");
            }
        }
    }

    const state = std.heap.smp_allocator.create(CacheState) catch return c.throwOutOfMemory(ctx);
    state.* = .{ .max_size = max_size, .default_ttl_ms = default_ttl_ms };

    const proto = if (c.isUndefined(new_target) == 0) blk: {
        const p = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isException(p) != 0 or c.isObject(p) == 0) {
            c.freeValue(ctx, p);
            break :blk c.getClassProto(ctx, cache_class_id);
        }
        break :blk p;
    } else c.getClassProto(ctx, cache_class_id);
    defer c.freeValue(ctx, proto);

    const obj = c.newObjectProtoClass(ctx, proto, cache_class_id);
    if (c.isException(obj) != 0) {
        std.heap.smp_allocator.destroy(state);
        return obj;
    }
    c.setOpaque(obj, state);
    return obj;
}

fn cacheLookupActive(ctx: ?*c.Context, state: *CacheState, key: []const u8) ?*CacheEntry {
    const entry = state.map.get(key) orelse return null;
    if (entry.expires_ms > 0 and nowMs() >= entry.expires_ms) {
        state.removeEntry(c.getRuntime(ctx), entry);
        return null;
    }
    state.unlink(entry);
    state.pushFront(entry);
    return entry;
}

fn jsCacheGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_UNDEFINED;
    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const entry = cacheLookupActive(ctx, state, kptr[0..klen]) orelse return c.JS_UNDEFINED;
    return c.dupValue(ctx, entry.val);
}

fn jsCacheHas(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_FALSE;
    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);
    return if (cacheLookupActive(ctx, state, kptr[0..klen]) != null) c.JS_TRUE else c.JS_FALSE;
}

fn jsCacheSet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    if (argc < 2) return c.throwTypeError(ctx, "Cache.set(key, value, ttlMs?) requires key and value");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);
    const key = kptr[0..klen];

    var ttl_ms: i64 = state.default_ttl_ms;
    if (argc >= 3 and c.isUndefined(argv[2]) == 0 and c.isNull(argv[2]) == 0) {
        if (c.toInt64(ctx, &ttl_ms, argv[2]) != 0 or ttl_ms < 0) {
            return c.throwRangeError(ctx, "ttlMs must be >= 0");
        }
    }
    const expires_ms: i64 = if (ttl_ms > 0) nowMs() + ttl_ms else 0;
    const rt = c.getRuntime(ctx);

    if (state.map.get(key)) |existing| {
        c.freeValueRT(rt, existing.val);
        existing.val = c.dupValue(ctx, argv[1]);
        existing.expires_ms = expires_ms;
        state.unlink(existing);
        state.pushFront(existing);
        return c.dupValue(ctx, this_val);
    }

    if (state.map.count() >= state.max_size) {
        if (state.tail) |lru| state.removeEntry(rt, lru);
    }

    const gpa = std.heap.smp_allocator;
    const owned_key = gpa.dupe(u8, key) catch return c.throwOutOfMemory(ctx);
    const entry = gpa.create(CacheEntry) catch {
        gpa.free(owned_key);
        return c.throwOutOfMemory(ctx);
    };
    entry.* = .{ .key = owned_key, .val = c.dupValue(ctx, argv[1]), .expires_ms = expires_ms };
    state.map.put(gpa, owned_key, entry) catch {
        c.freeValueRT(rt, entry.val);
        gpa.free(owned_key);
        gpa.destroy(entry);
        return c.throwOutOfMemory(ctx);
    };
    state.pushFront(entry);
    std.debug.assert(state.map.count() <= state.max_size);
    return c.dupValue(ctx, this_val);
}

fn jsCacheDelete(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_FALSE;
    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);

    const entry = state.map.get(kptr[0..klen]) orelse return c.JS_FALSE;
    state.removeEntry(c.getRuntime(ctx), entry);
    return c.JS_TRUE;
}

fn jsCacheClear(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    const rt = c.getRuntime(ctx);
    const gpa = std.heap.smp_allocator;
    var cur = state.head;
    while (cur) |entry| {
        const nxt = entry.next;
        c.freeValueRT(rt, entry.val);
        gpa.free(entry.key);
        gpa.destroy(entry);
        cur = nxt;
    }
    state.map.clearRetainingCapacity();
    state.head = null;
    state.tail = null;
    return c.JS_UNDEFINED;
}

fn jsCacheSizeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, cache_class_id) orelse return c.JS_EXCEPTION;
    const state: *CacheState = @ptrCast(@alignCast(ptr));
    return c.newInt64(ctx, @intCast(state.map.count()));
}

const WindowEntry = struct {
    count: u32,
    reset_ms: i64,
};

pub const RateLimitResult = struct {
    allowed: bool,
    remaining: u32,
    reset_ms: i64,
};

pub const RateLimiterState = struct {
    map: std.StringHashMapUnmanaged(WindowEntry) = .{},
    max_requests: u32 = 60,
    window_ms: i64 = 60_000,
    max_keys: usize = 16_384,

    pub fn deinit(self: *RateLimiterState, alloc: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.map.deinit(alloc);
    }

    pub fn checkKey(self: *RateLimiterState, alloc: std.mem.Allocator, key: []const u8, now: i64) error{OutOfMemory}!RateLimitResult {
        std.debug.assert(self.max_requests > 0);
        std.debug.assert(self.window_ms > 0);
        if (self.map.getPtr(key)) |entry| {
            var allowed = true;
            if (now >= entry.reset_ms) {
                entry.count = 1;
                entry.reset_ms = now + self.window_ms;
            } else if (entry.count < self.max_requests) {
                entry.count += 1;
            } else {
                allowed = false;
            }
            return .{
                .allowed = allowed,
                .remaining = self.max_requests - entry.count,
                .reset_ms = @max(@as(i64, 0), entry.reset_ms - now),
            };
        }

        if (self.map.count() >= self.max_keys) {
            sweepExpiredKeys(self, alloc, now);
            // Fail closed when saturated with active keys so an attacker
            // cycling keys cannot evict tracked counters.
            if (self.map.count() >= self.max_keys) {
                var min_reset: i64 = now + self.window_ms;
                var vit = self.map.valueIterator();
                while (vit.next()) |entry| {
                    if (entry.reset_ms < min_reset) min_reset = entry.reset_ms;
                }
                return .{
                    .allowed = false,
                    .remaining = 0,
                    .reset_ms = @max(@as(i64, 0), min_reset - now),
                };
            }
        }

        const owned = try alloc.dupe(u8, key);
        errdefer alloc.free(owned);
        try self.map.put(alloc, owned, .{ .count = 1, .reset_ms = now + self.window_ms });
        return .{
            .allowed = true,
            .remaining = self.max_requests - 1,
            .reset_ms = self.window_ms,
        };
    }
};

fn sweepExpiredKeys(state: *RateLimiterState, alloc: std.mem.Allocator, now: i64) void {
    var batch: [64][]const u8 = undefined;
    var rounds: usize = 0;
    const max_rounds = (state.max_keys / batch.len) + 1;
    while (rounds <= max_rounds) : (rounds += 1) {
        var batch_len: usize = 0;
        var it = state.map.iterator();
        while (it.next()) |kv| {
            if (now >= kv.value_ptr.reset_ms) {
                batch[batch_len] = kv.key_ptr.*;
                batch_len += 1;
                if (batch_len == batch.len) break;
            }
        }
        if (batch_len == 0) break;
        for (batch[0..batch_len]) |k| {
            _ = state.map.remove(k);
            alloc.free(k);
        }
        if (batch_len < batch.len) break;
    }
}

fn ratelimitFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, ratelimit_class_id) orelse return;
    const state: *RateLimiterState = @ptrCast(@alignCast(ptr));
    const gpa = std.heap.smp_allocator;
    var it = state.map.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    state.map.deinit(gpa);
    gpa.destroy(state);
}

fn jsRateLimiterConstructor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    var max_requests: u32 = 60;
    var window_ms: i64 = 60_000;
    var max_keys: usize = 16_384;
    if (argc >= 1 and c.isObject(argv[0]) != 0) {
        const mr_v = c.getPropertyStr(ctx, argv[0], "maxRequests");
        defer c.freeValue(ctx, mr_v);
        if (c.isUndefined(mr_v) == 0) {
            if (c.toUint32(ctx, &max_requests, mr_v) != 0 or max_requests == 0) {
                return c.throwRangeError(ctx, "RateLimiter maxRequests must be > 0");
            }
        }
        const wm_v = c.getPropertyStr(ctx, argv[0], "windowMs");
        defer c.freeValue(ctx, wm_v);
        if (c.isUndefined(wm_v) == 0) {
            if (c.toInt64(ctx, &window_ms, wm_v) != 0 or window_ms <= 0) {
                return c.throwRangeError(ctx, "RateLimiter windowMs must be > 0");
            }
        }
        const mk_v = c.getPropertyStr(ctx, argv[0], "maxKeys");
        defer c.freeValue(ctx, mk_v);
        if (c.isUndefined(mk_v) == 0) {
            var mk: i64 = 0;
            if (c.toInt64(ctx, &mk, mk_v) != 0 or mk < 1 or mk > MAX_RATELIMIT_KEYS) {
                return c.throwRangeError(ctx, "RateLimiter maxKeys must be between 1 and 65536");
            }
            max_keys = @intCast(mk);
        }
    }

    const state = std.heap.smp_allocator.create(RateLimiterState) catch return c.throwOutOfMemory(ctx);
    state.* = .{ .max_requests = max_requests, .window_ms = window_ms, .max_keys = max_keys };

    const proto = if (c.isUndefined(new_target) == 0) blk: {
        const p = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isException(p) != 0 or c.isObject(p) == 0) {
            c.freeValue(ctx, p);
            break :blk c.getClassProto(ctx, ratelimit_class_id);
        }
        break :blk p;
    } else c.getClassProto(ctx, ratelimit_class_id);
    defer c.freeValue(ctx, proto);

    const obj = c.newObjectProtoClass(ctx, proto, ratelimit_class_id);
    if (c.isException(obj) != 0) {
        std.heap.smp_allocator.destroy(state);
        return obj;
    }
    c.setOpaque(obj, state);
    return obj;
}

fn jsRateLimiterCheck(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, ratelimit_class_id) orelse return c.JS_EXCEPTION;
    const state: *RateLimiterState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.throwTypeError(ctx, "RateLimiter.check(key) requires a key");

    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);
    const key = kptr[0..klen];

    const now = nowMs();
    const gpa = std.heap.smp_allocator;
    const result = state.checkKey(gpa, key, now) catch return c.throwOutOfMemory(ctx);
    const allowed = result.allowed;
    const remaining = result.remaining;
    const reset_ms = result.reset_ms;

    std.debug.assert(remaining <= state.max_requests);
    const res = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, res, "allowed", if (allowed) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res, "remaining", c.newUint32(ctx, remaining), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res, "resetMs", c.newInt64(ctx, reset_ms), c.PROP_C_W_E);
    return res;
}

fn jsRateLimiterReset(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, ratelimit_class_id) orelse return c.JS_EXCEPTION;
    const state: *RateLimiterState = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_FALSE;
    var klen: usize = 0;
    const kptr = c.toCStringLen(ctx, &klen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kptr);
    if (state.map.fetchRemove(kptr[0..klen])) |kv| {
        std.heap.smp_allocator.free(kv.key);
        return c.JS_TRUE;
    }
    return c.JS_FALSE;
}

fn jsRateLimiterClear(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, ratelimit_class_id) orelse return c.JS_EXCEPTION;
    const state: *RateLimiterState = @ptrCast(@alignCast(ptr));
    var it = state.map.keyIterator();
    while (it.next()) |k| std.heap.smp_allocator.free(k.*);
    state.map.clearRetainingCapacity();
    return c.JS_UNDEFINED;
}

const cache_class_def = c.ClassDef{
    .class_name = "Cache",
    .finalizer = cacheFinalizer,
    .gc_mark = cacheGcMark,
    .call = null,
    .exotic = null,
};

const ratelimit_class_def = c.ClassDef{
    .class_name = "RateLimiter",
    .finalizer = ratelimitFinalizer,
    .gc_mark = null,
    .call = null,
    .exotic = null,
};

fn setupCacheClass(ctx: ?*c.Context, global: c.Value) void {
    const rt = c.getRuntime(ctx);
    if (cache_class_id == 0) _ = c.newClassID(rt, &cache_class_id);
    _ = c.newClass(rt, cache_class_id, &cache_class_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "get", c.newCFunction(ctx, jsCacheGet, "get", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "set", c.newCFunction(ctx, jsCacheSet, "set", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "has", c.newCFunction(ctx, jsCacheHas, "has", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "delete", c.newCFunction(ctx, jsCacheDelete, "delete", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "clear", c.newCFunction(ctx, jsCacheClear, "clear", 0), c.PROP_C_W_E);
    const size_atom = c.newAtom(ctx, "size");
    defer c.freeAtom(ctx, size_atom);
    _ = c.definePropertyGetSet(
        ctx,
        proto,
        size_atom,
        c.newCFunction(ctx, jsCacheSizeGetter, "get size", 0),
        c.JS_UNDEFINED,
        c.PROP_CONFIGURABLE,
    );
    c.setClassProto(ctx, cache_class_id, c.dupValue(ctx, proto));

    const ctor = c.newCFunction2(ctx, jsCacheConstructor, "Cache", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.freeValue(ctx, proto);
    _ = c.definePropertyValueStr(ctx, global, "Cache", ctor, c.PROP_C_W_E);
}

fn setupRateLimiterClass(ctx: ?*c.Context, global: c.Value) void {
    const rt = c.getRuntime(ctx);
    if (ratelimit_class_id == 0) _ = c.newClassID(rt, &ratelimit_class_id);
    _ = c.newClass(rt, ratelimit_class_id, &ratelimit_class_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "check", c.newCFunction(ctx, jsRateLimiterCheck, "check", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "reset", c.newCFunction(ctx, jsRateLimiterReset, "reset", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "clear", c.newCFunction(ctx, jsRateLimiterClear, "clear", 0), c.PROP_C_W_E);
    c.setClassProto(ctx, ratelimit_class_id, c.dupValue(ctx, proto));

    const ctor = c.newCFunction2(ctx, jsRateLimiterConstructor, "RateLimiter", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.freeValue(ctx, proto);
    _ = c.definePropertyValueStr(ctx, global, "RateLimiter", ctor, c.PROP_C_W_E);
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const cookies_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, cookies_obj, "parse", c.newCFunction(ctx, jsCookiesParse, "parse", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, cookies_obj, "serialize", c.newCFunction(ctx, jsCookiesSerialize, "serialize", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "cookies", cookies_obj, c.PROP_C_W_E);

    setupCacheClass(ctx, global);
    setupRateLimiterClass(ctx, global);
}

test "cookies, Cache, RateLimiter comprehensive JS tests" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const script =
        \\// cookies.parse edge cases
        \\const pEmpty = cookies.parse();
        \\const pNull = cookies.parse(null);
        \\const parsed = cookies.parse(' ; badpair ; =noname ; sid=abc123; theme="dark"');
        \\let cookieErrs = 0;
        \\try { cookies.parse("a=1;".repeat(5000)); } catch (_) { cookieErrs++; }
        \\
        \\// cookies.serialize options & validation errors
        \\const hdr1 = cookies.serialize("sid", "abc", {
        \\  domain: "example.com", path: "/", maxAge: 60, httpOnly: true, secure: true, sameSite: "strict"
        \\});
        \\const hdr2 = cookies.serialize("a", "b", { sameSite: "lax" });
        \\const hdr3 = cookies.serialize("a", "b", { sameSite: "none" });
        \\try { cookies.serialize("a"); } catch (_) { cookieErrs++; }
        \\try { cookies.serialize("bad;name", "v"); } catch (_) { cookieErrs++; }
        \\try { cookies.serialize("ok", "bad;val"); } catch (_) { cookieErrs++; }
        \\try { cookies.serialize("ok", "v", { sameSite: "bogus" }); } catch (_) { cookieErrs++; }
        \\try { cookies.serialize("ok", "v", { domain: "a;b" }); } catch (_) { cookieErrs++; }
        \\try { cookies.serialize("ok", "v", { maxAge: Symbol() }); } catch (_) { cookieErrs++; }
        \\
        \\// Cache: TTL, overwrite, delete, clear, GC, error paths
        \\const cache = new Cache({ maxSize: 2, defaultTtlMs: 5000 });
        \\cache.set("a", { n: 1 }).set("b", { n: 2 }).set("a", { n: 10 }, 1000);
        \\cache.set("c", { n: 3 }); // evicts "b"
        \\cache.clear(); // clear non-empty cache
        \\cache.set("a", { n: 10 }, 1000);
        \\cache.set("exp", 99, 1);
        \\const t0 = Date.now();
        \\while (Date.now() - t0 < 5) {}
        \\const expiredGone = !cache.has("exp") && cache.get("exp") === undefined;
        \\const hitA = cache.get("a") && cache.get("a").n === 10;
        \\const delOk = cache.delete("a") && !cache.delete("missing") && !cache.delete();
        \\const noArgGet = cache.get() === undefined && !cache.has();
        \\cache.clear();
        \\try { cookies.serialize("big", "x".repeat(9000)); } catch (_) { cookieErrs++; }
        \\globalThis.__cacheKeep = new Cache();
        \\globalThis.__cacheKeep.set("kept", { v: 1 });
        \\(() => {
        \\  const tmpC = new Cache();
        \\  tmpC.set("x", { y: 2 });
        \\  const tmpRl = new RateLimiter();
        \\  tmpRl.check("k1");
        \\  Reflect.construct(Cache, [], Object.assign(function(){}, { prototype: 123 }));
        \\  Reflect.construct(RateLimiter, [], Object.assign(function(){}, { prototype: 123 }));
        \\})();
        \\let cacheErrs = 0;
        \\try { new Cache({ maxSize: 0 }); } catch (_) { cacheErrs++; }
        \\try { new Cache({ defaultTtlMs: -1 }); } catch (_) { cacheErrs++; }
        \\try { cache.set("k"); } catch (_) { cacheErrs++; }
        \\try { cache.set("k", 1, -5); } catch (_) { cacheErrs++; }
        \\
        \\// RateLimiter: window expiry, maxKeys eviction, reset, clear, error paths
        \\const rl = new RateLimiter({ maxRequests: 2, windowMs: 2, maxKeys: 2 });
        \\const r1 = rl.check("ip1");
        \\const r2 = rl.check("ip1");
        \\const r3 = rl.check("ip1");
        \\const tw = Date.now();
        \\while (Date.now() - tw < 5) {}
        \\const rAfterExp = rl.check("ip1");
        \\rl.check("ip2");
        \\const rSat = rl.check("ip3"); // saturated: fails closed without evicting ip1/ip2
        \\const tw2 = Date.now();
        \\while (Date.now() - tw2 < 5) {}
        \\const rAfterSweep = rl.check("ip3"); // expired entries swept, ip3 admitted
        \\const rst = rl.reset("ip3") && !rl.reset("missing") && !rl.reset();
        \\rl.clear();
        \\let rlErrs = 0;
        \\try { new RateLimiter({ maxRequests: 0 }); } catch (_) { rlErrs++; }
        \\try { new RateLimiter({ windowMs: 0 }); } catch (_) { rlErrs++; }
        \\try { new RateLimiter({ maxKeys: 0 }); } catch (_) { rlErrs++; }
        \\try { rl.check(); } catch (_) { rlErrs++; }
        \\
        \\Object.keys(pEmpty).length === 0 && Object.keys(pNull).length === 0 &&
        \\parsed.sid === "abc123" && parsed.theme === "dark" && cookieErrs === 8 && hitA &&
        \\hdr1.includes("Domain=example.com") && hdr1.includes("SameSite=Strict") &&
        \\hdr2.includes("SameSite=Lax") && hdr3.includes("SameSite=None") &&
        \\expiredGone && delOk && noArgGet && cache.size === 0 && cacheErrs === 4 &&
        \\r1.allowed && r2.allowed && !r3.allowed && rAfterExp.allowed && !rSat.allowed && rAfterSweep.allowed && rst && rlErrs === 4
    ;
    const val = c.eval(ctx, script, script.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, val);
    try std.testing.expect(c.isException(val) == 0);
    try std.testing.expect(c.toBool(ctx, val) > 0);
    c.runGC(rt);
}

test "RateLimiter sweeps expired keys and fails closed on active saturation" {
    var rl = RateLimiterState{ .max_requests = 1, .window_ms = 100, .max_keys = 2 };
    defer rl.deinit(std.testing.allocator);

    try std.testing.expect((try rl.checkKey(std.testing.allocator, "a", 1000)).allowed);
    try std.testing.expect(!(try rl.checkKey(std.testing.allocator, "a", 1010)).allowed);
    try std.testing.expect((try rl.checkKey(std.testing.allocator, "b", 1020)).allowed);

    // Saturated with active keys: new key fails closed, active key "a" stays blocked.
    try std.testing.expect(!(try rl.checkKey(std.testing.allocator, "attacker1", 1030)).allowed);
    try std.testing.expect(!(try rl.checkKey(std.testing.allocator, "a", 1040)).allowed);

    // After "a" expires at 1100, sweepExpiredKeys reclaims it for "c".
    try std.testing.expect((try rl.checkKey(std.testing.allocator, "c", 1105)).allowed);
}

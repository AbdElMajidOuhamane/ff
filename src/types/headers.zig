const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig").c;
const web_events = @import("../api/web_events.zig");
const gpa = std.heap.smp_allocator;
const simd = std.simd;

pub var headers_class_id: c.ClassID = 0;

// ── DOD design note (skill: zig-data-oriented-design) ──
// Manual SoA: `entries: ArrayList(Entry)` 16B stride scanned by every
// get/has/forEach, plus dense byte pools `names`/`values`.
// `std.MultiArrayList(Entry)` was considered and rejected: name/value
// bytes are variable-length pools addressed by stable `off/len` indices,
// so splitting Entry into separate field arrays buys nothing while
// complicating stable indexing. Static SoA (like http_native 512-slot
// columns) is wrong here — header count per request is small (4-16)
// and lifetime is JS-GC bound, not a fixed slot array.

fn throwTypeError(ctx: ?*c.Context, msg: []const u8) void {
    _ = c.throwTypeError(ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
}

fn zigStringToJS(ctx: ?*c.Context, str: []const u8) c.Value {
    return c.newStringLen(ctx, str.ptr, @intCast(str.len));
}

const ExtractedStr = struct {
    slice: []const u8,
    heap: ?[:0]u8 = null,
    fn deinit(self: ExtractedStr) void {
        if (self.heap) |h| gpa.free(h);
    }
};

/// Upper bound on headers accepted from one JS init value. Without it a
/// sparse array (`new Array(2**31)`) reserves ~90 GB and then walks 2^31
/// properties: two unbounded quantities driven by JS input.
pub const MAX_HEADERS_INIT: c_uint = 2048;

fn extractStringAuto(ctx: ?*c.Context, val: c.Value, stack_buf: []u8) ?ExtractedStr {
    const cstr = c.toCString(ctx, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    const len = std.mem.len(cstr);
    if (len == 0) return .{ .slice = "" };
    if (len <= stack_buf.len) {
        @memcpy(stack_buf[0..len], cstr[0..len]);
        return .{ .slice = stack_buf[0..len] };
    }
    const heap_buf = gpa.allocSentinel(u8, len, 0) catch return null;
    @memcpy(heap_buf[0..len], cstr[0..len]);
    return .{ .slice = heap_buf, .heap = heap_buf };
}

fn lowerAsciiSimd(buf: []u8) void {
    const N = simd.suggestVectorLength(u8) orelse 16;
    const V = @Vector(N, u8);
    const spl_a: V = @splat('A');
    const spl_z: V = @splat('Z');
    const spl_32: V = @splat(0x20);
    const spl_0: V = @splat(0);
    var i: usize = 0;
    const tail = buf.len % N;
    const main_end = buf.len - tail;
    while (i < main_end) : (i += N) {
        var v: V = buf[i..][0..N].*;
        const upper = (v >= spl_a) & (v <= spl_z);
        v += @select(u8, upper, spl_32, spl_0);
        const arr: [N]u8 = v;
        buf[i..][0..N].* = arr;
    }
    while (i < buf.len) : (i += 1) {
        buf[i] = std.ascii.toLower(buf[i]);
    }
}

// ── Header syntax validation (RFC 7230 §3.2) ──
// Why here and not in the consumers: std.http.Client writes extra_headers
// verbatim ("name: value\r\n") and only *asserts* CR/LF-freedom under
// `std.debug.runtime_safety` (Client.zig request()). ReleaseFast is the
// shipped mode, so a CRLF-bearing value reaches the wire and splits the
// request. Validating at the dense-pool append keeps it one pass, zero alloc.

inline fn isTchar(ch: u8) bool {
    return switch (ch) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        '0'...'9', 'a'...'z', 'A'...'Z' => true,
        else => false,
    };
}

/// RFC 7230 token — the only byte class legal in a field-name.
fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        if (!isTchar(ch)) return false;
    }
    return true;
}

/// RFC 7230 field-value: HTAB, SP, VCHAR (0x21-0x7E) and obs-text (0x80-0xFF).
/// CR, LF, NUL and every other CTL are refused.
fn validHeaderValue(value: []const u8) bool {
    for (value) |ch| {
        if (ch == '\r' or ch == '\n' or ch == 0) return false;
        if (ch < 0x20 and ch != '\t') return false;
        if (ch == 0x7f) return false;
    }
    return true;
}

pub fn validHeaderPair(name: []const u8, value: []const u8) bool {
    return validHeaderName(name) and validHeaderValue(value);
}

// Gap-6 fix: stored names are ALWAYS lowercase (tryAppendEntry lowercases
// at insert), so per-scan `eqlIgnoreCase` re-cases both sides on every
// element. Lower the query ONCE per call into caller stack storage, then
// compare with plain `mem.eql`. Returns null when `name` exceeds `buf`
// (pathological >128B header name) — the caller then falls back to
// eqlIgnoreCase, preserving exact semantics in all cases.
// SIMD (§9): the lowering itself goes through lowerAsciiSimd (same helper
// as the insert path) instead of a scalar toLower loop.
fn lowerQuery(name: []const u8, buf: []u8) ?[]u8 {
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    lowerAsciiSimd(buf[0..name.len]);
    return buf[0..name.len];
}

inline fn nameMatches(stored_lower: []const u8, query: []const u8, query_lower: ?[]const u8) bool {
    if (query_lower) |q| return std.mem.eql(u8, stored_lower, q);
    return std.ascii.eqlIgnoreCase(stored_lower, query);
}

// ── Oracle test: SIMD lowercase must match std.ascii.toLower exactly ──
// Covers every byte value at full 256B width plus vector-boundary lengths
// with deterministic fill (the justified-SIMD pattern needs a scalar
// oracle, like unmask's — see ws_native.zig).
test "lowerAsciiSimd matches std.ascii.toLower" {
    // 1. Every byte value 0..255 in one 256B pass.
    var full: [256]u8 = undefined;
    var want: [256]u8 = undefined;
    for (0..256) |b| {
        full[b] = @intCast(b);
        want[b] = std.ascii.toLower(@intCast(b));
    }
    lowerAsciiSimd(&full);
    try std.testing.expectEqualSlices(u8, &want, &full);
    // 2. Boundary lengths around the vector width(s).
    const lens = [_]usize{ 0, 1, 3, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128 };
    var buf: [128]u8 = undefined;
    var exp: [128]u8 = undefined;
    for (lens) |len| {
        for (0..len) |i| buf[i] = @intCast((i * 131 + len * 7) & 0xff);
        for (0..len) |i| exp[i] = std.ascii.toLower(buf[i]);
        lowerAsciiSimd(buf[0..len]);
        try std.testing.expectEqualSlices(u8, exp[0..len], buf[0..len]);
    }
}

test "header syntax validation refuses injection primitives" {
    // Legal.
    try std.testing.expect(validHeaderPair("x-api-key", "abc"));
    try std.testing.expect(validHeaderPair("x-api-key", "héllo")); // obs-text
    try std.testing.expect(validHeaderPair("x-api-key", "a\tb")); // HTAB
    try std.testing.expect(validHeaderPair("x-api-key", ""));
    // Request-splitting primitives.
    try std.testing.expect(!validHeaderPair("x-api-key", "a\r\nX-Injected: 1"));
    try std.testing.expect(!validHeaderPair("x-api-key", "a\nb"));
    try std.testing.expect(!validHeaderPair("x-api-key", "a\x00b"));
    try std.testing.expect(!validHeaderPair("x-api-key", "a\r"));
    // Illegal names.
    try std.testing.expect(!validHeaderPair("bad name", "v"));
    try std.testing.expect(!validHeaderPair("bad:name", "v"));
    try std.testing.expect(!validHeaderPair("bad\r\nname", "v"));
    try std.testing.expect(!validHeaderPair("", "v"));
}

test "tryAppendEntry rejects CRLF instead of storing it" {
    var h = HeadersData.init();
    defer h.deinit();
    try h.tryAppendEntry("x-ok", "v");
    try std.testing.expectError(error.InvalidHeader, h.tryAppendEntry("x-bad", "a\r\nb"));
    try std.testing.expectError(error.InvalidHeader, h.tryAppendEntry("bad name", "v"));
    try std.testing.expectEqual(@as(usize, 1), h.len());
}

pub const Pair = struct { name: []const u8, value: []const u8 };
const Entry = struct {
    name_off: u32,
    name_len: u32,
    val_off: u32,
    val_len: u32,
};
comptime {
    std.debug.assert(@sizeOf(Entry) == 16);
    std.debug.assert(@alignOf(Entry) == 4);
}

// C1 FIX: HeadersData shell freelist — one `gpa.create` per fetch() call
// (api/fetch.zig) and per `new Headers()` otherwise. The 128B shell is
// pooled; the byte pools themselves are NOT retained (deinit frees them),
// so idle RSS never grows — only the create/destroy churn disappears.
// Pooling happens ONLY on the refcount-0 path below, never while a JS
// object references the container. JS-thread-only (no atomics needed).
const HDR_POOL_MAX: usize = 32;
var hdr_pool: [HDR_POOL_MAX]*HeadersData = undefined;
var hdr_pool_n: usize = 0;
// async_fetch releases fetch-owned header containers from 16 worker threads
// (ResponseData.releaseData -> HeadersData.release), so the index is shared.
// Guard the index only; a shell at refcount 0 has no other owner.
var hdr_pool_mutex: std.atomic.Mutex = .unlocked;

inline fn hdrPoolLock() void {
    while (!hdr_pool_mutex.tryLock()) std.atomic.spinLoopHint();
}
inline fn hdrPoolUnlock() void {
    hdr_pool_mutex.unlock();
}

pub var stat_pool_hit: std.atomic.Value(usize) = .{ .raw = 0 };
pub var stat_pool_miss: std.atomic.Value(usize) = .{ .raw = 0 };

const HDR_RETAIN_ENTRIES: usize = 64;
const HDR_RETAIN_BYTES: usize = 4096;
const HDR_RETAIN_SLICES: usize = 64;

/// Pooled HeadersData shell, freshly cleared (refcount = 1).
/// Null only on OOM — callers use `orelse` like the old gpa.create path.
pub fn acquire() ?*HeadersData {
    hdrPoolLock();
    if (hdr_pool_n > 0) {
        hdr_pool_n -= 1;
        if (builtin.is_test or builtin.mode == .debug) {
            _ = stat_pool_hit.fetchAdd(1, .monotonic);
        }
        const h = hdr_pool[hdr_pool_n];
        hdrPoolUnlock();
        h.refcount.store(1, .release);
        return h;
    }
    hdrPoolUnlock();
    if (builtin.is_test or builtin.mode == .debug) {
        _ = stat_pool_miss.fetchAdd(1, .monotonic);
    }
    const h = gpa.create(HeadersData) catch return null;
    h.* = HeadersData.init();
    return h;
}

fn releaseToPool(h: *HeadersData) void {
    // Refcount 0 means no other owner: shrink or clear outside the index lock.
    if (h.entries.capacity > HDR_RETAIN_ENTRIES or
        h.names.capacity > HDR_RETAIN_BYTES or
        h.values.capacity > HDR_RETAIN_BYTES or
        h.merge_buf.capacity > HDR_RETAIN_BYTES or
        h.view_buf.capacity > HDR_RETAIN_SLICES)
    {
        h.deinit();
        h.* = HeadersData.init();
    } else {
        h.clear();
    }
    hdrPoolLock();
    if (hdr_pool_n < HDR_POOL_MAX) {
        hdr_pool[hdr_pool_n] = h;
        hdr_pool_n += 1;
        hdrPoolUnlock();
        return;
    }
    hdrPoolUnlock();
    h.deinit();
    gpa.destroy(h);
}

// Hot data: `entries` (16B stride, scanned by every get/has/forEach).
// Cold data: `names`/`values` bytes, `merge_buf`/`view_buf` scratch.
// Hot loops touch entries + the referenced name bytes only; merge/view
// scratch never flows through the scan path.
pub const HeadersData = struct {
    entries: std.ArrayList(Entry),
    names: std.ArrayList(u8),
    values: std.ArrayList(u8),
    merge_buf: std.ArrayList(u8),
    view_buf: std.ArrayList([]const u8),
    refcount: std.atomic.Value(usize),
    pub const PairView = struct { name: []const u8, value: []const u8 };

    comptime {
        // A5 FIX: unmanaged ArrayList = 24B (ptr+len+capacity), not 16B —
        // the old comment was stale since Zig 0.15 (5×24 + atomic = 128B).
        // Small GC object, not a hot array element — size guard documents
        // cold-bridge intent and catches future std layout drift.
        std.debug.assert(@sizeOf(HeadersData) <= 5 * @sizeOf(std.ArrayList(u8)) + @sizeOf(std.atomic.Value(usize)));
        std.debug.assert(@alignOf(HeadersData) >= @alignOf(usize));
    }

    pub fn init() HeadersData {
        return .{
            .entries = std.ArrayList(Entry).empty,
            .names = std.ArrayList(u8).empty,
            .values = std.ArrayList(u8).empty,
            .merge_buf = std.ArrayList(u8).empty,
            .view_buf = std.ArrayList([]const u8).empty,
            .refcount = .{ .raw = 1 },
        };
    }
    pub fn deinit(self: *HeadersData) void {
        self.entries.deinit(gpa);
        self.names.deinit(gpa);
        self.values.deinit(gpa);
        self.merge_buf.deinit(gpa);
        self.view_buf.deinit(gpa);
    }
    pub fn retain(self: *HeadersData) void {
        _ = self.refcount.fetchAdd(1, .acq_rel);
    }
    pub fn release(self: *HeadersData) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            // C1 FIX: return the shell to the freelist instead of
            // destroying it (pools are freed by deinit inside releaseToPool).
            releaseToPool(self);
        }
    }
    // BUG-2 FIX: fetch adopts the REQUEST HeadersData into the Response
    // (async_fetch.runJob:341) so its byte pools can be reused instead of
    // allocating a throwaway per fetch. Without this reset the response
    // still contains the request's headers — `res.headers.get("x-api-key")`
    // returned the request value instead of null.
    // clearRetainingCapacity keeps every reserved pool, so the response
    // header append below is zero-alloc: one HeadersData + one growth per
    // fetch (DOD / TigerBeetle §1: no allocator call added to the I/O path).
    // Scratch (`merge_buf`/`view_buf`) is cleared too — those views are
    // already documented as invalidated by the next getFirst/getAllValues.
    pub fn clear(self: *HeadersData) void {
        self.entries.clearRetainingCapacity();
        self.names.clearRetainingCapacity();
        self.values.clearRetainingCapacity();
        self.merge_buf.clearRetainingCapacity();
        self.view_buf.clearRetainingCapacity();
    }
    // Batch reserve: one growth per bulk load instead of per-header realloc.
    // Call before any bulk append loop (fetch, async_fetch, constructor).
    pub fn reserve(self: *HeadersData, n_entries: usize, name_bytes: usize, val_bytes: usize) void {
        self.entries.ensureTotalCapacity(gpa, self.entries.items.len + n_entries) catch {};
        self.names.ensureTotalCapacity(gpa, self.names.items.len + name_bytes) catch {};
        self.values.ensureTotalCapacity(gpa, self.values.items.len + val_bytes) catch {};
    }
    pub const ensureCapacity = reserve;
    // Hint when only entry count is known (avg 16B name / 32B value estimate).
    pub fn reserveEntries(self: *HeadersData, n_entries: usize) void {
        self.reserve(n_entries, n_entries * 16, n_entries * 32);
    }
    // Single-reserve batch append — preferred over appendEntry in a loop.
    pub fn appendBatch(self: *HeadersData, pairs: []const Pair) !void {
        var nb: usize = 0;
        var vb: usize = 0;
        for (pairs) |p| {
            nb += p.name.len;
            vb += p.value.len;
        }
        self.reserve(pairs.len, nb, vb);
        for (pairs) |p| try self.appendEntry(p.name, p.value);
    }
    fn nameOf(self: *const HeadersData, e: Entry) []const u8 {
        return self.names.items[e.name_off .. e.name_off + e.name_len];
    }
    fn valueOf(self: *const HeadersData, e: Entry) []const u8 {
        return self.values.items[e.val_off .. e.val_off + e.val_len];
    }
    pub fn len(self: *const HeadersData) usize {
        return self.entries.items.len;
    }
    pub fn getPair(self: *const HeadersData, i: usize) PairView {
        return .{
            .name = self.nameOf(self.entries.items[i]),
            .value = self.valueOf(self.entries.items[i]),
        };
    }
    fn removeSwap(self: *HeadersData, i: usize) void {
        const last = self.entries.items.len - 1;
        if (i != last) self.entries.items[i] = self.entries.items[last];
        self.entries.items.len -= 1;
    }
    /// Append one header. Errors are the caller's: a rejected pair must become a
    /// JS TypeError and an allocation failure a JS RangeError, never a silent
    /// drop — a request leaving without an auth header is worse than a throw.
    pub fn appendEntry(self: *HeadersData, name: []const u8, value: []const u8) !void {
        try self.tryAppendEntry(name, value);
    }
    pub fn tryAppendEntry(self: *HeadersData, name: []const u8, value: []const u8) !void {
        // Ingest gate: a rejected pair never reaches the pools, so every
        // downstream serializer (std.http extra_headers, Response headers)
        // is CRLF-safe by construction.
        if (!validHeaderPair(name, value)) return error.InvalidHeader;
        const nbase = self.names.items.len;
        try self.names.appendSlice(gpa, name);
        errdefer self.names.items.len = nbase;
        lowerAsciiSimd(self.names.items[nbase..]);
        const vbase = self.values.items.len;
        try self.values.appendSlice(gpa, value);
        errdefer self.values.items.len = vbase;
        try self.entries.append(gpa, .{
            .name_off = @intCast(nbase),
            .name_len = @intCast(name.len),
            .val_off = @intCast(vbase),
            .val_len = @intCast(value.len),
        });
    }
    pub fn setEntry(self: *HeadersData, name: []const u8, value: []const u8) !void {
        // The replace branch writes `values` directly (no appendEntry), so the
        // gate must be repeated here or `headers.set("x", "a\r\nb")` would
        // bypass validation entirely.
        if (!validHeaderPair(name, value)) return error.InvalidHeader;
        var lower_buf: [128]u8 = undefined;
        const q = lowerQuery(name, &lower_buf);
        var first: ?usize = null;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (nameMatches(self.nameOf(self.entries.items[i]), name, q)) {
                if (first == null) {
                    first = i;
                    const vbase = self.values.items.len;
                    try self.values.appendSlice(gpa, value);
                    self.entries.items[i].val_off = @intCast(vbase);
                    self.entries.items[i].val_len = @intCast(value.len);
                    i += 1;
                } else {
                    self.removeSwap(i);
                }
            } else {
                i += 1;
            }
        }
        if (first == null) try self.appendEntry(name, value);
    }
    pub fn deleteEntry(self: *HeadersData, name: []const u8, value: ?[]const u8) void {
        var lower_buf: [128]u8 = undefined;
        const q = lowerQuery(name, &lower_buf);
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const e = self.entries.items[i];
            if (nameMatches(self.nameOf(e), name, q)) {
                if (value == null or std.mem.eql(u8, self.valueOf(e), value.?)) {
                    self.removeSwap(i);
                    if (value != null) return;
                    continue;
                }
            }
            i += 1;
        }
    }
    pub fn getFirst(self: *HeadersData, name: []const u8) ?[]const u8 {
        var lower_buf: [128]u8 = undefined;
        const q = lowerQuery(name, &lower_buf);
        var first: ?usize = null;
        var count: usize = 0;
        var joined_len: usize = 0;
        for (self.entries.items, 0..) |e, i| {
            if (nameMatches(self.nameOf(e), name, q)) {
                if (first == null) first = i;
                joined_len += self.valueOf(e).len + 2;
                count += 1;
            }
        }
        if (count == 0) return null;
        if (count == 1) return self.valueOf(self.entries.items[first.?]);

        // Set-Cookie is the conventional exception: return the first value; use
        // getAll() to retrieve every Set-Cookie header.
        if (std.ascii.eqlIgnoreCase(name, "set-cookie")) {
            return self.valueOf(self.entries.items[first.?]);
        }
        self.merge_buf.clearRetainingCapacity();
        self.merge_buf.ensureTotalCapacity(gpa, joined_len - 2) catch {};
        const is_cookie = std.ascii.eqlIgnoreCase(name, "cookie");
        const sep: []const u8 = if (is_cookie) "; " else ", ";
        var skipped = false;
        for (self.entries.items) |e| {
            if (!nameMatches(self.nameOf(e), name, q)) continue;
            if (!skipped) {
                skipped = true;
            } else {
                self.merge_buf.appendSlice(gpa, sep) catch break;
            }
            self.merge_buf.appendSlice(gpa, self.valueOf(e)) catch break;
        }
        return self.merge_buf.items;
    }
    pub fn getAllValues(self: *HeadersData, name: []const u8) [][]const u8 {
        var lower_buf: [128]u8 = undefined;
        const q = lowerQuery(name, &lower_buf);
        self.view_buf.clearRetainingCapacity();
        for (self.entries.items) |e| {
            if (nameMatches(self.nameOf(e), name, q)) {
                self.view_buf.append(gpa, self.valueOf(e)) catch break;
            }
        }
        return self.view_buf.items;
    }
    pub fn hasEntry(self: *const HeadersData, name: []const u8, value: ?[]const u8) bool {
        var lower_buf: [128]u8 = undefined;
        const q = lowerQuery(name, &lower_buf);
        for (self.entries.items) |e| {
            if (nameMatches(self.nameOf(e), name, q)) {
                if (value == null or std.mem.eql(u8, self.valueOf(e), value.?)) return true;
            }
        }
        return false;
    }
    // Cold JS-bridge helper: allocates per call, never used in I/O hot loop.
    pub fn getUniqueNames(self: *const HeadersData) [][]const u8 {
        var result = std.ArrayList([]const u8).empty;
        for (self.entries.items) |e| {
            const n = self.nameOf(e);
            var found = false;
            for (result.items) |existing| {
                if (std.mem.eql(u8, existing, n)) {
                    found = true;
                    break;
                }
            }
            if (!found) result.append(gpa, n) catch break;
        }
        return result.toOwnedSlice(gpa) catch &.{};
    }
    // Cold JS-bridge helper: allocates per call, never used in I/O hot loop.
    pub fn serialize(self: *HeadersData) ![]const u8 {
        var total: usize = 0;
        for (self.entries.items) |e| {
            total += self.nameOf(e).len + self.valueOf(e).len + 4;
        }
        var result = std.ArrayList(u8).empty;
        try result.ensureTotalCapacity(gpa, total);
        errdefer result.deinit(gpa);
        for (self.entries.items, 0..) |e, i| {
            if (i > 0) try result.appendSlice(gpa, "\r\n");
            try result.appendSlice(gpa, self.nameOf(e));
            try result.appendSlice(gpa, ": ");
            try result.appendSlice(gpa, self.valueOf(e));
        }
        return try result.toOwnedSlice(gpa);
    }
    pub fn fromPairs(self: *HeadersData, pairs: []const Pair) !void {
        try self.appendBatch(pairs);
    }
    pub fn fromRawHeaderString(self: *HeadersData, raw: []const u8) !void {
        self.reserve(8, raw.len / 2, raw.len / 2);
        var lines = std.mem.splitSequence(u8, raw, "\r\n");
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.indexOf(u8, line, ":")) |colon| {
                const name = std.mem.trim(u8, line[0..colon], " \t");
                const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (name.len > 0) try self.appendEntry(name, value);
            }
        }
    }
};

fn extractHeadersData(ctx: ?*c.Context, this_val: c.Value) ?*HeadersData {
    const ptr = c.getOpaque2(ctx, this_val, headers_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn headersGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_NULL;
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_NULL;
    var name_buf: [64]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_NULL;
    defer name.deinit();
    if (data.getFirst(name.slice)) |val| {
        return zigStringToJS(ctx, val);
    }
    return c.JS_NULL;
}

pub fn headersGetAll(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.newArray(ctx);
    const data = extractHeadersData(ctx, this_val) orelse return c.newArray(ctx);
    var name_buf: [64]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.newArray(ctx);
    defer name.deinit();
    const vals = data.getAllValues(name.slice);
    const arr = c.newArray(ctx);
    for (vals, 0..) |v, i| {
        const s = zigStringToJS(ctx, v);
        _ = c.definePropertyValueUint32(ctx, arr, @intCast(i), s, c.PROP_C_W_E);
    }
    return arr;
}

pub fn headersGetSetCookie(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.newArray(ctx);
    const vals = data.getAllValues("set-cookie");
    const arr = c.newArray(ctx);
    for (vals, 0..) |v, i| {
        const s = zigStringToJS(ctx, v);
        _ = c.definePropertyValueUint32(ctx, arr, @intCast(i), s, c.PROP_C_W_E);
    }
    return arr;
}

pub fn headersHas(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_FALSE;
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_FALSE;
    var name_buf: [64]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_FALSE;
    defer name.deinit();
    return if (data.hasEntry(name.slice, null)) c.JS_TRUE else c.JS_FALSE;
}

fn throwHeaderError(ctx: ?*c.Context, err: anyerror) c.Value {
    return switch (err) {
        error.InvalidHeader => c.throwTypeError(ctx, "invalid header name or value"),
        error.HeadersTooLarge => c.throwTypeError(ctx, "too many headers (max 2048)"),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        else => c.throwInternalError(ctx, "header update failed"),
    };
}

pub fn headersSet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "Headers.set requires name and value");
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_UNDEFINED;
    var name_buf: [64]u8 = undefined;
    var value_buf: [128]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_UNDEFINED;
    defer name.deinit();
    const value = extractStringAuto(ctx, argv[1], &value_buf) orelse return c.JS_UNDEFINED;
    defer value.deinit();
    data.setEntry(name.slice, value.slice) catch |err| return throwHeaderError(ctx, err);
    return c.JS_UNDEFINED;
}

pub fn headersAppend(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "Headers.append requires name and value");
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_UNDEFINED;
    var name_buf: [64]u8 = undefined;
    var value_buf: [128]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_UNDEFINED;
    defer name.deinit();
    const value = extractStringAuto(ctx, argv[1], &value_buf) orelse return c.JS_UNDEFINED;
    defer value.deinit();
    data.appendEntry(name.slice, value.slice) catch |err| return throwHeaderError(ctx, err);
    return c.JS_UNDEFINED;
}

pub fn headersDelete(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_UNDEFINED;
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_UNDEFINED;
    var name_buf: [64]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_UNDEFINED;
    defer name.deinit();
    var val: ?ExtractedStr = null;
    var vbuf: [128]u8 = undefined;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        val = extractStringAuto(ctx, argv[1], &vbuf);
    }
    defer if (val) |v| v.deinit();
    data.deleteEntry(name.slice, if (val) |v| v.slice else null);
    return c.JS_UNDEFINED;
}

pub fn headersEntries(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.newArray(ctx);
    const pairs_arr = c.newArray(ctx);
    for (0..data.len()) |i| {
        const p = data.getPair(i);
        const inner = c.newArray(ctx);
        _ = c.definePropertyValueUint32(ctx, inner, 0, zigStringToJS(ctx, p.name), c.PROP_C_W_E);
        _ = c.definePropertyValueUint32(ctx, inner, 1, zigStringToJS(ctx, p.value), c.PROP_C_W_E);
        _ = c.definePropertyValueUint32(ctx, pairs_arr, @intCast(i), inner, c.PROP_C_W_E);
    }
    return pairs_arr;
}

pub fn headersKeys(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.newArray(ctx);
    const names = data.getUniqueNames();
    defer gpa.free(names);
    const arr = c.newArray(ctx);
    for (names, 0..) |name, i| {
        _ = c.definePropertyValueUint32(ctx, arr, @intCast(i), zigStringToJS(ctx, name), c.PROP_C_W_E);
    }
    return arr;
}

pub fn headersValues(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.newArray(ctx);
    const arr = c.newArray(ctx);
    for (0..data.len()) |i| {
        const p = data.getPair(i);
        _ = c.definePropertyValueUint32(ctx, arr, @intCast(i), zigStringToJS(ctx, p.value), c.PROP_C_W_E);
    }
    return arr;
}

const MAX_HEADERS_FOREACH_ITERS: usize = 1_000_000;

pub fn headersForEach(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.JS_UNDEFINED;
    if (argc < 1) return c.JS_UNDEFINED;
    const callback = argv[0];
    const this_arg = if (argc > 1) argv[1] else this_val;
    data.retain();
    defer data.release();
    var i: usize = 0;
    while (i < data.len() and i < MAX_HEADERS_FOREACH_ITERS) : (i += 1) {
        const p = data.getPair(i);
        // JS_Call borrows argv — free after the call; `this_arg` is borrowed.
        const v = zigStringToJS(ctx, p.value);
        const n = zigStringToJS(ctx, p.name);
        var args = [_]c.Value{ v, n, this_val };
        const ret = c.call(ctx, callback, this_arg, 3, &args);
        c.freeValue(ctx, v);
        c.freeValue(ctx, n);
        if (c.isException(ret) != 0) return ret;
        c.freeValue(ctx, ret);
    }
    return c.JS_UNDEFINED;
}

pub fn headersToString(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return zigStringToJS(ctx, "");
    const serialized = data.serialize() catch return zigStringToJS(ctx, "");
    defer gpa.free(serialized);
    return zigStringToJS(ctx, serialized);
}

pub fn headersSize(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractHeadersData(ctx, this_val) orelse return c.newInt32(ctx, 0);
    return c.newInt32(ctx, @intCast(data.len()));
}

fn headersFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, headers_class_id)) |ptr| {
        const data: *HeadersData = @ptrCast(@alignCast(ptr));
        data.release();
    }
}

/// Unwind a half-built Headers object and throw the matching JS error.
fn failHeaders(ctx: ?*c.Context, data: *HeadersData, err: anyerror) c.Value {
    data.release();
    return throwHeaderError(ctx, err);
}

fn headersConstructor(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    // C1 FIX: pooled shell instead of gpa.create per `new Headers()`.
    const data = acquire() orelse return c.throwOutOfMemory(ctx);

    if (argc > 0) {
        const init_val = argv[0];
        if (c.isUndefined(init_val) != 0 or c.isNull(init_val) != 0) {} else if (c.isObject(init_val) != 0) {
            if (c.getOpaque2(ctx, init_val, headers_class_id)) |ptr| {
                const src: *HeadersData = @ptrCast(@alignCast(ptr));
                data.reserve(src.len(), src.names.items.len, src.values.items.len);
                for (0..src.len()) |i| {
                    const p = src.getPair(i);
                    data.appendEntry(p.name, p.value) catch |err|
                        return failHeaders(ctx, data, err);
                }
            } else if (c.isArray(ctx, init_val) != 0) {
                // DOD-FIX: append directly — old code stored n.slice/v.slice
                // (pointing at stack nbuf/vbuf) into pairs_buf → use-after-free.
                const len_val = c.getPropertyStr(ctx, init_val, "length");
                defer c.freeValue(ctx, len_val);
                var len: c_int = 0;
                _ = c.toInt32(ctx, &len, len_val);
                // JS_ToInt32 returns a negative c_int for length > 2^31;
                // @intCast of a negative value is UB in ReleaseFast (trap in
                // ReleaseSafe). Clamp, then bound the work as well.
                const count: c_uint = @intCast(@max(len, 0));
                if (count > MAX_HEADERS_INIT) return failHeaders(ctx, data, error.HeadersTooLarge);
                if (count > 0) data.reserveEntries(count);
                var i: c_uint = 0;
                while (i < count) : (i += 1) {
                    const item = c.getPropertyUint32(ctx, init_val, i);
                    defer c.freeValue(ctx, item);
                    if (c.isObject(item) == 0) continue;
                    const name_val = c.getPropertyUint32(ctx, item, 0);
                    defer c.freeValue(ctx, name_val);
                    const val_val = c.getPropertyUint32(ctx, item, 1);
                    defer c.freeValue(ctx, val_val);
                    var nbuf: [128]u8 = undefined;
                    var vbuf: [256]u8 = undefined;
                    const name_z = extractStringAuto(ctx, name_val, &nbuf) orelse continue;
                    defer name_z.deinit();
                    const val_z = extractStringAuto(ctx, val_val, &vbuf) orelse continue;
                    defer val_z.deinit();
                    data.appendEntry(name_z.slice, val_z.slice) catch |err|
                        return failHeaders(ctx, data, err);
                }
            } else {
                var p: [*c]c.PropertyEnum = null;
                var count: c_uint = 0;
                if (c.getOwnPropertyNames(ctx, &p, &count, init_val, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) == 0) {
                    defer c.freePropertyEnum(ctx, p, count);
                    // DOD-FIX: same dangling-slice fix — append directly.
                    data.reserveEntries(count);
                    for (0..count) |idx| {
                        const name_atom = p[idx].atom;
                        const name_val = c.atomToString(ctx, name_atom);
                        defer c.freeValue(ctx, name_val);
                        const val_val = c.getProperty(ctx, init_val, name_atom);
                        defer c.freeValue(ctx, val_val);
                        var nbuf: [128]u8 = undefined;
                        var vbuf: [256]u8 = undefined;
                        const name_z = extractStringAuto(ctx, name_val, &nbuf) orelse continue;
                        defer name_z.deinit();
                        const val_z = extractStringAuto(ctx, val_val, &vbuf) orelse continue;
                        defer val_z.deinit();
                        data.appendEntry(name_z.slice, val_z.slice) catch |err|
                            return failHeaders(ctx, data, err);
                    }
                }
            }
        }
    }

    const obj = c.newObjectClass(ctx, @intCast(headers_class_id));
    c.setOpaque(obj, data);
    return obj;
}

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    var class_def = c.ClassDef{
        .class_name = "Headers",
        .finalizer = headersFinalizer,
    };
    if (!web_events.isClassNamed(ctx, rt, headers_class_id, "Headers")) {
        headers_class_id = 0;
        _ = c.newClassID(rt, &headers_class_id);
        _ = c.newClass(rt, headers_class_id, &class_def);
    }

    const proto = c.newObject(ctx);
    const methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
        .{ .name = "get", .func = &headersGet, .len = 1 },
        .{ .name = "getAll", .func = &headersGetAll, .len = 1 },
        .{ .name = "getSetCookie", .func = &headersGetSetCookie, .len = 0 },
        .{ .name = "has", .func = &headersHas, .len = 1 },
        .{ .name = "set", .func = &headersSet, .len = 2 },
        .{ .name = "append", .func = &headersAppend, .len = 2 },
        .{ .name = "delete", .func = &headersDelete, .len = 1 },
        .{ .name = "entries", .func = &headersEntries, .len = 0 },
        .{ .name = "keys", .func = &headersKeys, .len = 0 },
        .{ .name = "values", .func = &headersValues, .len = 0 },
        .{ .name = "forEach", .func = &headersForEach, .len = 1 },
        .{ .name = "toString", .func = &headersToString, .len = 0 },
    };
    for (methods) |m| {
        const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
        _ = c.definePropertyValueStr(ctx, proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    }
    const size_atom = c.newAtomLen(ctx, "size", 4);
    defer c.freeAtom(ctx, size_atom);
    _ = c.definePropertyGetSet(ctx, proto, size_atom, c.newCFunction(ctx, &headersSize, "get size", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    web_events.setToStringTag(ctx, proto, "Headers");
    c.setClassProto(ctx, headers_class_id, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ctor = c.newCFunction2(ctx, &headersConstructor, "Headers", -1, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, global, "Headers", ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}
pub fn createJSObject(ctx: ?*c.Context, data: *HeadersData) c.Value {
    const obj = c.newObjectClass(ctx, @intCast(headers_class_id));
    if (c.isException(obj) != 0) {
        data.release();
        return c.JS_UNDEFINED;
    }
    c.setOpaque(obj, data);
    return obj;
}

test "HeadersData pool reuses capacity and tracks hit/miss" {
    const hits_before = stat_pool_hit.load(.monotonic);
    const misses_before = stat_pool_miss.load(.monotonic);

    const h1 = acquire() orelse return error.OutOfMemory;
    try std.testing.expect(stat_pool_miss.load(.monotonic) > misses_before or stat_pool_hit.load(.monotonic) > hits_before);

    // Append some headers to ensure capacity is allocated
    try h1.appendEntry("x-test-1", "value1");
    try h1.appendEntry("x-test-2", "value2");
    try std.testing.expect(h1.entries.capacity >= 2);
    const cap_entries = h1.entries.capacity;
    const cap_names = h1.names.capacity;

    // Release back to pool
    h1.release();

    // Re-acquire: must hit pool, retain capacity, and have 0 entries
    const hits_mid = stat_pool_hit.load(.monotonic);
    const h2 = acquire() orelse return error.OutOfMemory;
    defer h2.release();

    try std.testing.expectEqual(hits_mid + 1, stat_pool_hit.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), h2.len());
    try std.testing.expectEqual(cap_entries, h2.entries.capacity);
    try std.testing.expectEqual(cap_names, h2.names.capacity);
}

test "cookie and set-cookie behaviors per RFC 9113" {
    var h = HeadersData.init();
    defer h.deinit();

    try h.appendEntry("cookie", "a=1");
    try h.appendEntry("cookie", "b=2");
    try h.appendEntry("x-multi", "val1");
    try h.appendEntry("x-multi", "val2");
    try h.appendEntry("set-cookie", "a=1");
    try h.appendEntry("set-cookie", "b=2");

    try std.testing.expectEqualStrings("a=1; b=2", h.getFirst("cookie").?);
    try std.testing.expectEqualStrings("val1, val2", h.getFirst("x-multi").?);
    try std.testing.expectEqualStrings("a=1", h.getFirst("set-cookie").?);
    try std.testing.expectEqual(@as(usize, 2), h.getAllValues("set-cookie").len);
}

test "pathological oversized headers shrink instead of permanently pinning memory" {
    // 1. Exceed HDR_RETAIN_ENTRIES (64)
    {
        const h = acquire() orelse return error.OutOfMemory;
        var i: usize = 0;
        while (i < 70) : (i += 1) {
            try h.appendEntry("x-header", "value");
        }
        try std.testing.expect(h.entries.capacity > HDR_RETAIN_ENTRIES);
        h.release();

        const h2 = acquire() orelse return error.OutOfMemory;
        defer h2.release();
        try std.testing.expectEqual(@as(usize, 0), h2.entries.capacity);
    }

    // 2. Exceed HDR_RETAIN_SLICES in view_buf via getAllValues
    {
        const h = acquire() orelse return error.OutOfMemory;
        var i: usize = 0;
        while (i < 70) : (i += 1) {
            try h.appendEntry("x-multi", "val");
        }
        _ = h.getAllValues("x-multi");
        try std.testing.expect(h.view_buf.capacity > HDR_RETAIN_SLICES);
        h.release();

        const h2 = acquire() orelse return error.OutOfMemory;
        defer h2.release();
        try std.testing.expectEqual(@as(usize, 0), h2.view_buf.capacity);
    }

    // 3. Exceed HDR_RETAIN_BYTES in merge_buf via getFirst
    {
        const h = acquire() orelse return error.OutOfMemory;
        var long_val: [1000]u8 = undefined;
        @memset(&long_val, 'a');
        var i: usize = 0;
        while (i < 5) : (i += 1) {
            try h.appendEntry("x-join", &long_val);
        }
        _ = h.getFirst("x-join");
        try std.testing.expect(h.merge_buf.capacity > HDR_RETAIN_BYTES);
        h.release();

        const h2 = acquire() orelse return error.OutOfMemory;
        defer h2.release();
        try std.testing.expectEqual(@as(usize, 0), h2.merge_buf.capacity);
    }
}

test "headers: constructor forms, mutation, iteration, size, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  // Empty, null, undefined
        \\  const h0 = new Headers();
        \\  const hNull = new Headers(null);
        \\  const hUndef = new Headers(undefined);
        \\  if (h0.size !== 0 || hNull.size !== 0 || hUndef.size !== 0) return "empty-size";
        \\  if (Object.prototype.toString.call(h0) !== "[object Headers]") return "h-tag";
        \\
        \\  // Array init, object init, Headers clone init
        \\  const hArr = new Headers([["X-A", "1"], ["x-a", "2"], ["Set-Cookie", "a=1"], ["set-cookie", "b=2"]]);
        \\  if (hArr.size !== 4) return "arr-size:" + hArr.size;
        \\  if (hArr.get("X-A") !== "1, 2") return "arr-get:" + hArr.get("X-A");
        \\  if (hArr.getSetCookie().join("|") !== "a=1|b=2") return "arr-sc";
        \\  if (hArr.getAll("set-cookie").length !== 2) return "arr-all";
        \\  if (!hArr.has("x-a") || hArr.has("missing")) return "arr-has";
        \\
        \\  const hObj = new Headers({ "Content-Type": "text/plain", "X-B": "b" });
        \\  if (hObj.get("content-type") !== "text/plain" || hObj.get("x-b") !== "b") return "obj";
        \\
        \\  const hClone = new Headers(hObj);
        \\  if (hClone.size !== 2 || hClone.get("x-b") !== "b") return "clone";
        \\
        \\  // Mutation: set, append, delete(name), delete(name, value)
        \\  hClone.set("X-B", "replaced");
        \\  if (hClone.get("x-b") !== "replaced") return "set";
        \\  hClone.append("X-B", "extra");
        \\  if (hClone.get("x-b") !== "replaced, extra") return "append";
        \\  hClone.delete("X-B", "replaced");
        \\  if (hClone.get("x-b") !== "extra") return "del-val:" + hClone.get("x-b");
        \\  hClone.delete("X-B");
        \\  if (hClone.has("x-b")) return "del-all";
        \\  hClone.delete(); // no-op when missing arg
        \\
        \\  // Iteration: entries, keys, values, forEach, toString
        \\  const ents = hArr.entries();
        \\  if (ents.length !== 4 || ents[0][0] !== "x-a" || ents[0][1] !== "1") return "entries";
        \\  const ks = hArr.keys();
        \\  if (ks.length !== 2) return "keys:" + ks.length;
        \\  const vs = hArr.values();
        \\  if (vs.length !== 4) return "values";
        \\  const seen = [];
        \\  const thisObj = { tag: "T" };
        \\  hObj.forEach(function (v, k) { seen.push(this.tag + ":" + k + "=" + v); }, thisObj);
        \\  if (seen.length !== 2 || !seen[0].startsWith("T:")) return "foreach";
        \\  let feThrew = false;
        \\  try { hObj.forEach(() => { throw new Error("boom"); }); } catch (e) { feThrew = e.message === "boom"; }
        \\  if (!feThrew) return "fe-throw";
        \\  const s = hObj.toString();
        \\  if (!s.includes("content-type") || !s.includes("text/plain")) return "tostr:" + s;
        \\
        \\  // Error paths: missing args, invalid names/values, bad tuple
        \\  let errs = 0;
        \\  try { h0.set("a"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  try { h0.append("a"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  try { h0.set("", "v"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  try { h0.set("bad name", "v"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  try { h0.set("x-crlf", "a\r\nb"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  try { h0.append("bad:name", "v"); } catch (e) { if (e instanceof TypeError) errs++; }
        \\  if (errs !== 6) return "errs:" + errs;
        \\
        \\  // Large header set triggers map/index lookup paths
        \\  const hBig = new Headers();
        \\  for (let i = 0; i < 40; i++) hBig.set("x-k-" + i, "v-" + i);
        \\  if (hBig.size !== 40 || hBig.get("x-k-39") !== "v-39") return "big";
        \\  if (hBig.get("x-missing") !== null) return "big-miss";
        \\  hBig.delete("x-k-10");
        \\  if (hBig.size !== 39 || hBig.has("x-k-10")) return "big-del";
        \\
        \\  return "ok";
        \\})()
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<headers_cov>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    const cs = c.toCString(ctx, res) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

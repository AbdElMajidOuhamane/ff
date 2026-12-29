const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const pool_slice_mod = @import("pool_slice.zig");
const rs = @import("readable_stream.zig");
const web_events = @import("../api/web_events.zig");
const text_encoding = @import("../api/text_encoding.zig");
const gpa = std.heap.smp_allocator;

pub var blob_class_id: c.ClassID = 0;
pub var file_class_id: c.ClassID = 0;

// ── DOD note ──
// Cold JS-bridge object, NOT hot I/O path (same reasoning as RequestData in
// request.zig:9-13). AoS per-Blob is correct — GC lifetime, created once per
// .blob()/new Blob(), consumed via getters. No SoA, no hot-loop traffic.
const PoolSlice = pool_slice_mod.PoolSlice;

pub const BlobData = struct {
    pool: std.ArrayList(u8),
    _bytes: PoolSlice,
    _type: PoolSlice,
    _name: PoolSlice = .{},
    last_modified: i64 = 0,

    comptime {
        std.debug.assert(@sizeOf(PoolSlice) == 8);
        std.debug.assert(@alignOf(BlobData) >= 8);
    }

    pub fn init() BlobData {
        return .{ .pool = std.ArrayList(u8).empty, ._bytes = .{}, ._type = .{}, ._name = .{}, .last_modified = 0 };
    }
    pub fn deinit(self: *BlobData) void {
        self.pool.deinit(gpa);
    }
    pub fn bytes(self: *const BlobData) []const u8 {
        return self.pool.items[self._bytes.off .. self._bytes.off + self._bytes.len];
    }
    pub fn mimeType(self: *const BlobData) []const u8 {
        return self.pool.items[self._type.off .. self._type.off + self._type.len];
    }
    pub fn fileName(self: *const BlobData) []const u8 {
        return self.pool.items[self._name.off .. self._name.off + self._name.len];
    }
    pub fn setName(self: *BlobData, s: []const u8) void {
        self.store(s, &self._name);
    }
    pub fn size(self: *const BlobData) usize {
        return self._bytes.len;
    }
    fn store(self: *BlobData, owned: []const u8, dst: *PoolSlice) void {
        if (owned.len == 0) {
            dst.* = .{};
            return;
        }
        const off = self.pool.items.len;
        self.pool.appendSlice(gpa, owned) catch return;
        dst.* = .{ .off = @intCast(off), .len = @intCast(owned.len) };
    }
    pub fn setBytes(self: *BlobData, s: []const u8) void {
        self.store(s, &self._bytes);
    }
    /// WHATWG File API type normalization: reject outside 0x20..0x7E, else ASCII-lowercase.
    pub fn setTypeWhatwg(self: *BlobData, raw: []const u8) void {
        if (raw.len == 0) {
            self._type = .{};
            return;
        }
        for (raw) |ch| {
            if (ch < 0x20 or ch > 0x7E) {
                self._type = .{};
                return;
            }
        }
        const off = self.pool.items.len;
        self.pool.ensureTotalCapacity(gpa, off + raw.len) catch return;
        for (raw) |ch| self.pool.appendAssumeCapacity(if (ch >= 'A' and ch <= 'Z') ch + 32 else ch);
        self._type = .{ .off = @intCast(off), .len = @intCast(raw.len) };
    }
    /// WHATWG normalize: strip `; params`, trim spaces, ASCII-lowercase.
    pub fn setTypeNormalized(self: *BlobData, raw: []const u8) void {
        var s = raw;
        if (std.mem.indexOfScalar(u8, s, ';')) |i| s = s[0..i];
        while (s.len > 0 and (s[0] == ' ' or s[0] == '\t')) s = s[1..];
        while (s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t')) s = s[0 .. s.len - 1];
        if (s.len == 0) {
            self._type = .{};
            return;
        }
        const off = self.pool.items.len;
        self.pool.ensureTotalCapacity(gpa, off + s.len) catch return;
        for (s) |ch| self.pool.appendAssumeCapacity(if (ch >= 'A' and ch <= 'Z') ch + 32 else ch);
        self._type = .{ .off = @intCast(off), .len = @intCast(s.len) };
    }
};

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

fn extractStringAuto(ctx: ?*c.Context, val: c.Value, stack_buf: []u8) ?ExtractedStr {
    var len: usize = 0;
    const cstr = c.toCStringLen(ctx, &len, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    if (len == 0) return .{ .slice = "" };
    if (len <= stack_buf.len) {
        @memcpy(stack_buf[0..len], cstr[0..len]);
        return .{ .slice = stack_buf[0..len] };
    }
    const heap_buf = gpa.allocSentinel(u8, len, 0) catch return null;
    @memcpy(heap_buf[0..len], cstr[0..len]);
    return .{ .slice = heap_buf, .heap = heap_buf };
}

fn extractBlobData(ctx: ?*c.Context, this_val: c.Value) ?*BlobData {
    const ptr = c.getOpaque2(ctx, this_val, blob_class_id) orelse
        c.getOpaque2(ctx, this_val, file_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// Public for request.zig / response.zig / formdata.zig nested-part detection.
pub fn dataFromJS(ctx: ?*c.Context, val: c.Value) ?*BlobData {
    if (c.isObject(val) == 0) return null;
    const ptr = c.getOpaque2(ctx, val, blob_class_id) orelse
        c.getOpaque2(ctx, val, file_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// Raw bytes of an ArrayBuffer or any TypedArray view.
/// Mirrors crypto.zig:51-93 — each failed probe clears its exception.
/// NOTE: JS_HasException returns bool (not c_int like the JS_Is* wrappers,
// so no `!= 0` comparison — cf. crypto.zig:57).
fn backingBytes(ctx: ?*c.Context, arg: c.Value) ?[]const u8 {
    var size: usize = 0;
    if (c.getArrayBuffer(ctx, &size, arg)) |p| {
        if (size > 0) return p[0..size];
        return "";
    }
    if (c.hasException(ctx)) {
        const exc = c.getException(ctx);
        c.freeValue(ctx, exc);
    }
    var byte_size: usize = 0;
    if (c.getUint8Array(ctx, &byte_size, arg)) |p| {
        if (byte_size > 0) return p[0..byte_size];
        return "";
    }
    if (c.hasException(ctx)) {
        const exc = c.getException(ctx);
        c.freeValue(ctx, exc);
    }
    var byte_offset: usize = 0;
    var byte_length: usize = 0;
    var bpe: usize = 0;
    const buf_val = c.getTypedArrayBuffer(ctx, arg, &byte_offset, &byte_length, &bpe);
    if (c.getTag(buf_val) == c.TAG_EXCEPTION) {
        if (c.hasException(ctx)) {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
        }
        return null;
    }
    defer c.freeValue(ctx, buf_val);
    if (c.isNull(buf_val) != 0 or c.isUndefined(buf_val) != 0) return null;
    const base = c.getArrayBuffer(ctx, &size, buf_val) orelse {
        if (c.hasException(ctx)) {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
        }
        return null;
    };
    if (byte_offset > size or byte_length > size - byte_offset) return null;
    if (byte_length == 0) return "";
    return base[byte_offset..][0..byte_length];
}

fn backingBytesWithDataView(ctx: ?*c.Context, arg: c.Value) ?[]const u8 {
    if (backingBytes(ctx, arg)) |b| return b;
    if (c.isObject(arg) == 0) return null;
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const dv_ctor = c.getPropertyStr(ctx, global, "DataView");
    defer c.freeValue(ctx, dv_ctor);
    if (c.isUndefined(dv_ctor) != 0 or c.isInstanceOf(ctx, arg, dv_ctor) <= 0) return null;
    const inner_buf = c.getPropertyStr(ctx, arg, "buffer");
    defer c.freeValue(ctx, inner_buf);
    const off_val = c.getPropertyStr(ctx, arg, "byteOffset");
    defer c.freeValue(ctx, off_val);
    const len_val = c.getPropertyStr(ctx, arg, "byteLength");
    defer c.freeValue(ctx, len_val);
    // Coerce offset/length before acquiring the raw ArrayBuffer pointer so
    // valueOf/toString hooks cannot detach inner_buf while base is held.
    var dv_off: i64 = 0;
    var dv_len: i64 = 0;
    if (c.toInt64(ctx, &dv_off, off_val) != 0 or c.toInt64(ctx, &dv_len, len_val) != 0) {
        if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
        return "";
    }
    if (dv_off < 0 or dv_len < 0) return "";
    var total_len: usize = 0;
    const base = c.getArrayBuffer(ctx, &total_len, inner_buf) orelse {
        if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
        return "";
    };
    const off_u: usize = @intCast(dv_off);
    const len_u: usize = @intCast(dv_len);
    if (off_u > total_len or len_u > total_len - off_u) return "";
    return if (len_u == 0) "" else base[off_u..][0..len_u];
}

fn appendNormalizedString(data: *BlobData, s: []const u8, native_endings: bool) void {
    if (s.len == 0) return;
    const off = data.pool.items.len;
    if (!native_endings) {
        data.pool.appendSlice(gpa, s) catch return;
        const old = data._bytes;
        data._bytes = .{ .off = old.off, .len = old.len + @as(u32, @intCast(s.len)) };
        if (old.len == 0) data._bytes.off = @intCast(off);
        return;
    }
    data.pool.ensureUnusedCapacity(gpa, s.len) catch return;
    var i: usize = 0;
    var added: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\r') {
            if (i + 1 < s.len and s[i + 1] == '\n') i += 1;
            data.pool.appendAssumeCapacity('\n');
        } else {
            data.pool.appendAssumeCapacity(s[i]);
        }
        added += 1;
    }
    const old = data._bytes;
    data._bytes = .{ .off = old.off, .len = old.len + @as(u32, @intCast(added)) };
    if (old.len == 0) data._bytes.off = @intCast(off);
}

/// Append one blob-part: string | Blob | ArrayBuffer | TypedArray | DataView | primitive.
fn appendPart(ctx: ?*c.Context, data: *BlobData, part: c.Value, native_endings: bool) bool {
    if (c.isString(part) != 0) {
        var stack: [512]u8 = undefined;
        const s = extractStringAuto(ctx, part, &stack) orelse return false;
        defer s.deinit();
        appendNormalizedString(data, s.slice, native_endings);
        return true;
    }
    if (c.isObject(part) != 0) {
        if (dataFromJS(ctx, part)) |nested| {
            const nb = nested.bytes();
            if (nb.len == 0) return true;
            const off = data.pool.items.len;
            data.pool.appendSlice(gpa, nb) catch {
                _ = c.throwOutOfMemory(ctx);
                return false;
            };
            const old = data._bytes;
            data._bytes = .{ .off = old.off, .len = old.len + @as(u32, @intCast(nb.len)) };
            if (old.len == 0) data._bytes.off = @intCast(off);
            return true;
        }
        if (backingBytesWithDataView(ctx, part)) |b| {
            if (b.len == 0) return true;
            const off = data.pool.items.len;
            data.pool.appendSlice(gpa, b) catch {
                _ = c.throwOutOfMemory(ctx);
                return false;
            };
            const old = data._bytes;
            data._bytes = .{ .off = old.off, .len = old.len + @as(u32, @intCast(b.len)) };
            if (old.len == 0) data._bytes.off = @intCast(off);
            return true;
        }
    }
    const str_val = c.toString(ctx, part);
    if (c.isException(str_val) != 0) return false;
    defer c.freeValue(ctx, str_val);
    var stack: [512]u8 = undefined;
    const s = extractStringAuto(ctx, str_val, &stack) orelse return false;
    defer s.deinit();
    appendNormalizedString(data, s.slice, native_endings);
    return true;
}

fn setBlobProps(ctx: ?*c.Context, obj: c.Value, data: *BlobData) void {
    // Blob is immutable → snapshot size/type at creation, same style as
    // setRequestProps (request.zig:414) snapshotting url/method.
    _ = c.definePropertyValueStr(ctx, obj, "size", c.newInt32(ctx, @intCast(data.size())), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "type", zigStringToJS(ctx, data.mimeType()), c.PROP_C_W_E);
}

pub fn buildBlobJSObject(ctx: ?*c.Context, data: *BlobData) c.Value {
    const obj = c.newObjectClass(ctx, @intCast(blob_class_id));
    c.setOpaque(obj, data);
    setBlobProps(ctx, obj, data);
    return obj;
}

fn freeOpaqueBlobData(val: c.Value, class_id: c.ClassID) void {
    if (c.getOpaque(val, class_id)) |ptr| {
        const data: *BlobData = @ptrCast(@alignCast(ptr));
        data.deinit();
        gpa.destroy(data);
    }
}

fn blobFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    freeOpaqueBlobData(val, blob_class_id);
}

fn fileFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    freeOpaqueBlobData(val, file_class_id);
}

fn populateBlobParts(ctx: ?*c.Context, data: *BlobData, parts_val: c.Value, native_endings: bool) bool {
    if (c.isUndefined(parts_val) != 0) return true;
    if (c.isNull(parts_val) != 0 or c.isObject(parts_val) == 0) {
        _ = c.throwTypeError(ctx, "BlobParts must be iterable");
        return false;
    }
    var arr_val = parts_val;
    var owned_arr = false;
    if (c.isArray(ctx, parts_val) == 0) {
        const global = c.getGlobalObject(ctx);
        defer c.freeValue(ctx, global);
        const sym_obj = c.getPropertyStr(ctx, global, "Symbol");
        defer c.freeValue(ctx, sym_obj);
        const sym_iter = c.getPropertyStr(ctx, sym_obj, "iterator");
        defer c.freeValue(ctx, sym_iter);
        const sym_atom = c.valueToAtom(ctx, sym_iter);
        defer c.freeAtom(ctx, sym_atom);
        const iter_fn = c.getProperty(ctx, parts_val, sym_atom);
        defer c.freeValue(ctx, iter_fn);
        if (c.isException(iter_fn) != 0) return false;
        if (c.isFunction(ctx, iter_fn) == 0) {
            _ = c.throwTypeError(ctx, "BlobParts must be iterable");
            return false;
        }
        const array_ctor = c.getPropertyStr(ctx, global, "Array");
        defer c.freeValue(ctx, array_ctor);
        const from_fn = c.getPropertyStr(ctx, array_ctor, "from");
        defer c.freeValue(ctx, from_fn);
        var from_args = [_]c.Value{parts_val};
        arr_val = c.call(ctx, from_fn, array_ctor, 1, &from_args);
        if (c.isException(arr_val) != 0) return false;
        owned_arr = true;
    }
    defer if (owned_arr) c.freeValue(ctx, arr_val);

    const len_val = c.getPropertyStr(ctx, arr_val, "length");
    defer c.freeValue(ctx, len_val);
    var len: c_int = 0;
    _ = c.toInt32(ctx, &len, len_val);
    var i: c_uint = 0;
    while (i < @as(c_uint, @intCast(@max(len, 0)))) : (i += 1) {
        const part = c.getPropertyUint32(ctx, arr_val, i);
        defer c.freeValue(ctx, part);
        if (c.isException(part) != 0) return false;
        if (!appendPart(ctx, data, part, native_endings)) return false;
    }
    return true;
}

fn applyBlobOptions(ctx: ?*c.Context, data: *BlobData, opts: c.Value) ?bool {
    if (c.isUndefined(opts) != 0 or c.isNull(opts) != 0) return false;
    if (c.isObject(opts) == 0) {
        _ = c.throwTypeError(ctx, "Blob options must be an object");
        return null;
    }
    var native_endings = false;
    const end_val = c.getPropertyStr(ctx, opts, "endings");
    defer c.freeValue(ctx, end_val);
    if (c.isUndefined(end_val) == 0) {
        var estack: [64]u8 = undefined;
        const e = extractStringAuto(ctx, end_val, &estack) orelse return null;
        defer e.deinit();
        if (std.mem.eql(u8, e.slice, "native")) {
            native_endings = true;
        } else if (!std.mem.eql(u8, e.slice, "transparent")) {
            _ = c.throwTypeError(ctx, "Invalid endings value");
            return null;
        }
    }
    const type_val = c.getPropertyStr(ctx, opts, "type");
    defer c.freeValue(ctx, type_val);
    if (c.isUndefined(type_val) == 0) {
        var stack: [256]u8 = undefined;
        const t = extractStringAuto(ctx, type_val, &stack) orelse return null;
        defer t.deinit();
        data.setTypeWhatwg(t.slice);
    }
    return native_endings;
}

fn blobConstructor(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    const data = gpa.create(BlobData) catch return c.throwOutOfMemory(ctx);
    data.* = BlobData.init();
    var keep = false;
    defer if (!keep) {
        data.deinit();
        gpa.destroy(data);
    };

    const native_endings = if (argc > 1)
        applyBlobOptions(ctx, data, argv[1]) orelse return c.JS_EXCEPTION
    else
        false;
    if (argc > 0) {
        if (!populateBlobParts(ctx, data, argv[0], native_endings)) return c.JS_EXCEPTION;
    }
    const obj = buildBlobJSObject(ctx, data);
    if (c.isException(obj) == 0) keep = true;
    return obj;
}

fn fileConstructor(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (argc < 2) return c.throwTypeError(ctx, "File constructor requires fileBits and fileName");
    if (c.isUndefined(argv[0]) != 0 or c.isNull(argv[0]) != 0) {
        return c.throwTypeError(ctx, "File constructor requires iterable fileBits");
    }
    const data = gpa.create(BlobData) catch return c.throwOutOfMemory(ctx);
    data.* = BlobData.init();
    var keep = false;
    defer if (!keep) {
        data.deinit();
        gpa.destroy(data);
    };

    const native_endings = if (argc > 2)
        applyBlobOptions(ctx, data, argv[2]) orelse return c.JS_EXCEPTION
    else
        false;
    if (!populateBlobParts(ctx, data, argv[0], native_endings)) return c.JS_EXCEPTION;

    var nstack: [256]u8 = undefined;
    const name_str = extractStringAuto(ctx, argv[1], &nstack) orelse return c.JS_EXCEPTION;
    defer name_str.deinit();
    data.setName(name_str.slice);

    var ts_now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts_now);
    var last_mod: i64 = @as(i64, ts_now.sec) * 1000 + @divTrunc(@as(i64, ts_now.nsec), 1_000_000);
    if (argc > 2 and c.isObject(argv[2]) != 0) {
        const lm_val = c.getPropertyStr(ctx, argv[2], "lastModified");
        defer c.freeValue(ctx, lm_val);
        if (c.isUndefined(lm_val) == 0 and c.isNull(lm_val) == 0) {
            var lm_f: f64 = 0;
            if (c.toFloat64(ctx, &lm_f, lm_val) == 0 and !std.math.isNan(lm_f)) {
                last_mod = @intFromFloat(lm_f);
            }
        }
    }
    data.last_modified = last_mod;

    const obj = c.newObjectClass(ctx, @intCast(file_class_id));
    if (c.isException(obj) != 0) return obj;
    keep = true;
    _ = c.setOpaque(obj, data);
    setBlobProps(ctx, obj, data);
    _ = c.definePropertyValueStr(ctx, obj, "name", zigStringToJS(ctx, data.fileName()), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "lastModified", c.newFloat64(ctx, @floatFromInt(last_mod)), c.PROP_C_W_E);
    return obj;
}

fn clampSliceIndex(v: i64, len: i64) i64 {
    if (v < 0) return @max(len + v, 0);
    return @min(v, len);
}

fn coerceSliceIndex(ctx: ?*c.Context, val: c.Value, len: i64) ?i64 {
    var f: f64 = 0;
    if (c.toFloat64(ctx, &f, val) != 0) return null;
    if (std.math.isNan(f) or f == 0.0) return clampSliceIndex(0, len);
    if (std.math.isPositiveInf(f)) return len;
    if (std.math.isNegativeInf(f)) return 0;
    const trunc = @trunc(f);
    if (trunc >= @as(f64, @floatFromInt(len))) return len;
    if (trunc <= -@as(f64, @floatFromInt(len))) return 0;
    return clampSliceIndex(@intFromFloat(trunc), len);
}

fn blobSlice(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const src = data.bytes();
    const len: i64 = @intCast(src.len);
    var start: i64 = 0;
    var end: i64 = len;
    if (argc > 0 and c.isUndefined(argv[0]) == 0) {
        start = coerceSliceIndex(ctx, argv[0], len) orelse return c.JS_EXCEPTION;
    }
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        end = coerceSliceIndex(ctx, argv[1], len) orelse return c.JS_EXCEPTION;
    }
    const s: usize = @intCast(@max(start, 0));
    const e: usize = @intCast(@max(end, 0));
    const from = @min(s, src.len);
    const to = @min(e, src.len);
    const sub = if (to > from) src[from..to] else "";
    const out = gpa.create(BlobData) catch return c.throwOutOfMemory(ctx);
    out.* = BlobData.init();
    errdefer {
        out.deinit();
        gpa.destroy(out);
    }
    out.setBytes(sub);
    if (argc > 2 and c.isUndefined(argv[2]) == 0) {
        var stack: [256]u8 = undefined;
        const t = extractStringAuto(ctx, argv[2], &stack) orelse return c.JS_EXCEPTION;
        defer t.deinit();
        out.setTypeWhatwg(t.slice);
    }
    return buildBlobJSObject(ctx, out);
}

fn blobArrayBuffer(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const b = data.bytes();
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const promise = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    var ab = if (b.len > 0) c.newArrayBufferCopy(ctx, b.ptr, b.len) else c.newArrayBufferCopy(ctx, "", 0);
    defer c.freeValue(ctx, ab);
    _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &ab);
    return promise;
}

fn blobText(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    var b = data.bytes();
    if (b.len >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF) {
        b = b[3..];
    }
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const promise = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    var result = zigStringToJS(ctx, b);
    defer c.freeValue(ctx, result);
    _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &result);
    return promise;
}

fn blobBytes(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const b = data.bytes();
    var cap: [2]c.Value = .{ c.JS_UNDEFINED, c.JS_UNDEFINED };
    const promise = c.newPromiseCapability(ctx, &cap);
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);
    const ab = if (b.len > 0) c.newArrayBufferCopy(ctx, b.ptr, b.len) else c.newArrayBufferCopy(ctx, "", 0);
    if (c.getTag(ab) == c.TAG_EXCEPTION) {
        var exc = c.getException(ctx);
        defer c.freeValue(ctx, exc);
        _ = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &exc);
        return promise;
    }
    defer c.freeValue(ctx, ab);
    var targv = [_]c.Value{ ab, c.newInt32(ctx, 0), c.newInt32(ctx, @intCast(b.len)) };
    var u8arr = c.newTypedArray(ctx, 3, &targv, c.JS_TYPED_ARRAY_UINT8);
    defer c.freeValue(ctx, u8arr);
    _ = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &u8arr);
    return promise;
}

fn blobStream(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const slot = rs.createStream(ctx, .native_push) orelse
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    const b = data.bytes();
    if (b.len > 0) {
        const u8_arr = c.newUint8ArrayCopy(ctx, b.ptr, b.len);
        if (c.isException(u8_arr) != 0) {
            rs.closeStream(ctx, slot);
            return u8_arr;
        }
        defer c.freeValue(ctx, u8_arr);
        if (!rs.pushChunk(ctx, slot, u8_arr)) {
            rs.closeStream(ctx, slot);
            return c.JS_EXCEPTION;
        }
    }
    rs.closeStream(ctx, slot);
    return rs.createJsStream(ctx, slot);
}

fn blobTextStream(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractBlobData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const slot = rs.createStream(ctx, .native_push) orelse
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    const b = data.bytes();
    if (b.len > 0) {
        var st = text_encoding.DecoderState{ .encoding = .utf_8, .fatal = false, .ignore_bom = false };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        st.decodeChunk(b, false, &out) catch {
            rs.closeStream(ctx, slot);
            return c.throwOutOfMemory(ctx);
        };
        if (out.items.len > 0) {
            const s_val = c.newStringLen(ctx, out.items.ptr, out.items.len);
            if (c.isException(s_val) != 0) {
                rs.closeStream(ctx, slot);
                return s_val;
            }
            defer c.freeValue(ctx, s_val);
            if (!rs.pushChunk(ctx, slot, s_val)) {
                rs.closeStream(ctx, slot);
                return c.JS_EXCEPTION;
            }
        }
    }
    rs.closeStream(ctx, slot);
    return rs.createJsStream(ctx, slot);
}

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    var class_def = c.ClassDef{
        .class_name = "Blob",
        .finalizer = blobFinalizer,
    };
    if (!web_events.isClassNamed(ctx, rt, blob_class_id, "Blob")) {
        blob_class_id = 0;
        _ = c.newClassID(rt, &blob_class_id);
        _ = c.newClass(rt, blob_class_id, &class_def);
    }

    const proto = c.newObject(ctx);
    const methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
        .{ .name = "slice", .func = &blobSlice, .len = 3 },
        .{ .name = "arrayBuffer", .func = &blobArrayBuffer, .len = 0 },
        .{ .name = "text", .func = &blobText, .len = 0 },
        .{ .name = "bytes", .func = &blobBytes, .len = 0 },
        .{ .name = "stream", .func = &blobStream, .len = 0 },
        .{ .name = "textStream", .func = &blobTextStream, .len = 0 },
    };
    for (methods) |m| {
        const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
        _ = c.definePropertyValueStr(ctx, proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    }
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    web_events.setToStringTag(ctx, proto, "Blob");
    const ctor = c.newCFunction2(ctx, &blobConstructor, "Blob", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.setClassProto(ctx, blob_class_id, c.dupValue(ctx, proto));
    _ = c.definePropertyValueStr(ctx, global, "Blob", ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);

    var file_def = c.ClassDef{
        .class_name = "File",
        .finalizer = fileFinalizer,
    };
    if (!web_events.isClassNamed(ctx, rt, file_class_id, "File")) {
        file_class_id = 0;
        _ = c.newClassID(rt, &file_class_id);
        _ = c.newClass(rt, file_class_id, &file_def);
    }
    const file_proto = c.newObject(ctx);
    _ = c.setPrototype(ctx, file_proto, proto);
    c.freeValue(ctx, proto);
    web_events.setToStringTag(ctx, file_proto, "File");
    const file_ctor = c.newCFunction2(ctx, &fileConstructor, "File", 2, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, file_ctor, file_proto);
    c.setClassProto(ctx, file_class_id, file_proto);
    _ = c.definePropertyValueStr(ctx, global, "File", file_ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

test "BlobData stores bytes and normalizes MIME types" {
    var b = BlobData.init();
    defer b.deinit();

    try std.testing.expectEqual(@as(usize, 0), b.size());
    try std.testing.expectEqualStrings("", b.bytes());
    try std.testing.expectEqualStrings("", b.mimeType());

    b.setBytes("hello world");
    try std.testing.expectEqual(@as(usize, 11), b.size());
    try std.testing.expectEqualStrings("hello world", b.bytes());

    b.setBytes("");
    try std.testing.expectEqual(@as(usize, 0), b.size());
    try std.testing.expectEqualStrings("", b.bytes());

    b.setTypeNormalized("  Text/HTML ; charset=UTF-8 ");
    try std.testing.expectEqualStrings("text/html", b.mimeType());

    b.setTypeNormalized("   ;charset=utf-8");
    try std.testing.expectEqualStrings("", b.mimeType());

    b.setTypeNormalized("Application/JSON");
    try std.testing.expectEqualStrings("application/json", b.mimeType());
}

test "blob and file: constructors, options, slice, readers, and streams" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);
    rs.setup(ctx);
    setup(ctx);

    const js =
        \\globalThis.__blob_cov = "pending";
        \\(async () => {
        \\  // Empty blob + readers + streams
        \\  const b0 = new Blob();
        \\  if (b0.size !== 0 || b0.type !== "") return "b0-meta";
        \\  if (Object.prototype.toString.call(b0) !== "[object Blob]") return "b0-tag";
        \\  if ((await b0.arrayBuffer()).byteLength !== 0) return "b0-ab";
        \\  if ((await b0.bytes()).byteLength !== 0) return "b0-bytes";
        \\  if ((await b0.text()) !== "") return "b0-text";
        \\  const s0r = b0.stream().getReader();
        \\  if (!(await s0r.read()).done) return "b0-stream";
        \\  const ts0r = b0.textStream().getReader();
        \\  if (!(await ts0r.read()).done) return "b0-tstream";
        \\
        \\  // Mixed parts: string, Uint8Array, ArrayBuffer, DataView, Blob
        \\  const ab = new Uint8Array([100]).buffer;
        \\  const dv = new DataView(new Uint8Array([101]).buffer);
        \\  const bMix = new Blob(["a", new Uint8Array([98]), ab, dv, new Blob(["c"])], { type: "Text/Plain" });
        \\  if (bMix.size !== 5 || bMix.type !== "text/plain") return "mix-meta";
        \\  if ((await bMix.text()) !== "abdec") return "mix-text:" + (await bMix.text());
        \\  const mixAb = new Uint8Array(await bMix.arrayBuffer());
        \\  if (mixAb.length !== 5 || mixAb[4] !== 99) return "mix-ab";
        \\  const mixU8 = await bMix.bytes();
        \\  if (mixU8.length !== 5 || mixU8[1] !== 98) return "mix-u8";
        \\
        \\  // Iterable generator + endings options + long string (>256B) + invalid type
        \\  function* gen() { yield "x"; yield "y"; }
        \\  if ((await new Blob(gen()).text()) !== "xy") return "gen";
        \\  const bNat = new Blob(["a\r\nb\nc"], { endings: "native" });
        \\  if (!(await bNat.text()).includes("a")) return "endings-native";
        \\  const bTrans = new Blob(["a\r\nb"], { endings: "transparent" });
        \\  if ((await bTrans.text()) !== "a\r\nb") return "endings-trans";
        \\  const longStr = "L".repeat(300);
        \\  if ((await new Blob([longStr]).text()).length !== 300) return "long-str";
        \\  const bBadType = new Blob(["ok"], { type: "text/\x01plain" });
        \\  if (bBadType.type !== "") return "bad-type:" + bBadType.type;
        \\
        \\  // Constructor errors
        \\  let cErrs = 0;
        \\  try { new Blob("not-iterable"); } catch (e) { if (e instanceof TypeError) cErrs++; }
        \\  try { new Blob(["a"], { endings: "bogus" }); } catch (e) { if (e instanceof TypeError) cErrs++; }
        \\  try { new File(); } catch (e) { if (e instanceof TypeError) cErrs++; }
        \\  try { new File(null, "a"); } catch (e) { if (e instanceof TypeError) cErrs++; }
        \\  if (cErrs !== 4) return "c-errs:" + cErrs;
        \\
        \\  // File constructor with and without lastModified
        \\  const f = new File(["hi"], "note.txt", { type: "text/plain", lastModified: 123456 });
        \\  if (!(f instanceof File) || !(f instanceof Blob)) return "f-inst";
        \\  if (Object.prototype.toString.call(f) !== "[object File]") return "f-tag";
        \\  if (f.name !== "note.txt" || f.lastModified !== 123456 || f.size !== 2 || f.type !== "text/plain") return "f-meta";
        \\  const fDef = new File(["z"], "z.txt");
        \\  if (fDef.name !== "z.txt" || typeof fDef.lastModified !== "number") return "f-def";
        \\
        \\  // slice() edge cases
        \\  const bs = new Blob(["abcdef"]);
        \\  if ((await bs.slice().text()) !== "abcdef") return "sl-all";
        \\  if ((await bs.slice(1, 4).text()) !== "bcd") return "sl-14";
        \\  if ((await bs.slice(-3, -1).text()) !== "de") return "sl-neg";
        \\  if ((await bs.slice(NaN, Infinity).text()) !== "abcdef") return "sl-nan-inf";
        \\  if ((await bs.slice(-Infinity, 100).text()) !== "abcdef") return "sl-ninf-big";
        \\  if ((await bs.slice(4, 1).text()) !== "") return "sl-empty";
        \\  const slType = bs.slice(0, 2, "TEXT/HTML");
        \\  if (slType.type !== "text/html") return "sl-type:" + slType.type;
        \\
        \\  // UTF-8 BOM stripped in text()
        \\  const bBom = new Blob([new Uint8Array([0xef, 0xbb, 0xbf, 0x68, 0x69])]);
        \\  if ((await bBom.text()) !== "hi") return "bom";
        \\
        \\  // stream() and textStream() with content
        \\  const bStr = new Blob(["hello"]);
        \\  const sr = bStr.stream().getReader();
        \\  const c1 = await sr.read();
        \\  if (c1.done || c1.value.byteLength !== 5) return "stream-c1";
        \\  if (!(await sr.read()).done) return "stream-end";
        \\  const tsr = bStr.textStream().getReader();
        \\  const tc1 = await tsr.read();
        \\  if (tc1.done || tc1.value !== "hello") return "tstream-c1";
        \\  if (!(await tsr.read()).done) return "tstream-end";
        \\
        \\  return "ok";
        \\})().then(v => { globalThis.__blob_cov = v; }, e => { globalThis.__blob_cov = "ERR:" + e; });
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<blob_cov>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    const rv = c.getPropertyStr(ctx, g, "__blob_cov");
    defer c.freeValue(ctx, rv);
    const cs = c.toCString(ctx, rv) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
    c.runGC(rt);
}

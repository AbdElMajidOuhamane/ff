const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const gpa = std.heap.smp_allocator;
const PoolSlice = @import("../types/pool_slice.zig").PoolSlice;
const whatwg = @import("whatwg_url.zig");
const web_events = @import("web_events.zig");

var url_class_id: c.ClassID = 0;
var sp_class_id: c.ClassID = 0;
var sp_iter_class_id: c.ClassID = 0;

// ============================================================
// Helpers
// ============================================================
fn zigStringToJS(ctx: ?*c.Context, str: []const u8) c.Value {
    return c.newStringLen(ctx, str.ptr, @intCast(str.len));
}

const ExtractedStr = struct {
    slice: []const u8,
    heap: ?[]u8 = null,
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
    const heap_buf = gpa.alloc(u8, len) catch return null;
    @memcpy(heap_buf[0..len], cstr[0..len]);
    return .{ .slice = heap_buf, .heap = heap_buf };
}

pub fn defaultPortForScheme(scheme: []const u8) ?u16 {
    return whatwg.defaultPortForScheme(scheme);
}

pub fn isSpecialScheme(scheme: []const u8) bool {
    return whatwg.isSpecialScheme(scheme);
}

fn appendPairSanitized(data: *URLSearchParamsData, name: []const u8, value: []const u8) void {
    data.merge_buf.clearRetainingCapacity();
    var i: usize = 0;
    while (i < name.len) {
        if (i + 2 < name.len and name[i] == 0xED and
            (name[i + 1] >= 0xA0 and name[i + 1] <= 0xBF) and
            (name[i + 2] >= 0x80 and name[i + 2] <= 0xBF))
        {
            data.merge_buf.appendSlice(gpa, "\xEF\xBF\xBD") catch return;
            i += 3;
        } else {
            data.merge_buf.append(gpa, name[i]) catch return;
            i += 1;
        }
    }
    const n_len = data.merge_buf.items.len;
    i = 0;
    while (i < value.len) {
        if (i + 2 < value.len and value[i] == 0xED and
            (value[i + 1] >= 0xA0 and value[i + 1] <= 0xBF) and
            (value[i + 2] >= 0x80 and value[i + 2] <= 0xBF))
        {
            data.merge_buf.appendSlice(gpa, "\xEF\xBF\xBD") catch return;
            i += 3;
        } else {
            data.merge_buf.append(gpa, value[i]) catch return;
            i += 1;
        }
    }
    data.appendPair(data.merge_buf.items[0..n_len], data.merge_buf.items[n_len..]);
}

fn appendFormDecoded(out: *std.ArrayList(u8), raw: []const u8) void {
    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '+') {
            tmp.append(gpa, ' ') catch return;
            i += 1;
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |byte| {
                tmp.append(gpa, byte) catch return;
                i += 3;
                continue;
            } else |_| {}
            tmp.append(gpa, raw[i]) catch return;
            i += 1;
        } else {
            tmp.append(gpa, raw[i]) catch return;
            i += 1;
        }
    }
    // UTF-8 decode lossy into `out`
    const bytes = tmp.items;
    var j: usize = 0;
    while (j < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[j]) catch {
            out.appendSlice(gpa, "\xEF\xBF\xBD") catch return;
            j += 1;
            continue;
        };
        if (j + seq_len > bytes.len or !std.unicode.utf8ValidateSlice(bytes[j..][0..seq_len])) {
            out.appendSlice(gpa, "\xEF\xBF\xBD") catch return;
            j += 1;
            continue;
        }
        out.appendSlice(gpa, bytes[j..][0..seq_len]) catch return;
        j += seq_len;
    }
}

fn isFormUnreserved(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '*' or b == '-' or b == '.' or b == '_';
}

fn appendFormEncoded(out: *std.ArrayList(u8), raw: []const u8) void {
    const hex = "0123456789ABCDEF";
    var i: usize = 0;
    while (i < raw.len) {
        // Replace QuickJS CESU-8 lone surrogates with U+FFFD before percent-encoding
        if (i + 2 < raw.len and raw[i] == 0xED and
            (raw[i + 1] >= 0xA0 and raw[i + 1] <= 0xBF) and
            (raw[i + 2] >= 0x80 and raw[i + 2] <= 0xBF))
        {
            out.appendSlice(gpa, "%EF%BF%BD") catch return;
            i += 3;
            continue;
        }
        const b = raw[i];
        if (b == ' ') {
            out.append(gpa, '+') catch return;
        } else if (isFormUnreserved(b)) {
            out.append(gpa, b) catch return;
        } else {
            out.append(gpa, '%') catch return;
            out.append(gpa, hex[b >> 4]) catch return;
            out.append(gpa, hex[b & 0x0F]) catch return;
        }
        i += 1;
    }
}

fn compareUtf16CodeUnits(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.unicode.Utf8View.initUnchecked(a).iterator();
    var ib = std.unicode.Utf8View.initUnchecked(b).iterator();
    for (0..@max(a.len, b.len) + 1) |_| {
        const ca = ia.nextCodepoint();
        const cb = ib.nextCodepoint();
        if (ca == null and cb == null) return .eq;
        if (ca == null) return .lt;
        if (cb == null) return .gt;
        const ua = ca.?;
        const ub = cb.?;
        if (ua == ub) continue;
        // BMP vs astral: in UTF-16, astral (0x10000+) becomes high surrogate 0xD800..0xDBFF,
        // which is < 0xE000..0xFFFF!
        const ka: u16 = if (ua >= 0x10000) @intCast(0xD800 + ((ua - 0x10000) >> 10)) else @intCast(ua);
        const kb: u16 = if (ub >= 0x10000) @intCast(0xD800 + ((ub - 0x10000) >> 10)) else @intCast(ub);
        if (ka < kb) return .lt;
        if (ka > kb) return .gt;
        // Same high surrogate -> compare low surrogates
        const la: u16 = if (ua >= 0x10000) @intCast(0xDC00 + ((ua - 0x10000) & 0x3FF)) else @intCast(ua);
        const lb: u16 = if (ub >= 0x10000) @intCast(0xDC00 + ((ub - 0x10000) & 0x3FF)) else @intCast(ub);
        if (la < lb) return .lt;
        if (la > lb) return .gt;
    }
    return .eq;
}

// ============================================================
// URLSearchParamsData
// ============================================================
pub const SPEntry = struct {
    name_off: u32,
    name_len: u32,
    val_off: u32,
    val_len: u32,
};
comptime {
    std.debug.assert(@sizeOf(SPEntry) == 16);
}
pub const URLSearchParamsData = struct {
    names: std.ArrayList(u8),
    values: std.ArrayList(u8),
    entries: std.ArrayList(SPEntry),
    merge_buf: std.ArrayList(u8),
    view_buf: std.ArrayList([]const u8),
    ser_buf: std.ArrayList(u8),
    block: ?*UrlBlock = null,
    pub fn init() URLSearchParamsData {
        return .{
            .names = std.ArrayList(u8).empty,
            .values = std.ArrayList(u8).empty,
            .entries = std.ArrayList(SPEntry).empty,
            .merge_buf = std.ArrayList(u8).empty,
            .view_buf = std.ArrayList([]const u8).empty,
            .ser_buf = std.ArrayList(u8).empty,
        };
    }
    pub fn deinit(self: *URLSearchParamsData) void {
        self.names.deinit(gpa);
        self.values.deinit(gpa);
        self.entries.deinit(gpa);
        self.merge_buf.deinit(gpa);
        self.view_buf.deinit(gpa);
        self.ser_buf.deinit(gpa);
    }
    pub fn nameOf(self: *const URLSearchParamsData, e: SPEntry) []const u8 {
        return self.names.items[e.name_off .. e.name_off + e.name_len];
    }
    pub fn valueOf(self: *const URLSearchParamsData, e: SPEntry) []const u8 {
        return self.values.items[e.val_off .. e.val_off + e.val_len];
    }
    fn appendEntry(self: *URLSearchParamsData, name: []const u8, value: []const u8) void {
        const nbase = self.names.items.len;
        self.names.appendSlice(gpa, name) catch return;
        const vbase = self.values.items.len;
        self.values.appendSlice(gpa, value) catch {
            self.names.items.len = nbase;
            return;
        };
        self.entries.append(gpa, .{
            .name_off = @intCast(nbase),
            .name_len = @intCast(name.len),
            .val_off = @intCast(vbase),
            .val_len = @intCast(value.len),
        }) catch {
            self.names.items.len = nbase;
            self.values.items.len = vbase;
            return;
        };
    }
    fn appendDecodedPair(self: *URLSearchParamsData, raw_name: []const u8, raw_val: []const u8) void {
        self.merge_buf.clearRetainingCapacity();
        appendFormDecoded(&self.merge_buf, raw_name);
        const n_len = self.merge_buf.items.len;
        appendFormDecoded(&self.merge_buf, raw_val);
        const raw_n = self.merge_buf.items[0..n_len];
        const raw_v = self.merge_buf.items[n_len..];
        self.appendEntry(raw_n, raw_v);
    }
    pub fn parseFromString(self: *URLSearchParamsData, raw_str: []const u8, strip_leading_q: bool) void {
        var str = raw_str;
        if (strip_leading_q and str.len > 0 and str[0] == '?') str = str[1..];
        if (str.len == 0) return;
        var rest = str;
        for (0..str.len + 1) |_| {
            const amp = std.mem.indexOfScalar(u8, rest, '&');
            const pair_str = if (amp) |a| rest[0..a] else rest;
            if (pair_str.len > 0) {
                const eq = std.mem.indexOfScalar(u8, pair_str, '=');
                self.appendDecodedPair(
                    pair_str[0 .. eq orelse pair_str.len],
                    if (eq) |e| pair_str[e + 1 ..] else "",
                );
            }
            if (amp) |a| {
                rest = rest[a + 1 ..];
            } else {
                break;
            }
        }
    }
    pub fn deleteEntry(self: *URLSearchParamsData, name: []const u8, value: ?[]const u8) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const e = self.entries.items[i];
            if (std.mem.eql(u8, self.nameOf(e), name)) {
                if (value == null or std.mem.eql(u8, self.valueOf(e), value.?)) {
                    _ = self.entries.orderedRemove(i);
                    continue;
                }
            }
            i += 1;
        }
    }
    pub fn getFirst(self: *const URLSearchParamsData, name: []const u8) ?[]const u8 {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, self.nameOf(e), name)) return self.valueOf(e);
        }
        return null;
    }
    pub fn getAllValues(self: *URLSearchParamsData, name: []const u8) [][]const u8 {
        self.view_buf.clearRetainingCapacity();
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, self.nameOf(e), name)) {
                self.view_buf.append(gpa, self.valueOf(e)) catch break;
            }
        }
        return self.view_buf.items;
    }
    pub fn hasEntry(self: *URLSearchParamsData, name: []const u8, value: ?[]const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, self.nameOf(e), name)) {
                if (value == null or std.mem.eql(u8, self.valueOf(e), value.?)) return true;
            }
        }
        return false;
    }
    pub fn setEntry(self: *URLSearchParamsData, name: []const u8, value: []const u8) void {
        var found = false;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (std.mem.eql(u8, self.nameOf(self.entries.items[i]), name)) {
                if (!found) {
                    const vbase = self.values.items.len;
                    self.values.appendSlice(gpa, value) catch return;
                    self.entries.items[i].val_off = @intCast(vbase);
                    self.entries.items[i].val_len = @intCast(value.len);
                    found = true;
                    i += 1;
                } else {
                    _ = self.entries.orderedRemove(i);
                }
            } else {
                i += 1;
            }
        }
        if (!found) self.appendEntry(name, value);
    }
    pub fn appendPair(self: *URLSearchParamsData, name: []const u8, value: []const u8) void {
        self.appendEntry(name, value);
    }
    pub fn sortPairs(self: *URLSearchParamsData) void {
        std.sort.block(SPEntry, self.entries.items, self, struct {
            fn lessThan(ctx: *URLSearchParamsData, a: SPEntry, b: SPEntry) bool {
                return compareUtf16CodeUnits(ctx.nameOf(a), ctx.nameOf(b)) == .lt;
            }
        }.lessThan);
    }
    pub fn serialize(self: *URLSearchParamsData) []const u8 {
        self.ser_buf.clearRetainingCapacity();
        for (self.entries.items, 0..) |pair, i| {
            if (i > 0) self.ser_buf.append(gpa, '&') catch break;
            appendFormEncoded(&self.ser_buf, self.nameOf(pair));
            self.ser_buf.append(gpa, '=') catch break;
            appendFormEncoded(&self.ser_buf, self.valueOf(pair));
        }
        return self.ser_buf.items;
    }
};

fn extractSPData(ctx: ?*c.Context, this_val: c.Value) ?*URLSearchParamsData {
    const ptr = c.getOpaque2(ctx, this_val, sp_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn requireSPData(ctx: ?*c.Context, this_val: c.Value) ?*URLSearchParamsData {
    const data = extractSPData(ctx, this_val);
    if (data == null) _ = c.throwTypeError(ctx, "Illegal invocation");
    return data;
}

// ============================================================
// URLSearchParams callbacks
// ============================================================
fn spGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "URLSearchParams.get requires 1 argument");
    var name_buf: [128]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (data.getFirst(name.slice)) |v| {
        return zigStringToJS(ctx, v);
    }
    return c.JS_NULL;
}

fn spGetAll(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "URLSearchParams.getAll requires 1 argument");
    var name_buf: [128]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const vals = data.getAllValues(name.slice);
    const arr = c.newArray(ctx);
    for (vals, 0..) |v, i| {
        _ = c.definePropertyValueUint32(ctx, arr, @intCast(i), zigStringToJS(ctx, v), c.PROP_C_W_E);
    }
    return arr;
}

fn spHas(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "URLSearchParams.has requires 1 argument");
    var name_buf: [128]u8 = undefined;
    var val_stack: [256]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    var val: ?[]const u8 = null;
    var val_ex: ?ExtractedStr = null;
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        val_ex = extractStringAuto(ctx, argv[1], &val_stack) orelse return c.JS_EXCEPTION;
        val = val_ex.?.slice;
    }
    defer if (val_ex) |ex| ex.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    return if (data.hasEntry(name.slice, val)) c.JS_TRUE else c.JS_FALSE;
}

fn syncUrlFromSP(ctx: ?*c.Context, sp_val: c.Value, data: *URLSearchParamsData) void {
    _ = ctx;
    _ = sp_val;
    const block = data.block orelse return;
    const old = &block.url;
    const new_query = data.serialize();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    buf.appendSlice(gpa, old.scheme) catch return;
    buf.append(gpa, ':') catch return;
    if (old.has_authority) {
        buf.appendSlice(gpa, "//") catch return;
        if (old.username.len > 0 or old.password.len > 0) {
            buf.appendSlice(gpa, old.username) catch return;
            if (old.password.len > 0) {
                buf.append(gpa, ':') catch return;
                buf.appendSlice(gpa, old.password) catch return;
            }
            buf.append(gpa, '@') catch return;
        }
        buf.appendSlice(gpa, old.host_str) catch return;
    }
    var path_slice: []const u8 = old.path;
    var encoded_path: std.ArrayList(u8) = .empty;
    defer encoded_path.deinit(gpa);
    if (new_query.len == 0 and old.opaque_path and old.path.len > 0 and old.path[old.path.len - 1] == ' ') {
        var trim_end = old.path.len;
        while (trim_end > 0 and old.path[trim_end - 1] == ' ') : (trim_end -= 1) {}
        encoded_path.appendSlice(gpa, old.path[0..trim_end]) catch return;
        for (old.path[trim_end..]) |_| encoded_path.appendSlice(gpa, "%20") catch return;
        path_slice = encoded_path.items;
    }
    buf.appendSlice(gpa, path_slice) catch return;
    if (new_query.len > 0) {
        buf.append(gpa, '?') catch return;
        buf.appendSlice(gpa, new_query) catch return;
    }
    if (old.hash.len > 0) {
        buf.appendSlice(gpa, old.hash) catch return;
    } else if (old.has_fragment) {
        buf.append(gpa, '#') catch return;
    }
    const new_block = parseUrlAbsolute(buf.items) catch return;
    const needed = new_block.url.path.len + new_block.url.query.len + new_block.url.search.len + new_block.url.href.len + 16;
    const hdr = std.mem.alignForward(usize, @sizeOf(UrlBlock), 8);
    const pool_cap = block.mem_len - hdr;
    const end_used = @intFromPtr(old.href.ptr + old.href.len) - (@intFromPtr(block) + hdr);
    if (end_used <= pool_cap and end_used + needed <= pool_cap) {
        var w = PoolWriter{ .pool = block.poolSlice(), .used = end_used };
        old.path = w.put(new_block.url.path);
        old.query = w.put(new_block.url.query);
        old.search = w.put(new_block.url.search);
        old.href = w.put(new_block.url.href);
        old.has_query = new_block.url.has_query;
    }
    new_block.release();
}

fn spSet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 2) return c.throwTypeError(ctx, "URLSearchParams.set requires 2 arguments");
    var name_buf: [128]u8 = undefined;
    var value_buf: [256]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    const value = extractStringAuto(ctx, argv[1], &value_buf) orelse return c.JS_EXCEPTION;
    defer value.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    data.setEntry(name.slice, value.slice);
    syncUrlFromSP(ctx, this_val, data);
    return c.JS_UNDEFINED;
}

fn spAppend(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 2) return c.throwTypeError(ctx, "URLSearchParams.append requires 2 arguments");
    var name_buf: [128]u8 = undefined;
    var value_buf: [256]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    const value = extractStringAuto(ctx, argv[1], &value_buf) orelse return c.JS_EXCEPTION;
    defer value.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    data.appendPair(name.slice, value.slice);
    syncUrlFromSP(ctx, this_val, data);
    return c.JS_UNDEFINED;
}

fn spDelete(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "URLSearchParams.delete requires 1 argument");
    var name_buf: [128]u8 = undefined;
    var val_stack: [256]u8 = undefined;
    const name = extractStringAuto(ctx, argv[0], &name_buf) orelse return c.JS_EXCEPTION;
    defer name.deinit();
    var val: ?[]const u8 = null;
    var val_ex: ?ExtractedStr = null;
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        val_ex = extractStringAuto(ctx, argv[1], &val_stack) orelse return c.JS_EXCEPTION;
        val = val_ex.?.slice;
    }
    defer if (val_ex) |ex| ex.deinit();
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    data.deleteEntry(name.slice, val);
    syncUrlFromSP(ctx, this_val, data);
    return c.JS_UNDEFINED;
}

fn spSort(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    data.sortPairs();
    syncUrlFromSP(ctx, this_val, data);
    return c.JS_UNDEFINED;
}

fn spToString(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    return zigStringToJS(ctx, data.serialize());
}

fn spSizeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    return c.newInt32(ctx, @intCast(data.entries.items.len));
}

const SPIterKind = enum(u8) { entries = 0, keys = 1, values = 2 };

const SPIterator = struct {
    sp_obj: c.Value,
    idx: u32 = 0,
    kind: SPIterKind,
    done: bool = false,
};

fn spIterGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, sp_iter_class_id) orelse return;
    const it: *const SPIterator = @ptrCast(@alignCast(ptr));
    c.markValue(rt, it.sp_obj, mark_func);
}

fn spIterFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, sp_iter_class_id) orelse return;
    const it: *SPIterator = @ptrCast(@alignCast(ptr));
    if (rt) |r| c.freeValueRT(r, it.sp_obj);
    gpa.destroy(it);
}

fn spIterSelf(_: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.dupValue(null, this_val);
}

fn spIterNext(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, sp_iter_class_id) orelse {
        return c.throwTypeError(ctx, "Illegal invocation");
    };
    const it: *SPIterator = @ptrCast(@alignCast(ptr));
    const res = c.newObject(ctx);
    if (it.done) {
        _ = c.definePropertyValueStr(ctx, res, "done", c.JS_TRUE, c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, res, "value", c.JS_UNDEFINED, c.PROP_C_W_E);
        return res;
    }
    const data = requireSPData(ctx, it.sp_obj) orelse {
        c.freeValue(ctx, res);
        return c.JS_EXCEPTION;
    };
    if (it.idx >= data.entries.items.len) {
        it.done = true;
        _ = c.definePropertyValueStr(ctx, res, "done", c.JS_TRUE, c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, res, "value", c.JS_UNDEFINED, c.PROP_C_W_E);
        return res;
    }
    const e = data.entries.items[it.idx];
    it.idx += 1;
    const val = switch (it.kind) {
        .entries => blk: {
            const pair = c.newArray(ctx);
            _ = c.definePropertyValueUint32(ctx, pair, 0, zigStringToJS(ctx, data.nameOf(e)), c.PROP_C_W_E);
            _ = c.definePropertyValueUint32(ctx, pair, 1, zigStringToJS(ctx, data.valueOf(e)), c.PROP_C_W_E);
            break :blk pair;
        },
        .keys => zigStringToJS(ctx, data.nameOf(e)),
        .values => zigStringToJS(ctx, data.valueOf(e)),
    };
    _ = c.definePropertyValueStr(ctx, res, "done", c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res, "value", val, c.PROP_C_W_E);
    return res;
}

fn createSPIterator(ctx: ?*c.Context, this_val: c.Value, kind: SPIterKind) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    const it = gpa.create(SPIterator) catch return c.throwOutOfMemory(ctx);
    it.* = .{
        .sp_obj = c.dupValue(ctx, this_val),
        .idx = 0,
        .kind = kind,
    };
    const proto = c.getClassProto(ctx, sp_iter_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, @intCast(sp_iter_class_id));
    if (c.isException(obj) != 0) {
        c.freeValue(ctx, it.sp_obj);
        gpa.destroy(it);
        return obj;
    }
    c.setOpaque(obj, it);
    return obj;
}

fn spEntries(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return createSPIterator(ctx, this_val, .entries);
}

fn spKeys(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return createSPIterator(ctx, this_val, .keys);
}

fn spValues(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return createSPIterator(ctx, this_val, .values);
}

const MAX_SP_FOREACH_ITERS: usize = 1_000_000;

fn spForEach(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "URLSearchParams.forEach requires a callback");
    const callback = argv[0];
    if (c.isFunction(ctx, callback) == 0) return c.throwTypeError(ctx, "URLSearchParams.forEach callback must be a function");
    const this_arg = if (argc > 1) argv[1] else c.JS_UNDEFINED;
    var i: usize = 0;
    while (i < MAX_SP_FOREACH_ITERS) : (i += 1) {
        // Re-read opaque each iteration: callback may mutate parent URL or entries.
        const data = requireSPData(ctx, this_val) orelse return c.JS_EXCEPTION;
        if (i >= data.entries.items.len) break;
        const e = data.entries.items[i];
        const v = zigStringToJS(ctx, data.valueOf(e));
        const n = zigStringToJS(ctx, data.nameOf(e));
        var args = [_]c.Value{ v, n, this_val };
        const ret = c.call(ctx, callback, this_arg, 3, &args);
        c.freeValue(ctx, v);
        c.freeValue(ctx, n);
        if (c.isException(ret) != 0) return ret;
        c.freeValue(ctx, ret);
    }
    return c.JS_UNDEFINED;
}

fn spFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, sp_class_id)) |ptr| {
        const data: *URLSearchParamsData = @ptrCast(@alignCast(ptr));
        if (data.block) |b| {
            b.release();
        } else {
            data.deinit();
            gpa.destroy(data);
        }
    }
}

fn initSPFromIterable(
    ctx: ?*c.Context,
    data: *URLSearchParamsData,
    global: c.Value,
    init_val: c.Value,
) bool {
    const array_ctor = c.getPropertyStr(ctx, global, "Array");
    defer c.freeValue(ctx, array_ctor);
    const from_fn = c.getPropertyStr(ctx, array_ctor, "from");
    defer c.freeValue(ctx, from_fn);
    var fargs = [_]c.Value{init_val};
    const arr = c.call(ctx, from_fn, array_ctor, 1, &fargs);
    if (c.isException(arr) != 0) return false;
    defer c.freeValue(ctx, arr);

    const len_val = c.getPropertyStr(ctx, arr, "length");
    defer c.freeValue(ctx, len_val);
    var len: u32 = 0;
    _ = c.toUint32(ctx, &len, len_val);
    for (0..len) |idx| {
        const pair_raw = c.getPropertyUint32(ctx, arr, @intCast(idx));
        defer c.freeValue(ctx, pair_raw);
        if (c.isObject(pair_raw) == 0) {
            _ = c.throwTypeError(ctx, "URLSearchParams sequence elements must be pairs");
            return false;
        }
        var pair_args = [_]c.Value{pair_raw};
        const pair = c.call(ctx, from_fn, array_ctor, 1, &pair_args);
        if (c.isException(pair) != 0) return false;
        defer c.freeValue(ctx, pair);
        const plen_val = c.getPropertyStr(ctx, pair, "length");
        defer c.freeValue(ctx, plen_val);
        var plen: u32 = 0;
        _ = c.toUint32(ctx, &plen, plen_val);
        if (plen != 2) {
            _ = c.throwTypeError(ctx, "URLSearchParams pair must have length 2");
            return false;
        }
        const k_val = c.getPropertyUint32(ctx, pair, 0);
        defer c.freeValue(ctx, k_val);
        const v_val = c.getPropertyUint32(ctx, pair, 1);
        defer c.freeValue(ctx, v_val);
        var kbuf: [128]u8 = undefined;
        var vbuf: [256]u8 = undefined;
        const k = extractStringAuto(ctx, k_val, &kbuf) orelse return false;
        defer k.deinit();
        const v = extractStringAuto(ctx, v_val, &vbuf) orelse return false;
        defer v.deinit();
        appendPairSanitized(data, k.slice, v.slice);
    }
    return true;
}

fn initSPFromRecord(
    ctx: ?*c.Context,
    data: *URLSearchParamsData,
    global: c.Value,
    init_val: c.Value,
) bool {
    const obj_ctor = c.getPropertyStr(ctx, global, "Object");
    defer c.freeValue(ctx, obj_ctor);
    const keys_fn = c.getPropertyStr(ctx, obj_ctor, "keys");
    defer c.freeValue(ctx, keys_fn);
    var kargs = [_]c.Value{init_val};
    const keys = c.call(ctx, keys_fn, obj_ctor, 1, &kargs);
    if (c.isException(keys) != 0) return false;
    defer c.freeValue(ctx, keys);
    const len_val = c.getPropertyStr(ctx, keys, "length");
    defer c.freeValue(ctx, len_val);
    var len: u32 = 0;
    _ = c.toUint32(ctx, &len, len_val);
    for (0..len) |idx| {
        const k_val = c.getPropertyUint32(ctx, keys, @intCast(idx));
        defer c.freeValue(ctx, k_val);
        const k_atom = c.valueToAtom(ctx, k_val);
        defer c.freeAtom(ctx, k_atom);
        const v_val = c.getProperty(ctx, init_val, k_atom);
        if (c.isException(v_val) != 0) return false;
        defer c.freeValue(ctx, v_val);
        var kbuf: [128]u8 = undefined;
        var vbuf: [256]u8 = undefined;
        const k = extractStringAuto(ctx, k_val, &kbuf) orelse return false;
        defer k.deinit();
        const v = extractStringAuto(ctx, v_val, &vbuf) orelse return false;
        defer v.deinit();
        appendPairSanitized(data, k.slice, v.slice);
    }
    return true;
}

fn initSPFromObject(ctx: ?*c.Context, data: *URLSearchParamsData, init_val: c.Value) bool {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const sym_obj = c.getPropertyStr(ctx, global, "Symbol");
    defer c.freeValue(ctx, sym_obj);
    const sym_iter = c.getPropertyStr(ctx, sym_obj, "iterator");
    defer c.freeValue(ctx, sym_iter);
    const sym_atom = c.valueToAtom(ctx, sym_iter);
    defer c.freeAtom(ctx, sym_atom);
    const iter_prop = c.getProperty(ctx, init_val, sym_atom);
    defer c.freeValue(ctx, iter_prop);

    if (c.isFunction(ctx, iter_prop) != 0) {
        return initSPFromIterable(ctx, data, global, init_val);
    }
    return initSPFromRecord(ctx, data, global, init_val);
}

fn spConstructor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "URLSearchParams constructor must be called with 'new'");
    }
    const data = gpa.create(URLSearchParamsData) catch return c.throwOutOfMemory(ctx);
    data.* = URLSearchParamsData.init();
    if (argc > 0 and c.isUndefined(argv[0]) == 0) {
        if (c.isObject(argv[0]) != 0 and c.isNull(argv[0]) == 0) {
            if (!initSPFromObject(ctx, data, argv[0])) {
                data.deinit();
                gpa.destroy(data);
                return c.JS_EXCEPTION;
            }
        } else {
            var str_buf: [512]u8 = undefined;
            const s = extractStringAuto(ctx, argv[0], &str_buf) orelse {
                data.deinit();
                gpa.destroy(data);
                return c.JS_EXCEPTION;
            };
            defer s.deinit();
            data.parseFromString(s.slice, true);
        }
    }
    const proto = c.getClassProto(ctx, sp_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, @intCast(sp_class_id));
    c.setOpaque(obj, data);
    return obj;
}

// ============================================================
// UrlData + UrlBlock — single allocation per URL
// ============================================================
fn poolBound(len_a: usize, len_b: usize) !usize {
    const sum = std.math.add(usize, len_a, len_b) catch return error.OutOfPool;
    const four = std.math.mul(usize, sum, 4) catch return error.OutOfPool;
    return std.math.add(usize, four, 256) catch return error.OutOfPool;
}

pub const UrlData = struct {
    block: *UrlBlock,
    pool: [*]u8,
    port: ?u16 = null,
    has_authority: bool = true,
    opaque_path: bool = false,
    has_query: bool = false,
    has_fragment: bool = false,
    scheme: []const u8 = "",
    host: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    fragment: []const u8 = "",
    username: []const u8 = "",
    password: []const u8 = "",
    href: []const u8 = "",
    origin: []const u8 = "",
    host_str: []const u8 = "",
    search: []const u8 = "",
    hash: []const u8 = "",
    port_str: []const u8 = "",

    fn protocolStr(self: *const UrlData, buf: *[256]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}:", .{self.scheme}) catch self.scheme;
    }
};

pub const UrlBlock = struct {
    mem_len: u32,
    refs: u32,
    sp: URLSearchParamsData,
    url: UrlData,

    fn create(pool_len: usize) !*UrlBlock {
        const hdr = std.mem.alignForward(usize, @sizeOf(UrlBlock), 8);
        const total = std.math.add(usize, hdr, pool_len) catch return error.OutOfPool;
        if (total > std.math.maxInt(u32)) return error.OutOfPool;
        const mem = try gpa.alignedAlloc(u8, .of(UrlBlock), total);
        const block: *UrlBlock = @ptrCast(@alignCast(mem.ptr));
        block.* = .{
            .mem_len = @intCast(total),
            .refs = 1,
            .sp = URLSearchParamsData.init(),
            .url = .{ .block = block, .pool = mem.ptr + hdr },
        };
        return block;
    }
    fn poolSlice(self: *UrlBlock) []u8 {
        const hdr = std.mem.alignForward(usize, @sizeOf(UrlBlock), 8);
        return (@as([*]u8, @ptrCast(self)) + hdr)[0 .. self.mem_len - hdr];
    }
    pub fn retain(self: *UrlBlock) void {
        self.refs += 1;
    }
    pub fn release(self: *UrlBlock) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.sp.deinit();
            gpa.free(@as([*]u8, @ptrCast(self))[0..self.mem_len]);
        }
    }
};

comptime {
    std.debug.assert(@sizeOf(PoolSlice) == 8);
}

const PoolWriter = struct {
    pool: []u8,
    used: usize = 0,
    overflowed: bool = false,

    fn mark(self: *PoolWriter) usize {
        return self.used;
    }
    fn sliceFrom(self: *PoolWriter, off: usize) []const u8 {
        return self.pool[off..][0 .. self.used - off];
    }
    fn reserve(self: *PoolWriter, n: usize) []u8 {
        const avail = self.pool.len - self.used;
        const k = @min(n, avail);
        const off = self.used;
        self.used += k;
        return self.pool[off..][0..k];
    }
    fn put(self: *PoolWriter, bytes: []const u8) []const u8 {
        if (bytes.len == 0) return "";
        const off = self.used;
        const dst = self.reserve(bytes.len);
        if (dst.len < bytes.len) self.overflowed = true;
        @memcpy(dst, bytes[0..dst.len]);
        return self.pool[off..][0..dst.len];
    }
    fn putUint(self: *PoolWriter, v: u16) void {
        var buf: [5]u8 = undefined;
        var n: usize = 0;
        var x = v;
        if (x == 0) {
            buf[0] = '0';
            n = 1;
        } else {
            while (x > 0) : (x /= 10) {
                buf[n] = @intCast('0' + x % 10);
                n += 1;
            }
        }
        if (self.pool.len - self.used < n) self.overflowed = true;
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const dst = self.reserve(1);
            if (dst.len == 0) return;
            dst[0] = buf[i];
        }
    }
};

fn appendPort(url: *UrlData, w: *PoolWriter) void {
    const p = url.port orelse return;
    if (defaultPortForScheme(url.scheme)) |dp| {
        if (p == dp) return;
    }
    _ = w.put(":");
    w.putUint(p);
}

fn deriveStrings(url: *UrlData, w: *PoolWriter) void {
    var m = w.mark();
    if (url.query.len > 0) {
        _ = w.put("?");
        _ = w.put(url.query);
        url.search = w.sliceFrom(m);
    } else {
        url.search = "";
    }
    m = w.mark();
    if (url.fragment.len > 0) {
        _ = w.put("#");
        _ = w.put(url.fragment);
        url.hash = w.sliceFrom(m);
    } else {
        url.hash = "";
    }
    m = w.mark();
    _ = w.put(url.host);
    appendPort(url, w);
    url.host_str = w.sliceFrom(m);
    if (url.port != null and blk: {
        const dp = defaultPortForScheme(url.scheme) orelse break :blk true;
        break :blk url.port.? != dp;
    }) {
        m = w.mark();
        w.putUint(url.port.?);
        url.port_str = w.sliceFrom(m);
    }
    if (url.opaque_path or std.mem.eql(u8, url.scheme, "file") or !isSpecialScheme(url.scheme)) {
        url.origin = w.put("null");
    } else {
        m = w.mark();
        _ = w.put(url.scheme);
        _ = w.put("://");
        _ = w.put(url.host_str);
        url.origin = w.sliceFrom(m);
    }
    m = w.mark();
    _ = w.put(url.scheme);
    _ = w.put(":");
    if (url.has_authority) {
        _ = w.put("//");
        if (url.username.len > 0 or url.password.len > 0) {
            _ = w.put(url.username);
            if (url.password.len > 0) {
                _ = w.put(":");
                _ = w.put(url.password);
            }
            _ = w.put("@");
        }
        _ = w.put(url.host_str);
    }
    if (!url.has_authority and !url.opaque_path and std.mem.startsWith(u8, url.path, "//")) {
        _ = w.put("/.");
    }
    _ = w.put(url.path);
    if (url.search.len > 0) {
        _ = w.put(url.search);
    } else if (url.has_query) {
        _ = w.put("?");
    }
    if (url.hash.len > 0) {
        _ = w.put(url.hash);
    } else if (url.has_fragment) {
        _ = w.put("#");
    }
    url.href = w.sliceFrom(m);
}

fn parsedToBlock(parsed: *const whatwg.ParsedUrl, extra_len: usize) !*UrlBlock {
    const needed = parsed.scheme.len + parsed.username.len + parsed.password.len +
        parsed.host.len + parsed.path.len + parsed.query.len + parsed.fragment.len + extra_len;
    const block = try UrlBlock.create(try poolBound(needed, 64));
    errdefer block.release();
    var w = PoolWriter{ .pool = block.poolSlice() };
    const url = &block.url;
    url.port = parsed.port;
    url.has_authority = parsed.has_authority;
    url.opaque_path = parsed.opaque_path;
    url.has_query = parsed.has_query;
    url.has_fragment = parsed.has_fragment;
    url.scheme = w.put(parsed.scheme);
    url.host = w.put(parsed.host);
    url.path = w.put(parsed.path);
    url.query = w.put(parsed.query);
    url.fragment = w.put(parsed.fragment);
    url.username = w.put(parsed.username);
    url.password = w.put(parsed.password);
    block.sp.parseFromString(url.query, false);
    deriveStrings(url, &w);
    if (w.overflowed) return error.OutOfPool;
    return block;
}

pub fn parseUrlAbsolute(input: []const u8) !*UrlBlock {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parsed = whatwg.parse(arena.allocator(), input, null) catch |err| switch (err) {
        error.InvalidUrl => return error.InvalidUrl,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return try parsedToBlock(&parsed, input.len);
}

pub fn parseUrlRelative(input: []const u8, base_url: []const u8) !*UrlBlock {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parsed = whatwg.parse(arena.allocator(), input, base_url) catch |err| switch (err) {
        error.InvalidUrl => return error.InvalidUrl,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return try parsedToBlock(&parsed, input.len + base_url.len);
}

fn extractUrlData(ctx: ?*c.Context, this_val: c.Value) ?*UrlData {
    const ptr = c.getOpaque2(ctx, this_val, url_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

// ── URL property accessors ──────────────────────────────────────────────────
const UrlField = enum { href, protocol, host, hostname, port, pathname, search, hash, username, password };

fn appendAuthorityHead(buf: *std.ArrayList(u8), scheme: []const u8, user: []const u8, pass: []const u8) bool {
    buf.appendSlice(gpa, scheme) catch return false;
    buf.appendSlice(gpa, "://") catch return false;
    if (user.len > 0 or pass.len > 0) {
        buf.appendSlice(gpa, user) catch return false;
        if (pass.len > 0) {
            buf.append(gpa, ':') catch return false;
            buf.appendSlice(gpa, pass) catch return false;
        }
        buf.append(gpa, '@') catch return false;
    }
    return true;
}

fn composeProtocolField(old: *const UrlData, raw: []const u8, buf: *std.ArrayList(u8)) bool {
    const colon = std.mem.indexOfScalar(u8, raw, ':');
    const s = if (colon) |ci| raw[0..ci] else raw;
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    }
    const old_special = isSpecialScheme(old.scheme);
    const new_special = blk: {
        var lb: [16]u8 = undefined;
        if (s.len > lb.len) break :blk false;
        for (s, 0..) |ch, i| lb[i] = std.ascii.toLower(ch);
        break :blk isSpecialScheme(lb[0..s.len]);
    };
    if (old_special != new_special) return false;
    if (std.ascii.eqlIgnoreCase(s, "file") and (old.username.len > 0 or old.password.len > 0 or old.port != null)) return false;
    if (std.mem.eql(u8, old.scheme, "file") and old.host.len == 0) return false;
    const sep = std.mem.indexOfScalar(u8, old.href, ':') orelse return false;
    buf.appendSlice(gpa, s) catch return false;
    buf.appendSlice(gpa, old.href[sep..]) catch return false;
    return true;
}

fn composeHostField(old: *const UrlData, field: UrlField, raw: []const u8, buf: *std.ArrayList(u8)) bool {
    if (old.opaque_path) return false;
    const special = isSpecialScheme(old.scheme);
    var end: usize = 0;
    while (end < raw.len) : (end += 1) {
        const b = raw[end];
        if (b == '/' or b == '?' or b == '#' or (special and b == '\\')) break;
    }
    const truncated = raw[0..end];
    var host_part: []const u8 = truncated;
    var port_part: []const u8 = old.port_str;
    if (field == .host) {
        if (host_part.len > 0 and host_part[0] == '[') {
            if (std.mem.indexOfScalar(u8, host_part, ']')) |close| {
                if (close + 1 < host_part.len and host_part[close + 1] == ':') {
                    const p = host_part[close + 2 ..];
                    var d_end: usize = 0;
                    while (d_end < p.len and std.ascii.isDigit(p[d_end])) : (d_end += 1) {}
                    if (d_end > 0) {
                        if (std.fmt.parseInt(u16, p[0..d_end], 10)) |_| {
                            port_part = p[0..d_end];
                        } else |_| {}
                    }
                    host_part = host_part[0 .. close + 1];
                }
            }
        } else if (std.mem.lastIndexOfScalar(u8, truncated, ':')) |ci| {
            host_part = truncated[0..ci];
            const p = truncated[ci + 1 ..];
            var d_end: usize = 0;
            while (d_end < p.len and std.ascii.isDigit(p[d_end])) : (d_end += 1) {}
            if (d_end > 0) {
                if (std.fmt.parseInt(u16, p[0..d_end], 10)) |_| {
                    port_part = p[0..d_end];
                } else |_| {}
            }
        }
    }
    if (host_part.len == 0) {
        if (special and !std.mem.eql(u8, old.scheme, "file")) return false;
        if (old.username.len > 0 or old.password.len > 0 or port_part.len > 0) return false;
    }
    const validated_host = whatwg.parseHost(gpa, host_part, !special) catch return false;
    defer gpa.free(validated_host);
    if (!appendAuthorityHead(buf, old.scheme, old.username, old.password)) return false;
    buf.appendSlice(gpa, validated_host) catch return false;
    if (port_part.len > 0) {
        buf.append(gpa, ':') catch return false;
        buf.appendSlice(gpa, port_part) catch return false;
    }
    buf.appendSlice(gpa, old.path) catch return false;
    buf.appendSlice(gpa, old.search) catch return false;
    buf.appendSlice(gpa, old.hash) catch return false;
    return true;
}

fn composePortField(old: *const UrlData, raw: []const u8, buf: *std.ArrayList(u8)) bool {
    if (old.opaque_path or old.host.len == 0 or std.mem.eql(u8, old.scheme, "file")) return false;
    var digits_end: usize = 0;
    while (digits_end < raw.len and std.ascii.isDigit(raw[digits_end])) : (digits_end += 1) {}
    if (raw.len > 0 and digits_end == 0) return false;
    var new_port_str: []const u8 = raw[0..digits_end];
    if (new_port_str.len > 0) {
        const p = std.fmt.parseInt(u16, new_port_str, 10) catch return false;
        if (defaultPortForScheme(old.scheme)) |dp| {
            if (p == dp) new_port_str = "";
        }
    }
    if (!appendAuthorityHead(buf, old.scheme, old.username, old.password)) return false;
    buf.appendSlice(gpa, old.host) catch return false;
    if (new_port_str.len > 0) {
        buf.append(gpa, ':') catch return false;
        buf.appendSlice(gpa, new_port_str) catch return false;
    }
    buf.appendSlice(gpa, old.path) catch return false;
    buf.appendSlice(gpa, old.search) catch return false;
    buf.appendSlice(gpa, old.hash) catch return false;
    return true;
}

fn composePathnameField(old: *const UrlData, raw: []const u8, buf: *std.ArrayList(u8)) bool {
    if (old.opaque_path) return false;
    const special = isSpecialScheme(old.scheme);
    if (old.has_authority) {
        if (!appendAuthorityHead(buf, old.scheme, old.username, old.password)) return false;
        buf.appendSlice(gpa, old.host_str) catch return false;
    } else {
        buf.appendSlice(gpa, old.scheme) catch return false;
        buf.append(gpa, ':') catch return false;
    }
    const need_slash = if (!special and old.has_authority and raw.len == 0)
        false
    else
        raw.len == 0 or !(raw[0] == '/' or (special and raw[0] == '\\'));
    if (need_slash) buf.append(gpa, '/') catch return false;
    if (!old.has_authority and raw.len >= 2 and raw[0] == '/' and raw[1] == '/') {
        buf.appendSlice(gpa, "/.") catch return false;
    }
    whatwg.percentEncodeAppend(gpa, buf, raw, .path) catch return false;
    buf.appendSlice(gpa, old.search) catch return false;
    buf.appendSlice(gpa, old.hash) catch return false;
    return true;
}

fn composeSearchHashField(old: *const UrlData, field: UrlField, raw: []const u8, buf: *std.ArrayList(u8)) bool {
    var v: []const u8 = raw;
    const lead: u8 = if (field == .search) '?' else '#';
    if (v.len > 0 and v[0] == lead) v = v[1..];
    const cut = if (field == .search)
        (std.mem.indexOfScalar(u8, old.href, '?') orelse (std.mem.indexOfScalar(u8, old.href, '#') orelse old.href.len))
    else
        (std.mem.indexOfScalar(u8, old.href, '#') orelse old.href.len);
    buf.appendSlice(gpa, old.href[0..cut]) catch return false;
    if (raw.len > 0) {
        buf.append(gpa, lead) catch return false;
        const set: whatwg.EncodeSet = if (field == .search)
            (if (isSpecialScheme(old.scheme)) .special_query else .query)
        else
            .fragment;
        whatwg.percentEncodeAppend(gpa, buf, v, set) catch return false;
    }
    if (field == .search and old.hash.len > 0) {
        buf.appendSlice(gpa, old.hash) catch return false;
    } else if (field == .search and old.has_fragment) {
        buf.append(gpa, '#') catch return false;
    }
    return true;
}

fn composeUserinfoField(old: *const UrlData, field: UrlField, raw_unclean: []const u8, buf: *std.ArrayList(u8)) bool {
    if (old.opaque_path or old.host.len == 0 or std.mem.eql(u8, old.scheme, "file")) return false;
    var enc_list: std.ArrayList(u8) = .empty;
    defer enc_list.deinit(gpa);
    whatwg.percentEncodeAppend(gpa, &enc_list, raw_unclean, .userinfo) catch return false;
    const new_user = if (field == .username) enc_list.items else old.username;
    const new_pass = if (field == .password) enc_list.items else old.password;
    if (!appendAuthorityHead(buf, old.scheme, new_user, new_pass)) return false;
    buf.appendSlice(gpa, old.host_str) catch return false;
    buf.appendSlice(gpa, old.path) catch return false;
    buf.appendSlice(gpa, old.search) catch return false;
    buf.appendSlice(gpa, old.hash) catch return false;
    return true;
}

fn setUrlField(ctx: ?*c.Context, this_val: c.Value, field: UrlField, raw_unclean: []const u8) void {
    const old = extractUrlData(ctx, this_val) orelse return;
    if ((field == .host or field == .hostname) and !old.opaque_path and whatwg.containsCesu8Surrogate(raw_unclean)) {
        return;
    }
    const cleaned = whatwg.preprocessUrlInput(gpa, raw_unclean, field == .href) catch return;
    defer gpa.free(cleaned);
    const raw: []const u8 = cleaned;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    const ok = switch (field) {
        .href => blk: {
            buf.appendSlice(gpa, raw) catch break :blk false;
            break :blk true;
        },
        .protocol => composeProtocolField(old, raw, &buf),
        .host, .hostname => composeHostField(old, field, raw, &buf),
        .port => composePortField(old, raw, &buf),
        .pathname => composePathnameField(old, raw, &buf),
        .search, .hash => composeSearchHashField(old, field, raw, &buf),
        .username, .password => composeUserinfoField(old, field, raw_unclean, &buf),
    };
    if (!ok) return;

    const block = parseUrlAbsolute(buf.items) catch return;
    replaceUrlBlock(ctx, this_val, old, block);
}

fn replaceUrlBlock(ctx: ?*c.Context, this_val: c.Value, old: *UrlData, new_block: *UrlBlock) void {
    const sp_obj = c.getPropertyStr(ctx, this_val, "searchParams");
    defer c.freeValue(ctx, sp_obj);
    if (c.getOpaque2(ctx, sp_obj, sp_class_id)) |sp_ptr| {
        if (sp_ptr == @as(*anyopaque, @ptrCast(&old.block.sp))) {
            new_block.sp.block = new_block;
            new_block.retain();
            c.setOpaque(sp_obj, &new_block.sp);
            old.block.release();
        }
    }
    c.setOpaque(this_val, &new_block.url);
    old.block.release();
}

fn getHref(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.href);
}
fn getOrigin(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.origin);
}
fn getProtocol(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    var buf: [256]u8 = undefined;
    return zigStringToJS(ctx, data.protocolStr(&buf));
}
fn getHost(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.host_str);
}
fn getHostname(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.host);
}
fn getPort(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.port_str);
}
fn getPathname(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.path);
}
fn getSearch(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.search);
}
fn getHash(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.hash);
}
fn getUsername(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.username);
}
fn getPassword(ctx: ?*c.Context, this_val: c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.password);
}

fn setHref(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    const cleaned = whatwg.preprocessUrlInput(gpa, v.slice, true) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(cleaned);
    const old = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    const block = parseUrlAbsolute(cleaned) catch return c.throwTypeError(ctx, "Invalid URL");
    replaceUrlBlock(ctx, this_val, old, block);
    return c.JS_UNDEFINED;
}
fn setProtocol(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .protocol, v.slice);
    return c.JS_UNDEFINED;
}
fn setHost(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .host, v.slice);
    return c.JS_UNDEFINED;
}
fn setHostname(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .hostname, v.slice);
    return c.JS_UNDEFINED;
}
fn setPort(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .port, v.slice);
    return c.JS_UNDEFINED;
}
fn setPathname(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .pathname, v.slice);
    return c.JS_UNDEFINED;
}
fn setSearch(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .search, v.slice);
    return c.JS_UNDEFINED;
}
fn setHash(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .hash, v.slice);
    return c.JS_UNDEFINED;
}
fn setUsername(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .username, v.slice);
    return c.JS_UNDEFINED;
}
fn setPassword(ctx: ?*c.Context, this_val: c.Value, val: c.Value) callconv(.c) c.Value {
    var buf: [512]u8 = undefined;
    const v = extractStringAuto(ctx, val, &buf) orelse return c.JS_EXCEPTION;
    defer v.deinit();
    setUrlField(ctx, this_val, .password, v.slice);
    return c.JS_UNDEFINED;
}

pub fn removeDotSegmentsInto(out: []u8, input: []const u8) error{OutOfPool}!usize {
    if (input.len >= out.len) return error.OutOfPool;
    var n: usize = 0;
    var rest = input;
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, "../")) {
            rest = rest[3..];
        } else if (std.mem.startsWith(u8, rest, "./")) {
            rest = rest[2..];
        } else if (std.mem.startsWith(u8, rest, "/../")) {
            rest = rest[4..];
            while (n > 0) {
                n -= 1;
                if (n > 0 and out[n - 1] == '/') {
                    n -= 1;
                    break;
                }
                if (n == 0) break;
            }
            out[n] = '/';
            n += 1;
        } else if (std.mem.eql(u8, rest, "/..")) {
            rest = "";
            while (n > 0) {
                n -= 1;
                if (n > 0 and out[n - 1] == '/') {
                    n -= 1;
                    break;
                }
                if (n == 0) break;
            }
            out[n] = '/';
            n += 1;
        } else if (std.mem.startsWith(u8, rest, "/./")) {
            rest = rest[2..];
        } else if (std.mem.eql(u8, rest, "..")) {
            rest = "";
            out[n] = '/';
            n += 1;
        } else if (std.mem.eql(u8, rest, ".")) {
            rest = "";
        } else if (rest[0] == '/') {
            out[n] = '/';
            n += 1;
            rest = rest[1..];
        } else {
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            @memcpy(out[n..][0..slash], rest[0..slash]);
            n += slash;
            rest = if (slash < rest.len) rest[slash..] else "";
        }
    }
    if (n == 0) {
        out[n] = '/';
        n += 1;
    }
    return n;
}

// ============================================================
// Build URLSearchParams JS object & URL JS object
// ============================================================
fn createSPJsObject(ctx: ?*c.Context, data: *URLSearchParamsData) c.Value {
    const proto = c.getClassProto(ctx, sp_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, @intCast(sp_class_id));
    c.setOpaque(obj, data);
    return obj;
}

fn createUrlJsObject(ctx: ?*c.Context, data: *UrlData) c.Value {
    const proto = c.getClassProto(ctx, url_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, @intCast(url_class_id));
    c.setOpaque(obj, data);
    data.block.sp.block = data.block;
    data.block.retain();
    const sp_obj = createSPJsObject(ctx, &data.block.sp);
    _ = c.definePropertyValueStr(ctx, obj, "searchParams", sp_obj, c.PROP_ENUMERABLE);
    return obj;
}

// ============================================================
// URL callbacks
// ============================================================
fn urlToString(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const data = extractUrlData(ctx, this_val) orelse return c.throwTypeError(ctx, "Illegal invocation");
    return zigStringToJS(ctx, data.href);
}

fn urlToJSON(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    return urlToString(ctx, this_val, argc, argv);
}

fn urlFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, url_class_id)) |ptr| {
        const data: *UrlData = @ptrCast(@alignCast(ptr));
        data.block.release();
    }
}

fn urlConstructor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "URL constructor must be called with 'new'");
    }
    if (argc < 1) {
        return c.throwTypeError(ctx, "URL constructor requires at least 1 argument");
    }
    var input_buf: [512]u8 = undefined;
    var base_buf: [512]u8 = undefined;
    const input = extractStringAuto(ctx, argv[0], &input_buf) orelse return c.JS_EXCEPTION;
    defer input.deinit();
    var base: ?ExtractedStr = null;
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        base = extractStringAuto(ctx, argv[1], &base_buf) orelse return c.JS_EXCEPTION;
    }
    defer if (base) |b| b.deinit();
    const block = if (base) |b|
        parseUrlRelative(input.slice, b.slice) catch return c.throwTypeError(ctx, "Invalid URL")
    else
        parseUrlAbsolute(input.slice) catch return c.throwTypeError(ctx, "Invalid URL");
    return createUrlJsObject(ctx, &block.url);
}

fn urlParseStatic(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_NULL;
    var input_buf: [512]u8 = undefined;
    var base_buf: [512]u8 = undefined;
    const input = extractStringAuto(ctx, argv[0], &input_buf) orelse return c.JS_EXCEPTION;
    defer input.deinit();
    var base: ?ExtractedStr = null;
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        base = extractStringAuto(ctx, argv[1], &base_buf) orelse return c.JS_EXCEPTION;
    }
    defer if (base) |b| b.deinit();
    const block = if (base) |b|
        parseUrlRelative(input.slice, b.slice) catch return c.JS_NULL
    else
        parseUrlAbsolute(input.slice) catch return c.JS_NULL;
    return createUrlJsObject(ctx, &block.url);
}

fn urlCanParseStatic(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_FALSE;
    var input_buf: [512]u8 = undefined;
    var base_buf: [512]u8 = undefined;
    const input = extractStringAuto(ctx, argv[0], &input_buf) orelse return c.JS_EXCEPTION;
    defer input.deinit();
    var base: ?ExtractedStr = null;
    if (argc > 1 and c.isUndefined(argv[1]) == 0) {
        base = extractStringAuto(ctx, argv[1], &base_buf) orelse return c.JS_EXCEPTION;
    }
    defer if (base) |b| b.deinit();
    const valid = if (base) |b|
        parseUrlRelative(input.slice, b.slice) catch null
    else
        parseUrlAbsolute(input.slice) catch null;
    if (valid) |v| {
        v.release();
        return c.JS_TRUE;
    }
    return c.JS_FALSE;
}

// ============================================================
// Setup
// ============================================================
pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const sp_ctor = blk: {
        var sp_def = c.ClassDef{
            .class_name = "URLSearchParams",
            .finalizer = spFinalizer,
        };
        if (!web_events.isClassNamed(ctx, rt, sp_class_id, "URLSearchParams")) {
            sp_class_id = 0;
            _ = c.newClassID(rt, &sp_class_id);
            _ = c.newClass(rt, sp_class_id, &sp_def);
        }
        const sp_proto = c.newObject(ctx);
        const sp_methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
            .{ .name = "get", .func = &spGet, .len = 1 },
            .{ .name = "getAll", .func = &spGetAll, .len = 1 },
            .{ .name = "has", .func = &spHas, .len = 1 },
            .{ .name = "set", .func = &spSet, .len = 2 },
            .{ .name = "append", .func = &spAppend, .len = 2 },
            .{ .name = "delete", .func = &spDelete, .len = 1 },
            .{ .name = "sort", .func = &spSort, .len = 0 },
            .{ .name = "toString", .func = &spToString, .len = 0 },
            .{ .name = "entries", .func = &spEntries, .len = 0 },
            .{ .name = "keys", .func = &spKeys, .len = 0 },
            .{ .name = "values", .func = &spValues, .len = 0 },
            .{ .name = "forEach", .func = &spForEach, .len = 1 },
        };
        for (sp_methods) |m| {
            const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
            _ = c.definePropertyValueStr(ctx, sp_proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
        }
        const size_atom = c.newAtom(ctx, "size");
        defer c.freeAtom(ctx, size_atom);
        _ = c.definePropertyGetSet(ctx, sp_proto, size_atom, c.newCFunction(ctx, &spSizeGetter, "get size", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);

        // Set [Symbol.iterator] = entries
        const sym_obj = c.getPropertyStr(ctx, global, "Symbol");
        defer c.freeValue(ctx, sym_obj);
        const sym_iter = c.getPropertyStr(ctx, sym_obj, "iterator");
        defer c.freeValue(ctx, sym_iter);
        const sym_atom = c.valueToAtom(ctx, sym_iter);
        defer c.freeAtom(ctx, sym_atom);
        const entries_fn = c.getPropertyStr(ctx, sp_proto, "entries");
        _ = c.definePropertyValue(ctx, sp_proto, sym_atom, entries_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
        web_events.setToStringTag(ctx, sp_proto, "URLSearchParams");

        var iter_def = c.ClassDef{
            .class_name = "URLSearchParams Iterator",
            .finalizer = spIterFinalizer,
            .gc_mark = spIterGcMark,
        };
        if (!web_events.isClassNamed(ctx, rt, sp_iter_class_id, "URLSearchParams Iterator")) {
            sp_iter_class_id = 0;
            _ = c.newClassID(rt, &sp_iter_class_id);
            _ = c.newClass(rt, sp_iter_class_id, &iter_def);
        }
        const iter_proto = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, iter_proto, "next", c.newCFunction(ctx, &spIterNext, "next", 0), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
        _ = c.definePropertyValue(ctx, iter_proto, sym_atom, c.newCFunction(ctx, &spIterSelf, "[Symbol.iterator]", 0), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
        web_events.setToStringTag(ctx, iter_proto, "URLSearchParams Iterator");
        c.setClassProto(ctx, sp_iter_class_id, iter_proto);

        c.setClassProto(ctx, sp_class_id, c.dupValue(ctx, sp_proto));
        const ctor = c.newCFunction2(ctx, &spConstructor, "URLSearchParams", 0, c.JS_CFUNC_constructor, 0);
        _ = c.setConstructor(ctx, ctor, sp_proto);
        c.freeValue(ctx, sp_proto);
        break :blk ctor;
    };

    const url_ctor = blk: {
        var url_def = c.ClassDef{
            .class_name = "URL",
            .finalizer = urlFinalizer,
        };
        if (!web_events.isClassNamed(ctx, rt, url_class_id, "URL")) {
            url_class_id = 0;
            _ = c.newClassID(rt, &url_class_id);
            _ = c.newClass(rt, url_class_id, &url_def);
        }
        const url_proto = c.newObject(ctx);
        const url_methods = [_]struct { name: [*:0]const u8, func: *const c.CFunction, len: c_int }{
            .{ .name = "toString", .func = &urlToString, .len = 0 },
            .{ .name = "toJSON", .func = &urlToJSON, .len = 0 },
        };
        for (url_methods) |m| {
            const fn_val = c.newCFunction(ctx, m.func, m.name, m.len);
            _ = c.definePropertyValueStr(ctx, url_proto, m.name, fn_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
        }
        const GetSet = struct {
            name: [*:0]const u8,
            get: *const fn (?*c.Context, c.Value) callconv(.c) c.Value,
            set: ?*const fn (?*c.Context, c.Value, c.Value) callconv(.c) c.Value,
        };
        const url_getsets = [_]GetSet{
            .{ .name = "href", .get = &getHref, .set = &setHref },
            .{ .name = "origin", .get = &getOrigin, .set = null },
            .{ .name = "protocol", .get = &getProtocol, .set = &setProtocol },
            .{ .name = "host", .get = &getHost, .set = &setHost },
            .{ .name = "hostname", .get = &getHostname, .set = &setHostname },
            .{ .name = "port", .get = &getPort, .set = &setPort },
            .{ .name = "pathname", .get = &getPathname, .set = &setPathname },
            .{ .name = "search", .get = &getSearch, .set = &setSearch },
            .{ .name = "hash", .get = &getHash, .set = &setHash },
            .{ .name = "username", .get = &getUsername, .set = &setUsername },
            .{ .name = "password", .get = &getPassword, .set = &setPassword },
        };
        for (url_getsets) |gs| {
            const get_val = c.newCFunction2(ctx, @ptrCast(gs.get), gs.name, 0, c.JS_CFUNC_getter, 0);
            const set_val = if (gs.set) |sf|
                c.newCFunction2(ctx, @ptrCast(sf), gs.name, 1, c.JS_CFUNC_setter, 0)
            else
                c.JS_UNDEFINED;
            const atom = c.newAtomLen(ctx, gs.name, std.mem.len(gs.name));
            defer c.freeAtom(ctx, atom);
            _ = c.definePropertyGetSet(ctx, url_proto, atom, get_val, set_val, c.PROP_CONFIGURABLE | c.PROP_WRITABLE);
        }
        c.setClassProto(ctx, url_class_id, c.dupValue(ctx, url_proto));
        const ctor = c.newCFunction2(ctx, &urlConstructor, "URL", 1, c.JS_CFUNC_constructor, 0);
        _ = c.setConstructor(ctx, ctor, url_proto);
        c.freeValue(ctx, url_proto);
        break :blk ctor;
    };

    _ = c.definePropertyValueStr(ctx, global, "URLSearchParams", sp_ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, global, "URL", url_ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);

    const parse_fn = c.newCFunction(ctx, &urlParseStatic, "parse", 1);
    _ = c.definePropertyValueStr(ctx, url_ctor, "parse", parse_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    const can_parse_fn = c.newCFunction(ctx, &urlCanParseStatic, "canParse", 1);
    _ = c.definePropertyValueStr(ctx, url_ctor, "canParse", can_parse_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

test "defaultPortForScheme and isSpecialScheme" {
    try std.testing.expectEqual(@as(?u16, 80), defaultPortForScheme("http"));
    try std.testing.expectEqual(@as(?u16, 443), defaultPortForScheme("https"));
    try std.testing.expectEqual(@as(?u16, 80), defaultPortForScheme("ws"));
    try std.testing.expectEqual(@as(?u16, 443), defaultPortForScheme("wss"));
    try std.testing.expectEqual(@as(?u16, 21), defaultPortForScheme("ftp"));
    try std.testing.expect(defaultPortForScheme("custom") == null);

    try std.testing.expect(isSpecialScheme("http"));
    try std.testing.expect(isSpecialScheme("https"));
    try std.testing.expect(isSpecialScheme("file"));
    try std.testing.expect(!isSpecialScheme("custom"));
}

test "URLSearchParamsData parse, get, set, delete, sort, and serialize" {
    var sp = URLSearchParamsData.init();
    defer sp.deinit();

    sp.parseFromString("?b=2&a=1&b=3&flag", true);
    try std.testing.expectEqual(@as(usize, 4), sp.entries.items.len);
    try std.testing.expectEqualStrings("2", sp.getFirst("b").?);
    try std.testing.expectEqualStrings("", sp.getFirst("flag").?);
    try std.testing.expect(sp.getFirst("missing") == null);
    try std.testing.expect(sp.hasEntry("b", null));
    try std.testing.expect(sp.hasEntry("b", "3"));
    try std.testing.expect(!sp.hasEntry("b", "99"));

    sp.setEntry("b", "only");
    try std.testing.expectEqual(@as(usize, 1), sp.getAllValues("b").len);
    try std.testing.expectEqualStrings("only", sp.getFirst("b").?);
    sp.setEntry("c", "new");
    try std.testing.expectEqualStrings("new", sp.getFirst("c").?);

    sp.appendPair("a", "2");
    sp.deleteEntry("a", "999");
    try std.testing.expectEqual(@as(usize, 2), sp.getAllValues("a").len);
    sp.deleteEntry("a", "1");
    try std.testing.expectEqual(@as(usize, 1), sp.getAllValues("a").len);
    sp.deleteEntry("flag", null);
    try std.testing.expect(!sp.hasEntry("flag", null));

    sp.sortPairs();
    try std.testing.expectEqualStrings("a=2&b=only&c=new", sp.serialize());
}

test "parseUrlAbsolute and parseUrlRelative resolve schemes, ports, userinfo, and dot segments" {
    {
        const b = try parseUrlAbsolute("https://user:pass@example.com:443/a/b/../c%20d?k=1&m=2#sec");
        defer b.release();
        var proto_buf: [256]u8 = undefined;
        try std.testing.expectEqualStrings("https:", b.url.protocolStr(&proto_buf));
        try std.testing.expectEqualStrings("user", b.url.username);
        try std.testing.expectEqualStrings("pass", b.url.password);
        try std.testing.expectEqualStrings("example.com", b.url.host);
        try std.testing.expectEqualStrings("example.com", b.url.host_str);
        try std.testing.expectEqualStrings("", b.url.port_str);
        try std.testing.expectEqualStrings("https://example.com", b.url.origin);
        try std.testing.expectEqualStrings("/a/c%20d", b.url.path);
        try std.testing.expectEqualStrings("?k=1&m=2", b.url.search);
        try std.testing.expectEqualStrings("#sec", b.url.hash);
        try std.testing.expectEqualStrings("https://user:pass@example.com/a/c%20d?k=1&m=2#sec", b.url.href);
        try std.testing.expectEqualStrings("2", b.sp.getFirst("m").?);
    }

    {
        const b = try parseUrlAbsolute("custom://host:9000");
        defer b.release();
        try std.testing.expectEqualStrings("null", b.url.origin);
        try std.testing.expectEqualStrings("9000", b.url.port_str);
        try std.testing.expectEqualStrings("", b.url.path);
    }

    {
        const b = try parseUrlAbsolute("file:///tmp/x");
        defer b.release();
        try std.testing.expectEqualStrings("null", b.url.origin);
    }

    {
        const b1 = try parseUrlRelative("//other.org:8080/x?a=1#h", "https://base.org/dir/file");
        defer b1.release();
        try std.testing.expectEqualStrings("https://other.org:8080/x?a=1#h", b1.url.href);

        const b2 = try parseUrlRelative("/abs/../p?q=1#f", "https://base.org/dir/file");
        defer b2.release();
        try std.testing.expectEqualStrings("https://base.org/p?q=1#f", b2.url.href);

        const b3 = try parseUrlRelative("sub/../leaf?k=v#h", "https://base.org/dir/file");
        defer b3.release();
        try std.testing.expectEqualStrings("https://base.org/dir/leaf?k=v#h", b3.url.href);

        const b4 = try parseUrlRelative("?just=query", "https://base.org/dir/file?old=1");
        defer b4.release();
        try std.testing.expectEqualStrings("https://base.org/dir/file?just=query", b4.url.href);

        const b5 = try parseUrlRelative("#hash", "https://base.org/dir/file?x=1");
        defer b5.release();
        try std.testing.expectEqualStrings("https://base.org/dir/file?x=1#hash", b5.url.href);

        const b6 = try parseUrlRelative("", "https://base.org/dir/file?x=1");
        defer b6.release();
        try std.testing.expectEqualStrings("https://base.org/dir/file?x=1", b6.url.href);

        const b7 = try parseUrlRelative("http://override.test/", "https://base.org/");
        defer b7.release();
        try std.testing.expectEqualStrings("http://override.test/", b7.url.href);

        const b8 = try parseUrlRelative("//other.example:8080/path?q=1", "https://base.org/a/b");
        defer b8.release();
        try std.testing.expectEqualStrings("https://other.example:8080/path?q=1", b8.url.href);

        const b8b = try parseUrlRelative("//other.example", "https://base.org/a");
        defer b8b.release();
        try std.testing.expectEqualStrings("https://other.example/", b8b.url.href);
        b8b.sp.appendPair("k1", "v1");
        b8b.sp.appendPair("k2", "v2");
        b8b.sp.deleteEntry("k1", null);
        try std.testing.expect(b8b.sp.getFirst("k1") == null);

        const b9 = try parseUrlRelative("http://example.com:0/", "https://base.org/");
        defer b9.release();
        try std.testing.expectEqual(@as(?u16, 0), b9.url.port);
    }
}

test "removeDotSegmentsInto handles dot segments and OutOfPool" {
    var small: [3]u8 = undefined;
    try std.testing.expectError(error.OutOfPool, removeDotSegmentsInto(&small, "/abc"));

    var out: [64]u8 = undefined;
    var n = try removeDotSegmentsInto(&out, "");
    try std.testing.expectEqualStrings("/", out[0..n]);

    n = try removeDotSegmentsInto(&out, "/a/b/c/./../../g/..");
    try std.testing.expectEqualStrings("/a/b/", out[0..n]);

    n = try removeDotSegmentsInto(&out, "/a/b/c/../g");
    try std.testing.expectEqualStrings("/a/b/g", out[0..n]);

    n = try removeDotSegmentsInto(&out, ".././../..");
    try std.testing.expectEqualStrings("/", out[0..n]);
}

test "QuickJS URL setters, opaque-path sync, and live URLSearchParams iterator" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  // Live URLSearchParams iterator + Symbol.toStringTag + mutation during for..of
        \\  const u = new URL('http://a.b/c?a=1&b=2&c=3&d=4');
        \\  const sp = u.searchParams;
        \\  const out = [];
        \\  for (const pair of sp) {
        \\    u.search = 'x=1&y=2&z=3';
        \\    out.push(pair.join('='));
        \\  }
        \\  if (out.join(',') !== 'a=1,y=2,z=3') return 'iter_mut:' + out.join(',');
        \\  const it = sp.keys();
        \\  if (Object.prototype.toString.call(it) !== '[object URLSearchParams Iterator]') return 'iter_tag';
        \\  if (it[Symbol.iterator]() !== it) return 'iter_self';
        \\  while (!it.next().done) {}
        \\  if (!it.next().done) return 'iter_done';
        \\  try { it.next.call({}); return 'iter_brand'; } catch {}
        \\  for (const v of sp.values()) { if (!v) return 'iter_val'; }
        \\
        \\  // ?? leading question mark & lone surrogates
        \\  const u2 = new URL('http://example.org/file??a=b&c=d');
        \\  if (u2.searchParams.toString() !== '%3Fa=b&c=d') return 'qq';
        \\  const spSur = new URLSearchParams([['a', '\uD800\uD800']]);
        \\  if (spSur.get('a') !== '\uFFFD\uFFFD') return 'sur';
        \\  const spSurStr = new URLSearchParams('a=\uD800');
        \\  if (!spSurStr.get('a')) return 'sur_str';
        \\
        \\  // Opaque path trailing space & empty hash on searchParams mutation
        \\  const op = new URL('non-special:space   ?a=1#');
        \\  op.searchParams.delete('a');
        \\  if (op.href !== 'non-special:space  %20#') return 'op:' + op.href;
        \\
        \\  // Setters: host, hostname, pathname, search, hash, /. prefix
        \\  const s1 = new URL('http://example.net:8080/p');
        \\  s1.host = 'example.com:';
        \\  if (s1.href !== 'http://example.com:8080/p') return 'host_colon:' + s1.href;
        \\  s1.host = 'example.org:9090bad';
        \\  if (s1.href !== 'http://example.org:9090/p') return 'host_trail:' + s1.href;
        \\  s1.host = 'exa\uD800mple.com';
        \\  if (s1.host !== 'example.org:9090') return 'host_sur';
        \\
        \\  const s2 = new URL('foo://somehost/some/path');
        \\  s2.pathname = '';
        \\  if (s2.href !== 'foo://somehost') return 'path_empty:' + s2.href;
        \\  const s3 = new URL('non-spec:/');
        \\  s3.pathname = '//p';
        \\  if (s3.href !== 'non-spec:/.//p') return 'path_dot:' + s3.href;
        \\  const s4 = new URL('https://example.net?a=1#h');
        \\  s4.search = '?';
        \\  s4.hash = '#';
        \\  if (s4.href !== 'https://example.net/?#') return 'sh:' + s4.href;
        \\
        \\  // Constructor, static parse/canParse, and error paths
        \\  let threw = 0;
        \\  try { URL('http://a.com'); } catch { threw++; }
        \\  try { new URL(); } catch { threw++; }
        \\  try { new URL('http://[invalid'); } catch { threw++; }
        \\  try { new URL('/rel', 'not a base'); } catch { threw++; }
        \\  if (threw !== 4) return 'ctor_threw:' + threw;
        \\  if (URL.parse() !== null) return 'parse_noarg';
        \\  if (URL.parse('not a url') !== null) return 'parse_bad';
        \\  if (URL.parse('/p', 'http://ex.com').href !== 'http://ex.com/p') return 'parse_rel';
        \\  if (URL.canParse() !== false) return 'can_noarg';
        \\  if (URL.canParse('not a url') !== false) return 'can_bad';
        \\  if (!URL.canParse('/p', 'http://ex.com')) return 'can_rel';
        \\
        \\  // All URL getters + toString/toJSON + illegal invocation
        \\  const full = new URL('https://usr:pwd@ex.com:8443/p/q?k=v#frag');
        \\  if (full.origin !== 'https://ex.com:8443') return 'origin';
        \\  if (full.protocol !== 'https:') return 'protocol';
        \\  if (full.host !== 'ex.com:8443') return 'host';
        \\  if (full.hostname !== 'ex.com') return 'hostname';
        \\  if (full.port !== '8443') return 'port';
        \\  if (full.pathname !== '/p/q') return 'pathname';
        \\  if (full.search !== '?k=v') return 'search';
        \\  if (full.hash !== '#frag') return 'hash';
        \\  if (full.username !== 'usr') return 'username';
        \\  if (full.password !== 'pwd') return 'password';
        \\  if (full.toString() !== full.href || full.toJSON() !== full.href) return 'tostr';
        \\  for (const prop of ['href','origin','protocol','host','hostname','port','pathname','search','hash','username','password']) {
        \\    try { Object.getOwnPropertyDescriptor(URL.prototype, prop).get.call({}); return 'ill_g:' + prop; } catch {}
        \\  }
        \\  try { URL.prototype.toString.call({}); return 'ill_ts'; } catch {}
        \\  try { URL.prototype.toJSON.call({}); return 'ill_tj'; } catch {}
        \\
        \\  // All URL setters
        \\  full.href = 'http://u2:p2@a.org:8080/x?m=1#z';
        \\  if (full.href !== 'http://u2:p2@a.org:8080/x?m=1#z') return 'set_href';
        \\  try { full.href = 'bad url'; return 'set_href_bad'; } catch {}
        \\  full.protocol = 'https:';
        \\  full.protocol = '1bad:';
        \\  full.protocol = 'ws:';
        \\  full.protocol = 'custom:'; // special -> non-special ignored
        \\  full.protocol = 'file:'; // creds/port present -> ignored
        \\  const fUrl = new URL('file:///tmp/a');
        \\  fUrl.protocol = 'http:'; // file with empty host -> ignored
        \\  fUrl.host = 'myhost';
        \\  fUrl.host = '';
        \\  full.hostname = 'b.org';
        \\  full.port = '443'; // default port for https -> cleared
        \\  full.port = '9443';
        \\  full.port = 'bad';
        \\  full.port = '99999';
        \\  full.username = 'u3';
        \\  full.password = 'p3';
        \\  full.search = '';
        \\  full.hash = '';
        \\  if (full.host !== 'b.org:9443' || full.username !== 'u3' || full.password !== 'p3') return 'set_fields:' + full.href;
        \\  full.host = '[::1]:8081';
        \\  full.host = '[::1]:bad';
        \\  if (full.hostname !== '[::1]') return 'ipv6_host:' + full.href;
        \\  const spOnly = new URL('http://a.com/p');
        \\  spOnly.searchParams.append('a', '1');
        \\  spOnly.href = 'http://b.com/q';
        \\  if (spOnly.search !== '') return 'href_sync';
        \\
        \\  // URLSearchParams constructors, methods, and error paths
        \\  try { URLSearchParams('a=1'); return 'sp_nonew'; } catch {}
        \\  const spEmpty = new URLSearchParams();
        \\  if (spEmpty.size !== 0) return 'sp_empty';
        \\  const spRec = new URLSearchParams({ a: '1', b: '2', c: '3' });
        \\  if (spRec.size !== 3 || !spRec.has('a') || !spRec.has('a', '1') || spRec.has('a', '9')) return 'sp_rec';
        \\  const spArr = new URLSearchParams([['x', '10'], ['x', '20'], ['y', '5']]);
        \\  if (spArr.getAll('x').join(',') !== '10,20') return 'sp_getall';
        \\  spArr.set('x', '99');
        \\  spArr.append('a', '1');
        \\  spArr.delete('y', '999');
        \\  spArr.delete('y', '5');
        \\  spArr.sort();
        \\  if (spArr.toString() !== 'a=1&x=99') return 'sp_sort:' + spArr.toString();
        \\  const fe = [];
        \\  spArr.forEach((v, k, self) => { if (self !== spArr) fe.push('bad'); fe.push(k + '=' + v); }, { tag: 1 });
        \\  if (fe.join(',') !== 'a=1,x=99') return 'sp_fe:' + fe.join(',');
        \\  try { spArr.forEach(123); return 'sp_fe_bad'; } catch {}
        \\  try { new URLSearchParams([123]); return 'sp_pair_nonobj'; } catch {}
        \\  try { new URLSearchParams([['only1']]); return 'sp_pair_len'; } catch {}
        \\  try { spArr.getAll(); return 'sp_ga_noarg'; } catch {}
        \\  try { spArr.has(); return 'sp_has_noarg'; } catch {}
        \\  try { spArr.set('a'); return 'sp_set_noarg'; } catch {}
        \\  try { spArr.append('a'); return 'sp_app_noarg'; } catch {}
        \\  try { spArr.delete(); return 'sp_del_noarg'; } catch {}
        \\  for (const [k, v] of spArr.entries()) { if (!k || !v) return 'sp_ent'; }
        \\  const spCopy = new URLSearchParams(spArr);
        \\  if (spCopy.toString() !== 'a=1&x=99') return 'sp_copy';
        \\
        \\  // syncUrlFromSP with userinfo + hash, form decoding %ZZ, lone surrogate key, and GC mark on iterator
        \\  const uSync = new URL('http://u:p@ex.com/p?a=1#h');
        \\  uSync.searchParams.set('b', '2');
        \\  if (uSync.href !== 'http://u:p@ex.com/p?a=1&b=2#h') return 'sync_up:' + uSync.href;
        \\  const spPct = new URLSearchParams('k=%41%ZZ%2');
        \\  if (spPct.get('k') !== 'A%ZZ%2') return 'sp_pct:' + spPct.get('k');
        \\  const spSurK = new URLSearchParams([['\uD800k', 'v']]);
        \\  if (!spSurK.has('\uFFFDk')) return 'sp_surk';
        \\  const spAstral = new URLSearchParams([['\uD83D\uDE01', '2'], ['\uD83D\uDE00', '1']]);
        \\  spAstral.sort();
        \\  const spSurDec = new URLSearchParams('a=%ED%A0%80&b=ok');
        \\  if (!spSurDec.get('a')) return 'sp_surdec';
        \\  const uNoSp = new URL('http://a.com/x');
        \\  uNoSp.href = 'http://b.com/y';
        \\  if (uNoSp.href !== 'http://b.com/y') return 'unosp';
        \\  try { URLSearchParams.prototype.entries.call({}); return 'sp_ent_ill'; } catch {}
        \\  const spDelMatch = new URLSearchParams([['x', '10'], ['x', '20']]);
        \\  spDelMatch.delete('x', '10');
        \\  if (spDelMatch.toString() !== 'x=20') return 'sp_delm';
        \\  globalThis.__keepIt = spCopy.entries();
        \\  return 'ok';
        \\})()
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<url_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("ok", std.mem.span(s));
    c.runGC(rt);
}

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const rs = @import("../types/readable_stream.zig");
const ws = @import("../types/writable_stream.zig");
const tables = @import("encoding_tables.zig");
const gb18030_table = @import("gb18030_table.zig");
const jis0208_table = @import("jis0208_table.zig");
const web_events = @import("web_events.zig");
const Encoding = tables.Encoding;
const gpa = std.heap.smp_allocator;

var text_decoder_class_id: c.ClassID = 0;
var text_encoder_class_id: c.ClassID = 0;

const ExtractedStr = struct {
    slice: []const u8,
    heap: ?[]u8 = null,
    fn deinit(self: ExtractedStr) void {
        if (self.heap) |h| gpa.free(h);
    }
};

fn extractStr(ctx: ?*c.Context, val: c.Value, stack_buf: []u8) ?ExtractedStr {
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

fn isInstanceOfGlobal(ctx: ?*c.Context, arg: c.Value, ctor_name: [*:0]const u8) bool {
    if (c.isObject(arg) == 0) return false;
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ctor = c.getPropertyStr(ctx, global, ctor_name);
    defer c.freeValue(ctx, ctor);
    if (c.isUndefined(ctor) != 0) return false;
    return c.isInstanceOf(ctx, arg, ctor) > 0;
}

fn isDataView(ctx: ?*c.Context, arg: c.Value) bool {
    return isInstanceOfGlobal(ctx, arg, "DataView");
}

const BufferBytesResult = union(enum) {
    bytes: []const u8,
    detached: void,
    not_buffer_source: void,
};

fn clearPendingException(ctx: ?*c.Context) void {
    if (c.hasException(ctx)) {
        c.freeValue(ctx, c.getException(ctx));
    }
}

fn extractBufferSource(ctx: ?*c.Context, arg: c.Value) BufferBytesResult {
    var size: usize = 0;
    if (c.getArrayBuffer(ctx, &size, arg)) |p| {
        return .{ .bytes = if (size > 0) p[0..size] else "" };
    }
    clearPendingException(ctx);
    if (isInstanceOfGlobal(ctx, arg, "ArrayBuffer")) return .detached;

    var byte_size: usize = 0;
    if (c.getUint8Array(ctx, &byte_size, arg)) |p| {
        return .{ .bytes = if (byte_size > 0) p[0..byte_size] else "" };
    }
    clearPendingException(ctx);

    var byte_offset: usize = 0;
    var byte_length: usize = 0;
    var bpe: usize = 0;
    const buf_val = c.getTypedArrayBuffer(ctx, arg, &byte_offset, &byte_length, &bpe);
    if (c.getTag(buf_val) == c.TAG_EXCEPTION) {
        clearPendingException(ctx);
        // QuickJS throws TypeError from JS_GetTypedArrayBuffer both for non-TypedArrays
        // and for TypedArrays backed by a detached ArrayBuffer.
        if (c.isObject(arg) != 0) {
            const inner_buf = c.getPropertyStr(ctx, arg, "buffer");
            defer c.freeValue(ctx, inner_buf);
            if (c.isObject(inner_buf) != 0) {
                var ab_len: usize = 0;
                if (c.getArrayBuffer(ctx, &ab_len, inner_buf) == null) {
                    clearPendingException(ctx);
                    return .detached;
                }
            }
        }
    } else {
        defer c.freeValue(ctx, buf_val);
        if (c.isNull(buf_val) == 0 and c.isUndefined(buf_val) == 0) {
            const p = c.getArrayBuffer(ctx, &size, buf_val) orelse {
                clearPendingException(ctx);
                return .detached;
            };
            if (byte_offset > size or byte_length > size - byte_offset) return .detached;
            return .{ .bytes = if (byte_length > 0) p[byte_offset..][0..byte_length] else "" };
        }
    }

    if (isDataView(ctx, arg)) {
        const inner_buf = c.getPropertyStr(ctx, arg, "buffer");
        defer c.freeValue(ctx, inner_buf);
        const off_val = c.getPropertyStr(ctx, arg, "byteOffset");
        defer c.freeValue(ctx, off_val);
        const len_val = c.getPropertyStr(ctx, arg, "byteLength");
        defer c.freeValue(ctx, len_val);
        var dv_off: i64 = 0;
        var dv_len: i64 = 0;
        if (c.toInt64(ctx, &dv_off, off_val) != 0 or c.toInt64(ctx, &dv_len, len_val) != 0) {
            clearPendingException(ctx);
            return .detached;
        }
        const p = c.getArrayBuffer(ctx, &size, inner_buf) orelse {
            clearPendingException(ctx);
            return .detached;
        };
        if (dv_off < 0 or dv_len < 0) return .detached;
        const off_u: usize = @intCast(dv_off);
        const len_u: usize = @intCast(dv_len);
        if (off_u > size or len_u > size - off_u) return .detached;
        return .{ .bytes = if (len_u > 0) p[off_u..][0..len_u] else "" };
    }

    return .not_buffer_source;
}

fn backingBytes(ctx: ?*c.Context, arg: c.Value) ?[]const u8 {
    return switch (extractBufferSource(ctx, arg)) {
        .bytes => |b| b,
        .detached => "",
        .not_buffer_source => null,
    };
}

// ── UTF-8 / USVString Sanitization & Encoding ───────────────────────────────

fn isCesu8Surrogate(bytes: []const u8, i: usize) bool {
    return i + 2 < bytes.len and
        bytes[i] == 0xED and
        (bytes[i + 1] >= 0xA0 and bytes[i + 1] <= 0xBF) and
        (bytes[i + 2] >= 0x80 and bytes[i + 2] <= 0xBF);
}

fn decodeCesu8Surrogate(bytes: []const u8) u16 {
    assert(bytes.len >= 3);
    const cp = ((@as(u32, bytes[0] & 0x0F) << 12) |
        (@as(u32, bytes[1] & 0x3F) << 6) |
        @as(u32, bytes[2] & 0x3F));
    return @intCast(cp);
}

/// Replaces QuickJS CESU-8 lone surrogates in-place with U+FFFD (EF BF BD).
pub fn sanitizeCesu8InPlace(buf: []u8) void {
    var i: usize = 0;
    while (i < buf.len) {
        if (isCesu8Surrogate(buf, i)) {
            assert(i + 3 <= buf.len);
            buf[i] = 0xEF;
            buf[i + 1] = 0xBF;
            buf[i + 2] = 0xBD;
            i += 3;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(buf[i]) catch {
                i += 1;
                continue;
            };
            i += @min(seq_len, buf.len - i);
        }
    }
    assert(i == buf.len);
}

pub const EncodeIntoResult = struct {
    read: usize,
    written: usize,
};

pub fn utf8EncodeInto(src: []const u8, dst: []u8) EncodeIntoResult {
    var src_i: usize = 0;
    var read_u16: usize = 0;
    var written: usize = 0;
    while (src_i < src.len) {
        if (isCesu8Surrogate(src, src_i)) {
            if (written + 3 > dst.len) break;
            dst[written] = 0xEF;
            dst[written + 1] = 0xBF;
            dst[written + 2] = 0xBD;
            written += 3;
            src_i += 3;
            read_u16 += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(src[src_i]) catch break;
        if (src_i + seq_len > src.len) break;
        if (written + seq_len > dst.len) break;
        @memcpy(dst[written..][0..seq_len], src[src_i..][0..seq_len]);
        written += seq_len;
        src_i += seq_len;
        read_u16 += if (seq_len == 4) 2 else 1;
    }
    return .{ .read = read_u16, .written = written };
}

fn encoderEncodingGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (c.getOpaque2(ctx, this_val, text_encoder_class_id) == null) {
        return c.throwTypeError(ctx, "Illegal invocation");
    }
    return c.newStringLen(ctx, "utf-8", 5);
}

fn textEncoderCtor(ctx: ?*c.Context, new_target: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "TextEncoder constructor must be called with 'new'");
    }
    const proto = c.getClassProto(ctx, text_encoder_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, text_encoder_class_id);
    if (c.isException(obj) != 0) return obj;
    // Tag with non-null sentinel opaque so brand checks succeed without allocation.
    c.setOpaque(obj, @ptrFromInt(1));
    return obj;
}

fn writableUint8ArrayBytes(ctx: ?*c.Context, arg: c.Value) ?[]u8 {
    var len: usize = 0;
    if (c.getUint8Array(ctx, &len, arg)) |ptr| {
        return ptr[0..len];
    }
    if (c.hasException(ctx)) {
        c.freeValue(ctx, c.getException(ctx));
    }
    return null;
}

fn encoderEncodeInto(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "TextEncoder.encodeInto requires source and destination");
    // Coerce source before borrowing destination bytes so a toString() hook
    // cannot detach/reclaim the destination ArrayBuffer while dst is held.
    var src_slice: []const u8 = "";
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |h| gpa.free(h);
    var buf: [512]u8 = undefined;
    if (c.isUndefined(argv[0]) == 0) {
        const input = extractStr(ctx, argv[0], &buf) orelse return c.JS_EXCEPTION;
        src_slice = input.slice;
        heap_buf = input.heap;
    }
    const dst = writableUint8ArrayBytes(ctx, argv[1]) orelse
        return c.throwTypeError(ctx, "TextEncoder.encodeInto destination must be a Uint8Array");

    const r = utf8EncodeInto(src_slice, dst);
    const out = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, out, "read", c.newInt64(ctx, @intCast(r.read)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "written", c.newInt64(ctx, @intCast(r.written)), c.PROP_C_W_E);
    return out;
}

fn makeEmptyUint8Array(ctx: ?*c.Context) c.Value {
    const empty_ab = c.newArrayBufferCopy(ctx, "", 0);
    if (c.isException(empty_ab) != 0) return empty_ab;
    defer c.freeValue(ctx, empty_ab);
    const off = c.newInt32(ctx, 0);
    const len = c.newInt32(ctx, 0);
    defer c.freeValue(ctx, off);
    defer c.freeValue(ctx, len);
    var eargv = [_]c.Value{ empty_ab, off, len };
    return c.newTypedArray(ctx, 3, &eargv[0], c.JS_TYPED_ARRAY_UINT8);
}

fn encoderEncode(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc == 0 or c.isUndefined(argv[0]) != 0) {
        return makeEmptyUint8Array(ctx);
    }
    var len: usize = 0;
    const cstr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    if (len == 0) return makeEmptyUint8Array(ctx);

    const tmp = gpa.alloc(u8, len) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(tmp);
    @memcpy(tmp, cstr[0..len]);
    sanitizeCesu8InPlace(tmp);

    const ab = c.newArrayBufferCopy(ctx, tmp.ptr, tmp.len);
    if (c.isException(ab) != 0) return ab;
    defer c.freeValue(ctx, ab);
    const off = c.newInt32(ctx, 0);
    const alen = c.newInt32(ctx, @intCast(tmp.len));
    defer c.freeValue(ctx, off);
    defer c.freeValue(ctx, alen);
    var view_argv = [_]c.Value{ ab, off, alen };
    return c.newTypedArray(ctx, 3, &view_argv[0], c.JS_TYPED_ARRAY_UINT8);
}

// ── WHATWG Streaming Decoders (UTF-8, UTF-16LE/BE, Single-Byte, x-user-defined) ─

pub const DecoderState = struct {
    encoding: Encoding = .utf_8,
    fatal: bool = false,
    ignore_bom: bool = false,
    bom_seen: bool = false,
    // UTF-8 state
    utf8_cp: u32 = 0,
    utf8_seen: u8 = 0,
    utf8_needed: u8 = 0,
    utf8_lower: u8 = 0x80,
    utf8_upper: u8 = 0xBF,
    // UTF-16 state
    utf16_has_lead_byte: bool = false,
    utf16_lead_byte: u8 = 0,
    utf16_lead_surrogate: u16 = 0,
    // ISO-2022-JP state
    iso_state: enum(u8) { ascii, roman, katakana, lead_byte, trail_byte, escape_start, escape } = .ascii,
    iso_out_state: enum(u8) { ascii, roman, katakana, lead_byte } = .ascii,
    iso_lead: u8 = 0,
    iso_out_flag: bool = false,
    // gb18030 / gbk state
    gb_first: u8 = 0,
    gb_second: u8 = 0,
    gb_third: u8 = 0,
    // CJK 2-byte lead / euc-jp jis0212 state
    mb_lead: u8 = 0,
    euc_jis0212: bool = false,

    pub fn reset(self: *DecoderState) void {
        self.bom_seen = false;
        self.utf8_cp = 0;
        self.utf8_seen = 0;
        self.utf8_needed = 0;
        self.utf8_lower = 0x80;
        self.utf8_upper = 0xBF;
        self.utf16_has_lead_byte = false;
        self.utf16_lead_byte = 0;
        self.utf16_lead_surrogate = 0;
        self.iso_state = .ascii;
        self.iso_out_state = .ascii;
        self.iso_lead = 0;
        self.iso_out_flag = false;
        self.gb_first = 0;
        self.gb_second = 0;
        self.gb_third = 0;
        self.mb_lead = 0;
        self.euc_jis0212 = false;
    }

    fn emitScalar(self: *DecoderState, out: *std.ArrayList(u8), cp: u21) !void {
        if (!self.ignore_bom and !self.bom_seen) {
            self.bom_seen = true;
            if (cp == 0xFEFF and (self.encoding == .utf_8 or self.encoding == .utf_16le or self.encoding == .utf_16be)) {
                return;
            }
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        try out.appendSlice(gpa, buf[0..n]);
    }

    fn emitReplacement(self: *DecoderState, out: *std.ArrayList(u8)) !void {
        if (self.fatal) return error.InvalidEncoding;
        if (!self.ignore_bom and !self.bom_seen) {
            self.bom_seen = true;
        }
        try out.appendSlice(gpa, "\xEF\xBF\xBD");
    }

    pub fn decodeChunk(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        switch (self.encoding) {
            .utf_8 => try self.decodeUtf8(bytes, stream, out),
            .utf_16le, .utf_16be => try self.decodeUtf16(bytes, stream, out, self.encoding == .utf_16le),
            .gbk, .gb18030 => try self.decodeGb18030(bytes, stream, out),
            .euc_jp => try self.decodeEucJp(bytes, stream, out),
            .big5, .euc_kr, .shift_jis => try self.decodeTwoByteCjk(bytes, stream, out),
            .iso_2022_jp => try self.decodeIso2022Jp(bytes, stream, out),
            .x_user_defined => {
                for (bytes) |b| {
                    const cp: u21 = if (b < 0x80) b else 0xF780 + @as(u21, b - 0x80);
                    try self.emitScalar(out, cp);
                }
            },
            else => {
                if (self.encoding.singleByteTableIndex()) |idx| {
                    const table = &tables.single_byte_tables[idx];
                    for (bytes) |b| {
                        if (b < 0x80) {
                            try self.emitScalar(out, b);
                        } else {
                            const cp = table[b - 0x80];
                            if (cp == tables.unmapped_code_point) {
                                try self.emitReplacement(out);
                            } else {
                                try self.emitScalar(out, cp);
                            }
                        }
                    }
                } else {
                    try self.decodeUtf8(bytes, stream, out);
                }
            },
        }
        if (!stream) self.reset();
    }

    fn decodeUtf8(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (self.utf8_needed == 0) {
                if (b <= 0x7F) {
                    try self.emitScalar(out, b);
                    i += 1;
                } else if (b >= 0xC2 and b <= 0xDF) {
                    self.utf8_needed = 1;
                    self.utf8_cp = b & 0x1F;
                    self.utf8_lower = 0x80;
                    self.utf8_upper = 0xBF;
                    i += 1;
                } else if (b >= 0xE0 and b <= 0xEF) {
                    self.utf8_needed = 2;
                    self.utf8_lower = if (b == 0xE0) 0xA0 else 0x80;
                    self.utf8_upper = if (b == 0xED) 0x9F else 0xBF;
                    self.utf8_cp = b & 0x0F;
                    i += 1;
                } else if (b >= 0xF0 and b <= 0xF4) {
                    self.utf8_needed = 3;
                    self.utf8_lower = if (b == 0xF0) 0x90 else 0x80;
                    self.utf8_upper = if (b == 0xF4) 0x8F else 0xBF;
                    self.utf8_cp = b & 0x07;
                    i += 1;
                } else {
                    try self.emitReplacement(out);
                    i += 1;
                }
            } else {
                if (b < self.utf8_lower or b > self.utf8_upper) {
                    self.utf8_cp = 0;
                    self.utf8_needed = 0;
                    self.utf8_seen = 0;
                    self.utf8_lower = 0x80;
                    self.utf8_upper = 0xBF;
                    // Re-process `b` on the next iteration (WHATWG prepend byte to stream).
                    try self.emitReplacement(out);
                } else {
                    self.utf8_lower = 0x80;
                    self.utf8_upper = 0xBF;
                    self.utf8_cp = (self.utf8_cp << 6) | (b & 0x3F);
                    self.utf8_seen += 1;
                    i += 1;
                    if (self.utf8_seen == self.utf8_needed) {
                        const cp: u21 = @intCast(self.utf8_cp);
                        self.utf8_cp = 0;
                        self.utf8_seen = 0;
                        self.utf8_needed = 0;
                        try self.emitScalar(out, cp);
                    }
                }
            }
        }
        if (!stream and self.utf8_needed != 0) {
            self.utf8_cp = 0;
            self.utf8_seen = 0;
            self.utf8_needed = 0;
            self.utf8_lower = 0x80;
            self.utf8_upper = 0xBF;
            try self.emitReplacement(out);
        }
    }

    fn decodeUtf16(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8), little_endian: bool) !void {
        for (bytes) |b| {
            if (!self.utf16_has_lead_byte) {
                self.utf16_lead_byte = b;
                self.utf16_has_lead_byte = true;
                continue;
            }
            const lead = self.utf16_lead_byte;
            self.utf16_has_lead_byte = false;
            const unit: u16 = if (little_endian)
                (@as(u16, b) << 8) | lead
            else
                (@as(u16, lead) << 8) | b;

            if (self.utf16_lead_surrogate != 0) {
                const hi = self.utf16_lead_surrogate;
                self.utf16_lead_surrogate = 0;
                if (unit >= 0xDC00 and unit <= 0xDFFF) {
                    const cp: u21 = 0x10000 + ((@as(u21, hi - 0xD800) << 10) | @as(u21, unit - 0xDC00));
                    try self.emitScalar(out, cp);
                    continue;
                }
                try self.emitReplacement(out);
            }

            if (unit >= 0xD800 and unit <= 0xDBFF) {
                self.utf16_lead_surrogate = unit;
            } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
                try self.emitReplacement(out);
            } else {
                try self.emitScalar(out, unit);
            }
        }
        if (!stream and (self.utf16_has_lead_byte or self.utf16_lead_surrogate != 0)) {
            self.utf16_has_lead_byte = false;
            self.utf16_lead_surrogate = 0;
            try self.emitReplacement(out);
        }
    }

    fn gb18030RangesCodePoint(pointer: u32) ?u21 {
        if ((pointer > 39_419 and pointer < 189_000) or pointer > 1_237_575) return null;
        if (pointer == 7457) return 0xE7C7;
        const ranges = &gb18030_table.ranges;
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ranges[mid].ptr <= pointer) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        assert(lo > 0);
        const entry = ranges[lo - 1];
        const cp = @as(u32, entry.cp) + (pointer - entry.ptr);
        if (cp > 0x10FFFF) return null;
        return @intCast(cp);
    }

    fn decodeGb18030(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (self.gb_third != 0) {
                const first = self.gb_first;
                const second = self.gb_second;
                const third = self.gb_third;
                self.gb_first = 0;
                self.gb_second = 0;
                self.gb_third = 0;
                if (b < 0x30 or b > 0x39) {
                    // Prepend [second, third, b]: `second` is ASCII 0x30..0x39, `third` is 0x81..0xFE.
                    try self.emitReplacement(out);
                    try self.emitScalar(out, second);
                    self.gb_first = third;
                    continue;
                }
                i += 1;
                const pointer: u32 = ((@as(u32, first - 0x81) * 10 + (second - 0x30)) * 126 + (third - 0x81)) * 10 + (b - 0x30);
                if (gb18030RangesCodePoint(pointer)) |cp| {
                    try self.emitScalar(out, cp);
                } else {
                    try self.emitReplacement(out);
                }
            } else if (self.gb_second != 0) {
                if (b >= 0x81 and b <= 0xFE) {
                    self.gb_third = b;
                    i += 1;
                } else {
                    const second = self.gb_second;
                    self.gb_first = 0;
                    self.gb_second = 0;
                    try self.emitReplacement(out);
                    try self.emitScalar(out, second);
                }
            } else if (self.gb_first != 0) {
                const lead = self.gb_first;
                if (b >= 0x30 and b <= 0x39) {
                    self.gb_second = b;
                    i += 1;
                } else {
                    self.gb_first = 0;
                    if ((b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFE)) {
                        const offset: u32 = if (b < 0x7F) 0x40 else 0x41;
                        const ptr: u32 = @as(u32, lead - 0x81) * 190 + (b - offset);
                        assert(ptr < gb18030_table.TWO_BYTE_LEN);
                        const cp = gb18030_table.two_byte[ptr];
                        i += 1;
                        if (cp == 0) {
                            try self.emitReplacement(out);
                        } else {
                            try self.emitScalar(out, cp);
                        }
                    } else {
                        try self.emitReplacement(out);
                        if (b <= 0x7F) {
                            try self.emitScalar(out, b);
                        }
                        i += 1;
                    }
                }
            } else {
                if (b <= 0x7F) {
                    try self.emitScalar(out, b);
                    i += 1;
                } else if (b == 0x80) {
                    try self.emitScalar(out, 0x20AC);
                    i += 1;
                } else if (b >= 0x81 and b <= 0xFE) {
                    self.gb_first = b;
                    i += 1;
                } else {
                    try self.emitReplacement(out);
                    i += 1;
                }
            }
        }
        assert(i == bytes.len);
        if (!stream and (self.gb_first != 0 or self.gb_second != 0 or self.gb_third != 0)) {
            self.gb_first = 0;
            self.gb_second = 0;
            self.gb_third = 0;
            try self.emitReplacement(out);
        }
    }

    fn decodeEucJp(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (self.mb_lead != 0) {
                const lead = self.mb_lead;
                const is_212 = self.euc_jis0212;
                self.mb_lead = 0;
                self.euc_jis0212 = false;
                if (lead == 0x8E and b >= 0xA1 and b <= 0xDF) {
                    i += 1;
                    try self.emitScalar(out, 0xFF61 - 0xA1 + @as(u21, b));
                } else if (lead >= 0xA1 and b >= 0xA1 and b <= 0xFE) {
                    i += 1;
                    if (is_212) {
                        try self.emitReplacement(out);
                    } else {
                        const ptr: u32 = @as(u32, lead - 0xA1) * 94 + (b - 0xA1);
                        assert(ptr < jis0208_table.JIS0208_LEN);
                        const cp = jis0208_table.jis0208[ptr];
                        if (cp == 0) try self.emitReplacement(out) else try self.emitScalar(out, cp);
                    }
                } else {
                    try self.emitReplacement(out);
                    if (b > 0x7F) i += 1;
                }
            } else {
                i += 1;
                if (b <= 0x7F) {
                    try self.emitScalar(out, b);
                } else if (b == 0x8E or (b >= 0xA1 and b <= 0xFE)) {
                    self.mb_lead = b;
                } else if (b == 0x8F) {
                    self.euc_jis0212 = true;
                } else {
                    try self.emitReplacement(out);
                }
            }
        }
        assert(i == bytes.len);
        if (!stream and (self.mb_lead != 0 or self.euc_jis0212)) {
            self.mb_lead = 0;
            self.euc_jis0212 = false;
            try self.emitReplacement(out);
        }
    }

    fn decodeTwoByteCjk(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (self.mb_lead != 0) {
                const lead = self.mb_lead;
                self.mb_lead = 0;
                const valid_trail = switch (self.encoding) {
                    .big5 => (b >= 0x40 and b <= 0x7E) or (b >= 0xA1 and b <= 0xFE),
                    .euc_kr => b >= 0x41 and b <= 0xFE,
                    .shift_jis => (b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFC),
                    else => false,
                };
                if (valid_trail) {
                    i += 1;
                    if (self.encoding == .shift_jis) {
                        const l_off: u32 = if (lead < 0xA0) 0x81 else 0xC1;
                        const t_off: u32 = if (b < 0x7F) 0x40 else 0x41;
                        const ptr: u32 = (@as(u32, lead) - l_off) * 188 + (@as(u32, b) - t_off);
                        if (ptr < jis0208_table.JIS0208_LEN) {
                            const cp = jis0208_table.jis0208[ptr];
                            if (cp != 0) {
                                try self.emitScalar(out, cp);
                                continue;
                            }
                        }
                    }
                    try self.emitReplacement(out);
                } else {
                    try self.emitReplacement(out);
                    if (b > 0x7F) i += 1;
                }
            } else {
                i += 1;
                if (b <= 0x7F) {
                    if (self.encoding == .shift_jis and b == 0x5C) {
                        try self.emitScalar(out, 0x00A5);
                    } else if (self.encoding == .shift_jis and b == 0x7E) {
                        try self.emitScalar(out, 0x203E);
                    } else {
                        try self.emitScalar(out, b);
                    }
                } else if (self.encoding == .shift_jis and b >= 0xA1 and b <= 0xDF) {
                    try self.emitScalar(out, 0xFF61 - 0xA1 + @as(u21, b));
                } else if ((self.encoding == .big5 or self.encoding == .euc_kr) and b >= 0x81 and b <= 0xFE) {
                    self.mb_lead = b;
                } else if (self.encoding == .shift_jis and ((b >= 0x81 and b <= 0x9F) or (b >= 0xE0 and b <= 0xFC))) {
                    self.mb_lead = b;
                } else {
                    try self.emitReplacement(out);
                }
            }
        }
        assert(i == bytes.len);
        if (!stream and self.mb_lead != 0) {
            self.mb_lead = 0;
            try self.emitReplacement(out);
        }
    }

    fn stepIso2022JpEscape(self: *DecoderState, b: u8, i: *usize, out: *std.ArrayList(u8)) !void {
        assert(self.iso_state == .escape_start or self.iso_state == .escape);
        if (self.iso_state == .escape_start) {
            if (b == 0x24 or b == 0x28) {
                self.iso_lead = b;
                self.iso_state = .escape;
                i.* += 1;
            } else {
                self.iso_out_flag = false;
                self.iso_state = @fromBackingInt(@intCast(@backingInt(self.iso_out_state)));
                try self.emitReplacement(out);
            }
            return;
        }
        const lead = self.iso_lead;
        self.iso_lead = 0;
        var matched = false;
        if (lead == 0x28 and b == 0x42) {
            self.iso_out_state = .ascii;
            matched = true;
        } else if (lead == 0x28 and b == 0x4A) {
            self.iso_out_state = .roman;
            matched = true;
        } else if (lead == 0x28 and b == 0x49) {
            self.iso_out_state = .katakana;
            matched = true;
        } else if (lead == 0x24 and (b == 0x40 or b == 0x42)) {
            self.iso_out_state = .lead_byte;
            matched = true;
        }
        self.iso_state = @fromBackingInt(@intCast(@backingInt(self.iso_out_state)));
        if (matched) {
            i.* += 1;
            if (self.iso_out_flag) try self.emitReplacement(out);
            self.iso_out_flag = true;
        } else {
            self.iso_out_flag = false;
            try self.emitReplacement(out);
            if (lead <= 0x7F) try self.emitScalar(out, lead);
        }
    }

    fn stepIso2022JpByte(self: *DecoderState, b: u8, i: *usize, out: *std.ArrayList(u8)) !void {
        if (b == 0x1B) {
            if (self.iso_state == .trail_byte) try self.emitReplacement(out);
            self.iso_state = .escape_start;
            i.* += 1;
            return;
        }
        i.* += 1;
        switch (self.iso_state) {
            .ascii => {
                self.iso_out_flag = false;
                if (b <= 0x7F and b != 0x0E and b != 0x0F) try self.emitScalar(out, b) else try self.emitReplacement(out);
            },
            .roman => {
                self.iso_out_flag = false;
                if (b == 0x5C) {
                    try self.emitScalar(out, 0x00A5);
                } else if (b == 0x7E) {
                    try self.emitScalar(out, 0x203E);
                } else if (b <= 0x7F and b != 0x0E and b != 0x0F) {
                    try self.emitScalar(out, b);
                } else {
                    try self.emitReplacement(out);
                }
            },
            .katakana => {
                self.iso_out_flag = false;
                if (b >= 0x21 and b <= 0x5F) try self.emitScalar(out, 0xFF61 - 0x21 + @as(u21, b)) else try self.emitReplacement(out);
            },
            .lead_byte => {
                self.iso_out_flag = false;
                if (b >= 0x21 and b <= 0x7E) {
                    self.iso_lead = b;
                    self.iso_state = .trail_byte;
                } else {
                    try self.emitReplacement(out);
                }
            },
            .trail_byte => {
                self.iso_state = .lead_byte;
                if (self.iso_lead >= 0x21 and self.iso_lead <= 0x7E and b >= 0x21 and b <= 0x7E) {
                    const ptr: u32 = @as(u32, self.iso_lead - 0x21) * 94 + (b - 0x21);
                    assert(ptr < jis0208_table.JIS0208_LEN);
                    const cp = jis0208_table.jis0208[ptr];
                    if (cp == 0) try self.emitReplacement(out) else try self.emitScalar(out, cp);
                } else {
                    try self.emitReplacement(out);
                }
            },
            else => unreachable,
        }
    }

    fn decodeIso2022Jp(self: *DecoderState, bytes: []const u8, stream: bool, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (self.iso_state == .escape_start or self.iso_state == .escape) {
                try self.stepIso2022JpEscape(b, &i, out);
            } else {
                try self.stepIso2022JpByte(b, &i, out);
            }
        }
        assert(i == bytes.len);
        if (!stream) {
            switch (self.iso_state) {
                .trail_byte, .escape_start => {
                    self.iso_state = .ascii;
                    try self.emitReplacement(out);
                },
                .escape => {
                    const lead = self.iso_lead;
                    self.iso_state = .ascii;
                    try self.emitReplacement(out);
                    if (lead <= 0x7F) try self.emitScalar(out, lead);
                },
                else => {},
            }
        }
    }
};

/// Pure UTF-8 lossy-decode core kept for existing callers/tests.
pub fn decodeUtf8Lossy(bytes: []const u8, out: []u8) usize {
    assert(out.len >= bytes.len * 3);
    var st = DecoderState{ .encoding = .utf_8, .fatal = false, .ignore_bom = true };
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    st.decodeChunk(bytes, false, &list) catch return 0;
    @memcpy(out[0..list.items.len], list.items);
    return list.items.len;
}

// ── TextDecoder Class ───────────────────────────────────────────────────────

fn parseDecoderArgs(
    ctx: ?*c.Context,
    argc: c_int,
    argv: [*c]c.Value,
    out_enc: *Encoding,
    out_fatal: *bool,
    out_ignore_bom: *bool,
) bool {
    var enc: Encoding = .utf_8;
    if (argc >= 1 and c.isUndefined(argv[0]) == 0) {
        var lbuf: [128]u8 = undefined;
        const label = extractStr(ctx, argv[0], &lbuf) orelse return false;
        defer label.deinit();
        const found = tables.lookupLabel(label.slice) orelse {
            _ = c.throwRangeError(ctx, "The given encoding is not supported.");
            return false;
        };
        if (found == .replacement) {
            _ = c.throwRangeError(ctx, "The given encoding is not supported.");
            return false;
        }
        enc = found;
    }

    var fatal = false;
    var ignore_bom = false;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isObject(argv[1]) == 0) {
            _ = c.throwTypeError(ctx, "TextDecoder options must be an object");
            return false;
        }
        const f_val = c.getPropertyStr(ctx, argv[1], "fatal");
        if (c.isException(f_val) != 0) return false;
        fatal = c.toBool(ctx, f_val) > 0;
        c.freeValue(ctx, f_val);

        const b_val = c.getPropertyStr(ctx, argv[1], "ignoreBOM");
        if (c.isException(b_val) != 0) return false;
        ignore_bom = c.toBool(ctx, b_val) > 0;
        c.freeValue(ctx, b_val);
    }

    out_enc.* = enc;
    out_fatal.* = fatal;
    out_ignore_bom.* = ignore_bom;
    return true;
}

fn textDecoderFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, text_decoder_class_id) orelse return;
    const st: *DecoderState = @ptrCast(@alignCast(ptr));
    gpa.destroy(st);
}

fn getDecoderState(ctx: ?*c.Context, this_val: c.Value) ?*DecoderState {
    const ptr = c.getOpaque2(ctx, this_val, text_decoder_class_id) orelse {
        _ = c.throwTypeError(ctx, "Illegal invocation");
        return null;
    };
    return @ptrCast(@alignCast(ptr));
}

fn decoderEncodingGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getDecoderState(ctx, this_val) orelse return c.JS_EXCEPTION;
    const name = st.encoding.canonicalName();
    return c.newStringLen(ctx, name.ptr, name.len);
}

fn decoderFatalGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getDecoderState(ctx, this_val) orelse return c.JS_EXCEPTION;
    return if (st.fatal) c.JS_TRUE else c.JS_FALSE;
}

fn decoderIgnoreBomGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getDecoderState(ctx, this_val) orelse return c.JS_EXCEPTION;
    return if (st.ignore_bom) c.JS_TRUE else c.JS_FALSE;
}

fn textDecoderCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "TextDecoder constructor must be called with 'new'");
    }
    var enc: Encoding = .utf_8;
    var fatal = false;
    var ignore_bom = false;
    if (!parseDecoderArgs(ctx, argc, argv, &enc, &fatal, &ignore_bom)) return c.JS_EXCEPTION;

    const proto = c.getClassProto(ctx, text_decoder_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, text_decoder_class_id);
    if (c.isException(obj) != 0) return obj;

    const st = gpa.create(DecoderState) catch {
        c.freeValue(ctx, obj);
        return c.throwOutOfMemory(ctx);
    };
    st.* = .{
        .encoding = enc,
        .fatal = fatal,
        .ignore_bom = ignore_bom,
    };
    c.setOpaque(obj, st);
    return obj;
}

fn decoderDecode(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const st = getDecoderState(ctx, this_val) orelse return c.JS_EXCEPTION;

    const has_input = argc >= 1 and c.isUndefined(argv[0]) == 0;
    if (has_input and extractBufferSource(ctx, argv[0]) == .not_buffer_source) {
        return c.throwTypeError(ctx, "TextDecoder.decode requires ArrayBuffer or ArrayBufferView input");
    }

    var stream = false;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isObject(argv[1]) == 0) {
            return c.throwTypeError(ctx, "TextDecoder.decode options must be an object");
        }
        const s_val = c.getPropertyStr(ctx, argv[1], "stream");
        if (c.isException(s_val) != 0) return c.JS_EXCEPTION;
        stream = c.toBool(ctx, s_val) > 0;
        c.freeValue(ctx, s_val);
    }

    // Re-read bytes after options conversion so buffers detached by an options getter yield "".
    const input_bytes: []const u8 = if (has_input)
        (backingBytes(ctx, argv[0]) orelse "")
    else
        "";

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    st.decodeChunk(input_bytes, stream, &out) catch |err| switch (err) {
        error.InvalidEncoding => {
            st.reset();
            return c.throwTypeError(ctx, "The encoded data was not valid");
        },
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };

    return c.newStringLen(ctx, out.items.ptr, out.items.len);
}

// ── TextEncoderStream ───────────────────────────────────────────────────────

const EncoderStreamCtx = struct {
    finished: bool = false,
    has_pending_hi: bool = false,
    pending_hi: u16 = 0,

    fn create() !*EncoderStreamCtx {
        const p = try gpa.create(EncoderStreamCtx);
        p.* = .{};
        return p;
    }

    fn destroy(self: *EncoderStreamCtx) void {
        gpa.destroy(self);
    }
};

fn flushPendingHighSurrogate(
    ctx: ?*c.Context,
    ec: *EncoderStreamCtx,
    src: []const u8,
    out: *std.ArrayList(u8),
) ?usize {
    assert(ec.has_pending_hi);
    var i: usize = 0;
    if (src.len > 0 and isCesu8Surrogate(src, 0)) {
        const lo = decodeCesu8Surrogate(src[0..3]);
        if (lo >= 0xDC00 and lo <= 0xDFFF) {
            const cp: u21 = 0x10000 + ((@as(u21, ec.pending_hi - 0xD800) << 10) | @as(u21, lo - 0xDC00));
            var ubuf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
            out.appendSlice(gpa, ubuf[0..n]) catch {
                _ = c.throwOutOfMemory(ctx);
                return null;
            };
            ec.has_pending_hi = false;
            i = 3;
        }
    }
    if (ec.has_pending_hi and src.len > 0) {
        ec.has_pending_hi = false;
        out.appendSlice(gpa, "\xEF\xBF\xBD") catch {
            _ = c.throwOutOfMemory(ctx);
            return null;
        };
    }
    return i;
}

fn encoderStreamWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    chunk: c.Value,
) bool {
    const ec: *EncoderStreamCtx = @ptrCast(@alignCast(native_ctx orelse return false));
    if (ec.finished) return false;
    var buf: [512]u8 = undefined;
    const input = extractStr(ctx, chunk, &buf) orelse return false;
    defer input.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const src = input.slice;
    var i: usize = if (ec.has_pending_hi)
        (flushPendingHighSurrogate(ctx, ec, src, &out) orelse return false)
    else
        0;

    while (i < src.len) {
        if (isCesu8Surrogate(src, i)) {
            const sur = decodeCesu8Surrogate(src[i..][0..3]);
            if (i + 3 == src.len and sur >= 0xD800 and sur <= 0xDBFF) {
                ec.has_pending_hi = true;
                ec.pending_hi = sur;
                i += 3;
                break;
            }
            out.appendSlice(gpa, "\xEF\xBF\xBD") catch {
                _ = c.throwOutOfMemory(ctx);
                return false;
            };
            i += 3;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
            const take = @min(seq_len, src.len - i);
            out.appendSlice(gpa, src[i..][0..take]) catch {
                _ = c.throwOutOfMemory(ctx);
                return false;
            };
            i += take;
        }
    }

    if (out.items.len == 0) return true;
    const u8_arr = c.newUint8ArrayCopy(ctx, out.items.ptr, out.items.len);
    if (c.isException(u8_arr) != 0) return false;
    defer c.freeValue(ctx, u8_arr);
    return rs.pushChunkChecked(ctx, readable, u8_arr);
}

fn encoderStreamCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    is_abort: bool,
) bool {
    const ec: *EncoderStreamCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer ec.destroy();
    if (ec.finished) return true;
    ec.finished = true;
    if (!is_abort and ctx != null and ec.has_pending_hi) {
        ec.has_pending_hi = false;
        const fffd = "\xEF\xBF\xBD";
        const u8_arr = c.newUint8ArrayCopy(ctx, fffd.ptr, fffd.len);
        if (c.isException(u8_arr) == 0) {
            defer c.freeValue(ctx, u8_arr);
            _ = rs.pushChunkChecked(ctx, readable, u8_arr);
        }
    }
    if (ctx != null) rs.closeStreamChecked(ctx, readable);
    return true;
}

fn textEncoderStreamCtor(ctx: ?*c.Context, new_target: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "TextEncoderStream constructor must be called with 'new'");
    }
    const r_slot = rs.createStream(ctx, .native_push) orelse
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    const ec = EncoderStreamCtx.create() catch {
        rs.closeStream(ctx, r_slot);
        return c.throwOutOfMemory(ctx);
    };
    const w_obj = ws.createNativeWritable(ctx, encoderStreamWriteHook, encoderStreamCloseHook, ec, r_slot) orelse {
        ec.destroy();
        rs.closeStream(ctx, r_slot);
        return c.throwRangeError(ctx, "WritableStream limit exceeded");
    };
    const r_obj = rs.createJsStream(ctx, r_slot);
    const obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, obj, "encoding", c.newStringLen(ctx, "utf-8", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "readable", r_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "writable", w_obj, c.PROP_C_W_E);
    return obj;
}

// ── TextDecoderStream ───────────────────────────────────────────────────────

const DecoderStreamCtx = struct {
    state: DecoderState,
    finished: bool = false,

    fn create(enc: Encoding, fatal: bool, ignore_bom: bool) !*DecoderStreamCtx {
        const p = try gpa.create(DecoderStreamCtx);
        p.* = .{
            .state = .{
                .encoding = enc,
                .fatal = fatal,
                .ignore_bom = ignore_bom,
            },
        };
        return p;
    }

    fn destroy(self: *DecoderStreamCtx) void {
        gpa.destroy(self);
    }
};

fn decoderStreamWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    chunk: c.Value,
) bool {
    const dc: *DecoderStreamCtx = @ptrCast(@alignCast(native_ctx orelse return false));
    if (dc.finished) return false;

    const bytes = backingBytes(ctx, chunk) orelse {
        _ = c.throwTypeError(ctx, "TextDecoderStream requires ArrayBuffer or ArrayBufferView input");
        return false;
    };
    if (bytes.len == 0) return true;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    dc.state.decodeChunk(bytes, true, &out) catch |err| switch (err) {
        error.InvalidEncoding => {
            _ = c.throwTypeError(ctx, "The encoded data was not valid");
            return false;
        },
        error.OutOfMemory => {
            _ = c.throwOutOfMemory(ctx);
            return false;
        },
    };
    if (out.items.len == 0) return true;

    const s = c.newStringLen(ctx, out.items.ptr, out.items.len);
    if (c.isException(s) != 0) return false;
    defer c.freeValue(ctx, s);
    return rs.pushChunkChecked(ctx, readable, s);
}

fn decoderStreamCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    is_abort: bool,
) bool {
    const dc: *DecoderStreamCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer dc.destroy();
    if (dc.finished) return true;
    dc.finished = true;

    if (is_abort or ctx == null) {
        if (ctx != null) rs.closeStreamChecked(ctx, readable);
        return true;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    dc.state.decodeChunk("", false, &out) catch |err| switch (err) {
        error.InvalidEncoding => {
            _ = c.throwTypeError(ctx, "The encoded data was not valid");
            return false;
        },
        error.OutOfMemory => {
            _ = c.throwOutOfMemory(ctx);
            return false;
        },
    };

    if (out.items.len > 0) {
        const s = c.newStringLen(ctx, out.items.ptr, out.items.len);
        if (c.isException(s) != 0) return false;
        defer c.freeValue(ctx, s);
        if (!rs.pushChunkChecked(ctx, readable, s)) return false;
    }

    rs.closeStreamChecked(ctx, readable);
    return true;
}

fn textDecoderStreamCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "TextDecoderStream constructor must be called with 'new'");
    }
    var enc: Encoding = .utf_8;
    var fatal = false;
    var ignore_bom = false;
    if (!parseDecoderArgs(ctx, argc, argv, &enc, &fatal, &ignore_bom)) return c.JS_EXCEPTION;

    const r_slot = rs.createStream(ctx, .native_push) orelse
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    const dc = DecoderStreamCtx.create(enc, fatal, ignore_bom) catch {
        rs.closeStream(ctx, r_slot);
        return c.throwOutOfMemory(ctx);
    };
    const w_obj = ws.createNativeWritable(ctx, decoderStreamWriteHook, decoderStreamCloseHook, dc, r_slot) orelse {
        dc.destroy();
        rs.closeStream(ctx, r_slot);
        return c.throwRangeError(ctx, "WritableStream limit exceeded");
    };
    const r_obj = rs.createJsStream(ctx, r_slot);
    const obj = c.newObject(ctx);
    const name = enc.canonicalName();
    _ = c.definePropertyValueStr(ctx, obj, "encoding", c.newStringLen(ctx, name.ptr, name.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "fatal", if (fatal) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "ignoreBOM", if (ignore_bom) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "readable", r_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "writable", w_obj, c.PROP_C_W_E);
    return obj;
}

pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    if (text_encoder_class_id == 0) {
        _ = c.newClassID(rt, &text_encoder_class_id);
    }
    const te_def = c.ClassDef{ .class_name = "TextEncoder" };
    _ = c.newClass(rt, text_encoder_class_id, &te_def);
    const te_proto = c.newObject(ctx);
    const te_enc_atom = c.newAtom(ctx, "encoding");
    defer c.freeAtom(ctx, te_enc_atom);
    _ = c.definePropertyGetSet(ctx, te_proto, te_enc_atom, c.newCFunction(ctx, encoderEncodingGetter, "get encoding", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    _ = c.definePropertyValueStr(ctx, te_proto, "encode", c.newCFunction(ctx, &encoderEncode, "encode", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, te_proto, "encodeInto", c.newCFunction(ctx, &encoderEncodeInto, "encodeInto", 2), c.PROP_C_W_E);
    web_events.setToStringTag(ctx, te_proto, "TextEncoder");
    c.setClassProto(ctx, text_encoder_class_id, c.dupValue(ctx, te_proto));
    const te_ctor = c.newCFunction2(ctx, &textEncoderCtor, "TextEncoder", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, te_ctor, te_proto);
    c.freeValue(ctx, te_proto);
    _ = c.definePropertyValueStr(ctx, global, "TextEncoder", te_ctor, c.PROP_C_W_E);

    if (text_decoder_class_id == 0) {
        _ = c.newClassID(rt, &text_decoder_class_id);
    }
    const td_def = c.ClassDef{
        .class_name = "TextDecoder",
        .finalizer = textDecoderFinalizer,
    };
    _ = c.newClass(rt, text_decoder_class_id, &td_def);

    const td_proto = c.newObject(ctx);
    const enc_atom = c.newAtom(ctx, "encoding");
    defer c.freeAtom(ctx, enc_atom);
    const fatal_atom = c.newAtom(ctx, "fatal");
    defer c.freeAtom(ctx, fatal_atom);
    const bom_atom = c.newAtom(ctx, "ignoreBOM");
    defer c.freeAtom(ctx, bom_atom);

    _ = c.definePropertyGetSet(ctx, td_proto, enc_atom, c.newCFunction(ctx, decoderEncodingGetter, "get encoding", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    _ = c.definePropertyGetSet(ctx, td_proto, fatal_atom, c.newCFunction(ctx, decoderFatalGetter, "get fatal", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    _ = c.definePropertyGetSet(ctx, td_proto, bom_atom, c.newCFunction(ctx, decoderIgnoreBomGetter, "get ignoreBOM", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    _ = c.definePropertyValueStr(ctx, td_proto, "decode", c.newCFunction(ctx, &decoderDecode, "decode", 0), c.PROP_C_W_E);
    web_events.setToStringTag(ctx, td_proto, "TextDecoder");

    c.setClassProto(ctx, text_decoder_class_id, c.dupValue(ctx, td_proto));
    const td_ctor = c.newCFunction2(ctx, &textDecoderCtor, "TextDecoder", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, td_ctor, td_proto);
    c.freeValue(ctx, td_proto);
    _ = c.definePropertyValueStr(ctx, global, "TextDecoder", td_ctor, c.PROP_C_W_E);

    const tes_proto = c.newObject(ctx);
    web_events.setToStringTag(ctx, tes_proto, "TextEncoderStream");
    const tes_ctor = c.newCFunction2(ctx, &textEncoderStreamCtor, "TextEncoderStream", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, tes_ctor, tes_proto);
    c.freeValue(ctx, tes_proto);
    _ = c.definePropertyValueStr(ctx, global, "TextEncoderStream", tes_ctor, c.PROP_C_W_E);

    const tds_proto = c.newObject(ctx);
    web_events.setToStringTag(ctx, tds_proto, "TextDecoderStream");
    const tds_ctor = c.newCFunction2(ctx, &textDecoderStreamCtor, "TextDecoderStream", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, tds_ctor, tds_proto);
    c.freeValue(ctx, tds_proto);
    _ = c.definePropertyValueStr(ctx, global, "TextDecoderStream", tds_ctor, c.PROP_C_W_E);
}

test "DecoderState handles UTF-8 maximal subpart, streaming, BOM, UTF-16, and single-byte" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // UTF-8 maximal subpart: C0 80 -> 2 replacements; F0 90 80 41 -> 1 replacement + 'A'
    var st = DecoderState{ .encoding = .utf_8 };
    try st.decodeChunk("\xF0\x90\x80A", false, &out);
    try std.testing.expectEqualStrings("\xEF\xBF\xBDA", out.items);

    // UTF-8 BOM stripped once across chunks
    out.clearRetainingCapacity();
    try st.decodeChunk("\xEF\xBB", true, &out);
    try st.decodeChunk("\xBFhi", false, &out);
    try std.testing.expectEqualStrings("hi", out.items);

    // UTF-16LE astral surrogate pair
    out.clearRetainingCapacity();
    var st16 = DecoderState{ .encoding = .utf_16le };
    try st16.decodeChunk("\xFF\xFE\x3D\xD8\x00\xDE", false, &out);
    try std.testing.expectEqualStrings("😀", out.items);

    // Single-byte windows-1252 0x80 -> Euro sign €
    out.clearRetainingCapacity();
    var st1252 = DecoderState{ .encoding = .windows_1252 };
    try st1252.decodeChunk("\x80", false, &out);
    try std.testing.expectEqualStrings("€", out.items);

    // Single-byte unmapped fatal
    var st88593 = DecoderState{ .encoding = .iso_8859_3, .fatal = true };
    try std.testing.expectError(error.InvalidEncoding, st88593.decodeChunk("\xA5", false, &out));

    // x-user-defined
    out.clearRetainingCapacity();
    var st_x = DecoderState{ .encoding = .x_user_defined };
    try st_x.decodeChunk("a\x80", false, &out);
    try std.testing.expect(out.items.len == 4);

    // UTF-16BE + lone surrogates + EOF trailing byte
    out.clearRetainingCapacity();
    var st16be = DecoderState{ .encoding = .utf_16be };
    try st16be.decodeChunk("\xFE\xFF\x00A\xD8\x00\x00B\xDC\x00\x00", false, &out);
    try std.testing.expectEqualStrings("A\xEF\xBF\xBDB\xEF\xBF\xBD\xEF\xBF\xBD", out.items);

    // ISO-2022-JP: ASCII, Roman, Katakana, JIS lead/trail, ESC errors, EOF
    out.clearRetainingCapacity();
    var stjp = DecoderState{ .encoding = .iso_2022_jp };
    try stjp.decodeChunk("a\xFF\x1B(J\\~\xFF\x1B(I!\xFF\x1B$B!!\xFF\x1B$B!\x1B(B\x1B$X\x1B$", false, &out);
    try std.testing.expect(out.items.len > 4);

    // decodeUtf8Lossy direct helper
    var lossy_buf: [16]u8 = undefined;
    const ln = decodeUtf8Lossy("hi\xFF", &lossy_buf);
    try std.testing.expectEqualStrings("hi\xEF\xBF\xBD", lossy_buf[0..ln]);
}

test "utf8EncodeInto handles ASCII, astral emoji, lone surrogates, and truncation" {
    var dst: [5]u8 = undefined;
    const r1 = utf8EncodeInto("hello world", &dst);
    try std.testing.expectEqual(@as(usize, 5), r1.read);
    try std.testing.expectEqual(@as(usize, 5), r1.written);
    try std.testing.expectEqualStrings("hello", dst[0..5]);

    const r2 = utf8EncodeInto("a\xF0\x9F\x98\x80", dst[0..4]);
    try std.testing.expectEqual(@as(usize, 1), r2.read);
    try std.testing.expectEqual(@as(usize, 1), r2.written);

    const r3 = utf8EncodeInto("a\xF0\x9F\x98\x80", &dst);
    try std.testing.expectEqual(@as(usize, 3), r3.read);
    try std.testing.expectEqual(@as(usize, 5), r3.written);

    // Lone surrogate in CESU-8 (\xED\xA0\x80) -> U+FFFD (3 bytes, 1 UTF-16 unit)
    const r4 = utf8EncodeInto("\xED\xA0\x80", &dst);
    try std.testing.expectEqual(@as(usize, 1), r4.read);
    try std.testing.expectEqual(@as(usize, 3), r4.written);
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", dst[0..3]);
}

test "QuickJS TextEncoder, TextDecoder, TextEncoderStream, TextDecoderStream" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    ws.setup(ctx);
    setup(ctx);

    const js =
        \\globalThis.__ok = false;
        \\(async () => {
        \\  const te = new TextEncoder();
        \\  const td = new TextDecoder();
        \\  if (te.encode('').length !== 0) return;
        \\  if (te.encode('a'.repeat(600)).length !== 600) return;
        \\  if (td.decode() !== '') return;
        \\  if (td.decode(new ArrayBuffer(0)) !== '') return;
        \\  if (td.decode(new Uint8Array([65, 66]).buffer) !== 'AB') return;
        \\  try { td.decode('not-bytes'); return; } catch {}
        \\  try { te.encodeInto('hi'); return; } catch {}
        \\  try { te.encodeInto('hi', 'not-u8'); return; } catch {}
        \\  const u8 = new Uint8Array(5);
        \\  const ei = te.encodeInto('a😀', u8);
        \\  if (ei.read !== 3 || ei.written !== 5) return;
        \\  if (td.decode(te.encode('hi')) !== 'hi') return;
        \\  if (td.decode(new Uint8Array([0xff])) !== '\uFFFD') return;
        \\  if (new TextDecoder('latin1').encoding !== 'windows-1252') return;
        \\  const tdf = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
        \\  if (!tdf.fatal || !tdf.ignoreBOM) return;
        \\  try { tdf.decode(new Uint8Array([0xff])); return; } catch {}
        \\  try { new TextDecoder('invalid-encoding-name'); return; } catch {}
        \\  if (td.decode(new Int16Array([0x4241])) !== 'AB') return;
        \\  if (te.encode('\uD800').length !== 3) return;
        \\
        \\  const tes = new TextEncoderStream();
        \\  const tw = tes.writable.getWriter();
        \\  tw.write('\uD83D');
        \\  tw.write('\uDE00');
        \\  tw.close();
        \\  const tr = tes.readable.getReader();
        \\  const r1 = await tr.read();
        \\  if (r1.done || r1.value.length !== 4) return;
        \\  const tes2 = new TextEncoderStream();
        \\  const tw2 = tes2.writable.getWriter();
        \\  tw2.write('\uD83D');
        \\  tw2.close();
        \\  const tesAbort = new TextEncoderStream();
        \\  tesAbort.writable.getWriter().abort('stop').catch(() => {});
        \\
        \\  try { new TextDecoderStream('not-an-encoding'); return; } catch {}
        \\  const tds = new TextDecoderStream();
        \\  const dw = tds.writable.getWriter();
        \\  dw.write(new Uint8Array([0xef, 0xbb, 0xbf, 0x61]));
        \\  dw.write(new Uint8Array([0xf0, 0x9f]));
        \\  dw.write(new Uint8Array([0x98, 0x80]));
        \\  dw.write(new Uint8Array([0xff]));
        \\  dw.write(new Uint8Array([0xf0, 0x9f]));
        \\  const big = new Uint8Array(4200);
        \\  big.fill(65);
        \\  big[0] = 0x98;
        \\  big[1] = 0x80;
        \\  dw.write(big);
        \\  dw.write(new Uint8Array([0xf0, 0x9f]));
        \\  dw.close();
        \\  const dr = tds.readable.getReader();
        \\  let out = '';
        \\  while (true) {
        \\    const r = await dr.read();
        \\    if (r.done) break;
        \\    out += r.value;
        \\  }
        \\  if (!out.startsWith('a😀\uFFFD😀AAA') || !out.endsWith('\uFFFD')) return;
        \\
        \\  const tdsFatal = new TextDecoderStream('utf-8', { fatal: true });
        \\  const fw = tdsFatal.writable.getWriter();
        \\  fw.write('bad').catch(() => {});
        \\  fw.write(new Uint8Array([0xff])).catch(() => {});
        \\  const tdsFatalPend = new TextDecoderStream('utf-8', { fatal: true });
        \\  const fpw = tdsFatalPend.writable.getWriter();
        \\  fpw.write(new Uint8Array([0xf0, 0x9f]));
        \\  fpw.close().catch(() => {});
        \\  const tdsAbort = new TextDecoderStream();
        \\  tdsAbort.writable.getWriter().abort('stop').catch(() => {});
        \\  globalThis.__ok = true;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ok_val = c.getPropertyStr(ctx, global, "__ok");
    defer c.freeValue(ctx, ok_val);
    try std.testing.expect(c.toBool(ctx, ok_val) == 1);
}

test "DecoderState handles gb18030, gbk, euc-jp, shift_jis, big5, euc-kr, and iso-2022-jp" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    // gb18030 & gbk: ASCII, 0x80->€, 2-byte valid/unmapped/pushback, 3/4-byte error & ranges, EOF
    var st_gb = DecoderState{ .encoding = .gb18030 };
    try st_gb.decodeChunk("s\x80\xFF\x81\x40\x81\x28\x81\xFF\x81\x30\xFE\x29\x81\x35\xF4\x37\x90\x30\x81\x30\x84\x31\xA5\x30", false, &out);
    try std.testing.expect(out.items.len > 10);

    out.clearRetainingCapacity();
    try st_gb.decodeChunk("\x81\x30\x41", false, &out); // gb_second error pushback
    try std.testing.expectEqualStrings("\xEF\xBF\xBD0A", out.items);

    out.clearRetainingCapacity();
    try st_gb.decodeChunk("\x81", false, &out); // EOF pending gb_first
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", out.items);

    out.clearRetainingCapacity();
    try st_gb.decodeChunk("\x81\x30", false, &out); // EOF pending gb_second
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", out.items);

    out.clearRetainingCapacity();
    try st_gb.decodeChunk("\x81\x30\xFE", false, &out); // EOF pending gb_third
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", out.items);

    // euc-jp: ASCII, 0x8E katakana, 0x8F jis0212 + pushback, jis0208 pair, invalid, EOF
    out.clearRetainingCapacity();
    var st_euc = DecoderState{ .encoding = .euc_jp };
    try st_euc.decodeChunk("a\x8E\xA1\x8F\xA2 \xA1\xA1\x8F\xA1\xA1\xFF", false, &out);
    try std.testing.expect(out.items.len > 6);
    out.clearRetainingCapacity();
    try st_euc.decodeChunk("\xA1", false, &out); // EOF pending lead
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", out.items);

    // shift_jis, big5, euc-kr: ASCII, yen/overline, halfwidth katakana, 2-byte, pushback, EOF
    out.clearRetainingCapacity();
    var st_sjis = DecoderState{ .encoding = .shift_jis };
    try st_sjis.decodeChunk("a\\~\xA1\x81\x40\x81\x20\xFF\x81", false, &out);
    try std.testing.expect(out.items.len > 6);

    out.clearRetainingCapacity();
    var st_big5 = DecoderState{ .encoding = .big5 };
    try st_big5.decodeChunk("\x81\x40\x81\x81\x81\x20\x81", false, &out);
    try std.testing.expectEqualStrings("\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD \xEF\xBF\xBD", out.items);

    out.clearRetainingCapacity();
    var st_kr = DecoderState{ .encoding = .euc_kr };
    try st_kr.decodeChunk("\x81\x41\x81\x20\xFF\x81", false, &out);
    try std.testing.expectEqualStrings("\xEF\xBF\xBD\xEF\xBF\xBD \xEF\xBF\xBD\xEF\xBF\xBD", out.items);

    // iso-2022-jp: valid jis0208 pair + invalid trail byte
    out.clearRetainingCapacity();
    var st_iso = DecoderState{ .encoding = .iso_2022_jp };
    try st_iso.decodeChunk("\x1B$BPP\x50\x20\x1B(B", false, &out);
    try std.testing.expect(out.items.len > 3);

    var invalid_utf8 = [_]u8{ 'a', 0xFF, 'b' };
    sanitizeCesu8InPlace(&invalid_utf8);
    try std.testing.expectEqual(@as(u8, 'a'), invalid_utf8[0]);
}

test "QuickJS TextEncoder/TextDecoder DataView, detached buffers, and prototypes" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    ws.setup(ctx);
    setup(ctx);

    const js =
        \\globalThis.__ok2 = false;
        \\(async () => {
        \\  const te = new TextEncoder();
        \\  if (te.encoding !== 'utf-8' || String(te) !== '[object TextEncoder]') return;
        \\  try { TextEncoder(); return; } catch {}
        \\  try { TextDecoder(); return; } catch {}
        \\  try { Object.getOwnPropertyDescriptor(TextEncoder.prototype, 'encoding').get.call({}); return; } catch {}
        \\  try { TextEncoderStream(); return; } catch {}
        \\  try { TextDecoderStream(); return; } catch {}
        \\
        \\  const td = new TextDecoder();
        \\  const ab = new Uint8Array([65, 66, 67, 68]).buffer;
        \\  const dv = new DataView(ab, 1, 2);
        \\  if (td.decode(dv) !== 'BC') throw new Error('dv');
        \\  try { td.decode(new Uint8Array(2), 123); throw new Error('opt'); } catch (e) { if (e.message === 'opt') throw e; }
        \\
        \\  // Detached buffer during options.stream getter
        \\  const u8 = new Uint8Array([65, 66, 67]);
        \\  if (td.decode(u8, { get stream() { u8.buffer.transfer(0); return false; } }) !== '') throw new Error('tr1');
        \\  if (td.decode(u8) !== '') throw new Error('tr2');
        \\
        \\  const ab2 = new ArrayBuffer(4);
        \\  const dv2 = new DataView(ab2);
        \\  ab2.transfer(0);
        \\  if (td.decode(ab2) !== '' || td.decode(dv2) !== '') throw new Error('tr3');
        \\
        \\  // DataView in TextDecoderStream + throwing toString in TextEncoderStream
        \\  const tds = new TextDecoderStream();
        \\  const dw = tds.writable.getWriter();
        \\  const dv3 = new DataView(new Uint8Array([72, 105]).buffer);
        \\  await dw.write(dv3);
        \\  await dw.close();
        \\  const dr = tds.readable.getReader();
        \\  const r = await dr.read();
        \\  if (r.value !== 'Hi') throw new Error('tds_dv');
        \\
        \\  const tes = new TextEncoderStream();
        \\  const tw = tes.writable.getWriter();
        \\  await tw.write({ toString() { throw new Error('boom'); } }).catch(() => {});
        \\
        \\  // TextDecoderStream fatal: true on invalid UTF-8 write and close flush + bad chunk
        \\  const tdsFatal = new TextDecoderStream('utf-8', { fatal: true });
        \\  const fw = tdsFatal.writable.getWriter();
        \\  await fw.write('not-buffer').catch(() => {});
        \\  await fw.write(new Uint8Array([0xFF])).catch(() => {});
        \\  const tdsFatal2 = new TextDecoderStream('utf-8', { fatal: true });
        \\  const fw2 = tdsFatal2.writable.getWriter();
        \\  await fw2.write(new Uint8Array([0xC3]));
        \\  await fw2.close().catch(() => {});
        \\  new TextDecoder('windows-1252').decode(new Uint8Array([65, 66]));
        \\  try { new TextDecoder('utf-8', 123); } catch {}
        \\  try { Object.getOwnPropertyDescriptor(TextDecoder.prototype, 'encoding').get.call({}); } catch {}
        \\  const bigRes = te.encodeInto('a'.repeat(600), new Uint8Array(600));
        \\  if (bigRes.written !== 600) throw new Error('big');
        \\  const tesSur = new TextEncoderStream();
        \\  const tsw = tesSur.writable.getWriter();
        \\  await tsw.write('\uD83D');
        \\  await tsw.write('A\u00e9\uD83D\uDE00');
        \\  await tsw.close();
        \\  globalThis.__ok2 = true;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test2>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ok_val = c.getPropertyStr(ctx, global, "__ok2");
    defer c.freeValue(ctx, ok_val);
    try std.testing.expect(c.toBool(ctx, ok_val) == 1);

    // Exhaust ReadableStream and WritableStream limits for TextEncoderStream / TextDecoderStream
    const lim_js =
        \\(() => {
        \\  let rsList = [];
        \\  try { for (let i = 0; i < 1024; i++) rsList.push(new ReadableStream({})); } catch {}
        \\  let rHits = 0;
        \\  try { new TextEncoderStream(); } catch { rHits++; }
        \\  try { new TextDecoderStream(); } catch { rHits++; }
        \\  rsList = null;
        \\  return rHits;
        \\})()
    ;
    const l1 = c.eval(ctx, lim_js.ptr, lim_js.len, "<telim1>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, l1);
    try std.testing.expectEqual(@as(i32, 2), l1.u.int32);
    c.runGC(rt);

    const wlim_js =
        \\(() => {
        \\  let wsList = [];
        \\  try { for (let i = 0; i < 512; i++) wsList.push(new WritableStream({})); } catch {}
        \\  let wHits = 0;
        \\  try { new TextEncoderStream(); } catch { wHits++; }
        \\  try { new TextDecoderStream(); } catch { wHits++; }
        \\  wsList = null;
        \\  return wHits;
        \\})()
    ;
    const l2 = c.eval(ctx, wlim_js.ptr, wlim_js.len, "<telim2>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, l2);
    try std.testing.expectEqual(@as(i32, 2), l2.u.int32);
    c.runGC(rt);

    // ISO-2022-JP truncated escape sequences hit .escape_start and .escape finalize branches
    const iso_js =
        \\(() => {
        \\  const d1 = new TextDecoder('iso-2022-jp');
        \\  const s1 = d1.decode(new Uint8Array([0x1B, 0x24]));
        \\  const d2 = new TextDecoder('iso-2022-jp');
        \\  const s2 = d2.decode(new Uint8Array([0x1B, 0x24, 0x58]));
        \\  return s1.includes('\uFFFD') && s2.includes('\uFFFD');
        \\})()
    ;
    const ires = c.eval(ctx, iso_js.ptr, iso_js.len, "<iso-esc>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, ires);
    try std.testing.expect(c.isException(ires) == 0);
    try std.testing.expect(c.toBool(ctx, ires) == 1);
}

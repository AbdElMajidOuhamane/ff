const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_BINARY_BYTES: usize = 64 * 1024 * 1024;
const SCRATCH_RETAIN_MAX: usize = 16 * 1024;
const SIMD_WIDTH: usize = 16;
const Vec16 = @Vector(SIMD_WIDTH, u8);

const HEX_LOWER = "0123456789abcdef";

threadlocal var tls_bin_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_bin_scratch_in_use: bool = false;

fn acquireScratch() *std.ArrayList(u8) {
    assert(!tls_bin_scratch_in_use);
    tls_bin_scratch_in_use = true;
    tls_bin_scratch.clearRetainingCapacity();
    return &tls_bin_scratch;
}

fn releaseScratch(buf: *std.ArrayList(u8)) void {
    assert(buf == &tls_bin_scratch);
    assert(tls_bin_scratch_in_use);
    tls_bin_scratch_in_use = false;
    if (buf.capacity > SCRATCH_RETAIN_MAX) {
        buf.deinit(gpa);
        buf.* = .empty;
    } else {
        buf.clearRetainingCapacity();
    }
}

fn clearPendingException(ctx: ?*c.Context) void {
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
}

fn getUint8Slice(ctx: ?*c.Context, val: c.Value) ?[]const u8 {
    var len: usize = 0;
    if (c.getUint8Array(ctx, &len, val)) |ptr| {
        clearPendingException(ctx);
        return ptr[0..len];
    }
    clearPendingException(ctx);
    var byte_off: usize = 0;
    var byte_len: usize = 0;
    var bpe: usize = 0;
    const ab_val = c.getTypedArrayBuffer(ctx, val, &byte_off, &byte_len, &bpe);
    if (c.isException(ab_val) != 0) {
        clearPendingException(ctx);
        return null;
    }
    defer c.freeValue(ctx, ab_val);
    var total_len: usize = 0;
    const ptr = c.getArrayBuffer(ctx, &total_len, ab_val) orelse {
        clearPendingException(ctx);
        return null;
    };
    if (byte_off > total_len or byte_len > total_len - byte_off) return null;
    return ptr[byte_off..][0..byte_len];
}

/// SIMD-accelerated byte substring search.
pub fn indexOfBytesSimd(haystack: []const u8, needle: []const u8, start: usize) ?usize {
    if (needle.len == 0) return if (start <= haystack.len) start else null;
    if (start >= haystack.len or haystack.len - start < needle.len) return null;
    if (needle.len == 1) {
        return std.mem.indexOfScalarPos(u8, haystack, start, needle[0]);
    }

    const first_vec: Vec16 = @splat(needle[0]);
    const last_idx = needle.len - 1;
    const last_vec: Vec16 = @splat(needle[last_idx]);
    const limit = haystack.len - needle.len;

    var i = start;
    while (i + SIMD_WIDTH <= limit + 1) : (i += SIMD_WIDTH) {
        const c0: Vec16 = haystack[i..][0..SIMD_WIDTH].*;
        const c1: Vec16 = haystack[i + last_idx ..][0..SIMD_WIDTH].*;
        const eq = (c0 == first_vec) & (c1 == last_vec);
        var mask: u16 = @bitCast(eq);
        while (mask != 0) {
            const off: usize = @ctz(mask);
            const pos = i + off;
            if (std.mem.eql(u8, haystack[pos .. pos + needle.len], needle)) {
                return pos;
            }
            mask &= mask - 1;
        }
    }

    while (i <= limit) : (i += 1) {
        if (haystack[i] == needle[0] and std.mem.eql(u8, haystack[i .. i + needle.len], needle)) {
            return i;
        }
    }
    return null;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

// ── JS Callbacks ────────────────────────────────────────────────────────────

fn uint8ToBase64(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const bytes = getUint8Slice(ctx, this_val) orelse {
        return c.throwTypeError(ctx, "toBase64 requires a TypedArray");
    };
    if (bytes.len == 0) return c.newStringLen(ctx, "", 0);
    if (bytes.len > MAX_BINARY_BYTES) return c.throwRangeError(ctx, "toBase64 input exceeds 64 MiB");

    const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const scratch = acquireScratch();
    defer releaseScratch(scratch);
    scratch.resize(gpa, enc_len) catch return c.throwOutOfMemory(ctx);

    const encoded = std.base64.standard.Encoder.encode(scratch.items, bytes);
    return c.newStringLen(ctx, encoded.ptr, encoded.len);
}

fn uint8FromBase64(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "Uint8Array.fromBase64 requires a string");
    }
    var slen: usize = 0;
    const cstr = c.toCStringLen(ctx, &slen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    const src = cstr[0..slen];
    if (src.len == 0) return c.newUint8ArrayCopy(ctx, "", 0);
    if (src.len > MAX_BINARY_BYTES) return c.throwRangeError(ctx, "fromBase64 input exceeds 64 MiB");

    const dec_max = std.base64.standard.Decoder.calcSizeForSlice(src) catch {
        return c.throwSyntaxError(ctx, "Uint8Array.fromBase64: invalid base64 string");
    };
    const scratch = acquireScratch();
    defer releaseScratch(scratch);
    scratch.resize(gpa, dec_max) catch return c.throwOutOfMemory(ctx);

    std.base64.standard.Decoder.decode(scratch.items, src) catch {
        return c.throwSyntaxError(ctx, "Uint8Array.fromBase64: invalid base64 string");
    };
    return c.newUint8ArrayCopy(ctx, scratch.items.ptr, dec_max);
}

fn uint8ToHex(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const bytes = getUint8Slice(ctx, this_val) orelse {
        return c.throwTypeError(ctx, "toHex requires a TypedArray");
    };
    if (bytes.len == 0) return c.newStringLen(ctx, "", 0);
    if (bytes.len > MAX_BINARY_BYTES / 2) return c.throwRangeError(ctx, "toHex input too large");

    const scratch = acquireScratch();
    defer releaseScratch(scratch);
    scratch.resize(gpa, bytes.len * 2) catch return c.throwOutOfMemory(ctx);

    for (bytes, 0..) |b, i| {
        scratch.items[i * 2] = HEX_LOWER[b >> 4];
        scratch.items[i * 2 + 1] = HEX_LOWER[b & 0x0f];
    }
    return c.newStringLen(ctx, scratch.items.ptr, scratch.items.len);
}

fn uint8FromHex(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "Uint8Array.fromHex requires a string");
    }
    var slen: usize = 0;
    const cstr = c.toCStringLen(ctx, &slen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    const src = cstr[0..slen];
    if ((src.len & 1) != 0) {
        return c.throwSyntaxError(ctx, "Uint8Array.fromHex: odd hex string length");
    }
    if (src.len == 0) return c.newUint8ArrayCopy(ctx, "", 0);
    if (src.len > MAX_BINARY_BYTES) return c.throwRangeError(ctx, "fromHex input too large");

    const out_len = src.len / 2;
    const scratch = acquireScratch();
    defer releaseScratch(scratch);
    scratch.resize(gpa, out_len) catch return c.throwOutOfMemory(ctx);

    var i: usize = 0;
    while (i < out_len) : (i += 1) {
        const hi = hexNibble(src[i * 2]) orelse return c.throwSyntaxError(ctx, "Uint8Array.fromHex: invalid hex char");
        const lo = hexNibble(src[i * 2 + 1]) orelse return c.throwSyntaxError(ctx, "Uint8Array.fromHex: invalid hex char");
        scratch.items[i] = (hi << 4) | lo;
    }
    return c.newUint8ArrayCopy(ctx, scratch.items.ptr, out_len);
}

fn uint8Concat(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isArray(ctx, argv[0]) == 0) {
        return c.throwTypeError(ctx, "Uint8Array.concat requires an array of Uint8Arrays");
    }
    const len_val = c.getPropertyStr(ctx, argv[0], "length");
    if (c.isException(len_val) != 0) return c.JS_EXCEPTION;
    defer c.freeValue(ctx, len_val);
    var count: u32 = 0;
    if (c.toUint32(ctx, &count, len_val) < 0) return c.JS_EXCEPTION;

    const use_tls = !tls_bin_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const scratch = if (use_tls) acquireScratch() else &local_buf;
    defer if (use_tls) releaseScratch(scratch) else local_buf.deinit(gpa);

    var idx: u32 = 0;
    while (idx < count) : (idx += 1) {
        const item = c.getPropertyUint32(ctx, argv[0], idx);
        if (c.isException(item) != 0) return c.JS_EXCEPTION;
        defer c.freeValue(ctx, item);
        const slice = getUint8Slice(ctx, item) orelse {
            return c.throwTypeError(ctx, "Uint8Array.concat: element is not a TypedArray");
        };
        if (scratch.items.len + slice.len > MAX_BINARY_BYTES) {
            return c.throwRangeError(ctx, "Uint8Array.concat exceeds 64 MiB limit");
        }
        scratch.appendSlice(gpa, slice) catch return c.throwOutOfMemory(ctx);
    }

    return c.newUint8ArrayCopy(ctx, scratch.items.ptr, scratch.items.len);
}

fn uint8IndexOfBytes(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (getUint8Slice(ctx, this_val) == null) {
        return c.throwTypeError(ctx, "indexOfBytes requires a TypedArray");
    }
    if (argc < 1) return c.newInt32(ctx, -1);

    // Coerce needle (if not a TypedArray) and start offset BEFORE holding
    // raw borrowed slices so toString()/valueOf() cannot detach them.
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);
    const needle_is_ta = getUint8Slice(ctx, argv[0]) != null;
    if (!needle_is_ta) {
        var slen: usize = 0;
        const cstr = c.toCStringLen(ctx, &slen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, cstr);
        owned = gpa.dupe(u8, cstr[0..slen]) catch return c.throwOutOfMemory(ctx);
    }

    var start: usize = 0;
    if (argc > 1) {
        var off: i64 = 0;
        if (c.toInt64(ctx, &off, argv[1]) != 0) return c.JS_EXCEPTION;
        if (off > 0) start = @intCast(off);
    }

    // Re-acquire borrowed slices after all JS coercions have finished.
    const haystack = getUint8Slice(ctx, this_val) orelse "";
    const needle = if (owned) |o| o else (getUint8Slice(ctx, argv[0]) orelse "");
    const found = indexOfBytesSimd(haystack, needle, start) orelse return c.newInt32(ctx, -1);
    return c.newInt64(ctx, @intCast(found));
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const ctor = c.getPropertyStr(ctx, global, "Uint8Array");
    if (c.isUndefined(ctor) != 0) {
        c.freeValue(ctx, ctor);
        return;
    }
    defer c.freeValue(ctx, ctor);

    _ = c.definePropertyValueStr(ctx, ctor, "fromBase64", c.newCFunction(ctx, uint8FromBase64, "fromBase64", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ctor, "fromHex", c.newCFunction(ctx, uint8FromHex, "fromHex", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, ctor, "concat", c.newCFunction(ctx, uint8Concat, "concat", 1), c.PROP_C_W_E);

    const proto = c.getPropertyStr(ctx, ctor, "prototype");
    if (c.isObject(proto) != 0) {
        _ = c.definePropertyValueStr(ctx, proto, "toBase64", c.newCFunction(ctx, uint8ToBase64, "toBase64", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, proto, "toHex", c.newCFunction(ctx, uint8ToHex, "toHex", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, proto, "indexOfBytes", c.newCFunction(ctx, uint8IndexOfBytes, "indexOfBytes", 2), c.PROP_C_W_E);
    }
    c.freeValue(ctx, proto);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "binary_native: SIMD indexOfBytes, base64, hex, concat" {
    const hay = "0123456789abcdef_NEEDLE_ghijklmnopqrstuvwxyz";
    try std.testing.expectEqual(@as(?usize, 17), indexOfBytesSimd(hay, "NEEDLE", 0));
    try std.testing.expectEqual(@as(?usize, null), indexOfBytesSimd(hay, "NEEDLE", 18));
    try std.testing.expectEqual(@as(?usize, null), indexOfBytesSimd(hay, "MISSING", 0));

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\const a = Uint8Array.fromHex('48656c6c6f');
        \\const b = Uint8Array.fromBase64(a.toBase64());
        \\const c = Uint8Array.concat([a, new Uint8Array([33]), b]);
        \\c.toHex() + ':' + c.indexOfBytes(new Uint8Array([33, 0x48]));
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("48656c6c6f2148656c6c6f:5", std.mem.span(s));
}

test "binary_native: SIMD alignments 0..48 and error paths" {
    var hay_buf: [64]u8 = undefined;
    for (0..48) |len| {
        @memset(hay_buf[0..len], 'a');
        if (len >= 3) {
            hay_buf[len - 3] = 'X';
            hay_buf[len - 2] = 'Y';
            hay_buf[len - 1] = 'Z';
            try std.testing.expectEqual(@as(?usize, len - 3), indexOfBytesSimd(hay_buf[0..len], "XYZ", 0));
        }
        try std.testing.expectEqual(@as(?usize, 0), indexOfBytesSimd(hay_buf[0..len], "", 0));
    }

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\let errHex = false, errOdd = false, errB64 = false;
        \\try { Uint8Array.fromHex('zz'); } catch (e) { errHex = true; }
        \\try { Uint8Array.fromHex('abc'); } catch (e) { errOdd = true; }
        \\try { Uint8Array.fromBase64('!!!'); } catch (e) { errB64 = true; }
        \\const a = Uint8Array.fromHex('deadbeef');
        \\const b = Uint8Array.fromBase64('AQID');
        \\const j = Uint8Array.concat([a, b]);
        \\const idx = j.indexOfBytes(new Uint8Array([0xbe, 0xef]));
        \\const sidx = Uint8Array.fromHex('616263').indexOfBytes('bc');
        \\const e0 = new Uint8Array(0);
        \\const empty = Uint8Array.concat([]);
        \\let invErrs = 0;
        \\for (const fn_ of [
        \\  () => Uint8Array.fromBase64(123),
        \\  () => Uint8Array.fromHex(123),
        \\  () => Uint8Array.concat(123),
        \\  () => Uint8Array.concat([123]),
        \\  () => Uint8Array.prototype.toBase64.call({}),
        \\  () => Uint8Array.prototype.toHex.call({}),
        \\  () => Uint8Array.prototype.indexOfBytes.call({}),
        \\]) { try { fn_(); } catch (e) { invErrs++; } }
        \\const noNeedle = a.indexOfBytes();
        \\const fromIdx = j.indexOfBytes('be', 3);
        \\const u16Hex = Uint8Array.prototype.toHex.call(new Uint16Array([0x0102]));
        \\const upperHex = Uint8Array.fromHex('DEADBEEF');
        \\const bigU8 = new Uint8Array(3000);
        \\bigU8.fill(0xab);
        \\const bigHex = Uint8Array.fromHex(bigU8.toHex());
        \\const bigB64 = Uint8Array.fromBase64(bigU8.toBase64());
        \\const bigCat = Uint8Array.concat([bigHex, bigB64]);
        \\let errB64Char = false, errCatLim = false;
        \\try { Uint8Array.fromBase64('!!!!'); } catch (e) { errB64Char = true; }
        \\try { const c33 = new Uint8Array(33 * 1024 * 1024); Uint8Array.concat([c33, c33]); } catch (e) { errCatLim = true; }
        \\if (!errB64Char || !errCatLim) throw new Error('b64_cat');
        \\`${errHex}:${errOdd}:${errB64}:${empty.length}:${a.toHex()}:${b.toBase64()}:${j.length}:${idx}:${sidx}:${e0.toHex()}:${e0.toBase64()}:${Uint8Array.fromHex('').length}:${Uint8Array.fromBase64('').length}:${invErrs}:${noNeedle}:${fromIdx}:${u16Hex.length}:${upperHex.length}:${bigCat.length}`;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("true:true:true:0:deadbeef:AQID:7:2:1:::0:0:7:-1:-1:4:4:6000", std.mem.span(s));
}

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

// ── Fixed Bounds (TigerStyle) ───────────────────────────────────────────────
pub const MAX_DEPTH: u32 = 512;
pub const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_CONTAINER_LEN: u32 = 1_000_000;
pub const SCRATCH_RETAIN_MAX: usize = 16 * 1024;

const SIMD_WIDTH: usize = 16;
const Vec16 = @Vector(SIMD_WIDTH, u8);

const HEX_LOWER = "0123456789abcdef";

// 2-digit lookup table for fast integer formatting (200 bytes, fits in 4 cache lines).
const DIGIT_PAIRS: [200]u8 = blk: {
    var table: [200]u8 = undefined;
    for (0..100) |i| {
        table[i * 2] = @intCast('0' + (i / 10));
        table[i * 2 + 1] = @intCast('0' + (i % 10));
    }
    break :blk table;
};

// Thread-local reusable scratch buffers for JSON.stringify/parse so repeated
// non-reentrant calls perform zero Zig heap allocations while capping retained
// idle RSS at 16 KiB. Reentrant calls fall back to a stack-local buffer.
threadlocal var tls_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_scratch_in_use: bool = false;
threadlocal var tls_parse_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_parse_scratch_in_use: bool = false;

fn acquireTlsScratch() *std.ArrayList(u8) {
    assert(!tls_scratch_in_use);
    tls_scratch_in_use = true;
    tls_scratch.clearRetainingCapacity();
    return &tls_scratch;
}

fn releaseTlsScratch(buf: *std.ArrayList(u8)) void {
    assert(buf == &tls_scratch);
    assert(tls_scratch_in_use);
    tls_scratch_in_use = false;
    if (buf.capacity > SCRATCH_RETAIN_MAX) {
        buf.deinit(gpa);
        buf.* = .empty;
    } else {
        buf.clearRetainingCapacity();
    }
}

fn acquireParseScratch() *std.ArrayList(u8) {
    assert(!tls_parse_scratch_in_use);
    tls_parse_scratch_in_use = true;
    tls_parse_scratch.clearRetainingCapacity();
    return &tls_parse_scratch;
}

fn releaseParseScratch(buf: *std.ArrayList(u8)) void {
    assert(buf == &tls_parse_scratch);
    assert(tls_parse_scratch_in_use);
    tls_parse_scratch_in_use = false;
    if (buf.capacity > SCRATCH_RETAIN_MAX) {
        buf.deinit(gpa);
        buf.* = .empty;
    } else {
        buf.clearRetainingCapacity();
    }
}

pub const StringifyOutcome = enum {
    written,
    omitted,
};

pub const StringifyError = error{
    OutOfMemory,
    JsException,
    OutputTooLarge,
    DepthExceeded,
};

pub const Serializer = struct {
    ctx: ?*c.Context,
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    depth: u32 = 0,
    ancestors: [MAX_DEPTH]?*anyopaque = @splat(null),

    comptime {
        assert(@sizeOf(Serializer) <= 4096 + 64);
        assert(@alignOf(Serializer) >= @alignOf(usize));
    }
};

/// Serialize a QuickJS `Value` directly into `out` (appending bytes).
/// Returns `.omitted` for top-level `undefined`, functions, and symbols.
/// Throws a JS exception and returns `error.JsException` on circular refs,
/// BigInt, or excessive nesting.
pub fn stringifyInto(
    ctx: ?*c.Context,
    val: c.Value,
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
) StringifyError!StringifyOutcome {
    assert(ctx != null);
    const start_len = out.items.len;
    var ser = Serializer{
        .ctx = ctx,
        .out = out,
        .alloc = alloc,
    };
    const outcome = try serializeValue(&ser, val);
    assert(out.items.len >= start_len);
    assert(out.items.len <= MAX_OUTPUT_BYTES);
    return outcome;
}

fn appendChecked(ser: *Serializer, bytes: []const u8) StringifyError!void {
    if (bytes.len > MAX_OUTPUT_BYTES or ser.out.items.len > MAX_OUTPUT_BYTES - bytes.len) {
        _ = c.throwRangeError(ser.ctx, "JSON.stringify output exceeds maximum size");
        return error.OutputTooLarge;
    }
    try ser.out.appendSlice(ser.alloc, bytes);
}

fn appendByteChecked(ser: *Serializer, byte: u8) StringifyError!void {
    if (ser.out.items.len >= MAX_OUTPUT_BYTES) {
        _ = c.throwRangeError(ser.ctx, "JSON.stringify output exceeds maximum size");
        return error.OutputTooLarge;
    }
    try ser.out.append(ser.alloc, byte);
}

fn serializeValue(ser: *Serializer, raw_val: c.Value) StringifyError!StringifyOutcome {
    var val = raw_val;
    var owned_tojson: ?c.Value = null;
    defer if (owned_tojson) |ov| c.freeValue(ser.ctx, ov);

    // Spec: if value is an object (or BigInt) with a callable `toJSON`, call it first.
    if (val.tag == c.TAG_OBJECT) {
        const to_json = c.getPropertyStr(ser.ctx, val, "toJSON");
        if (c.isException(to_json) != 0) return error.JsException;
        defer c.freeValue(ser.ctx, to_json);
        if (c.isFunction(ser.ctx, to_json) != 0) {
            var empty_key = c.newStringLen(ser.ctx, "", 0);
            defer c.freeValue(ser.ctx, empty_key);
            const replaced = c.call(ser.ctx, to_json, val, 1, &empty_key);
            if (c.isException(replaced) != 0) return error.JsException;
            owned_tojson = replaced;
            val = replaced;
        }
    }

    switch (val.tag) {
        c.TAG_NULL => {
            try appendChecked(ser, "null");
            return .written;
        },
        c.TAG_BOOL => {
            try appendChecked(ser, if (val.u.int32 != 0) "true" else "false");
            return .written;
        },
        c.TAG_INT => {
            try writeI32(ser, val.u.int32);
            return .written;
        },
        c.TAG_FLOAT64 => {
            try writeF64(ser, val.u.float64);
            return .written;
        },
        c.TAG_STRING, c.TAG_STRING_ROPE => {
            var len: usize = 0;
            const cstr = c.toCStringLen(ser.ctx, &len, val) orelse return error.JsException;
            defer c.freeCString(ser.ctx, cstr);
            try writeJsonString(ser, cstr[0..len]);
            return .written;
        },
        c.TAG_UNDEFINED, c.TAG_SYMBOL => {
            return .omitted;
        },
        c.TAG_BIG_INT, c.TAG_SHORT_BIG_INT => {
            _ = c.throwTypeError(ser.ctx, "Do not know how to serialize a BigInt");
            return error.JsException;
        },
        c.TAG_OBJECT => {
            if (c.isFunction(ser.ctx, val) != 0) {
                return .omitted;
            }
            if (ser.depth >= MAX_DEPTH) {
                _ = c.throwRangeError(ser.ctx, "JSON.stringify maximum nesting depth exceeded");
                return error.DepthExceeded;
            }
            const ptr = val.u.ptr;
            for (ser.ancestors[0..ser.depth]) |anc| {
                if (anc == ptr) {
                    _ = c.throwTypeError(ser.ctx, "Converting circular structure to JSON");
                    return error.JsException;
                }
            }
            ser.ancestors[ser.depth] = ptr;
            ser.depth += 1;
            defer {
                ser.depth -= 1;
                ser.ancestors[ser.depth] = null;
            }

            if (c.isArray(ser.ctx, val) != 0) {
                try serializeArray(ser, val);
                return .written;
            }

            // Plain JS objects (JS_CLASS_OBJECT == 1) use the fast property-enum path.
            // Boxed primitives (Number/String/Boolean) or Proxy delegate to QuickJS.
            if (c.getClassID(val) != 1) {
                const fallback = c.jsonStringify(ser.ctx, val, c.JS_UNDEFINED, c.JS_UNDEFINED);
                if (c.isException(fallback) != 0) return error.JsException;
                defer c.freeValue(ser.ctx, fallback);
                if (c.isUndefined(fallback) != 0) return .omitted;
                var flen: usize = 0;
                const fcstr = c.toCStringLen(ser.ctx, &flen, fallback) orelse return error.JsException;
                defer c.freeCString(ser.ctx, fcstr);
                try appendChecked(ser, fcstr[0..flen]);
                return .written;
            }

            try serializeObject(ser, val);
            return .written;
        },
        else => return .omitted,
    }
}

fn serializeArray(ser: *Serializer, arr: c.Value) StringifyError!void {
    const len_val = c.getPropertyStr(ser.ctx, arr, "length");
    if (c.isException(len_val) != 0) return error.JsException;
    defer c.freeValue(ser.ctx, len_val);

    var arr_len: u32 = 0;
    if (c.toUint32(ser.ctx, &arr_len, len_val) < 0) return error.JsException;
    if (arr_len > MAX_CONTAINER_LEN) {
        _ = c.throwRangeError(ser.ctx, "JSON.stringify array exceeds maximum length");
        return error.OutputTooLarge;
    }

    try appendByteChecked(ser, '[');
    var idx: u32 = 0;
    while (idx < arr_len) : (idx += 1) {
        if (idx > 0) try appendByteChecked(ser, ',');
        const elem = c.getPropertyUint32(ser.ctx, arr, idx);
        if (c.isException(elem) != 0) return error.JsException;
        defer c.freeValue(ser.ctx, elem);
        const outcome = try serializeValue(ser, elem);
        if (outcome == .omitted) {
            try appendChecked(ser, "null");
        }
    }
    try appendByteChecked(ser, ']');
}

fn serializeObject(ser: *Serializer, obj: c.Value) StringifyError!void {
    var ptab: [*c]c.PropertyEnum = null;
    var plen: u32 = 0;
    if (c.getOwnPropertyNames(ser.ctx, &ptab, &plen, obj, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) < 0) {
        return error.JsException;
    }
    defer if (ptab != null) c.freePropertyEnum(ser.ctx, ptab, plen);

    if (plen > MAX_CONTAINER_LEN) {
        _ = c.throwRangeError(ser.ctx, "JSON.stringify object exceeds maximum property count");
        return error.OutputTooLarge;
    }

    try appendByteChecked(ser, '{');
    var first = true;
    var i: u32 = 0;
    while (i < plen) : (i += 1) {
        const atom = ptab[i].atom;
        const prop_val = c.getProperty(ser.ctx, obj, atom);
        if (c.isException(prop_val) != 0) return error.JsException;
        defer c.freeValue(ser.ctx, prop_val);

        // Quick-skip unboxed undefined/symbol/function before emitting key.
        if (prop_val.tag == c.TAG_UNDEFINED or prop_val.tag == c.TAG_SYMBOL) continue;
        if (prop_val.tag == c.TAG_OBJECT and c.isFunction(ser.ctx, prop_val) != 0) continue;

        const saved_len = ser.out.items.len;
        if (!first) try appendByteChecked(ser, ',');

        var klen: usize = 0;
        const kcstr = c.atomToCStringLen(ser.ctx, &klen, atom) orelse return error.JsException;
        defer c.freeCString(ser.ctx, kcstr);
        try writeJsonString(ser, kcstr[0..klen]);
        try appendByteChecked(ser, ':');

        const outcome = try serializeValue(ser, prop_val);
        if (outcome == .omitted) {
            // Rewind key + ':' + comma if `toJSON()` returned undefined/function.
            ser.out.items.len = saved_len;
            continue;
        }
        first = false;
    }
    try appendByteChecked(ser, '}');
}

fn writeI32(ser: *Serializer, val: i32) StringifyError!void {
    var buf: [16]u8 = undefined;
    var pos: usize = buf.len;
    const negative = val < 0;
    var u: u32 = if (negative) @intCast(-@as(i64, val)) else @intCast(val);

    while (u >= 100) {
        const q = u / 100;
        const r = (u % 100) * 2;
        u = q;
        pos -= 2;
        buf[pos] = DIGIT_PAIRS[r];
        buf[pos + 1] = DIGIT_PAIRS[r + 1];
    }
    if (u >= 10) {
        const r = u * 2;
        pos -= 2;
        buf[pos] = DIGIT_PAIRS[r];
        buf[pos + 1] = DIGIT_PAIRS[r + 1];
    } else {
        pos -= 1;
        buf[pos] = @intCast('0' + u);
    }
    if (negative) {
        pos -= 1;
        buf[pos] = '-';
    }
    assert(pos < buf.len);
    try appendChecked(ser, buf[pos..]);
}

fn writeF64(ser: *Serializer, val: f64) StringifyError!void {
    if (!std.math.isFinite(val)) {
        try appendChecked(ser, "null");
        return;
    }
    if (val == 0.0) {
        // Both +0.0 and -0.0 serialize as "0" in JSON.
        try appendByteChecked(ser, '0');
        return;
    }
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{val}) catch unreachable;
    try appendChecked(ser, s);
}

/// SIMD-accelerated JSON string writer (`"` + escaped UTF-8 + `"`).
pub fn writeJsonString(ser: *Serializer, s: []const u8) StringifyError!void {
    // Upper bound on escaped size: 6x per byte + 2 quotes. Check before hot loop.
    if (s.len > (MAX_OUTPUT_BYTES - ser.out.items.len) / 6) {
        // Check exact worst case only if near limit; still cap at MAX_OUTPUT_BYTES.
        if (ser.out.items.len + 2 > MAX_OUTPUT_BYTES) return error.OutputTooLarge;
    }
    try appendByteChecked(ser, '"');

    const vec_ctrl: Vec16 = @splat(0x20);
    const vec_quote: Vec16 = @splat('"');
    const vec_slash: Vec16 = @splat('\\');

    var i: usize = 0;
    while (i + SIMD_WIDTH <= s.len) {
        const chunk: Vec16 = s[i..][0..SIMD_WIDTH].*;
        const mask_vec = (chunk < vec_ctrl) | (chunk == vec_quote) | (chunk == vec_slash);
        const mask: u16 = @bitCast(mask_vec);
        if (mask == 0) {
            try appendChecked(ser, s[i .. i + SIMD_WIDTH]);
            i += SIMD_WIDTH;
            continue;
        }
        const safe_len: usize = @ctz(mask);
        if (safe_len > 0) {
            try appendChecked(ser, s[i .. i + safe_len]);
            i += safe_len;
        }
        try writeEscapedByte(ser, s[i]);
        i += 1;
    }

    // Scalar tail.
    var plain_start = i;
    while (i < s.len) : (i += 1) {
        const b = s[i];
        if (b < 0x20 or b == '"' or b == '\\') {
            if (i > plain_start) {
                try appendChecked(ser, s[plain_start..i]);
            }
            try writeEscapedByte(ser, b);
            plain_start = i + 1;
        }
    }
    if (s.len > plain_start) {
        try appendChecked(ser, s[plain_start..s.len]);
    }
    try appendByteChecked(ser, '"');
}

fn writeEscapedByte(ser: *Serializer, b: u8) StringifyError!void {
    assert(b < 0x20 or b == '"' or b == '\\');
    switch (b) {
        '"' => try appendChecked(ser, "\\\""),
        '\\' => try appendChecked(ser, "\\\\"),
        '\x08' => try appendChecked(ser, "\\b"),
        '\x0c' => try appendChecked(ser, "\\f"),
        '\n' => try appendChecked(ser, "\\n"),
        '\r' => try appendChecked(ser, "\\r"),
        '\t' => try appendChecked(ser, "\\t"),
        else => {
            const esc = [6]u8{
                '\\',
                'u',
                '0',
                '0',
                HEX_LOWER[(b >> 4) & 0x0f],
                HEX_LOWER[b & 0x0f],
            };
            try appendChecked(ser, &esc);
        },
    }
}

// ── SIMD JSON Parser ────────────────────────────────────────────────────────

pub const Parser = struct {
    ctx: ?*c.Context,
    input: []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    str_buf: *std.ArrayList(u8),

    comptime {
        assert(@sizeOf(Parser) <= 48);
        assert(@alignOf(Parser) >= @alignOf(usize));
    }

    fn deinit(self: *Parser) void {
        releaseParseScratch(self.str_buf);
    }
};

/// Parse a JSON UTF-8 slice directly into a QuickJS `Value`.
/// On syntax/depth error, throws the appropriate JS error (`SyntaxError` or
/// `RangeError`) on `ctx` and returns `c.JS_EXCEPTION`.
pub fn parseSlice(ctx: ?*c.Context, input: []const u8) c.Value {
    assert(ctx != null);
    const use_tls = !tls_parse_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const scratch = if (use_tls) acquireParseScratch() else &local_buf;
    defer if (use_tls) releaseParseScratch(scratch) else local_buf.deinit(gpa);

    var p = Parser{
        .ctx = ctx,
        .input = input,
        .str_buf = scratch,
    };

    skipWhitespace(&p);
    if (p.pos >= p.input.len) {
        return c.throwSyntaxError(ctx, "JSON.parse: unexpected end of input");
    }

    const val = parseValue(&p) orelse return c.JS_EXCEPTION;
    skipWhitespace(&p);
    if (p.pos != p.input.len) {
        c.freeValue(ctx, val);
        return c.throwSyntaxError(ctx, "JSON.parse: unexpected trailing character");
    }
    assert(p.depth == 0);
    return val;
}

fn skipWhitespace(p: *Parser) void {
    while (p.pos < p.input.len) {
        switch (p.input[p.pos]) {
            ' ', '\t', '\r', '\n' => p.pos += 1,
            else => break,
        }
    }
}

fn parseValue(p: *Parser) ?c.Value {
    skipWhitespace(p);
    if (p.pos >= p.input.len) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: unexpected end of input");
        return null;
    }

    const ch = p.input[p.pos];
    return switch (ch) {
        '"' => parseStringValue(p),
        '{' => parseObject(p),
        '[' => parseArray(p),
        't' => parseLiteral(p, "true", c.JS_TRUE),
        'f' => parseLiteral(p, "false", c.JS_FALSE),
        'n' => parseLiteral(p, "null", c.JS_NULL),
        '-', '0'...'9' => parseNumber(p),
        else => {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: unexpected token");
            return null;
        },
    };
}

fn parseLiteral(p: *Parser, comptime lit: []const u8, val: c.Value) ?c.Value {
    if (p.pos + lit.len > p.input.len or !std.mem.eql(u8, p.input[p.pos .. p.pos + lit.len], lit)) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid literal");
        return null;
    }
    p.pos += lit.len;
    return val;
}

/// Scan a JSON string starting at `"` using SIMD `@Vector(16, u8)`.
/// Returns either a zero-copy slice into `p.input` (when no escapes) or
/// a slice into `p.str_buf.items` (when unescaped).
fn parseStringSlice(p: *Parser) ?[]const u8 {
    assert(p.pos < p.input.len);
    assert(p.input[p.pos] == '"');
    p.pos += 1;
    const start = p.pos;

    const vec_ctrl: Vec16 = @splat(0x20);
    const vec_quote: Vec16 = @splat('"');
    const vec_slash: Vec16 = @splat('\\');

    // Fast scan until we hit `"`, `\`, or an unescaped control byte (< 0x20).
    while (p.pos + SIMD_WIDTH <= p.input.len) {
        const chunk: Vec16 = p.input[p.pos..][0..SIMD_WIDTH].*;
        const mask_vec = (chunk < vec_ctrl) | (chunk == vec_quote) | (chunk == vec_slash);
        const mask: u16 = @bitCast(mask_vec);
        if (mask == 0) {
            p.pos += SIMD_WIDTH;
            continue;
        }
        p.pos += @ctz(mask);
        break;
    }
    if (p.pos + SIMD_WIDTH > p.input.len) {
        while (p.pos < p.input.len) : (p.pos += 1) {
            const b = p.input[p.pos];
            if (b == '"' or b == '\\' or b < 0x20) break;
        }
    }

    if (p.pos >= p.input.len) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: unterminated string");
        return null;
    }

    if (p.input[p.pos] == '"') {
        const slice = p.input[start..p.pos];
        p.pos += 1;
        return slice;
    }
    if (p.input[p.pos] < 0x20) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: unescaped control character in string");
        return null;
    }

    // Slow path: string contains escape sequences. Seed `p.str_buf` with the
    // clean prefix we already scanned.
    p.str_buf.clearRetainingCapacity();
    p.str_buf.appendSlice(gpa, p.input[start..p.pos]) catch {
        _ = c.throwOutOfMemory(p.ctx);
        return null;
    };

    while (p.pos < p.input.len) {
        const run_start = p.pos;
        while (p.pos + SIMD_WIDTH <= p.input.len) {
            const chunk: Vec16 = p.input[p.pos..][0..SIMD_WIDTH].*;
            const mask_vec = (chunk < vec_ctrl) | (chunk == vec_quote) | (chunk == vec_slash);
            const mask: u16 = @bitCast(mask_vec);
            if (mask == 0) {
                p.pos += SIMD_WIDTH;
                continue;
            }
            p.pos += @ctz(mask);
            break;
        }
        if (p.pos + SIMD_WIDTH > p.input.len) {
            while (p.pos < p.input.len) : (p.pos += 1) {
                const ch = p.input[p.pos];
                if (ch == '"' or ch == '\\' or ch < 0x20) break;
            }
        }
        if (p.pos > run_start) {
            p.str_buf.appendSlice(gpa, p.input[run_start..p.pos]) catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            };
        }
        if (p.pos >= p.input.len) break;

        const b = p.input[p.pos];
        if (b == '"') {
            p.pos += 1;
            return p.str_buf.items;
        }
        if (b < 0x20) {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: unescaped control character in string");
            return null;
        }
        assert(b == '\\');

        // Escape sequence.
        p.pos += 1;
        if (p.pos >= p.input.len) {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: unterminated escape");
            return null;
        }
        const esc = p.input[p.pos];
        p.pos += 1;
        switch (esc) {
            '"', '\\', '/' => p.str_buf.append(gpa, esc) catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            'b' => p.str_buf.append(gpa, '\x08') catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            'f' => p.str_buf.append(gpa, '\x0c') catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            'n' => p.str_buf.append(gpa, '\n') catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            'r' => p.str_buf.append(gpa, '\r') catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            't' => p.str_buf.append(gpa, '\t') catch {
                _ = c.throwOutOfMemory(p.ctx);
                return null;
            },
            'u' => {
                const cp = parseUnicodeEscape(p) orelse return null;
                var utf8_buf: [4]u8 = undefined;
                const ulen = std.unicode.utf8Encode(cp, &utf8_buf) catch {
                    _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid unicode codepoint");
                    return null;
                };
                p.str_buf.appendSlice(gpa, utf8_buf[0..ulen]) catch {
                    _ = c.throwOutOfMemory(p.ctx);
                    return null;
                };
            },
            else => {
                _ = c.throwSyntaxError(p.ctx, "JSON.parse: bad escape character");
                return null;
            },
        }
    }

    _ = c.throwSyntaxError(p.ctx, "JSON.parse: unterminated string");
    return null;
}

fn parseHex4(p: *Parser) ?u16 {
    if (p.pos + 4 > p.input.len) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: truncated unicode escape");
        return null;
    }
    var acc: u16 = 0;
    for (p.input[p.pos .. p.pos + 4]) |ch| {
        const nibble: u16 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => {
                _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid hex digit");
                return null;
            },
        };
        acc = (acc << 4) | nibble;
    }
    p.pos += 4;
    return acc;
}

fn parseUnicodeEscape(p: *Parser) ?u21 {
    const hi = parseHex4(p) orelse return null;
    if (hi >= 0xD800 and hi <= 0xDBFF) {
        // High surrogate: check for trailing low surrogate \uDC00..\uDFFF.
        if (p.pos + 6 <= p.input.len and p.input[p.pos] == '\\' and p.input[p.pos + 1] == 'u') {
            const saved = p.pos;
            p.pos += 2;
            if (parseHex4(p)) |lo| {
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    const combined: u21 = 0x10000 + ((@as(u21, hi - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                    return combined;
                }
            }
            p.pos = saved;
        }
        return 0xFFFD;
    }
    if (hi >= 0xDC00 and hi <= 0xDFFF) {
        return 0xFFFD;
    }
    return @intCast(hi);
}

fn parseStringValue(p: *Parser) ?c.Value {
    const s = parseStringSlice(p) orelse return null;
    const val = c.newStringLen(p.ctx, s.ptr, s.len);
    if (c.isException(val) != 0) return null;
    return val;
}

fn parseNumber(p: *Parser) ?c.Value {
    const start = p.pos;
    const negative = p.input[p.pos] == '-';
    if (negative) p.pos += 1;

    if (p.pos >= p.input.len) {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid number");
        return null;
    }

    var is_float = false;
    var int_acc: i64 = 0;
    var digit_count: usize = 0;

    if (p.input[p.pos] == '0') {
        p.pos += 1;
        digit_count = 1;
        if (p.pos < p.input.len and p.input[p.pos] >= '0' and p.input[p.pos] <= '9') {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: leading zero in number");
            return null;
        }
    } else if (p.input[p.pos] >= '1' and p.input[p.pos] <= '9') {
        while (p.pos < p.input.len and p.input[p.pos] >= '0' and p.input[p.pos] <= '9') : (p.pos += 1) {
            const d: i64 = p.input[p.pos] - '0';
            if (!is_float and digit_count < 18) {
                int_acc = int_acc * 10 + d;
            } else {
                is_float = true;
            }
            digit_count += 1;
        }
    } else {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid number");
        return null;
    }

    if (p.pos < p.input.len and p.input[p.pos] == '.') {
        is_float = true;
        p.pos += 1;
        if (p.pos >= p.input.len or p.input[p.pos] < '0' or p.input[p.pos] > '9') {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid fraction in number");
            return null;
        }
        while (p.pos < p.input.len and p.input[p.pos] >= '0' and p.input[p.pos] <= '9') : (p.pos += 1) {}
    }

    if (p.pos < p.input.len and (p.input[p.pos] == 'e' or p.input[p.pos] == 'E')) {
        is_float = true;
        p.pos += 1;
        if (p.pos < p.input.len and (p.input[p.pos] == '+' or p.input[p.pos] == '-')) {
            p.pos += 1;
        }
        if (p.pos >= p.input.len or p.input[p.pos] < '0' or p.input[p.pos] > '9') {
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid exponent in number");
            return null;
        }
        while (p.pos < p.input.len and p.input[p.pos] >= '0' and p.input[p.pos] <= '9') : (p.pos += 1) {}
    }

    if (!is_float) {
        if (negative and int_acc == 0) {
            // Preserve JS `-0` semantics.
            return c.newFloat64(p.ctx, -0.0);
        }
        const signed: i64 = if (negative) -int_acc else int_acc;
        if (signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32)) {
            return c.newInt32(p.ctx, @intCast(signed));
        }
    }

    const num_slice = p.input[start..p.pos];
    const f = std.fmt.parseFloat(f64, num_slice) catch {
        _ = c.throwSyntaxError(p.ctx, "JSON.parse: invalid number");
        return null;
    };
    return c.newFloat64(p.ctx, f);
}

fn parseArray(p: *Parser) ?c.Value {
    assert(p.pos < p.input.len);
    assert(p.input[p.pos] == '[');
    if (p.depth >= MAX_DEPTH) {
        _ = c.throwRangeError(p.ctx, "JSON.parse: maximum nesting depth exceeded");
        return null;
    }
    p.depth += 1;
    defer p.depth -= 1;

    p.pos += 1;
    const arr = c.newArray(p.ctx);
    if (c.isException(arr) != 0) return null;
    errdefer c.freeValue(p.ctx, arr);

    skipWhitespace(p);
    if (p.pos < p.input.len and p.input[p.pos] == ']') {
        p.pos += 1;
        return arr;
    }

    var idx: u32 = 0;
    while (idx <= MAX_CONTAINER_LEN) {
        if (idx >= MAX_CONTAINER_LEN) {
            c.freeValue(p.ctx, arr);
            _ = c.throwRangeError(p.ctx, "JSON.parse: array exceeds maximum length");
            return null;
        }
        const elem = parseValue(p) orelse {
            c.freeValue(p.ctx, arr);
            return null;
        };
        if (c.definePropertyValueUint32(p.ctx, arr, idx, elem, c.PROP_C_W_E) < 0) {
            c.freeValue(p.ctx, arr);
            return null;
        }
        idx += 1;

        skipWhitespace(p);
        if (p.pos >= p.input.len) {
            c.freeValue(p.ctx, arr);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: unterminated array");
            return null;
        }
        if (p.input[p.pos] == ']') {
            p.pos += 1;
            return arr;
        }
        if (p.input[p.pos] != ',') {
            c.freeValue(p.ctx, arr);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: expected ',' or ']' in array");
            return null;
        }
        p.pos += 1;
    }
    unreachable;
}

fn parseObject(p: *Parser) ?c.Value {
    assert(p.pos < p.input.len);
    assert(p.input[p.pos] == '{');
    if (p.depth >= MAX_DEPTH) {
        _ = c.throwRangeError(p.ctx, "JSON.parse: maximum nesting depth exceeded");
        return null;
    }
    p.depth += 1;
    defer p.depth -= 1;

    p.pos += 1;
    const obj = c.newObject(p.ctx);
    if (c.isException(obj) != 0) return null;

    skipWhitespace(p);
    if (p.pos < p.input.len and p.input[p.pos] == '}') {
        p.pos += 1;
        return obj;
    }

    var count: u32 = 0;
    while (count <= MAX_CONTAINER_LEN) {
        if (count >= MAX_CONTAINER_LEN) {
            c.freeValue(p.ctx, obj);
            _ = c.throwRangeError(p.ctx, "JSON.parse: object exceeds maximum property count");
            return null;
        }
        skipWhitespace(p);
        if (p.pos >= p.input.len or p.input[p.pos] != '"') {
            c.freeValue(p.ctx, obj);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: expected property name string");
            return null;
        }
        const key_slice = parseStringSlice(p) orelse {
            c.freeValue(p.ctx, obj);
            return null;
        };
        const atom = c.newAtomLen(p.ctx, key_slice.ptr, key_slice.len);
        if (atom == 0) {
            c.freeValue(p.ctx, obj);
            return null;
        }

        skipWhitespace(p);
        if (p.pos >= p.input.len or p.input[p.pos] != ':') {
            c.freeAtom(p.ctx, atom);
            c.freeValue(p.ctx, obj);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: expected ':' after property name");
            return null;
        }
        p.pos += 1;

        const val = parseValue(p) orelse {
            c.freeAtom(p.ctx, atom);
            c.freeValue(p.ctx, obj);
            return null;
        };

        // definePropertyValue defines an own data property (safe for "__proto__").
        const def_rc = c.definePropertyValue(p.ctx, obj, atom, val, c.PROP_C_W_E);
        c.freeAtom(p.ctx, atom);
        if (def_rc < 0) {
            c.freeValue(p.ctx, obj);
            return null;
        }
        count += 1;

        skipWhitespace(p);
        if (p.pos >= p.input.len) {
            c.freeValue(p.ctx, obj);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: unterminated object");
            return null;
        }
        if (p.input[p.pos] == '}') {
            p.pos += 1;
            return obj;
        }
        if (p.input[p.pos] != ',') {
            c.freeValue(p.ctx, obj);
            _ = c.throwSyntaxError(p.ctx, "JSON.parse: expected ',' or '}' in object");
            return null;
        }
        p.pos += 1;
    }
    unreachable;
}

// ── JS Global `JSON.stringify` / `JSON.parse` Integration ───────────────────

fn jsonStringifyCallback(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const val = if (argc > 0) argv[0] else c.JS_UNDEFINED;
    const replacer = if (argc > 1) argv[1] else c.JS_UNDEFINED;
    const space = if (argc > 2) argv[2] else c.JS_UNDEFINED;

    // Delegate to QuickJS when replacer or space is provided.
    const has_replacer = c.isUndefined(replacer) == 0 and c.isNull(replacer) == 0;
    const has_space = c.isUndefined(space) == 0 and c.isNull(space) == 0;
    if (has_replacer or has_space) {
        return c.jsonStringify(ctx, val, replacer, space);
    }

    const use_tls = !tls_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const scratch = if (use_tls) acquireTlsScratch() else &local_buf;
    defer if (use_tls) releaseTlsScratch(scratch) else local_buf.deinit(gpa);

    const outcome = stringifyInto(ctx, val, scratch, gpa) catch |err| switch (err) {
        error.JsException, error.OutputTooLarge, error.DepthExceeded => return c.JS_EXCEPTION,
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };
    if (outcome == .omitted) return c.JS_UNDEFINED;
    return c.newStringLen(ctx, scratch.items.ptr, scratch.items.len);
}

fn jsonParseCallback(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
    _: c_int,
    func_data: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 1) {
        return c.throwSyntaxError(ctx, "JSON.parse: unexpected end of input");
    }
    // Delegate to original QuickJS JSON.parse when a reviver function is passed.
    if (argc > 1 and c.isFunction(ctx, argv[1]) != 0) {
        return c.call(ctx, func_data[0], this_val, argc, argv);
    }

    var len: usize = 0;
    const cstr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    return parseSlice(ctx, cstr[0..len]);
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const json_obj = c.getPropertyStr(ctx, global, "JSON");
    if (c.isUndefined(json_obj) != 0) {
        c.freeValue(ctx, json_obj);
        return;
    }
    defer c.freeValue(ctx, json_obj);

    var orig_parse = c.getPropertyStr(ctx, json_obj, "parse");
    defer c.freeValue(ctx, orig_parse);

    const stringify_fn = c.newCFunction(ctx, jsonStringifyCallback, "stringify", 3);
    _ = c.definePropertyValueStr(ctx, json_obj, "stringify", stringify_fn, c.PROP_C_W_E);

    const parse_fn = c.newCFunctionData(ctx, jsonParseCallback, 2, 0, 1, &orig_parse);
    _ = c.definePropertyValueStr(ctx, json_obj, "parse", parse_fn, c.PROP_C_W_E);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

fn testStringifyVal(ctx: ?*c.Context, val: c.Value) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    const outcome = try stringifyInto(ctx, val, &out, std.testing.allocator);
    if (outcome == .omitted) {
        out.deinit(std.testing.allocator);
        return null;
    }
    return try out.toOwnedSlice(std.testing.allocator);
}

test "json_native: SIMD string escaping and roundtrip" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const long_plain = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    const s_in = "hello\n\"world\"\\\t\x01" ++ long_plain;
    const js_str = c.newStringLen(ctx, s_in.ptr, s_in.len);
    defer c.freeValue(ctx, js_str);

    const json_bytes = (try testStringifyVal(ctx, js_str)).?;
    defer std.testing.allocator.free(json_bytes);
    try std.testing.expectEqualStrings(
        "\"hello\\n\\\"world\\\"\\\\\\t\\u0001" ++ long_plain ++ "\"",
        json_bytes,
    );

    const parsed = parseSlice(ctx, json_bytes);
    defer c.freeValue(ctx, parsed);
    try std.testing.expect(c.isException(parsed) == 0);
    var plen: usize = 0;
    const pcstr = c.toCStringLen(ctx, &plen, parsed).?;
    defer c.freeCString(ctx, pcstr);
    try std.testing.expectEqualStrings(s_in, pcstr[0..plen]);
}

test "json_native: numbers, surrogate pairs, __proto__, and edge cases" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    // Surrogate pair (U+1F600 😀)
    const emoji_val = parseSlice(ctx, "\"\\uD83D\\uDE00\"");
    defer c.freeValue(ctx, emoji_val);
    try std.testing.expect(c.isException(emoji_val) == 0);
    var elen: usize = 0;
    const ecstr = c.toCStringLen(ctx, &elen, emoji_val).?;
    defer c.freeCString(ctx, ecstr);
    try std.testing.expectEqualStrings("😀", ecstr[0..elen]);

    // "__proto__" must be an own data property, not mutate prototype.
    const proto_val = parseSlice(ctx, "{\"__proto__\":{\"admin\":true},\"x\":42}");
    defer c.freeValue(ctx, proto_val);
    try std.testing.expect(c.isException(proto_val) == 0);
    const admin_val = c.getPropertyStr(ctx, proto_val, "admin");
    defer c.freeValue(ctx, admin_val);
    try std.testing.expect(c.isUndefined(admin_val) != 0);

    // Numbers: int32, -0, float
    const num_arr = parseSlice(ctx, "[0,-42,2147483647,3.5,-0]");
    defer c.freeValue(ctx, num_arr);
    const ser_arr = (try testStringifyVal(ctx, num_arr)).?;
    defer std.testing.allocator.free(ser_arr);
    try std.testing.expectEqualStrings("[0,-42,2147483647,3.5,0]", ser_arr);
}

test "json_native: depth limit throws RangeError, circular throws TypeError" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const opens: [600]u8 = @splat('[');
    const closes: [600]u8 = @splat(']');
    const deep = opens ++ closes;
    const deep_val = parseSlice(ctx, &deep);
    try std.testing.expect(c.isException(deep_val) != 0);
    const exc = c.getException(ctx);
    defer c.freeValue(ctx, exc);
    const name_val = c.getPropertyStr(ctx, exc, "name");
    defer c.freeValue(ctx, name_val);
    const name_cstr = c.toCString(ctx, name_val).?;
    defer c.freeCString(ctx, name_cstr);
    try std.testing.expectEqualStrings("RangeError", std.mem.span(name_cstr));

    // Circular reference throws TypeError
    const circ_js = "const a = {}; a.self = a; a";
    const circ_obj = c.eval(ctx, circ_js.ptr, circ_js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, circ_obj);
    try std.testing.expect(c.isException(circ_obj) == 0);
    try std.testing.expectError(error.JsException, testStringifyVal(ctx, circ_obj));
    const circ_exc = c.getException(ctx);
    defer c.freeValue(ctx, circ_exc);
    const circ_name = c.getPropertyStr(ctx, circ_exc, "name");
    defer c.freeValue(ctx, circ_name);
    const circ_cstr = c.toCString(ctx, circ_name).?;
    defer c.freeCString(ctx, circ_cstr);
    try std.testing.expectEqualStrings("TypeError", std.mem.span(circ_cstr));

    // toJSON + BigInt + malformed syntax
    const tojson_js = "JSON.stringify({ a: { toJSON() { return 99; } }, b: undefined, c: () => 1 })";
    const tj_res = c.eval(ctx, tojson_js.ptr, tojson_js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, tj_res);
    const tj_cstr = c.toCString(ctx, tj_res).?;
    defer c.freeCString(ctx, tj_cstr);
    try std.testing.expectEqualStrings("{\"a\":99}", std.mem.span(tj_cstr));

    const bad_val = parseSlice(ctx, "{\"a\":01}");
    try std.testing.expect(c.isException(bad_val) != 0);
    const bad_exc = c.getException(ctx);
    c.freeValue(ctx, bad_exc);
}

test "json_native: SIMD boundary lengths, fallbacks, boxed primitives, BigInt, trailing" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    // SIMD boundary lengths (15, 16, 17, 31, 32, 33) with escaped char at end.
    for ([_]usize{ 15, 16, 17, 31, 32, 33 }) |n| {
        var buf: [64]u8 = undefined;
        @memset(buf[0..n], 'x');
        buf[n] = '"';
        const js_s = c.newStringLen(ctx, &buf, n + 1);
        defer c.freeValue(ctx, js_s);
        const ser = (try testStringifyVal(ctx, js_s)).?;
        defer std.testing.allocator.free(ser);
        const parsed = parseSlice(ctx, ser);
        defer c.freeValue(ctx, parsed);
        var plen: usize = 0;
        const pcstr = c.toCStringLen(ctx, &plen, parsed).?;
        defer c.freeCString(ctx, pcstr);
        try std.testing.expectEqualStrings(buf[0 .. n + 1], pcstr[0..plen]);
    }

    // Empty containers, replacer/space/reviver fallbacks, boxed primitives
    const js =
        \\JSON.stringify({}) + '|' + JSON.stringify([]) + '|' +
        \\JSON.stringify({a:1,b:2}, ['b']) + '|' +
        \\JSON.stringify([new Number(7), new String('hi'), new Boolean(false)]) + '|' +
        \\JSON.parse('{"x":2}', (k, v) => k === 'x' ? v * 10 : v).x;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("{}|[]|{\"b\":2}|[7,\"hi\",false]|20", std.mem.span(s));

    // BigInt throws TypeError
    const bi_js = "123n";
    const bi = c.eval(ctx, bi_js.ptr, bi_js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, bi);
    try std.testing.expectError(error.JsException, testStringifyVal(ctx, bi));
    c.freeValue(ctx, c.getException(ctx));

    // Trailing token throws SyntaxError
    const trail = parseSlice(ctx, "123 456");
    try std.testing.expect(c.isException(trail) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // Lone surrogate decodes to U+FFFD
    const lone = parseSlice(ctx, "\"\\uD800\"");
    defer c.freeValue(ctx, lone);
    var llen: usize = 0;
    const lcstr = c.toCStringLen(ctx, &llen, lone).?;
    defer c.freeCString(ctx, lcstr);
    try std.testing.expectEqualStrings("\xef\xbf\xbd", lcstr[0..llen]);

    // Undefined stringify returns null
    try std.testing.expectEqual(@as(?[]u8, null), try testStringifyVal(ctx, c.JS_UNDEFINED));

    // Control char escaping (\b, \f, \t, \r, \n, \x01)
    const ctrl_s = c.newStringLen(ctx, "\x08\x0c\t\r\n\x01", 6);
    defer c.freeValue(ctx, ctrl_s);
    const ctrl_ser = (try testStringifyVal(ctx, ctrl_s)).?;
    defer std.testing.allocator.free(ctrl_ser);
    try std.testing.expectEqualStrings("\"\\b\\f\\t\\r\\n\\u0001\"", ctrl_ser);

    // Parser syntax error & depth limit paths
    const bad_inputs = [_][]const u8{
        "[1",
        "[1 2]",
        "{\"a\" 1}",
        "{\"a\":1",
        "{\"a\":1 2}",
        "{1:2}",
        "\"unterminated",
        "1e+",
        "-a",
        "01",
        "\"\\u12\"",
        "\"\\x\"",
        "\"\\",
        "\"\\uZZZZ\"",
    };
    for (bad_inputs) |bad| {
        const bv = parseSlice(ctx, bad);
        try std.testing.expect(c.isException(bv) != 0);
        c.freeValue(ctx, c.getException(ctx));
    }

    const pair_bad = parseSlice(ctx, "\"\\uD800\\u0041\"");
    try std.testing.expect(c.isException(pair_bad) == 0);
    c.freeValue(ctx, pair_bad);

    var deep_buf: [3072]u8 = undefined;
    var di: usize = 0;
    for (0..520) |_| {
        @memcpy(deep_buf[di .. di + 5], "{\"a\":");
        di += 5;
    }
    const dv = parseSlice(ctx, deep_buf[0..di]);
    try std.testing.expect(c.isException(dv) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // JS callbacks: zero-arg parse, undefined stringify, circular stringify error, depth/scratch limits
    const js2 =
        \\let p0 = false, circ = false, dStr = false;
        \\try { JSON.parse(); } catch (e) { p0 = true; }
        \\const o = {}; o.self = o;
        \\try { JSON.stringify(o); } catch (e) { circ = true; }
        \\let deepObj = 1;
        \\for (let i = 0; i < 520; i++) deepObj = { a: deepObj };
        \\try { JSON.stringify(deepObj); } catch (e) { dStr = true; }
        \\const bigStr = JSON.stringify('x'.repeat(20000));
        \\const bigParsed = JSON.parse(bigStr);
        \\const toJsonUndef = { a: { toJSON() { return undefined; } }, b: 2 };
        \\`${p0}:${circ}:${dStr}:${bigParsed.length}:${JSON.stringify(undefined)}:${JSON.stringify(toJsonUndef)}:${JSON.parse('{"a":1}').a}:${JSON.stringify([undefined, NaN])}`;
    ;
    const res2 = c.eval(ctx, js2.ptr, js2.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res2);
    const s2 = c.toCString(ctx, res2).?;
    defer c.freeCString(ctx, s2);
    try std.testing.expectEqualStrings("true:true:true:20000:undefined:{\"b\":2}:1:[null,null]", std.mem.span(s2));

    // setup() when globalThis.JSON is missing
    const del_js = "delete globalThis.JSON;";
    const del_res = c.eval(ctx, del_js.ptr, del_js.len, "<del>", c.EVAL_TYPE_GLOBAL);
    c.freeValue(ctx, del_res);
    setup(ctx);
}

test "json_native extreme limits, empty parse, and parse scratch shrink" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\let hits = 0;
        \\try { JSON.parse("   "); } catch { hits++; }
        \\const longEsc = JSON.parse('"' + 'a\\n'.repeat(10000) + '"');
        \\if (longEsc.length !== 20000) throw new Error('esc');
        \\const sp = []; sp.length = 1000001;
        \\try { JSON.stringify(sp); } catch { hits++; }
        \\const big = 'a'.repeat(33 * 1024 * 1024);
        \\try { JSON.stringify([big, big]); } catch { hits++; }
        \\const bigArrJson = '[' + '0,'.repeat(1000000) + '0]';
        \\try { JSON.parse(bigArrJson); } catch { hits++; }
        \\hits;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<json_lim>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expectEqual(@as(i32, 4), res.u.int32);
}

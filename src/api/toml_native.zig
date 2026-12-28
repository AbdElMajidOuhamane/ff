//! Native TOML parser and serializer (`TOML.parse` / `TOML.stringify`).
//!
//! Zero external dependencies, bounded static limits, thread-local reusable
//! scratch buffers, direct QuickJS `Value` construction, and prototype-pollution
//! safe (`JS_DefinePropertyValue` with `newAtomLen` so `"__proto__"` is a
//! normal own data property).

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_DEPTH: u32 = 64;
pub const MAX_INPUT_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_OUTPUT_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_KEYS: u32 = 100_000;
pub const MAX_ARRAY_LEN: u32 = 100_000;
pub const MAX_KEY_PARTS: usize = 32;
pub const SCRATCH_RETAIN_MAX: usize = 16 * 1024;

threadlocal var tls_parse_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_parse_scratch_in_use: bool = false;
threadlocal var tls_ser_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_ser_scratch_in_use: bool = false;

fn acquireScratch(buf: *std.ArrayList(u8), in_use: *bool) *std.ArrayList(u8) {
    assert(!in_use.*);
    in_use.* = true;
    buf.clearRetainingCapacity();
    return buf;
}

fn releaseScratch(buf: *std.ArrayList(u8), in_use: *bool) void {
    assert(in_use.*);
    in_use.* = false;
    if (buf.capacity > SCRATCH_RETAIN_MAX) {
        buf.deinit(gpa);
        buf.* = .empty;
    } else {
        buf.clearRetainingCapacity();
    }
}

const ParseError = error{
    SyntaxError,
    OutOfMemory,
    DepthExceeded,
};

const Parser = struct {
    ctx: ?*c.Context,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    depth: u32 = 0,
    key_count: u32 = 0,
    scratch: *std.ArrayList(u8),

    comptime {
        assert(MAX_DEPTH <= 128);
        assert(MAX_KEY_PARTS <= 64);
    }

    fn fail(p: *Parser, msg: []const u8) ParseError {
        var buf: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "TOML.parse (line {d}): {s}", .{ p.line, msg }) catch msg;
        var zbuf: [257]u8 = undefined;
        const n = @min(full.len, 256);
        @memcpy(zbuf[0..n], full[0..n]);
        zbuf[n] = 0;
        _ = c.throwSyntaxError(p.ctx, @ptrCast(&zbuf));
        return error.SyntaxError;
    }

    fn peek(p: *const Parser) ?u8 {
        if (p.pos >= p.src.len) return null;
        return p.src[p.pos];
    }

    fn advance(p: *Parser) u8 {
        const ch = p.src[p.pos];
        p.pos += 1;
        if (ch == '\n') p.line += 1;
        return ch;
    }

    fn skipWs(p: *Parser) void {
        while (p.pos < p.src.len) {
            const ch = p.src[p.pos];
            if (ch == ' ' or ch == '\t') {
                p.pos += 1;
            } else break;
        }
    }

    fn skipWsAndComments(p: *Parser) void {
        while (p.pos < p.src.len) {
            const ch = p.src[p.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r') {
                p.pos += 1;
            } else if (ch == '\n') {
                p.pos += 1;
                p.line += 1;
            } else if (ch == '#') {
                while (p.pos < p.src.len and p.src[p.pos] != '\n') p.pos += 1;
            } else break;
        }
    }

    fn expectLineEnd(p: *Parser) ParseError!void {
        p.skipWs();
        if (p.pos >= p.src.len) return;
        if (p.src[p.pos] == '#') {
            while (p.pos < p.src.len and p.src[p.pos] != '\n') p.pos += 1;
        }
        if (p.pos >= p.src.len) return;
        if (p.src[p.pos] == '\r') {
            p.pos += 1;
            if (p.pos < p.src.len and p.src[p.pos] == '\n') {
                p.pos += 1;
                p.line += 1;
            }
            return;
        }
        if (p.src[p.pos] == '\n') {
            p.pos += 1;
            p.line += 1;
            return;
        }
        return p.fail("expected newline or comment");
    }
};

fn isBareKeyChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or
        (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or
        ch == '_' or ch == '-';
}

fn parseHexDigits(p: *Parser, count: usize) ParseError!u21 {
    if (p.pos + count > p.src.len) return p.fail("truncated unicode escape");
    var val: u21 = 0;
    for (0..count) |_| {
        const ch = p.src[p.pos];
        p.pos += 1;
        const d: u21 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return p.fail("invalid hex digit in unicode escape"),
        };
        val = (val << 4) | d;
    }
    return val;
}

fn appendUtf8(p: *Parser, out: *std.ArrayList(u8), cp: u21) ParseError!void {
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) {
        return p.fail("invalid unicode scalar value");
    }
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return p.fail("invalid unicode scalar value");
    try out.appendSlice(gpa, buf[0..len]);
}

fn parseBasicStringInto(p: *Parser, out: *std.ArrayList(u8), multiline: bool) ParseError!void {
    if (multiline) {
        // Trim immediate newline after """
        if (p.pos < p.src.len and p.src[p.pos] == '\r') p.pos += 1;
        if (p.pos < p.src.len and p.src[p.pos] == '\n') {
            p.pos += 1;
            p.line += 1;
        }
    }
    while (p.pos < p.src.len) {
        const ch = p.src[p.pos];
        if (multiline) {
            if (p.pos + 2 < p.src.len and p.src[p.pos] == '"' and p.src[p.pos + 1] == '"' and p.src[p.pos + 2] == '"') {
                p.pos += 3;
                // Allow up to 2 extra quotes right at the end (TOML spec)
                var extra: usize = 0;
                while (extra < 2 and p.pos < p.src.len and p.src[p.pos] == '"') : (extra += 1) {
                    try out.append(gpa, '"');
                    p.pos += 1;
                }
                return;
            }
        } else {
            if (ch == '"') {
                p.pos += 1;
                return;
            }
            if (ch == '\n' or ch == '\r') return p.fail("unescaped newline in basic string");
        }
        if (ch == '\\') {
            p.pos += 1;
            if (p.pos >= p.src.len) return p.fail("unterminated escape");
            const esc = p.src[p.pos];
            p.pos += 1;
            switch (esc) {
                'b' => try out.append(gpa, 0x08),
                't' => try out.append(gpa, '\t'),
                'n' => try out.append(gpa, '\n'),
                'f' => try out.append(gpa, 0x0c),
                'r' => try out.append(gpa, '\r'),
                '"' => try out.append(gpa, '"'),
                '\\' => try out.append(gpa, '\\'),
                'u' => {
                    const cp = try parseHexDigits(p, 4);
                    try appendUtf8(p, out, cp);
                },
                'U' => {
                    const cp = try parseHexDigits(p, 8);
                    try appendUtf8(p, out, cp);
                },
                ' ', '\t', '\r', '\n' => if (multiline) {
                    if (esc == '\n') p.line += 1;
                    // Line-ending backslash trims all whitespace & newlines
                    if (esc != '\n' and esc != '\r') {
                        while (p.pos < p.src.len and (p.src[p.pos] == ' ' or p.src[p.pos] == '\t')) p.pos += 1;
                        if (p.pos >= p.src.len or (p.src[p.pos] != '\n' and p.src[p.pos] != '\r')) {
                            return p.fail("invalid escape sequence");
                        }
                    }
                    while (p.pos < p.src.len) {
                        const w = p.src[p.pos];
                        if (w == ' ' or w == '\t' or w == '\r') {
                            p.pos += 1;
                        } else if (w == '\n') {
                            p.pos += 1;
                            p.line += 1;
                        } else break;
                    }
                } else {
                    return p.fail("invalid escape sequence");
                },
                else => return p.fail("invalid escape sequence"),
            }
        } else {
            if (ch < 0x20 and ch != '\t' and !(multiline and (ch == '\n' or ch == '\r'))) {
                return p.fail("control character in string");
            }
            _ = p.advance();
            try out.append(gpa, ch);
        }
    }
    return p.fail("unterminated string");
}

fn parseLiteralStringInto(p: *Parser, out: *std.ArrayList(u8), multiline: bool) ParseError!void {
    if (multiline) {
        if (p.pos < p.src.len and p.src[p.pos] == '\r') p.pos += 1;
        if (p.pos < p.src.len and p.src[p.pos] == '\n') {
            p.pos += 1;
            p.line += 1;
        }
    }
    while (p.pos < p.src.len) {
        const ch = p.src[p.pos];
        if (multiline) {
            if (p.pos + 2 < p.src.len and p.src[p.pos] == '\'' and p.src[p.pos + 1] == '\'' and p.src[p.pos + 2] == '\'') {
                p.pos += 3;
                var extra: usize = 0;
                while (extra < 2 and p.pos < p.src.len and p.src[p.pos] == '\'') : (extra += 1) {
                    try out.append(gpa, '\'');
                    p.pos += 1;
                }
                return;
            }
        } else {
            if (ch == '\'') {
                p.pos += 1;
                return;
            }
            if (ch == '\n' or ch == '\r') return p.fail("unescaped newline in literal string");
        }
        if (ch < 0x20 and ch != '\t' and !(multiline and (ch == '\n' or ch == '\r'))) {
            return p.fail("control character in literal string");
        }
        _ = p.advance();
        try out.append(gpa, ch);
    }
    return p.fail("unterminated literal string");
}

fn parseSimpleKey(p: *Parser) ParseError![]const u8 {
    p.skipWs();
    const ch = p.peek() orelse return p.fail("expected key");
    const start = p.scratch.items.len;
    if (ch == '"') {
        p.pos += 1;
        try parseBasicStringInto(p, p.scratch, false);
        return p.scratch.items[start..];
    }
    if (ch == '\'') {
        p.pos += 1;
        try parseLiteralStringInto(p, p.scratch, false);
        return p.scratch.items[start..];
    }
    if (!isBareKeyChar(ch)) return p.fail("invalid key character");
    const kstart = p.pos;
    while (p.pos < p.src.len and isBareKeyChar(p.src[p.pos])) p.pos += 1;
    try p.scratch.appendSlice(gpa, p.src[kstart..p.pos]);
    return p.scratch.items[start..];
}

const KeyParts = struct {
    buf: [512]u8 = undefined,
    buf_len: usize = 0,
    offs: [MAX_KEY_PARTS]u16 = undefined,
    lens: [MAX_KEY_PARTS]u16 = undefined,
    count: usize = 0,

    fn part(self: *const KeyParts, i: usize) []const u8 {
        return self.buf[self.offs[i]..][0..self.lens[i]];
    }
};

fn parseKeyPath(p: *Parser) ParseError!KeyParts {
    var kp: KeyParts = .{};
    for (0..MAX_KEY_PARTS) |_| {
        p.scratch.clearRetainingCapacity();
        const k = try parseSimpleKey(p);
        if (kp.buf_len + k.len > kp.buf.len) return p.fail("key path too long");
        @memcpy(kp.buf[kp.buf_len..][0..k.len], k);
        kp.offs[kp.count] = @intCast(kp.buf_len);
        kp.lens[kp.count] = @intCast(k.len);
        kp.buf_len += k.len;
        kp.count += 1;
        assert(kp.count <= MAX_KEY_PARTS);
        assert(kp.buf_len <= kp.buf.len);
        p.skipWs();
        if (p.peek() == '.') {
            p.pos += 1;
            continue;
        }
        assert(kp.count > 0);
        return kp;
    }
    return p.fail("dotted key path too deep");
}

fn getPropSafe(ctx: ?*c.Context, obj: c.Value, key: []const u8) c.Value {
    const atom = c.newAtomLen(ctx, key.ptr, key.len);
    if (atom == 0) return c.JS_EXCEPTION;
    defer c.freeAtom(ctx, atom);
    var desc: c.PropertyDescriptor = undefined;
    const rc = c.getOwnProperty(ctx, &desc, obj, atom);
    if (rc < 0) return c.JS_EXCEPTION;
    if (rc == 0) return c.JS_UNDEFINED;
    if ((desc.flags & c.PROP_GETSET) != 0) {
        c.freeValue(ctx, desc.getter);
        c.freeValue(ctx, desc.setter);
        return c.JS_UNDEFINED;
    }
    return desc.value;
}

fn setPropSafe(ctx: ?*c.Context, obj: c.Value, key: []const u8, val: c.Value) ParseError!void {
    const atom = c.newAtomLen(ctx, key.ptr, key.len);
    if (atom == 0) {
        c.freeValue(ctx, val);
        return error.OutOfMemory;
    }
    defer c.freeAtom(ctx, atom);
    if (c.definePropertyValue(ctx, obj, atom, val, c.PROP_C_W_E) < 0) {
        return error.OutOfMemory;
    }
}

/// Navigate or create intermediate tables for `kp[0..kp.count-1]` and return
/// the parent object (caller does NOT own extra ref if it's `base`, wait:
/// always return a dup'd ref so caller always `freeValue`s it!).
fn resolveParentTable(p: *Parser, base: c.Value, kp: *const KeyParts, end_idx: usize) ParseError!c.Value {
    var cur = c.dupValue(p.ctx, base);
    for (0..end_idx) |i| {
        const key = kp.part(i);
        const next = getPropSafe(p.ctx, cur, key);
        if (c.isException(next) != 0) {
            c.freeValue(p.ctx, cur);
            return error.OutOfMemory;
        }
        if (c.isUndefined(next) != 0) {
            const fresh = c.newObject(p.ctx);
            if (c.isException(fresh) != 0) {
                c.freeValue(p.ctx, cur);
                return error.OutOfMemory;
            }
            const dup_fresh = c.dupValue(p.ctx, fresh);
            try setPropSafe(p.ctx, cur, key, fresh);
            c.freeValue(p.ctx, cur);
            cur = dup_fresh;
        } else if (c.isArray(p.ctx, next) != 0) {
            // Array of tables: descend into last element
            const len_v = c.getPropertyStr(p.ctx, next, "length");
            var arr_len: i64 = 0;
            _ = c.toInt64(p.ctx, &arr_len, len_v);
            c.freeValue(p.ctx, len_v);
            if (arr_len <= 0) {
                c.freeValue(p.ctx, next);
                c.freeValue(p.ctx, cur);
                return p.fail("empty array of tables");
            }
            const elem = c.getPropertyUint32(p.ctx, next, @intCast(arr_len - 1));
            c.freeValue(p.ctx, next);
            c.freeValue(p.ctx, cur);
            cur = elem;
        } else if (c.isObject(next) != 0) {
            c.freeValue(p.ctx, cur);
            cur = next;
        } else {
            c.freeValue(p.ctx, next);
            c.freeValue(p.ctx, cur);
            return p.fail("cannot redefine non-table key as table");
        }
    }
    return cur;
}

fn parseNumberOrDate(p: *Parser) ParseError!c.Value {
    const start = p.pos;
    while (p.pos < p.src.len) {
        const ch = p.src[p.pos];
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '#' or ch == ',' or ch == ']' or ch == '}') {
            // Allow space inside ISO-8601 datetime (e.g. "1979-05-27 07:32:00Z")
            if (ch == ' ' and p.pos >= start + 10 and p.src[start + 4] == '-' and p.src[start + 7] == '-') {
                if (p.pos + 1 < p.src.len and p.src[p.pos + 1] >= '0' and p.src[p.pos + 1] <= '9') {
                    p.pos += 1;
                    continue;
                }
            }
            break;
        }
        p.pos += 1;
    }
    const tok = p.src[start..p.pos];
    if (tok.len == 0) return p.fail("expected value");

    if (std.mem.eql(u8, tok, "true")) return c.JS_TRUE;
    if (std.mem.eql(u8, tok, "false")) return c.JS_FALSE;
    if (std.mem.eql(u8, tok, "inf") or std.mem.eql(u8, tok, "+inf")) return c.newFloat64(p.ctx, std.math.inf(f64));
    if (std.mem.eql(u8, tok, "-inf")) return c.newFloat64(p.ctx, -std.math.inf(f64));
    if (std.mem.eql(u8, tok, "nan") or std.mem.eql(u8, tok, "+nan") or std.mem.eql(u8, tok, "-nan")) {
        return c.newFloat64(p.ctx, std.math.nan(f64));
    }

    // ISO-8601 date/time literal (contains '-' after index 0 or ':')
    if ((tok.len >= 5 and std.mem.indexOfScalarPos(u8, tok, 1, '-') != null and std.mem.indexOfScalar(u8, tok, 'e') == null and std.mem.indexOfScalar(u8, tok, 'E') == null) or
        std.mem.indexOfScalar(u8, tok, ':') != null)
    {
        return c.newStringLen(p.ctx, tok.ptr, tok.len);
    }

    // Strip underscores into a stack buffer for numeric parsing
    var clean_buf: [128]u8 = undefined;
    var clen: usize = 0;
    for (tok, 0..) |ch, idx| {
        if (ch == '_') {
            if (idx == 0 or idx + 1 == tok.len) return p.fail("invalid underscore in number");
            continue;
        }
        if (clen >= clean_buf.len) return p.fail("number literal too long");
        clean_buf[clen] = ch;
        clen += 1;
    }
    const clean = clean_buf[0..clen];

    // Prefixed integers: 0x, 0o, 0b
    if (clean.len >= 3 and clean[0] == '0') {
        const base: ?u8 = switch (clean[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => null,
        };
        if (base) |b| {
            const iv = std.fmt.parseInt(i64, clean[2..], b) catch return p.fail("invalid integer literal");
            return c.newInt64(p.ctx, iv);
        }
    }

    // Float vs integer
    if (std.mem.indexOfAny(u8, clean, ".eE") != null) {
        const fv = std.fmt.parseFloat(f64, clean) catch return p.fail("invalid float literal");
        return c.newFloat64(p.ctx, fv);
    }
    const iv = std.fmt.parseInt(i64, clean, 10) catch return p.fail("invalid integer literal");
    return c.newInt64(p.ctx, iv);
}

fn parseValue(p: *Parser) ParseError!c.Value {
    p.skipWs();
    const ch = p.peek() orelse return p.fail("unexpected end of input");
    if (ch == '"') {
        p.scratch.clearRetainingCapacity();
        if (p.pos + 2 < p.src.len and p.src[p.pos + 1] == '"' and p.src[p.pos + 2] == '"') {
            p.pos += 3;
            try parseBasicStringInto(p, p.scratch, true);
        } else {
            p.pos += 1;
            try parseBasicStringInto(p, p.scratch, false);
        }
        return c.newStringLen(p.ctx, p.scratch.items.ptr, p.scratch.items.len);
    }
    if (ch == '\'') {
        p.scratch.clearRetainingCapacity();
        if (p.pos + 2 < p.src.len and p.src[p.pos + 1] == '\'' and p.src[p.pos + 2] == '\'') {
            p.pos += 3;
            try parseLiteralStringInto(p, p.scratch, true);
        } else {
            p.pos += 1;
            try parseLiteralStringInto(p, p.scratch, false);
        }
        return c.newStringLen(p.ctx, p.scratch.items.ptr, p.scratch.items.len);
    }
    if (ch == '[') {
        if (p.depth >= MAX_DEPTH) return p.fail("maximum nesting depth exceeded");
        p.depth += 1;
        defer p.depth -= 1;
        p.pos += 1;
        const arr = c.newArray(p.ctx);
        if (c.isException(arr) != 0) return error.OutOfMemory;
        errdefer c.freeValue(p.ctx, arr);
        var idx: u32 = 0;
        while (idx < MAX_ARRAY_LEN) {
            assert(p.pos <= p.src.len);
            assert(p.depth <= MAX_DEPTH);
            p.skipWsAndComments();
            if (p.peek() == ']') {
                p.pos += 1;
                return arr;
            }
            const elem = try parseValue(p);
            if (c.definePropertyValueUint32(p.ctx, arr, idx, elem, c.PROP_C_W_E) < 0) {
                return error.OutOfMemory;
            }
            idx += 1;
            p.skipWsAndComments();
            const sep = p.peek() orelse return p.fail("unterminated array");
            if (sep == ',') {
                p.pos += 1;
                continue;
            }
            if (sep == ']') {
                p.pos += 1;
                return arr;
            }
            return p.fail("expected ',' or ']' in array");
        }
        return p.fail("array exceeds maximum length");
    }
    if (ch == '{') {
        if (p.depth >= MAX_DEPTH) return p.fail("maximum nesting depth exceeded");
        p.depth += 1;
        defer p.depth -= 1;
        p.pos += 1;
        const obj = c.newObject(p.ctx);
        if (c.isException(obj) != 0) return error.OutOfMemory;
        errdefer c.freeValue(p.ctx, obj);
        var entries: u32 = 0;
        while (entries < MAX_KEYS) : (entries += 1) {
            assert(p.pos <= p.src.len);
            assert(p.depth <= MAX_DEPTH);
            p.skipWs();
            if (p.peek() == '}') {
                p.pos += 1;
                return obj;
            }
            if (p.key_count >= MAX_KEYS) return p.fail("maximum key count exceeded");
            p.key_count += 1;
            const kp = try parseKeyPath(p);
            p.skipWs();
            if (p.peek() != '=') return p.fail("expected '=' in inline table");
            p.pos += 1;
            const val = try parseValue(p);
            const parent = resolveParentTable(p, obj, &kp, kp.count - 1) catch |e| {
                c.freeValue(p.ctx, val);
                return e;
            };
            defer c.freeValue(p.ctx, parent);
            const leaf = kp.part(kp.count - 1);
            try setPropSafe(p.ctx, parent, leaf, val);
            p.skipWs();
            const sep = p.peek() orelse return p.fail("unterminated inline table");
            if (sep == ',') {
                p.pos += 1;
                continue;
            }
            if (sep == '}') {
                p.pos += 1;
                return obj;
            }
            return p.fail("expected ',' or '}' in inline table");
        }
        return p.fail("inline table exceeds maximum key count");
    }
    return parseNumberOrDate(p);
}

pub fn parseSlice(ctx: ?*c.Context, input: []const u8) c.Value {
    if (input.len > MAX_INPUT_BYTES) {
        return c.throwRangeError(ctx, "TOML.parse input exceeds maximum size");
    }
    const use_tls = !tls_parse_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const scratch = if (use_tls) acquireScratch(&tls_parse_scratch, &tls_parse_scratch_in_use) else &local_buf;
    defer if (use_tls) releaseScratch(scratch, &tls_parse_scratch_in_use) else local_buf.deinit(gpa);

    var p = Parser{
        .ctx = ctx,
        .src = input,
        .scratch = scratch,
    };

    const root = c.newObject(ctx);
    if (c.isException(root) != 0) return root;
    var cur_table = c.dupValue(ctx, root);
    defer c.freeValue(ctx, cur_table);

    var stmts: u32 = 0;
    const max_stmts: u32 = MAX_KEYS * 2;
    while (stmts < max_stmts) : (stmts += 1) {
        assert(p.pos <= p.src.len);
        p.skipWsAndComments();
        const ch = p.peek() orelse break;

        if (ch == '[') {
            p.pos += 1;
            const is_array_table = (p.peek() == '[');
            if (is_array_table) p.pos += 1;

            const kp = parseKeyPath(&p) catch {
                c.freeValue(ctx, root);
                return c.JS_EXCEPTION;
            };
            p.skipWs();
            if (p.peek() != ']') {
                _ = p.fail("expected ']' after table header") catch {};
                c.freeValue(ctx, root);
                return c.JS_EXCEPTION;
            }
            p.pos += 1;
            if (is_array_table) {
                if (p.peek() != ']') {
                    _ = p.fail("expected ']]' after array-of-tables header") catch {};
                    c.freeValue(ctx, root);
                    return c.JS_EXCEPTION;
                }
                p.pos += 1;
            }
            p.expectLineEnd() catch {
                c.freeValue(ctx, root);
                return c.JS_EXCEPTION;
            };

            const parent = resolveParentTable(&p, root, &kp, kp.count - 1) catch {
                c.freeValue(ctx, root);
                return c.JS_EXCEPTION;
            };
            defer c.freeValue(ctx, parent);
            const leaf = kp.part(kp.count - 1);

            if (is_array_table) {
                var arr = getPropSafe(ctx, parent, leaf);
                if (c.isUndefined(arr) != 0) {
                    arr = c.newArray(ctx);
                    if (c.isException(arr) != 0) {
                        c.freeValue(ctx, root);
                        return c.JS_EXCEPTION;
                    }
                    const arr_dup = c.dupValue(ctx, arr);
                    setPropSafe(ctx, parent, leaf, arr) catch {
                        c.freeValue(ctx, arr_dup);
                        c.freeValue(ctx, root);
                        return c.JS_EXCEPTION;
                    };
                    arr = arr_dup;
                } else if (c.isArray(ctx, arr) == 0) {
                    c.freeValue(ctx, arr);
                    _ = p.fail("key is not an array of tables") catch {};
                    c.freeValue(ctx, root);
                    return c.JS_EXCEPTION;
                }
                const len_v = c.getPropertyStr(ctx, arr, "length");
                var arr_len: i64 = 0;
                _ = c.toInt64(ctx, &arr_len, len_v);
                c.freeValue(ctx, len_v);

                const item = c.newObject(ctx);
                const item_dup = c.dupValue(ctx, item);
                _ = c.definePropertyValueUint32(ctx, arr, @intCast(arr_len), item, c.PROP_C_W_E);
                c.freeValue(ctx, arr);
                c.freeValue(ctx, cur_table);
                cur_table = item_dup;
            } else {
                var leaf_kp: KeyParts = .{ .count = 1 };
                const leaf_s = kp.part(kp.count - 1);
                @memcpy(leaf_kp.buf[0..leaf_s.len], leaf_s);
                leaf_kp.offs[0] = 0;
                leaf_kp.lens[0] = @intCast(leaf_s.len);
                leaf_kp.buf_len = leaf_s.len;
                const next = resolveParentTable(&p, parent, &leaf_kp, 1) catch {
                    c.freeValue(ctx, root);
                    return c.JS_EXCEPTION;
                };
                c.freeValue(ctx, cur_table);
                cur_table = next;
            }
            continue;
        }

        // Key = Value
        if (p.key_count >= MAX_KEYS) {
            _ = p.fail("maximum key count exceeded") catch {};
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        }
        p.key_count += 1;
        const kp = parseKeyPath(&p) catch {
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        };
        p.skipWs();
        if (p.peek() != '=') {
            _ = p.fail("expected '=' after key") catch {};
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        }
        p.pos += 1;
        const val = parseValue(&p) catch {
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        };
        p.expectLineEnd() catch {
            c.freeValue(ctx, val);
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        };
        const parent = resolveParentTable(&p, cur_table, &kp, kp.count - 1) catch {
            c.freeValue(ctx, val);
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        };
        defer c.freeValue(ctx, parent);
        const leaf = kp.part(kp.count - 1);
        setPropSafe(ctx, parent, leaf, val) catch {
            c.freeValue(ctx, root);
            return c.JS_EXCEPTION;
        };
    }

    return root;
}

// ── TOML.stringify ───────────────────────────────────────────────────

fn writeQuotedString(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x08 => try out.appendSlice(alloc, "\\b"),
            0x0c => try out.appendSlice(alloc, "\\f"),
            else => if (ch < 0x20 or ch == 0x7f) {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(alloc, esc);
            } else {
                try out.append(alloc, ch);
            },
        }
    }
    try out.append(alloc, '"');
}

fn writeKey(out: *std.ArrayList(u8), alloc: std.mem.Allocator, key: []const u8) !void {
    var bare = key.len > 0;
    for (key) |ch| {
        if (!isBareKeyChar(ch)) {
            bare = false;
            break;
        }
    }
    if (bare) {
        try out.appendSlice(alloc, key);
    } else {
        try writeQuotedString(out, alloc, key);
    }
}

fn isObjectArray(ctx: ?*c.Context, val: c.Value) bool {
    if (c.isArray(ctx, val) == 0) return false;
    const len_v = c.getPropertyStr(ctx, val, "length");
    var n: i64 = 0;
    _ = c.toInt64(ctx, &n, len_v);
    c.freeValue(ctx, len_v);
    if (n <= 0) return false;
    const first = c.getPropertyUint32(ctx, val, 0);
    defer c.freeValue(ctx, first);
    return c.isObject(first) != 0 and c.isArray(ctx, first) == 0 and c.isNull(first) == 0;
}

const SerCtx = struct {
    ctx: ?*c.Context,
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    depth: u32 = 0,
    ancestors: [MAX_DEPTH]?*anyopaque = @splat(null),
};

fn enterContainer(ser: *SerCtx, val: c.Value) !void {
    if (ser.depth >= MAX_DEPTH) return error.DepthExceeded;
    const ptr = val.u.ptr;
    for (ser.ancestors[0..ser.depth]) |anc| {
        if (anc == ptr) return error.CircularReference;
    }
    ser.ancestors[ser.depth] = ptr;
    ser.depth += 1;
}

fn leaveContainer(ser: *SerCtx) void {
    ser.depth -= 1;
    ser.ancestors[ser.depth] = null;
}

fn serializeInline(ser: *SerCtx, val: c.Value) anyerror!void {
    const ctx = ser.ctx;
    const out = ser.out;
    const alloc = ser.alloc;
    if (out.items.len >= MAX_OUTPUT_BYTES) return error.OutputTooLarge;

    if (c.isBool(val) != 0) {
        try out.appendSlice(alloc, if (c.toBool(ctx, val) > 0) "true" else "false");
    } else if (c.isNumber(val) != 0) {
        var f: f64 = 0;
        _ = c.toFloat64(ctx, &f, val);
        if (std.math.isNan(f)) {
            try out.appendSlice(alloc, "nan");
        } else if (std.math.isPositiveInf(f)) {
            try out.appendSlice(alloc, "inf");
        } else if (std.math.isNegativeInf(f)) {
            try out.appendSlice(alloc, "-inf");
        } else {
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return error.OutOfMemory;
            try out.appendSlice(alloc, s);
        }
    } else if (c.isString(val) != 0) {
        var len: usize = 0;
        const ptr = c.toCStringLen2(ctx, &len, val, false) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, ptr);
        try writeQuotedString(out, alloc, ptr[0..len]);
    } else if (c.isArray(ctx, val) != 0) {
        try enterContainer(ser, val);
        defer leaveContainer(ser);
        const len_v = c.getPropertyStr(ctx, val, "length");
        var n: i64 = 0;
        _ = c.toInt64(ctx, &n, len_v);
        c.freeValue(ctx, len_v);
        try out.append(alloc, '[');
        var i: u32 = 0;
        while (i < @as(u32, @intCast(n))) : (i += 1) {
            if (i > 0) try out.appendSlice(alloc, ", ");
            const elem = c.getPropertyUint32(ctx, val, i);
            defer c.freeValue(ctx, elem);
            try serializeInline(ser, elem);
        }
        try out.append(alloc, ']');
    } else if (c.isObject(val) != 0 and c.isNull(val) == 0) {
        try enterContainer(ser, val);
        defer leaveContainer(ser);
        var ptab: [*c]c.PropertyEnum = null;
        var plen: u32 = 0;
        if (c.getOwnPropertyNames(ctx, &ptab, &plen, val, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) < 0) return error.OutOfMemory;
        defer c.freePropertyEnum(ctx, ptab, plen);
        try out.appendSlice(alloc, "{ ");
        var first = true;
        for (0..plen) |i| {
            const prop_val = c.getProperty(ctx, val, ptab[i].atom);
            defer c.freeValue(ctx, prop_val);
            if (c.isUndefined(prop_val) != 0 or c.isNull(prop_val) != 0) continue;
            if (!first) try out.appendSlice(alloc, ", ");
            first = false;
            const kcs = c.atomToCString(ctx, ptab[i].atom) orelse return error.OutOfMemory;
            defer c.freeCString(ctx, kcs);
            try writeKey(out, alloc, std.mem.span(kcs));
            try out.appendSlice(alloc, " = ");
            try serializeInline(ser, prop_val);
        }
        try out.appendSlice(alloc, " }");
    }
}

pub fn serializeTable(
    ctx: ?*c.Context,
    obj: c.Value,
    prefix: []const u8,
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    depth: u32,
) !void {
    var ser = SerCtx{
        .ctx = ctx,
        .out = out,
        .alloc = alloc,
        .depth = depth,
    };
    try serializeTableInner(&ser, obj, prefix);
}

fn serializeTableInner(
    ser: *SerCtx,
    obj: c.Value,
    prefix: []const u8,
) anyerror!void {
    try enterContainer(ser, obj);
    defer leaveContainer(ser);

    const ctx = ser.ctx;
    const out = ser.out;
    const alloc = ser.alloc;

    var ptab: [*c]c.PropertyEnum = null;
    var plen: u32 = 0;
    if (c.getOwnPropertyNames(ctx, &ptab, &plen, obj, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) < 0) return error.OutOfMemory;
    defer c.freePropertyEnum(ctx, ptab, plen);

    // Pass 1: scalar & inline-array entries
    for (0..plen) |i| {
        const prop_val = c.getProperty(ctx, obj, ptab[i].atom);
        defer c.freeValue(ctx, prop_val);
        if (c.isUndefined(prop_val) != 0 or c.isNull(prop_val) != 0) continue;
        if (c.isObject(prop_val) != 0 and c.isArray(ctx, prop_val) == 0) continue;
        if (isObjectArray(ctx, prop_val)) continue;
        const kcs = c.atomToCString(ctx, ptab[i].atom) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, kcs);
        try writeKey(out, alloc, std.mem.span(kcs));
        try out.appendSlice(alloc, " = ");
        try serializeInline(ser, prop_val);
        try out.append(alloc, '\n');
    }

    // Pass 2: sub-tables & arrays of tables
    for (0..plen) |i| {
        const prop_val = c.getProperty(ctx, obj, ptab[i].atom);
        defer c.freeValue(ctx, prop_val);
        if (c.isUndefined(prop_val) != 0 or c.isNull(prop_val) != 0) continue;

        const kcs = c.atomToCString(ctx, ptab[i].atom) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, kcs);
        const key_s = std.mem.span(kcs);

        var next_prefix: std.ArrayList(u8) = .empty;
        defer next_prefix.deinit(alloc);
        if (prefix.len > 0) {
            try next_prefix.appendSlice(alloc, prefix);
            try next_prefix.append(alloc, '.');
        }
        try writeKey(&next_prefix, alloc, key_s);

        if (isObjectArray(ctx, prop_val)) {
            try enterContainer(ser, prop_val);
            defer leaveContainer(ser);
            const len_v = c.getPropertyStr(ctx, prop_val, "length");
            var n: i64 = 0;
            _ = c.toInt64(ctx, &n, len_v);
            c.freeValue(ctx, len_v);
            for (0..@as(usize, @intCast(n))) |idx| {
                const elem = c.getPropertyUint32(ctx, prop_val, @intCast(idx));
                defer c.freeValue(ctx, elem);
                if (out.items.len > 0) try out.append(alloc, '\n');
                try out.appendSlice(alloc, "[[");
                try out.appendSlice(alloc, next_prefix.items);
                try out.appendSlice(alloc, "]]\n");
                try serializeTableInner(ser, elem, next_prefix.items);
            }
        } else if (c.isObject(prop_val) != 0 and c.isArray(ctx, prop_val) == 0) {
            if (out.items.len > 0) try out.append(alloc, '\n');
            try out.append(alloc, '[');
            try out.appendSlice(alloc, next_prefix.items);
            try out.appendSlice(alloc, "]\n");
            try serializeTableInner(ser, prop_val, next_prefix.items);
        }
    }
}

fn jsParse(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "TOML.parse: string argument required");
    }
    var len: usize = 0;
    const ptr = c.toCStringLen2(ctx, &len, argv[0], false) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, ptr);
    return parseSlice(ctx, ptr[0..len]);
}

fn jsStringify(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isObject(argv[0]) == 0 or c.isArray(ctx, argv[0]) != 0 or c.isNull(argv[0]) != 0) {
        return c.throwTypeError(ctx, "TOML.stringify: object argument required");
    }
    const use_tls = !tls_ser_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const out = if (use_tls) acquireScratch(&tls_ser_scratch, &tls_ser_scratch_in_use) else &local_buf;
    defer if (use_tls) releaseScratch(out, &tls_ser_scratch_in_use) else local_buf.deinit(gpa);
    serializeTable(ctx, argv[0], "", out, gpa, 0) catch |err| switch (err) {
        error.CircularReference => return c.throwTypeError(ctx, "TOML.stringify: circular reference"),
        error.DepthExceeded => return c.throwRangeError(ctx, "TOML.stringify: maximum depth exceeded"),
        error.OutputTooLarge => return c.throwRangeError(ctx, "TOML.stringify: output exceeds maximum size"),
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
        else => return c.throwTypeError(ctx, "TOML.stringify: serialization failed"),
    };
    return c.newStringLen(ctx, out.items.ptr, out.items.len);
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const obj = c.newObject(ctx);
    const parse_fn = c.newCFunction(ctx, &jsParse, "parse", 1);
    const stringify_fn = c.newCFunction(ctx, &jsStringify, "stringify", 1);
    _ = c.definePropertyValueStr(ctx, obj, "parse", parse_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "stringify", stringify_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, global, "TOML", obj, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

// ── Tests ────────────────────────────────────────────────────────────

test "TOML.parse covers tables, arrays of tables, dotted keys, multiline strings, and numbers" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const input =
        \\# config
        \\title = "fairyfly"
        \\port = 8_080
        \\hex = 0xdead_beef
        \\ratio = 3.14e0
        \\enabled = true
        \\a.b.c = 'literal'
        \\multi = """
        \\hello \
        \\  world"""
        \\
        \\[server]
        \\hosts = ["localhost", "127.0.0.1",]
        \\inline = { x = 1, y = "ok" }
        \\
        \\[[items]]
        \\name = "one"
        \\[[items]]
        \\name = "two"
    ;

    const val = parseSlice(ctx, input);
    try std.testing.expect(c.isException(val) == 0);
    defer c.freeValue(ctx, val);

    const t = c.getPropertyStr(ctx, val, "title");
    defer c.freeValue(ctx, t);
    const ts = c.toCString(ctx, t).?;
    defer c.freeCString(ctx, ts);
    try std.testing.expectEqualStrings("fairyfly", std.mem.span(ts));

    const p = c.getPropertyStr(ctx, val, "port");
    defer c.freeValue(ctx, p);
    var pi: i64 = 0;
    _ = c.toInt64(ctx, &pi, p);
    try std.testing.expectEqual(@as(i64, 8080), pi);

    const m = c.getPropertyStr(ctx, val, "multi");
    defer c.freeValue(ctx, m);
    const ms = c.toCString(ctx, m).?;
    defer c.freeCString(ctx, ms);
    try std.testing.expectEqualStrings("hello world", std.mem.span(ms));

    // Stringify roundtrip
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try serializeTable(ctx, val, "", &out, std.testing.allocator, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "title = \"fairyfly\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[[items]]") != null);
}

test "TOML.parse rejects invalid syntax and handles __proto__ safely" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    const bad = parseSlice(ctx, "key = \"unterminated\n");
    try std.testing.expect(c.isException(bad) != 0);
    c.freeValue(ctx, c.getException(ctx));

    const proto_val = parseSlice(ctx, "__proto__ = { polluted = true }\n");
    try std.testing.expect(c.isException(proto_val) == 0);
    c.freeValue(ctx, proto_val);

    // Table, dotted key, and array-of-tables named __proto__ must never pollute Object.prototype.
    const proto_cases = [_][]const u8{
        "[__proto__]\npolluted = true\n",
        "a.__proto__.polluted = true\n",
        "[[__proto__]]\npolluted = true\n",
        "[constructor.prototype]\npolluted = true\n",
    };
    for (proto_cases) |src| {
        const v = parseSlice(ctx, src);
        try std.testing.expect(c.isException(v) == 0);
        c.freeValue(ctx, v);
    }
    const check_js = "({}).polluted === undefined && Object.prototype.polluted === undefined";
    const check_res = c.eval(ctx, check_js.ptr, check_js.len, "<proto>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, check_res);
    try std.testing.expect(c.isException(check_res) == 0);
    try std.testing.expect(c.toBool(ctx, check_res) == 1);
}

test "QuickJS TOML.parse, TOML.stringify, escapes, numbers, dates, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const doc = TOML.parse(
        \\    'esc = "\\b\\t\\n\\f\\r\\"\\\\\\u0041\\U0001F600"\n' +
        \\    'ml = """\r\nline1 ""x""\r\n\\   \r\n  end"""\n' +
        \\    'lit = \'\'\'\r\nraw \'\'q\'\' end\'\'\'\n' +
        \\    'cmt = 42 # inline comment\r\n' +
        \\    'lhex = "\\u00e9"\n' +
        \\    '\'lit.key\' = 7\n' +
        \\    'empty = {}\n' +
        \\    'oct = 0o755\n' +
        \\    'bin = 0b1010_0101\n' +
        \\    'f_inf = inf\n' +
        \\    'f_ninf = -inf\n' +
        \\    'f_nan = nan\n' +
        \\    'dt = 1979-05-27 07:32:00Z\n' +
        \\    '"quoted.key" = 99\n' +
        \\    'arr = [1, [2, 3], { k = "v" }]\n' +
        \\    '[a."b.c"]\n' +
        \\    'v = false\n' +
        \\    '[[aot]]\n' +
        \\    '[aot.sub]\n' +
        \\    'x = 1\n'
        \\  );
        \\  if (doc.esc.length < 8 || !doc.esc.includes('A')) return false;
        \\  if (!doc.ml.includes('""x""') || !doc.ml.endsWith('end')) return false;
        \\  if (!doc.lit.includes("''q''")) return false;
        \\  if (doc.oct !== 493 || doc.bin !== 165) return false;
        \\  if (doc.f_inf !== Infinity || doc.f_ninf !== -Infinity || !Number.isNaN(doc.f_nan)) return false;
        \\  if (doc.dt !== '1979-05-27 07:32:00Z') return false;
        \\  if (doc['quoted.key'] !== 99 || doc.a['b.c'].v !== false) return false;
        \\  if (doc.cmt !== 42 || doc['lit.key'] !== 7 || doc.aot[0].sub.x !== 1) return false;
        \\
        \\  // Stringify edge cases
        \\  const s = TOML.stringify({
        \\    plain: 'hello\n\t"\\',
        \\    ctrl: '\x01\b\f\r',
        \\    'need quote': 123,
        \\    f: 1.25,
        \\    b: true,
        \\    inf: Infinity,
        \\    nan: NaN,
        \\    arr: [1, 2, 3],
        \\    nested: { x: 1 },
        \\    list: [{ a: 1 }, { a: 2 }],
        \\    matrix: [[{ a: 1, b: "x", c: null, d: undefined }]],
        \\  });
        \\  if (!s.includes('"need quote" = 123') || !s.includes('[[list]]')) return false;
        \\  if (!s.includes('{ a = 1, b = "x" }')) return false;
        \\
        \\  // Reentrant TOML.stringify inside getter must not corrupt outer buffer
        \\  const reent = TOML.stringify({ a: 1, get b() { TOML.stringify({ x: 1 }); return 2; }, c: 3 });
        \\  if (!reent.includes('a = 1') || !reent.includes('b = 2') || !reent.includes('c = 3')) return false;
        \\
        \\  // CRLF line-ending escape in multiline basic string & literal backslash in literal string
        \\  const mlCrlf = TOML.parse('k = """\r\nhello\\\r\n  world"""\nlit = \'a\\\\b\'\n');
        \\  if (mlCrlf.k !== 'helloworld') return false;
        \\
        \\  // Error paths
        \\  let errs = 0;
        \\  const bads = [
        \\    'k = "\\x"',
        \\    'k = "\\u12"',
        \\    'k = "\\uZZZZ"',
        \\    'k = "\\uD800"',
        \\    'k = "nl\n"',
        \\    'k = "\x01"',
        \\    "k = 'nl\n'",
        \\    "k = '\x01'",
        \\    "k = 'unterminated",
        \\    'k = """bad \\ x"""',
        \\    'k = _123',
        \\    'k = 0xZZ',
        \\    'k = 1.2.3',
        \\    'k = 999999999999999999999999999999',
        \\    'k = [1, 2',
        \\    'k = [1 2]',
        \\    'k = { a = 1',
        \\    'k = { a = 1 b = 2 }',
        \\    'k = { a 1 }',
        \\    'k = 1_',
        \\    'a = 1\n[a]\nb = 2',
        \\    'x = 1\n[[x]]\ny = 2',
        \\    'arr = []\n[arr.sub]\nx = 1',
        \\    '[]\na = 1',
        \\    '[a\nb = 1',
        \\    'bad key = 1',
        \\    'a = 1 extra',
        \\    '= 1',
        \\    'k =',
        \\  ];
        \\  for (const b of bads) {
        \\    try { TOML.parse(b); } catch (_) { errs++; }
        \\  }
        \\  try { TOML.parse(); } catch (_) { errs++; }
        \\  try { TOML.parse(123); } catch (_) { errs++; }
        \\  try { TOML.stringify(); } catch (_) { errs++; }
        \\  try { TOML.stringify([]); } catch (_) { errs++; }
        \\  const cyc = {};
        \\  cyc.self = cyc;
        \\  try { TOML.stringify(cyc); } catch (_) { errs++; }
        \\  return errs === bads.length + 5;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

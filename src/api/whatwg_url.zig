const std = @import("std");
const assert = std.debug.assert;

pub const Error = error{
    InvalidUrl,
    OutOfMemory,
};

pub fn defaultPortForScheme(scheme: []const u8) ?u16 {
    if (std.mem.eql(u8, scheme, "http")) return 80;
    if (std.mem.eql(u8, scheme, "https")) return 443;
    if (std.mem.eql(u8, scheme, "ws")) return 80;
    if (std.mem.eql(u8, scheme, "wss")) return 443;
    if (std.mem.eql(u8, scheme, "ftp")) return 21;
    return null;
}

pub fn isSpecialScheme(scheme: []const u8) bool {
    return defaultPortForScheme(scheme) != null or std.mem.eql(u8, scheme, "file");
}

pub fn isAsciiTabOrNewline(b: u8) bool {
    return b == 0x09 or b == 0x0A or b == 0x0D;
}

fn isC0OrSpace(b: u8) bool {
    return b <= 0x20;
}

fn isSchemeStart(b: u8) bool {
    return std.ascii.isAlphabetic(b);
}

fn isSchemeChar(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '+' or b == '-' or b == '.';
}

/// Replaces QuickJS CESU-8 lone surrogates with U+FFFD, trims leading/trailing
/// C0 controls & space (if `trim_c0`), and strips ASCII \t, \n, \r.
pub fn preprocessUrlInput(alloc: std.mem.Allocator, raw: []const u8, trim_c0: bool) ![]u8 {
    var start: usize = 0;
    var end: usize = raw.len;
    if (trim_c0) {
        while (start < end and isC0OrSpace(raw[start])) : (start += 1) {}
        while (end > start and isC0OrSpace(raw[end - 1])) : (end -= 1) {}
    }
    const trimmed = raw[start..end];
    var out = try std.ArrayList(u8).initCapacity(alloc, trimmed.len);
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < trimmed.len) {
        const b = trimmed[i];
        if (isAsciiTabOrNewline(b)) {
            i += 1;
            continue;
        }
        if (i + 2 < trimmed.len and b == 0xED and
            (trimmed[i + 1] >= 0xA0 and trimmed[i + 1] <= 0xBF) and
            (trimmed[i + 2] >= 0x80 and trimmed[i + 2] <= 0xBF))
        {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 3;
            continue;
        }
        try out.append(alloc, b);
        i += 1;
    }
    return try out.toOwnedSlice(alloc);
}

pub const EncodeSet = enum {
    c0,
    fragment,
    query,
    special_query,
    path,
    userinfo,
    component,
};

fn shouldEncode(b: u8, set: EncodeSet) bool {
    if (b < 0x20 or b > 0x7E) return true;
    if (set == .c0) return false;
    // fragment set
    if (b == ' ' or b == '"' or b == '<' or b == '>') return true;
    if (b == '`') return set != .query and set != .special_query;
    if (set == .fragment) return false;
    // query set
    if (b == '#') return true;
    if (set == .query) return false;
    if (set == .special_query) return b == '\'';
    if (b == '\'') return false;
    // path set
    if (b == '?' or b == '^' or b == '{' or b == '}') return true;
    if (set == .path) return false;
    // userinfo set
    if (b == '/' or b == ':' or b == ';' or b == '=' or b == '@' or
        (b >= '[' and b <= ']')) return true;
    if (set == .userinfo) return false;
    // component set
    return b == '$' or b == '%' or b == '&' or b == '+' or b == ',';
}

const hex_upper = "0123456789ABCDEF";

pub fn percentEncodeAppend(alloc: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8, set: EncodeSet) !void {
    for (input) |b| {
        if (shouldEncode(b, set)) {
            try out.append(alloc, '%');
            try out.append(alloc, hex_upper[b >> 4]);
            try out.append(alloc, hex_upper[b & 0x0F]);
        } else {
            try out.append(alloc, b);
        }
    }
}

pub fn percentDecode(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(alloc, input.len);
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            if (std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16)) |byte| {
                try out.append(alloc, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return try out.toOwnedSlice(alloc);
}

fn isForbiddenHostCodePoint(b: u8) bool {
    return switch (b) {
        0x00, 0x09, 0x0A, 0x0D, ' ', '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

fn isForbiddenDomainCodePoint(b: u8) bool {
    return isForbiddenHostCodePoint(b) or b < 0x20 or b == 0x7F or b == '%';
}

fn parseIpv4Number(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var radix: u8 = 10;
    var digits = part;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        radix = 16;
        digits = digits[2..];
        if (digits.len == 0) return 0;
    } else if (digits.len >= 2 and digits[0] == '0') {
        radix = 8;
        digits = digits[1..];
    }
    return std.fmt.parseInt(u64, digits, radix) catch null;
}

fn endsInIpv4Number(input: []const u8) bool {
    if (input.len == 0) return false;
    var trimmed = input;
    if (trimmed[trimmed.len - 1] == '.') {
        trimmed = trimmed[0 .. trimmed.len - 1];
        if (trimmed.len == 0) return false;
    }
    const last_dot = std.mem.lastIndexOfScalar(u8, trimmed, '.');
    const last = if (last_dot) |d| trimmed[d + 1 ..] else trimmed;
    if (last.len == 0) return false;
    var all_digits = true;
    for (last) |ch| {
        if (!std.ascii.isDigit(ch)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return true;
    if (parseIpv4Number(last) != null) return true;
    return false;
}

fn parseIpv4(alloc: std.mem.Allocator, input: []const u8) Error!?[]u8 {
    if (input.len == 0) return null;
    var parts: [5][]const u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    for (input, 0..) |b, i| {
        if (b == '.') {
            if (count >= 4) return error.InvalidUrl;
            parts[count] = input[start..i];
            count += 1;
            start = i + 1;
        }
    }
    if (count >= 5) return error.InvalidUrl;
    parts[count] = input[start..];
    count += 1;

    if (parts[count - 1].len == 0) {
        if (count == 1) return null;
        count -= 1;
    }
    if (count > 4) return error.InvalidUrl;

    var nums: [4]u64 = undefined;
    for (0..count) |idx| {
        nums[idx] = parseIpv4Number(parts[idx]) orelse return error.InvalidUrl;
    }
    for (0..count - 1) |idx| {
        if (nums[idx] > 255) return error.InvalidUrl;
    }
    const max_last: u64 = @as(u64, 1) << @intCast(8 * (5 - count));
    if (nums[count - 1] >= max_last) return error.InvalidUrl;

    var addr: u32 = @intCast(nums[count - 1]);
    for (0..count - 1) |idx| {
        const shift: u5 = @intCast(8 * (3 - idx));
        addr += @as(u32, @intCast(nums[idx])) << shift;
    }

    return try std.fmt.allocPrint(alloc, "{d}.{d}.{d}.{d}", .{
        (addr >> 24) & 0xFF,
        (addr >> 16) & 0xFF,
        (addr >> 8) & 0xFF,
        addr & 0xFF,
    });
}

fn parseIpv6EmbeddedIpv4(input: []const u8, start: usize, addr: *[8]u16, piece_idx: *usize) Error!void {
    assert(piece_idx.* <= 6);
    var i = start;
    var numbers_seen: usize = 0;
    while (i < input.len) {
        if (numbers_seen > 0) {
            if (input[i] == '.' and numbers_seen < 4) {
                i += 1;
            } else {
                return error.InvalidUrl;
            }
        }
        if (i >= input.len or !std.ascii.isDigit(input[i])) return error.InvalidUrl;
        var ipv4_piece: ?u32 = null;
        while (i < input.len and std.ascii.isDigit(input[i])) {
            const digit = input[i] - '0';
            if (ipv4_piece == null) {
                ipv4_piece = digit;
            } else if (ipv4_piece.? == 0) {
                return error.InvalidUrl;
            } else {
                ipv4_piece = ipv4_piece.? * 10 + digit;
            }
            if (ipv4_piece.? > 255) return error.InvalidUrl;
            i += 1;
        }
        addr[piece_idx.*] = addr[piece_idx.*] * 256 + @as(u16, @intCast(ipv4_piece.?));
        numbers_seen += 1;
        if (numbers_seen == 2 or numbers_seen == 4) piece_idx.* += 1;
    }
    if (numbers_seen != 4) return error.InvalidUrl;
    assert(piece_idx.* <= 8);
}

fn formatIpv6Compressed(alloc: std.mem.Allocator, addr: [8]u16) Error![]u8 {
    var best_start: ?usize = null;
    var best_len: usize = 1;
    var cur_start: ?usize = null;
    var cur_len: usize = 0;
    for (addr, 0..) |piece, idx| {
        if (piece == 0) {
            if (cur_start == null) cur_start = idx;
            cur_len += 1;
            if (cur_len > best_len) {
                best_len = cur_len;
                best_start = cur_start;
            }
        } else {
            cur_start = null;
            cur_len = 0;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '[');
    var ignore0 = false;
    for (0..8) |idx| {
        if (ignore0 and addr[idx] == 0) continue;
        if (ignore0) ignore0 = false;
        if (best_start != null and best_start.? == idx) {
            try out.appendSlice(alloc, if (idx == 0) "::" else ":");
            ignore0 = true;
            continue;
        }
        var hbuf: [4]u8 = undefined;
        const h = std.fmt.bufPrint(&hbuf, "{x}", .{addr[idx]}) catch unreachable;
        try out.appendSlice(alloc, h);
        if (idx != 7) try out.append(alloc, ':');
    }
    try out.append(alloc, ']');
    assert(out.items.len >= 4);
    return try out.toOwnedSlice(alloc);
}

fn parseIpv6(alloc: std.mem.Allocator, input: []const u8) Error![]u8 {
    var addr = [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var piece_idx: usize = 0;
    var compress: ?usize = null;
    var i: usize = 0;

    if (i < input.len and input[i] == ':') {
        if (i + 1 >= input.len or input[i + 1] != ':') return error.InvalidUrl;
        i += 2;
        piece_idx += 1;
        compress = piece_idx;
    }

    while (i < input.len) {
        if (piece_idx == 8) return error.InvalidUrl;
        if (input[i] == ':') {
            if (compress != null) return error.InvalidUrl;
            i += 1;
            piece_idx += 1;
            compress = piece_idx;
            continue;
        }
        var value: u32 = 0;
        var length: usize = 0;
        const token_start = i;
        while (length < 4 and i < input.len and std.ascii.isHex(input[i])) {
            const d: u32 = switch (input[i]) {
                '0'...'9' => input[i] - '0',
                'a'...'f' => input[i] - 'a' + 10,
                'A'...'F' => input[i] - 'A' + 10,
                else => unreachable,
            };
            value = value * 16 + d;
            i += 1;
            length += 1;
        }
        if (i < input.len and input[i] == '.') {
            if (length == 0 or piece_idx > 6) return error.InvalidUrl;
            try parseIpv6EmbeddedIpv4(input, token_start, &addr, &piece_idx);
            break;
        } else if (i < input.len and input[i] == ':') {
            i += 1;
            if (i >= input.len) return error.InvalidUrl;
        } else if (i < input.len) {
            return error.InvalidUrl;
        }
        addr[piece_idx] = @intCast(value);
        piece_idx += 1;
    }

    if (compress) |c_idx| {
        assert(piece_idx >= c_idx);
        var swaps = piece_idx - c_idx;
        piece_idx = 7;
        while (piece_idx != 0 and swaps > 0) {
            const tmp = addr[piece_idx];
            addr[piece_idx] = addr[c_idx + swaps - 1];
            addr[c_idx + swaps - 1] = tmp;
            piece_idx -= 1;
            swaps -= 1;
        }
    } else if (piece_idx != 8) {
        return error.InvalidUrl;
    }

    return try formatIpv6Compressed(alloc, addr);
}

pub const MAX_HOST_LEN: usize = 4096;
const MAX_PUNYCODE_ITERS: usize = 16_384;

pub fn containsCesu8Surrogate(raw: []const u8) bool {
    var i: usize = 0;
    while (i + 2 < raw.len) {
        if (raw[i] == 0xED and
            (raw[i + 1] >= 0xA0 and raw[i + 1] <= 0xBF) and
            (raw[i + 2] >= 0x80 and raw[i + 2] <= 0xBF))
        {
            return true;
        }
        i += 1;
    }
    return false;
}

fn punycodeDigit(d: u32) u8 {
    assert(d < 36);
    return if (d < 26) @intCast('a' + d) else @intCast('0' + (d - 26));
}

fn punycodeAdapt(delta_in: u32, num_points: u32, first_time: bool) u32 {
    var delta = if (first_time) delta_in / 700 else delta_in / 2;
    delta += delta / num_points;
    var k: u32 = 0;
    var iters: usize = 0;
    while (delta > ((36 - 1) * 26) / 2 and iters < 64) : (iters += 1) {
        delta /= 36 - 1;
        k += 36;
    }
    return k + ((36 * delta) / (delta + 38));
}

fn punycodeEncodeLabel(alloc: std.mem.Allocator, cps: []const u21, out: *std.ArrayList(u8)) Error!void {
    assert(cps.len > 0);
    if (cps.len > MAX_HOST_LEN) return error.InvalidUrl;
    try out.appendSlice(alloc, "xn--");

    var basic_count: u32 = 0;
    for (cps) |cp| {
        if (cp < 0x80) {
            try out.append(alloc, @intCast(cp));
            basic_count += 1;
        }
    }
    if (basic_count > 0) try out.append(alloc, '-');

    var n: u32 = 128;
    var delta: u32 = 0;
    var bias: u32 = 72;
    var h: u32 = basic_count;
    const total: u32 = @intCast(cps.len);

    var guard: usize = 0;
    while (h < total) : (guard += 1) {
        if (guard >= MAX_PUNYCODE_ITERS) return error.InvalidUrl;
        var m: u32 = std.math.maxInt(u32);
        for (cps) |cp| {
            const c32: u32 = cp;
            if (c32 >= n and c32 < m) m = c32;
        }
        const diff = std.math.sub(u32, m, n) catch return error.InvalidUrl;
        const mul = std.math.mul(u32, diff, h + 1) catch return error.InvalidUrl;
        delta = std.math.add(u32, delta, mul) catch return error.InvalidUrl;
        n = m;

        for (cps) |cp| {
            const c32: u32 = cp;
            if (c32 < n) {
                delta = std.math.add(u32, delta, 1) catch return error.InvalidUrl;
            } else if (c32 == n) {
                var q: u32 = delta;
                var k: u32 = 36;
                var dguard: usize = 0;
                while (dguard < 32) : (dguard += 1) {
                    const t: u32 = if (k <= bias) 1 else if (k >= bias + 26) 26 else k - bias;
                    if (q < t) break;
                    try out.append(alloc, punycodeDigit(t + ((q - t) % (36 - t))));
                    q = (q - t) / (36 - t);
                    k += 36;
                }
                try out.append(alloc, punycodeDigit(q));
                bias = punycodeAdapt(delta, h + 1, h == basic_count);
                delta = 0;
                h += 1;
            }
        }
        delta += 1;
        n += 1;
    }
}

fn uts46MapCodePoint(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    if (cp >= 0xFF01 and cp <= 0xFF5E) {
        const ascii = cp - 0xFEE0;
        return if (ascii >= 'A' and ascii <= 'Z') ascii + 32 else ascii;
    }
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return cp + 32;
    if (cp >= 0x0391 and cp <= 0x03A1) return cp + 32;
    if (cp >= 0x03A3 and cp <= 0x03AB) return cp + 32;
    if (cp >= 0x0410 and cp <= 0x042F) return cp + 32;
    if (cp >= 0x0100 and cp <= 0x012E and (cp & 1) == 0) return cp + 1;
    return cp;
}

fn isDomainLabelSep(cp: u21) bool {
    return cp == '.' or cp == 0x3002 or cp == 0xFF0E or cp == 0xFF61;
}

fn isUts46Ignored(cp: u21) bool {
    return cp == 0x00AD or cp == 0x200B or cp == 0x2060 or cp == 0xFEFF;
}

fn isUts46Disallowed(cp: u21) bool {
    if (cp == 0x00A0 or cp == 0x3000 or cp == 0xFFFD) return true;
    if (cp >= 0x7F and cp <= 0x9F) return true;
    if (cp >= 0xFDD0 and cp <= 0xFDEF) return true;
    if ((cp & 0xFFFF) >= 0xFFFE) return true;
    return false;
}

fn domainToAscii(alloc: std.mem.Allocator, raw: []const u8) Error![]u8 {
    if (raw.len > MAX_HOST_LEN * 4) return error.InvalidUrl;
    if (containsCesu8Surrogate(raw)) return error.InvalidUrl;

    var cps: [MAX_HOST_LEN]u21 = undefined;
    var cp_len: usize = 0;
    var it = std.unicode.Utf8View.init(raw) catch return error.InvalidUrl;
    var iter = it.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (isUts46Ignored(cp)) continue;
        if (isUts46Disallowed(cp)) return error.InvalidUrl;
        if (cp_len >= MAX_HOST_LEN) return error.InvalidUrl;
        const mapped = uts46MapCodePoint(cp);
        if (mapped < 0x80 and isForbiddenDomainCodePoint(@intCast(mapped))) return error.InvalidUrl;
        cps[cp_len] = mapped;
        cp_len += 1;
    }

    if (cp_len == 1 and isDomainLabelSep(cps[0])) {
        return try alloc.dupe(u8, ".");
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var start: usize = 0;
    var idx: usize = 0;
    while (idx <= cp_len) : (idx += 1) {
        const at_end = idx == cp_len;
        if (!at_end and !isDomainLabelSep(cps[idx])) continue;
        const label = cps[start..idx];
        if (start > 0) try out.append(alloc, '.');
        var has_non_ascii = false;
        for (label) |cp| {
            if (cp >= 0x80) {
                has_non_ascii = true;
                break;
            }
        }
        if (has_non_ascii) {
            try punycodeEncodeLabel(alloc, label, &out);
        } else {
            for (label) |cp| try out.append(alloc, @intCast(cp));
        }
        start = idx + 1;
    }
    if (raw.len > 0 and out.items.len == 0) return error.InvalidUrl;
    return try out.toOwnedSlice(alloc);
}

pub fn parseHost(alloc: std.mem.Allocator, input: []const u8, is_opaque: bool) Error![]u8 {
    if (input.len > 0 and input[0] == '[') {
        if (input[input.len - 1] != ']') return error.InvalidUrl;
        return try parseIpv6(alloc, input[1 .. input.len - 1]);
    }
    if (is_opaque) {
        for (input) |b| {
            if (isForbiddenHostCodePoint(b)) return error.InvalidUrl;
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try percentEncodeAppend(alloc, &out, input, .c0);
        return try out.toOwnedSlice(alloc);
    }
    if (input.len == 0) return try alloc.dupe(u8, "");
    const decoded = try percentDecode(alloc, input);
    defer alloc.free(decoded);
    const domain = try domainToAscii(alloc, decoded);
    errdefer alloc.free(domain);
    if (endsInIpv4Number(domain)) {
        if (try parseIpv4(alloc, domain)) |ipv4| {
            alloc.free(domain);
            return ipv4;
        }
    }
    return domain;
}

pub const ParsedUrl = struct {
    scheme: []u8,
    username: []u8,
    password: []u8,
    has_authority: bool,
    host: []u8,
    port: ?u16,
    opaque_path: bool,
    path: []u8,
    has_query: bool,
    query: []u8,
    has_fragment: bool,
    fragment: []u8,

    pub fn deinit(self: *ParsedUrl, alloc: std.mem.Allocator) void {
        alloc.free(self.scheme);
        alloc.free(self.username);
        alloc.free(self.password);
        alloc.free(self.host);
        alloc.free(self.path);
        alloc.free(self.query);
        alloc.free(self.fragment);
    }

    pub fn formatHref(self: *const ParsedUrl, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, self.scheme);
        try out.append(alloc, ':');
        if (self.has_authority) {
            try out.appendSlice(alloc, "//");
            if (self.username.len > 0 or self.password.len > 0) {
                try out.appendSlice(alloc, self.username);
                if (self.password.len > 0) {
                    try out.append(alloc, ':');
                    try out.appendSlice(alloc, self.password);
                }
                try out.append(alloc, '@');
            }
            try out.appendSlice(alloc, self.host);
            if (self.port) |p| {
                var pbuf: [8]u8 = undefined;
                const pstr = std.fmt.bufPrint(&pbuf, ":{d}", .{p}) catch unreachable;
                try out.appendSlice(alloc, pstr);
            }
        }
        try out.appendSlice(alloc, self.path);
        if (self.has_query) {
            try out.append(alloc, '?');
            try out.appendSlice(alloc, self.query);
        }
        if (self.has_fragment) {
            try out.append(alloc, '#');
            try out.appendSlice(alloc, self.fragment);
        }
        return try out.toOwnedSlice(alloc);
    }
};

fn splitScheme(input: []const u8) ?struct { scheme: []const u8, rest: []const u8 } {
    if (input.len == 0 or !isSchemeStart(input[0])) return null;
    var i: usize = 1;
    while (i < input.len and isSchemeChar(input[i])) : (i += 1) {}
    if (i < input.len and input[i] == ':') {
        return .{ .scheme = input[0..i], .rest = input[i + 1 ..] };
    }
    return null;
}

fn isSlash(b: u8, special: bool) bool {
    return b == '/' or (special and b == '\\');
}

fn parseAuthority(
    alloc: std.mem.Allocator,
    auth: []const u8,
    special: bool,
    out_user: *[]u8,
    out_pass: *[]u8,
    out_host: *[]u8,
    out_port: *?u16,
) Error!void {
    var userinfo: []const u8 = "";
    var hostport = auth;
    var has_at = false;
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| {
        has_at = true;
        userinfo = auth[0..at];
        hostport = auth[at + 1 ..];
    }
    var user_owned = false;
    var pass_owned = false;
    errdefer if (user_owned) alloc.free(out_user.*);
    errdefer if (pass_owned) alloc.free(out_pass.*);
    if (userinfo.len > 0) {
        var u_list: std.ArrayList(u8) = .empty;
        errdefer u_list.deinit(alloc);
        var p_list: std.ArrayList(u8) = .empty;
        errdefer p_list.deinit(alloc);
        if (std.mem.indexOfScalar(u8, userinfo, ':')) |ci| {
            try percentEncodeAppend(alloc, &u_list, userinfo[0..ci], .userinfo);
            try percentEncodeAppend(alloc, &p_list, userinfo[ci + 1 ..], .userinfo);
        } else {
            try percentEncodeAppend(alloc, &u_list, userinfo, .userinfo);
        }
        out_user.* = try u_list.toOwnedSlice(alloc);
        user_owned = true;
        out_pass.* = try p_list.toOwnedSlice(alloc);
        pass_owned = true;
    } else {
        out_user.* = try alloc.dupe(u8, "");
        user_owned = true;
        out_pass.* = try alloc.dupe(u8, "");
        pass_owned = true;
    }

    var host_raw = hostport;
    var port_val: ?u16 = null;
    var has_colon_port = false;
    if (hostport.len > 0 and hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidUrl;
        host_raw = hostport[0 .. close + 1];
        if (close + 1 < hostport.len) {
            if (hostport[close + 1] != ':') return error.InvalidUrl;
            has_colon_port = true;
            const pstr = hostport[close + 2 ..];
            if (pstr.len > 0) {
                for (pstr) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidUrl;
                port_val = std.fmt.parseInt(u16, pstr, 10) catch return error.InvalidUrl;
            }
        }
    } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |ci| {
        has_colon_port = true;
        host_raw = hostport[0..ci];
        const pstr = hostport[ci + 1 ..];
        if (pstr.len > 0) {
            for (pstr) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidUrl;
            port_val = std.fmt.parseInt(u16, pstr, 10) catch return error.InvalidUrl;
        }
    }
    if (host_raw.len == 0 and (special or has_at or has_colon_port)) return error.InvalidUrl;
    out_host.* = try parseHost(alloc, host_raw, !special);
    out_port.* = port_val;
}

fn normalizeSpecialPathAndEncode(
    alloc: std.mem.Allocator,
    raw_path: []const u8,
    special: bool,
    leading_slash: bool,
) ![]u8 {
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(alloc);

    var rest = raw_path;
    if (rest.len > 0 and isSlash(rest[0], special)) {
        rest = rest[1..];
    }
    for (0..rest.len + 1) |_| {
        var next_slash: ?usize = null;
        for (rest, 0..) |b, i| {
            if (isSlash(b, special)) {
                next_slash = i;
                break;
            }
        }
        const seg = if (next_slash) |idx| rest[0..idx] else rest;
        if (std.mem.eql(u8, seg, "..") or
            std.ascii.eqlIgnoreCase(seg, ".%2e") or
            std.ascii.eqlIgnoreCase(seg, "%2e.") or
            std.ascii.eqlIgnoreCase(seg, "%2e%2e"))
        {
            if (segments.items.len > 0) _ = segments.pop();
            if (next_slash == null) {
                try segments.append(alloc, "");
            }
        } else if (std.mem.eql(u8, seg, ".") or std.ascii.eqlIgnoreCase(seg, "%2e")) {
            if (next_slash == null) {
                try segments.append(alloc, "");
            }
        } else {
            try segments.append(alloc, seg);
        }
        if (next_slash) |idx| {
            rest = rest[idx + 1 ..];
        } else {
            break;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (segments.items, 0..) |seg, idx| {
        if (leading_slash or idx > 0) try out.append(alloc, '/');
        try percentEncodeAppend(alloc, &out, seg, .path);
    }
    if (out.items.len == 0 and leading_slash) {
        try out.append(alloc, '/');
    }
    return try out.toOwnedSlice(alloc);
}

fn splitQueryAndFragment(rest: []const u8) struct { before: []const u8, has_q: bool, q: []const u8, has_f: bool, f: []const u8 } {
    var before = rest;
    var has_f = false;
    var f: []const u8 = "";
    if (std.mem.indexOfScalar(u8, before, '#')) |hi| {
        has_f = true;
        f = before[hi + 1 ..];
        before = before[0..hi];
    }
    var has_q = false;
    var q: []const u8 = "";
    if (std.mem.indexOfScalar(u8, before, '?')) |qi| {
        has_q = true;
        q = before[qi + 1 ..];
        before = before[0..qi];
    }
    return .{ .before = before, .has_q = has_q, .q = q, .has_f = has_f, .f = f };
}

fn findAuthorityEnd(s: []const u8, special: bool) usize {
    for (s, 0..) |b, i| {
        if (b == '?' or b == '#' or b == '/' or (special and b == '\\')) return i;
    }
    return s.len;
}

const EncodedTail = struct {
    query: []u8,
    fragment: []u8,
};

fn encodeQueryAndFragment(
    alloc: std.mem.Allocator,
    has_q: bool,
    q: []const u8,
    has_f: bool,
    f: []const u8,
    query_set: EncodeSet,
) Error!EncodedTail {
    assert(query_set == .query or query_set == .special_query);
    var q_list: std.ArrayList(u8) = .empty;
    errdefer q_list.deinit(alloc);
    if (has_q) try percentEncodeAppend(alloc, &q_list, q, query_set);
    var f_list: std.ArrayList(u8) = .empty;
    errdefer f_list.deinit(alloc);
    if (has_f) try percentEncodeAppend(alloc, &f_list, f, .fragment);
    const query = try q_list.toOwnedSlice(alloc);
    errdefer alloc.free(query);
    const fragment = try f_list.toOwnedSlice(alloc);
    return .{
        .query = query,
        .fragment = fragment,
    };
}

fn parseSpecialScheme(
    alloc: std.mem.Allocator,
    scheme: []u8,
    sp_rest: []const u8,
) Error!ParsedUrl {
    assert(isSpecialScheme(scheme));
    assert(!std.mem.eql(u8, scheme, "file"));
    var rest = sp_rest;
    while (rest.len > 0 and isSlash(rest[0], true)) : (rest = rest[1..]) {}
    const auth_end = findAuthorityEnd(rest, true);
    const tail = splitQueryAndFragment(rest[auth_end..]);

    var user: []u8 = undefined;
    var pass: []u8 = undefined;
    var host: []u8 = undefined;
    var port: ?u16 = null;
    try parseAuthority(alloc, rest[0..auth_end], true, &user, &pass, &host, &port);
    errdefer {
        alloc.free(user);
        alloc.free(pass);
        alloc.free(host);
    }
    if (port) |pv| {
        if (defaultPortForScheme(scheme)) |dp| {
            if (pv == dp) port = null;
        }
    }
    const path = try normalizeSpecialPathAndEncode(alloc, tail.before, true, true);
    errdefer alloc.free(path);
    const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, .special_query);
    return .{
        .scheme = scheme,
        .username = user,
        .password = pass,
        .has_authority = true,
        .host = host,
        .port = port,
        .opaque_path = false,
        .path = path,
        .has_query = tail.has_q,
        .query = enc.query,
        .has_fragment = tail.has_f,
        .fragment = enc.fragment,
    };
}

fn isWindowsDriveSeg(seg: []const u8) bool {
    return seg.len == 2 and std.ascii.isAlphabetic(seg[0]) and (seg[1] == ':' or seg[1] == '|');
}

fn startsWithWindowsDrive(s: []const u8) bool {
    return s.len >= 2 and isWindowsDriveSeg(s[0..2]) and
        (s.len == 2 or s[2] == '/' or s[2] == '\\' or s[2] == '?' or s[2] == '#');
}

fn normalizeFileDriveInPath(path: []u8) void {
    if (path.len >= 3 and path[0] == '/' and isWindowsDriveSeg(path[1..3])) {
        if (path.len == 3 or path[3] == '/') path[2] = ':';
    }
}

fn parseFileScheme(alloc: std.mem.Allocator, scheme: []u8, sp_rest: []const u8) Error!ParsedUrl {
    assert(std.mem.eql(u8, scheme, "file"));
    var rest = sp_rest;
    var slash_count: usize = 0;
    while (slash_count < rest.len and isSlash(rest[slash_count], true)) : (slash_count += 1) {}
    rest = rest[slash_count..];
    var host: []u8 = try alloc.dupe(u8, "");
    errdefer alloc.free(host);
    var path_raw = rest;
    if (slash_count == 2) {
        const auth_end = findAuthorityEnd(rest, true);
        const h_raw = rest[0..auth_end];
        if (!(h_raw.len == 2 and std.ascii.isAlphabetic(h_raw[0]) and (h_raw[1] == ':' or h_raw[1] == '|'))) {
            alloc.free(host);
            host = if (std.ascii.eqlIgnoreCase(h_raw, "localhost"))
                try alloc.dupe(u8, "")
            else
                try parseHost(alloc, h_raw, false);
            path_raw = rest[auth_end..];
        }
    }
    const tail = splitQueryAndFragment(path_raw);
    const path = if (slash_count >= 4) blk: {
        // file://// or file:\\\\ keeps leading empty path segments.
        var extra: std.ArrayList(u8) = .empty;
        errdefer extra.deinit(alloc);
        const norm = try normalizeSpecialPathAndEncode(alloc, tail.before, true, true);
        defer alloc.free(norm);
        const extra_slashes = @min(slash_count - 3, 1);
        for (0..extra_slashes) |_| try extra.append(alloc, '/');
        try extra.appendSlice(alloc, norm);
        break :blk try extra.toOwnedSlice(alloc);
    } else try normalizeSpecialPathAndEncode(alloc, tail.before, true, true);
    normalizeFileDriveInPath(path);
    errdefer alloc.free(path);
    const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, .query);
    return .{
        .scheme = scheme,
        .username = try alloc.dupe(u8, ""),
        .password = try alloc.dupe(u8, ""),
        .has_authority = true,
        .host = host,
        .port = null,
        .opaque_path = false,
        .path = path,
        .has_query = tail.has_q,
        .query = enc.query,
        .has_fragment = tail.has_f,
        .fragment = enc.fragment,
    };
}

fn parseNonSpecialScheme(alloc: std.mem.Allocator, scheme: []u8, sp_rest: []const u8) Error!ParsedUrl {
    assert(!isSpecialScheme(scheme));
    if (std.mem.startsWith(u8, sp_rest, "//")) {
        const rest = sp_rest[2..];
        const auth_end = findAuthorityEnd(rest, false);
        const tail = splitQueryAndFragment(rest[auth_end..]);
        var user: []u8 = undefined;
        var pass: []u8 = undefined;
        var host: []u8 = undefined;
        var port: ?u16 = null;
        try parseAuthority(alloc, rest[0..auth_end], false, &user, &pass, &host, &port);
        errdefer {
            alloc.free(user);
            alloc.free(pass);
            alloc.free(host);
        }
        const path = if (tail.before.len == 0) try alloc.dupe(u8, "") else try normalizeSpecialPathAndEncode(alloc, tail.before, false, true);
        errdefer alloc.free(path);
        const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, .query);
        return .{
            .scheme = scheme,
            .username = user,
            .password = pass,
            .has_authority = true,
            .host = host,
            .port = port,
            .opaque_path = false,
            .path = path,
            .has_query = tail.has_q,
            .query = enc.query,
            .has_fragment = tail.has_f,
            .fragment = enc.fragment,
        };
    }

    const tail = splitQueryAndFragment(sp_rest);
    const is_slash_path = sp_rest.len > 0 and sp_rest[0] == '/';
    const path = if (is_slash_path)
        try normalizeSpecialPathAndEncode(alloc, tail.before, false, true)
    else blk: {
        var p_list: std.ArrayList(u8) = .empty;
        errdefer p_list.deinit(alloc);
        try percentEncodeAppend(alloc, &p_list, tail.before, .c0);
        if ((tail.has_q or tail.has_f) and p_list.items.len > 0 and p_list.items[p_list.items.len - 1] == ' ') {
            p_list.items.len -= 1;
            try p_list.appendSlice(alloc, "%20");
        }
        break :blk try p_list.toOwnedSlice(alloc);
    };
    errdefer alloc.free(path);
    const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, .query);
    return .{
        .scheme = scheme,
        .username = try alloc.dupe(u8, ""),
        .password = try alloc.dupe(u8, ""),
        .has_authority = false,
        .host = try alloc.dupe(u8, ""),
        .port = null,
        .opaque_path = !is_slash_path,
        .path = path,
        .has_query = tail.has_q,
        .query = enc.query,
        .has_fragment = tail.has_f,
        .fragment = enc.fragment,
    };
}

pub fn parse(alloc: std.mem.Allocator, raw_input: []const u8, raw_base: ?[]const u8) Error!ParsedUrl {
    const input = try preprocessUrlInput(alloc, raw_input, true);
    defer alloc.free(input);

    var base_parsed: ?ParsedUrl = null;
    defer if (base_parsed) |*bp| bp.deinit(alloc);
    if (raw_base) |rb| {
        base_parsed = try parse(alloc, rb, null);
    }

    if (splitScheme(input)) |sp| {
        const scheme = try alloc.dupe(u8, sp.scheme);
        errdefer alloc.free(scheme);
        for (scheme) |*ch| ch.* = std.ascii.toLower(ch.*);
        if (std.mem.eql(u8, scheme, "file")) {
            if (base_parsed) |base| {
                const two_slashes = sp.rest.len >= 2 and isSlash(sp.rest[0], true) and isSlash(sp.rest[1], true);
                if (std.mem.eql(u8, base.scheme, "file") and !two_slashes and
                    !startsWithWindowsDrive(sp.rest))
                {
                    alloc.free(scheme);
                    return try parseRelativeWithBase(alloc, sp.rest, &base);
                }
            }
            return try parseFileScheme(alloc, scheme, sp.rest);
        }
        if (isSpecialScheme(scheme)) {
            if (base_parsed) |base| {
                const two_slashes = sp.rest.len >= 2 and isSlash(sp.rest[0], true) and isSlash(sp.rest[1], true);
                if (std.mem.eql(u8, scheme, base.scheme) and !two_slashes) {
                    alloc.free(scheme);
                    return try parseRelativeWithBase(alloc, sp.rest, &base);
                }
            }
            return try parseSpecialScheme(alloc, scheme, sp.rest);
        }
        return try parseNonSpecialScheme(alloc, scheme, sp.rest);
    }

    const base = base_parsed orelse return error.InvalidUrl;
    return try parseRelativeWithBase(alloc, input, &base);
}

fn parseSchemeRelative(alloc: std.mem.Allocator, raw_rest: []const u8, base: *const ParsedUrl) Error!ParsedUrl {
    const special = isSpecialScheme(base.scheme);
    var rest = raw_rest;
    if (special and !std.mem.eql(u8, base.scheme, "file")) {
        while (rest.len > 0 and isSlash(rest[0], true)) : (rest = rest[1..]) {}
    }
    const auth_end = findAuthorityEnd(rest, special);
    const auth = rest[0..auth_end];
    const tail = splitQueryAndFragment(rest[auth_end..]);
    var user: []u8 = undefined;
    var pass: []u8 = undefined;
    var host: []u8 = undefined;
    var port: ?u16 = null;
    if (std.mem.eql(u8, base.scheme, "file")) {
        user = try alloc.dupe(u8, "");
        pass = try alloc.dupe(u8, "");
        const auth_is_drive = startsWithWindowsDrive(auth);
        if (auth_is_drive) {
            host = try alloc.dupe(u8, "");
            const tail2 = splitQueryAndFragment(rest);
            var path2 = try normalizeSpecialPathAndEncode(alloc, tail2.before, true, true);
            if (path2.len < 3 or !isWindowsDriveSeg(path2[1..3])) {
                const prefix = [_]u8{ '/', auth[0], ':' };
                const restored = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, path2 });
                alloc.free(path2);
                path2 = restored;
            }
            normalizeFileDriveInPath(path2);
            errdefer alloc.free(path2);
            const enc2 = try encodeQueryAndFragment(alloc, tail2.has_q, tail2.q, tail2.has_f, tail2.f, .query);
            return .{
                .scheme = try alloc.dupe(u8, base.scheme),
                .username = user,
                .password = pass,
                .has_authority = true,
                .host = host,
                .port = null,
                .opaque_path = false,
                .path = path2,
                .has_query = tail2.has_q,
                .query = enc2.query,
                .has_fragment = tail2.has_f,
                .fragment = enc2.fragment,
            };
        }
        host = if (std.ascii.eqlIgnoreCase(auth, "localhost")) try alloc.dupe(u8, "") else try parseHost(alloc, auth, false);
    } else {
        try parseAuthority(alloc, auth, special, &user, &pass, &host, &port);
    }
    errdefer {
        alloc.free(user);
        alloc.free(pass);
        alloc.free(host);
    }
    if (port) |pv| {
        if (defaultPortForScheme(base.scheme)) |dp| {
            if (pv == dp) port = null;
        }
    }
    const path = if (!special and tail.before.len == 0) try alloc.dupe(u8, "") else try normalizeSpecialPathAndEncode(alloc, tail.before, special, true);
    errdefer alloc.free(path);
    const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, if (special) .special_query else .query);
    return .{
        .scheme = try alloc.dupe(u8, base.scheme),
        .username = user,
        .password = pass,
        .has_authority = true,
        .host = host,
        .port = port,
        .opaque_path = false,
        .path = path,
        .has_query = tail.has_q,
        .query = enc.query,
        .has_fragment = tail.has_f,
        .fragment = enc.fragment,
    };
}

fn parseRelativeWithBase(alloc: std.mem.Allocator, input: []const u8, base: *const ParsedUrl) Error!ParsedUrl {
    assert(base.scheme.len > 0);
    const special = isSpecialScheme(base.scheme);

    if (input.len == 0 or input[0] == '#') {
        var f_list: std.ArrayList(u8) = .empty;
        errdefer f_list.deinit(alloc);
        if (input.len > 0) try percentEncodeAppend(alloc, &f_list, input[1..], .fragment);
        const scheme = try alloc.dupe(u8, base.scheme);
        errdefer alloc.free(scheme);
        const username = try alloc.dupe(u8, base.username);
        errdefer alloc.free(username);
        const password = try alloc.dupe(u8, base.password);
        errdefer alloc.free(password);
        const host = try alloc.dupe(u8, base.host);
        errdefer alloc.free(host);
        const path = try alloc.dupe(u8, base.path);
        errdefer alloc.free(path);
        const query = try alloc.dupe(u8, base.query);
        errdefer alloc.free(query);
        return .{
            .scheme = scheme,
            .username = username,
            .password = password,
            .has_authority = base.has_authority,
            .host = host,
            .port = base.port,
            .opaque_path = base.opaque_path,
            .path = path,
            .has_query = base.has_query,
            .query = query,
            .has_fragment = input.len > 0,
            .fragment = try f_list.toOwnedSlice(alloc),
        };
    }

    if (base.opaque_path) return error.InvalidUrl;

    if (input[0] == '?') {
        const tail = splitQueryAndFragment(input);
        const enc = try encodeQueryAndFragment(alloc, true, tail.q, tail.has_f, tail.f, if (special) .special_query else .query);
        return .{
            .scheme = try alloc.dupe(u8, base.scheme),
            .username = try alloc.dupe(u8, base.username),
            .password = try alloc.dupe(u8, base.password),
            .has_authority = base.has_authority,
            .host = try alloc.dupe(u8, base.host),
            .port = base.port,
            .opaque_path = false,
            .path = try alloc.dupe(u8, base.path),
            .has_query = true,
            .query = enc.query,
            .has_fragment = tail.has_f,
            .fragment = enc.fragment,
        };
    }

    if (input.len >= 2 and isSlash(input[0], special) and isSlash(input[1], special)) {
        return try parseSchemeRelative(alloc, input[2..], base);
    }

    const is_file = std.mem.eql(u8, base.scheme, "file");
    const tail = splitQueryAndFragment(input);
    const base_has_drive = is_file and base.path.len >= 3 and base.path[0] == '/' and isWindowsDriveSeg(base.path[1..3]);
    const input_is_drive = is_file and startsWithWindowsDrive(tail.before);
    const path = if (tail.before.len == 0 and is_file)
        try alloc.dupe(u8, base.path)
    else if (input_is_drive)
        try normalizeSpecialPathAndEncode(alloc, tail.before, true, true)
    else if (isSlash(tail.before[0], special)) blk: {
        if (base_has_drive and !(tail.before.len >= 3 and isWindowsDriveSeg(tail.before[1..3]))) {
            const combined = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base.path[0..3], tail.before });
            defer alloc.free(combined);
            break :blk try normalizeSpecialPathAndEncode(alloc, combined, special, true);
        }
        break :blk try normalizeSpecialPathAndEncode(alloc, tail.before, special, true);
    } else blk: {
        const dir_end = if (std.mem.lastIndexOfScalar(u8, base.path, '/')) |idx| idx + 1 else 0;
        const merged = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base.path[0..dir_end], tail.before });
        defer alloc.free(merged);
        const norm = try normalizeSpecialPathAndEncode(alloc, merged, special, true);
        if (base_has_drive and (norm.len < 3 or !isWindowsDriveSeg(norm[1..3]))) {
            const restored = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base.path[0..3], norm });
            alloc.free(norm);
            break :blk restored;
        }
        break :blk norm;
    };
    if (is_file) normalizeFileDriveInPath(path);
    errdefer alloc.free(path);
    const enc = try encodeQueryAndFragment(alloc, tail.has_q, tail.q, tail.has_f, tail.f, if (special) .special_query else .query);
    return .{
        .scheme = try alloc.dupe(u8, base.scheme),
        .username = try alloc.dupe(u8, base.username),
        .password = try alloc.dupe(u8, base.password),
        .has_authority = base.has_authority,
        .host = try alloc.dupe(u8, base.host),
        .port = base.port,
        .opaque_path = false,
        .path = path,
        .has_query = tail.has_q,
        .query = enc.query,
        .has_fragment = tail.has_f,
        .fragment = enc.fragment,
    };
}

test "whatwg_url parses tabs/newlines, backslashes, IPv4, IPv6, and opaque bases" {
    const a = std.testing.allocator;
    var url1 = try parse(a, "http://example\t.\norg/a\\b/../c", null);
    defer url1.deinit(a);
    try std.testing.expectEqualStrings("example.org", url1.host);
    try std.testing.expectEqualStrings("/a/c", url1.path);

    var url2 = try parse(a, "http://127.1:80/", null);
    defer url2.deinit(a);
    try std.testing.expectEqualStrings("127.0.0.1", url2.host);
    try std.testing.expectEqual(@as(?u16, null), url2.port);

    var url3 = try parse(a, "http://[2001:0db8:0000:0000:0000:ff00:0042:8329]/", null);
    defer url3.deinit(a);
    try std.testing.expectEqualStrings("[2001:db8::ff00:42:8329]", url3.host);

    try std.testing.expectError(error.InvalidUrl, parse(a, "undefined", "aaa:b"));

    // IPv4 hex/octal/overflow & IPv6 embedded IPv4
    var url4 = try parse(a, "http://0x7f.0.0.1/", null);
    defer url4.deinit(a);
    try std.testing.expectEqualStrings("127.0.0.1", url4.host);
    var url5 = try parse(a, "http://[::ffff:192.0.2.1]/", null);
    defer url5.deinit(a);
    try std.testing.expectEqualStrings("[::ffff:c000:201]", url5.host);
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://256.0.0.1/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://[1:2:3/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://[1:2:3::4::5]/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://[::1.2.3.256]/", null));

    // file: localhost, host, and non-special opaque/authority
    var f1 = try parse(a, "file://localhost/tmp/a", null);
    defer f1.deinit(a);
    try std.testing.expectEqualStrings("", f1.host);
    try std.testing.expectEqualStrings("/tmp/a", f1.path);
    var f2 = try parse(a, "file://myhost/tmp/a?q=1#h", null);
    defer f2.deinit(a);
    try std.testing.expectEqualStrings("myhost", f2.host);
    var ns = try parse(a, "custom://u:p@host:90/p?q=1#f", null);
    defer ns.deinit(a);
    try std.testing.expectEqualStrings("host", ns.host);
    try std.testing.expectEqual(@as(?u16, 90), ns.port);
    try std.testing.expectError(error.InvalidUrl, parse(a, "custom://bad host/", null));

    // Same-scheme relative and opaque-base hash
    var r1 = try parse(a, "http:sub?x=1#y", "http://example.org/dir/file");
    defer r1.deinit(a);
    try std.testing.expectEqualStrings("/dir/sub", r1.path);
    var r2 = try parse(a, "#frag", "aaa:b");
    defer r2.deinit(a);
    try std.testing.expectEqualStrings("frag", r2.fragment);
    var r3 = try parse(a, "//other.org/p", "file:///tmp/x");
    defer r3.deinit(a);
    try std.testing.expectEqualStrings("other.org", r3.host);
    var r4 = try parse(a, "/x/y/.././z", "http://example.org/a");
    defer r4.deinit(a);
    try std.testing.expectEqualStrings("/x/z", r4.path);
    var r5 = try parse(a, "", "http://example.org/a?q=1#h");
    defer r5.deinit(a);
    try std.testing.expectEqualStrings("q=1", r5.query);
    var r6 = try parse(a, "?nq=2#nf", "http://example.org/a?q=1");
    defer r6.deinit(a);
    try std.testing.expectEqualStrings("nq=2", r6.query);
    var r7 = try parse(a, "http://010.0.0.1./", null);
    defer r7.deinit(a);
    try std.testing.expectEqualStrings("8.0.0.1", r7.host);
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://example.org:99999/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://example.org:abc/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://[1:2:3:4:5:6:7:8:9]/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://[1:2:3]/", null));
}

test "whatwg_url IDNA, file drives, opaque paths, and scheme-relative edge cases" {
    const a = std.testing.allocator;

    // IDNA Punycode, non-transitional ß, ignored & disallowed chars, single-dot host, surrogates
    var idn1 = try parse(a, "http://é@É.example。com/", null);
    defer idn1.deinit(a);
    try std.testing.expectEqualStrings("xn--9ca.example.com", idn1.host);

    var idn2 = try parse(a, "https://ß/", null);
    defer idn2.deinit(a);
    try std.testing.expectEqualStrings("xn--zca", idn2.host);

    var idn3 = try parse(a, "http://GOO\xE2\x80\x8Bgoo\xEF\xBC\xA1.com/", null);
    defer idn3.deinit(a);
    try std.testing.expectEqualStrings("googooa.com", idn3.host);

    var dot = try parse(a, "http://./", null);
    defer dot.deinit(a);
    try std.testing.expectEqualStrings(".", dot.host);

    try std.testing.expectError(error.InvalidUrl, parse(a, "https://\xC2\xAD/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://\xC2\xA0/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "http://\xED\xA0\x80.com/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "sc://@/", null));
    try std.testing.expectError(error.InvalidUrl, parse(a, "sc://:12/", null));

    // file: Windows drive letters & relative file: resolution
    var f_drv = try parse(a, "file:///c|/m", null);
    defer f_drv.deinit(a);
    try std.testing.expectEqualStrings("/c:/m", f_drv.path);

    var f_extra = try parse(a, "file:\\\\\\\\", null);
    defer f_extra.deinit(a);
    try std.testing.expectEqualStrings("//", f_extra.path);

    var f_rel1 = try parse(a, "file:test", "file:///tmp/mock/path");
    defer f_rel1.deinit(a);
    try std.testing.expectEqualStrings("/tmp/mock/test", f_rel1.path);

    var f_rel2 = try parse(a, "//d:/..", "file:///C:/a/b");
    defer f_rel2.deinit(a);
    try std.testing.expectEqualStrings("/d:/", f_rel2.path);

    var f_rel3 = try parse(a, "C|/foo/bar", "file:///tmp/mock/path");
    defer f_rel3.deinit(a);
    try std.testing.expectEqualStrings("/C:/foo/bar", f_rel3.path);

    var f_rel4 = try parse(a, "/", "file:///C:/a/b");
    defer f_rel4.deinit(a);
    try std.testing.expectEqualStrings("/C:/", f_rel4.path);

    var f_rel5 = try parse(a, "..", "file:///C:/");
    defer f_rel5.deinit(a);
    try std.testing.expectEqualStrings("/C:/", f_rel5.path);

    var f_rel6 = try parse(a, "file:", "file:///test?test#test");
    defer f_rel6.deinit(a);
    try std.testing.expectEqualStrings("/test", f_rel6.path);

    // Special scheme-relative triple slash
    var sr = try parse(a, "///example.org/../path", "http://other.org/");
    defer sr.deinit(a);
    try std.testing.expectEqualStrings("example.org", sr.host);
    try std.testing.expectEqualStrings("/path", sr.path);

    // Opaque path trailing space before query/fragment & backtick in query vs ^ in path
    var opq = try parse(a, "non-special:opaque  ?`#`", null);
    defer opq.deinit(a);
    try std.testing.expectEqualStrings("opaque %20", opq.path);
    try std.testing.expectEqualStrings("`", opq.query);
    try std.testing.expectEqualStrings("%60", opq.fragment);

    var p_caret = try parse(a, "http://h/^?`", null);
    defer p_caret.deinit(a);
    try std.testing.expectEqualStrings("/%5E", p_caret.path);
    try std.testing.expectEqualStrings("`", p_caret.query);

    // Uppercase IPv6 hex, percentDecode, CESU-8 surrogate preprocessing, mixed ASCII+Unicode punycode
    var v6u = try parse(a, "http://[2001:DB8::1]/", null);
    defer v6u.deinit(a);
    try std.testing.expectEqualStrings("[2001:db8::1]", v6u.host);

    const dec = try percentDecode(a, "a%41%ZZb");
    defer a.free(dec);
    try std.testing.expectEqualStrings("aA%ZZb", dec);

    const pre = try preprocessUrlInput(a, " \xED\xA0\x80x\t ", true);
    defer a.free(pre);
    try std.testing.expectEqualStrings("\xEF\xBF\xBDx", pre);

    var puny_mix = try parse(a, "http://caf\xC3\xA9.example/\xF0\x9F\x98\x80", null);
    defer puny_mix.deinit(a);
    try std.testing.expectEqualStrings("xn--caf-dma.example", puny_mix.host);

    var puny_adapt = try parse(a, "http://a\xF0\x9F\x98\x80.example/", null);
    defer puny_adapt.deinit(a);
    try std.testing.expect(std.mem.startsWith(u8, puny_adapt.host, "xn--"));

    var rel_dp = try parse(a, "//host:80/p", "http://base/");
    defer rel_dp.deinit(a);
    try std.testing.expectEqual(@as(?u16, null), rel_dp.port);

    var rel_frag = try parse(a, "#frag", "http://base/path");
    defer rel_frag.deinit(a);
    try std.testing.expectEqualStrings("/path", rel_frag.path);
    try std.testing.expectEqualStrings("frag", rel_frag.fragment);
}

test "whatwg_url FailingAllocator OOM cleanup" {
    for (0..64) |fail_idx| {
        var fa_state = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        const fa = fa_state.allocator();
        if (percentDecode(fa, "a%41b")) |s| fa.free(s) else |_| {}
        if (preprocessUrlInput(fa, " a\xED\xA0\x80b ", true)) |s| fa.free(s) else |_| {}
        var arena = std.heap.ArenaAllocator.init(fa);
        defer arena.deinit();
        const aa = arena.allocator();
        _ = parse(aa, "https://u:p@[2001:db8::1]:8080/a/b?q=1#f", null) catch {};
        _ = parse(aa, "file:////a/b?q=1#f", null) catch {};
        _ = parse(aa, "custom://u:p@h/p?q=1#f", null) catch {};
        _ = parse(aa, "custom:opaque ?q=1#f", null) catch {};
        _ = parse(aa, "//u:p@h:80/a?q=1#f", "http://base/x") catch {};
        _ = parse(aa, "#frag", "http://base/x") catch {};
    }

    // Direct allocator sweep (no arena) to cover errdefer cleanup paths and formatHref.
    const urls = [_]struct { input: []const u8, base: ?[]const u8 }{
        .{ .input = "http://user:pass@example.com:8080/p?q=1&r=2#frag", .base = null },
        .{ .input = "http://example.com", .base = null },
        .{ .input = "#onlyfrag", .base = "http://example.com/base/path" },
        .{ .input = "custom://u:p@host/p?a=1#b", .base = null },
        .{ .input = "file:///tmp/a?q=1#h", .base = null },
    };
    for (urls) |tc| {
        var ok = try parse(std.testing.allocator, tc.input, tc.base);
        defer ok.deinit(std.testing.allocator);
        const href = try ok.formatHref(std.testing.allocator);
        defer std.testing.allocator.free(href);
        try std.testing.expect(href.len > 0);

        for (0..24) |fail_idx| {
            var fa_state = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
            const fa = fa_state.allocator();
            if (parse(fa, tc.input, tc.base)) |u_ok| {
                var u = u_ok;
                defer u.deinit(fa);
                if (u.formatHref(fa)) |h| fa.free(h) else |_| {}
            } else |_| {}
        }
    }
    var subdelim = try parse(std.testing.allocator, "http://example.com/a?x=$%&+,#f", null);
    defer subdelim.deinit(std.testing.allocator);
    const sub_href = try subdelim.formatHref(std.testing.allocator);
    defer std.testing.allocator.free(sub_href);
    try std.testing.expect(std.mem.indexOf(u8, sub_href, "$%&+,") != null);
}

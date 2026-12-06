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
    if (b == ' ' or b == '"' or b == '<' or b == '>' or b == '`') return true;
    if (set == .fragment) return false;
    // query set
    if (b == '#') return true;
    if (set == .query) return false;
    if (set == .special_query) return b == '\'';
    if (b == '\'') return false;
    // path set
    if (b == '?' or b == '{' or b == '}') return true;
    if (set == .path) return false;
    // userinfo set
    if (b == '/' or b == ':' or b == ';' or b == '=' or b == '@' or
        (b >= '[' and b <= '^') or b == '|') return true;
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
    const domain = try alloc.dupe(u8, decoded);
    errdefer alloc.free(domain);
    for (domain) |*b| {
        if (isForbiddenDomainCodePoint(b.*)) return error.InvalidUrl;
        b.* = std.ascii.toLower(b.*);
    }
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
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| {
        userinfo = auth[0..at];
        hostport = auth[at + 1 ..];
    }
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
        out_pass.* = try p_list.toOwnedSlice(alloc);
    } else {
        out_user.* = try alloc.dupe(u8, "");
        out_pass.* = try alloc.dupe(u8, "");
    }

    var host_raw = hostport;
    var port_val: ?u16 = null;
    if (hostport.len > 0 and hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidUrl;
        host_raw = hostport[0 .. close + 1];
        if (close + 1 < hostport.len) {
            if (hostport[close + 1] != ':') return error.InvalidUrl;
            const pstr = hostport[close + 2 ..];
            if (pstr.len > 0) {
                for (pstr) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidUrl;
                port_val = std.fmt.parseInt(u16, pstr, 10) catch return error.InvalidUrl;
            }
        }
    } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |ci| {
        host_raw = hostport[0..ci];
        const pstr = hostport[ci + 1 ..];
        if (pstr.len > 0) {
            for (pstr) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidUrl;
            port_val = std.fmt.parseInt(u16, pstr, 10) catch return error.InvalidUrl;
        }
    }
    if (special and host_raw.len == 0) return error.InvalidUrl;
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
    while (true) {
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
    return .{
        .query = try q_list.toOwnedSlice(alloc),
        .fragment = try f_list.toOwnedSlice(alloc),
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
    const path = try normalizeSpecialPathAndEncode(alloc, tail.before, true, true);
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
        if (std.mem.eql(u8, scheme, "file")) return try parseFileScheme(alloc, scheme, sp.rest);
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

fn parseSchemeRelative(alloc: std.mem.Allocator, rest: []const u8, base: *const ParsedUrl) Error!ParsedUrl {
    const special = isSpecialScheme(base.scheme);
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
        return .{
            .scheme = try alloc.dupe(u8, base.scheme),
            .username = try alloc.dupe(u8, base.username),
            .password = try alloc.dupe(u8, base.password),
            .has_authority = base.has_authority,
            .host = try alloc.dupe(u8, base.host),
            .port = base.port,
            .opaque_path = base.opaque_path,
            .path = try alloc.dupe(u8, base.path),
            .has_query = base.has_query,
            .query = try alloc.dupe(u8, base.query),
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

    const tail = splitQueryAndFragment(input);
    const path = if (isSlash(tail.before[0], special))
        try normalizeSpecialPathAndEncode(alloc, tail.before, special, true)
    else blk: {
        const dir_end = if (std.mem.lastIndexOfScalar(u8, base.path, '/')) |idx| idx + 1 else 0;
        const merged = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base.path[0..dir_end], tail.before });
        defer alloc.free(merged);
        break :blk try normalizeSpecialPathAndEncode(alloc, merged, special, true);
    };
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

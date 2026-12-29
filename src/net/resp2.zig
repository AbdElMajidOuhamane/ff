//! Pure RESP2 protocol codec and Redis URL parser.
//! Zero I/O and zero QuickJS dependencies; all bounds are explicit and
//! enforced with TigerStyle assertions and typed error sets.

const std = @import("std");
const assert = std.debug.assert;

pub const MAX_DEPTH: u8 = 16;
pub const MAX_ARRAY_LEN: usize = 16_384;
pub const MAX_BULK_LEN: usize = 16 * 1024 * 1024;
pub const MAX_HOST_LEN: usize = 255;
pub const MAX_AUTH_LEN: usize = 256;
pub const MAX_DB: u8 = 15;
pub const DEFAULT_PORT: u16 = 6379;

comptime {
    assert(MAX_DEPTH >= 1);
    assert(MAX_DEPTH <= 64);
    assert(MAX_ARRAY_LEN > 0);
    assert(MAX_BULK_LEN > 0);
    assert(MAX_HOST_LEN <= 255);
}

pub const RedisUrl = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    username: ?[]const u8,
    password: ?[]const u8,
    db: u8,
};

pub const UrlError = error{
    InvalidScheme,
    EmptyHost,
    HostTooLong,
    InvalidPort,
    InvalidDb,
    AuthTooLong,
    InvalidUrl,
};

pub fn parseUrl(raw: []const u8) UrlError!RedisUrl {
    const tls = if (std.mem.startsWith(u8, raw, "rediss://"))
        true
    else if (std.mem.startsWith(u8, raw, "redis://"))
        false
    else
        return error.InvalidScheme;

    var rest = if (tls) raw["rediss://".len..] else raw["redis://".len..];

    // Split optional /db path (and reject query/fragment junk with InvalidUrl if non-numeric).
    var db: u8 = 0;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash_idx| {
        const path_part = rest[slash_idx + 1 ..];
        rest = rest[0..slash_idx];
        if (path_part.len > 0) {
            const db_str = if (std.mem.indexOfScalar(u8, path_part, '?')) |q_idx|
                path_part[0..q_idx]
            else
                path_part;
            if (db_str.len > 0) {
                const parsed_db = std.fmt.parseInt(u16, db_str, 10) catch return error.InvalidDb;
                if (parsed_db > MAX_DB) return error.InvalidDb;
                db = @intCast(parsed_db);
            }
        }
    } else if (std.mem.indexOfScalar(u8, rest, '?')) |q_idx| {
        rest = rest[0..q_idx];
    }

    // Split optional user[:pass]@ authority.
    var username: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at_idx| {
        const auth_part = rest[0..at_idx];
        rest = rest[at_idx + 1 ..];
        if (std.mem.indexOfScalar(u8, auth_part, ':')) |colon_idx| {
            const u_part = auth_part[0..colon_idx];
            const p_part = auth_part[colon_idx + 1 ..];
            if (u_part.len > MAX_AUTH_LEN or p_part.len > MAX_AUTH_LEN) {
                return error.AuthTooLong;
            }
            if (u_part.len > 0) username = u_part;
            if (p_part.len > 0) password = p_part;
        } else if (auth_part.len > 0) {
            if (auth_part.len > MAX_AUTH_LEN) return error.AuthTooLong;
            password = auth_part;
        }
    }

    // Parse host[:port] (supporting bracketed IPv6 like [::1]:6379).
    var host: []const u8 = "";
    var port: u16 = DEFAULT_PORT;
    if (rest.len > 0 and rest[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidUrl;
        host = rest[1..close_bracket];
        const after = rest[close_bracket + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidUrl;
            const port_str = after[1..];
            if (port_str.len == 0) return error.InvalidPort;
            port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
            if (port == 0) return error.InvalidPort;
        }
    } else if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon_idx| {
        host = rest[0..colon_idx];
        const port_str = rest[colon_idx + 1 ..];
        if (port_str.len == 0) return error.InvalidPort;
        port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
    } else {
        host = rest;
    }

    if (host.len == 0) return error.EmptyHost;
    if (host.len > MAX_HOST_LEN) return error.HostTooLong;

    assert(port >= 1);
    assert(db <= MAX_DB);
    return .{
        .tls = tls,
        .host = host,
        .port = port,
        .username = username,
        .password = password,
        .db = db,
    };
}

fn decimalDigits(n: usize) usize {
    if (n == 0) return 1;
    var v = n;
    var d: usize = 0;
    while (v > 0) : (v /= 10) d += 1;
    return d;
}

pub fn encodedCommandLen(args: []const []const u8) usize {
    assert(args.len > 0);
    assert(args.len <= MAX_ARRAY_LEN);
    var total: usize = 1 + decimalDigits(args.len) + 2; // *<argc>\r\n
    for (args) |arg| {
        assert(arg.len <= MAX_BULK_LEN);
        total += 1 + decimalDigits(arg.len) + 2 + arg.len + 2; // $<len>\r\n<arg>\r\n
    }
    return total;
}

/// Encode a single RESP2 command array into `buf` with one upfront capacity reservation.
pub fn encodeCommand(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    args: []const []const u8,
) !void {
    if (args.len == 0 or args.len > MAX_ARRAY_LEN) return error.ArrayTooLarge;
    for (args) |arg| {
        if (arg.len > MAX_BULK_LEN) return error.BulkTooLarge;
    }

    const total = encodedCommandLen(args);
    try buf.ensureUnusedCapacity(alloc, total);
    const start_len = buf.items.len;

    var len_buf: [24]u8 = undefined;
    buf.appendAssumeCapacity('*');
    const argc_str = std.fmt.bufPrint(&len_buf, "{d}", .{args.len}) catch unreachable;
    buf.appendSliceAssumeCapacity(argc_str);
    buf.appendSliceAssumeCapacity("\r\n");

    for (args) |arg| {
        buf.appendAssumeCapacity('$');
        const arg_len_str = std.fmt.bufPrint(&len_buf, "{d}", .{arg.len}) catch unreachable;
        buf.appendSliceAssumeCapacity(arg_len_str);
        buf.appendSliceAssumeCapacity("\r\n");
        buf.appendSliceAssumeCapacity(arg);
        buf.appendSliceAssumeCapacity("\r\n");
    }

    assert(buf.items.len - start_len == total);
}

pub const RespValue = union(enum) {
    simple_string: []const u8,
    err: []const u8,
    integer: i64,
    bulk_string: []const u8,
    null_val,
    array: []RespValue,
};

pub const ParseError = error{
    ProtocolError,
    DepthExceeded,
    ArrayTooLarge,
    BulkTooLarge,
    OutOfMemory,
};

pub const ParseOutcome = union(enum) {
    incomplete,
    complete: struct {
        value: RespValue,
        consumed: usize,
    },
};

pub fn parseFrame(buf: []const u8, alloc: std.mem.Allocator) ParseError!ParseOutcome {
    const res = try parseAt(buf, 0, alloc, 0);
    return switch (res) {
        .incomplete => .incomplete,
        .complete => |c| .{ .complete = .{ .value = c.value, .consumed = c.next_pos } },
    };
}

const InternalOutcome = union(enum) {
    incomplete,
    complete: struct {
        value: RespValue,
        next_pos: usize,
    },
};

fn readLine(buf: []const u8, pos: usize) ParseError!?struct { line: []const u8, next_pos: usize } {
    assert(pos <= buf.len);
    const lf_rel = std.mem.indexOfScalar(u8, buf[pos..], '\n') orelse return null;
    if (lf_rel == 0) return error.ProtocolError;
    const lf_pos = pos + lf_rel;
    if (buf[lf_pos - 1] != '\r') return error.ProtocolError;
    return .{
        .line = buf[pos .. lf_pos - 1],
        .next_pos = lf_pos + 1,
    };
}

fn parseAt(
    buf: []const u8,
    pos: usize,
    alloc: std.mem.Allocator,
    depth: u8,
) ParseError!InternalOutcome {
    if (depth > MAX_DEPTH) return error.DepthExceeded;
    if (pos >= buf.len) return .incomplete;

    const prefix = buf[pos];
    const header = (try readLine(buf, pos + 1)) orelse return .incomplete;

    switch (prefix) {
        '+' => {
            return .{ .complete = .{
                .value = .{ .simple_string = header.line },
                .next_pos = header.next_pos,
            } };
        },
        '-' => {
            return .{ .complete = .{
                .value = .{ .err = header.line },
                .next_pos = header.next_pos,
            } };
        },
        ':' => {
            const val = std.fmt.parseInt(i64, header.line, 10) catch return error.ProtocolError;
            return .{ .complete = .{
                .value = .{ .integer = val },
                .next_pos = header.next_pos,
            } };
        },
        '$' => {
            const len_i64 = std.fmt.parseInt(i64, header.line, 10) catch return error.ProtocolError;
            if (len_i64 == -1) {
                return .{ .complete = .{
                    .value = .null_val,
                    .next_pos = header.next_pos,
                } };
            }
            if (len_i64 < -1) return error.ProtocolError;
            const len: usize = @intCast(len_i64);
            if (len > MAX_BULK_LEN) return error.BulkTooLarge;

            const data_start = header.next_pos;
            const data_end = std.math.add(usize, data_start, len) catch return error.BulkTooLarge;
            const frame_end = std.math.add(usize, data_end, 2) catch return error.BulkTooLarge;
            if (frame_end > buf.len) return .incomplete;
            if (buf[data_end] != '\r' or buf[data_end + 1] != '\n') return error.ProtocolError;

            return .{ .complete = .{
                .value = .{ .bulk_string = buf[data_start..data_end] },
                .next_pos = frame_end,
            } };
        },
        '*' => {
            const count_i64 = std.fmt.parseInt(i64, header.line, 10) catch return error.ProtocolError;
            if (count_i64 == -1) {
                return .{ .complete = .{
                    .value = .null_val,
                    .next_pos = header.next_pos,
                } };
            }
            if (count_i64 < -1) return error.ProtocolError;
            const count: usize = @intCast(count_i64);
            if (count > MAX_ARRAY_LEN) return error.ArrayTooLarge;

            if (depth == MAX_DEPTH) return error.DepthExceeded;

            const items = try alloc.alloc(RespValue, count);
            var cur = header.next_pos;
            for (items) |*slot| {
                const elem = try parseAt(buf, cur, alloc, depth + 1);
                switch (elem) {
                    .incomplete => return .incomplete,
                    .complete => |c| {
                        slot.* = c.value;
                        cur = c.next_pos;
                    },
                }
            }
            return .{ .complete = .{
                .value = .{ .array = items },
                .next_pos = cur,
            } };
        },
        else => return error.ProtocolError,
    }
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "parseUrl valid and invalid cases" {
    const url1 = try parseUrl("redis://127.0.0.1");
    try std.testing.expect(!url1.tls);
    try std.testing.expectEqualStrings("127.0.0.1", url1.host);
    try std.testing.expectEqual(@as(u16, 6379), url1.port);
    try std.testing.expect(url1.username == null);
    try std.testing.expect(url1.password == null);
    try std.testing.expectEqual(@as(u8, 0), url1.db);

    const url2 = try parseUrl("rediss://alice:s3cr3t@redis.internal:6380/5");
    try std.testing.expect(url2.tls);
    try std.testing.expectEqualStrings("redis.internal", url2.host);
    try std.testing.expectEqual(@as(u16, 6380), url2.port);
    try std.testing.expectEqualStrings("alice", url2.username.?);
    try std.testing.expectEqualStrings("s3cr3t", url2.password.?);
    try std.testing.expectEqual(@as(u8, 5), url2.db);

    const url3 = try parseUrl("redis://:onlypass@[::1]:16379/15");
    try std.testing.expect(!url3.tls);
    try std.testing.expectEqualStrings("::1", url3.host);
    try std.testing.expectEqual(@as(u16, 16379), url3.port);
    try std.testing.expect(url3.username == null);
    try std.testing.expectEqualStrings("onlypass", url3.password.?);
    try std.testing.expectEqual(@as(u8, 15), url3.db);

    const url4 = try parseUrl("redis://onlypass@127.0.0.1/2?foo=bar");
    try std.testing.expectEqualStrings("onlypass", url4.password.?);
    try std.testing.expectEqual(@as(u8, 2), url4.db);

    const url5 = try parseUrl("redis://127.0.0.1?foo=bar");
    try std.testing.expectEqualStrings("127.0.0.1", url5.host);

    var long_host: [268]u8 = undefined;
    @memcpy(long_host[0..8], "redis://");
    @memset(long_host[8..], 'a');
    var long_auth: [278]u8 = undefined;
    @memcpy(long_auth[0..8], "redis://");
    @memset(long_auth[8..268], 'x');
    @memcpy(long_auth[268..], "@127.0.0.1");
    try std.testing.expectError(error.HostTooLong, parseUrl(&long_host));
    try std.testing.expectError(error.AuthTooLong, parseUrl(&long_auth));
    var long_user_pass: [283]u8 = undefined;
    @memcpy(long_user_pass[0..13], "redis://user:");
    @memset(long_user_pass[13..273], 'p');
    @memcpy(long_user_pass[273..], "@127.0.0.1");
    try std.testing.expectError(error.AuthTooLong, parseUrl(&long_user_pass));
    try std.testing.expectError(error.InvalidUrl, parseUrl("redis://[::1"));
    try std.testing.expectError(error.InvalidUrl, parseUrl("redis://[::1]x"));
    try std.testing.expectError(error.InvalidPort, parseUrl("redis://[::1]:"));
    try std.testing.expectError(error.InvalidPort, parseUrl("redis://127.0.0.1:"));

    try std.testing.expectError(error.InvalidScheme, parseUrl("http://127.0.0.1"));
    try std.testing.expectError(error.EmptyHost, parseUrl("redis://"));
    try std.testing.expectError(error.InvalidPort, parseUrl("redis://127.0.0.1:0"));
    try std.testing.expectError(error.InvalidPort, parseUrl("redis://127.0.0.1:70000"));
    try std.testing.expectError(error.InvalidDb, parseUrl("redis://127.0.0.1/16"));
    try std.testing.expectError(error.InvalidDb, parseUrl("redis://127.0.0.1/abc"));
}

test "encodeCommand produces exact RESP2 wire bytes" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    try std.testing.expectError(error.ArrayTooLarge, encodeCommand(&buf, std.testing.allocator, &.{}));
    try encodeCommand(&buf, std.testing.allocator, &.{ "SET", "mykey", "hello\r\nworld" });
    try std.testing.expectEqualStrings(
        "*3\r\n$3\r\nSET\r\n$5\r\nmykey\r\n$12\r\nhello\r\nworld\r\n",
        buf.items,
    );

    // Parse back our own encoded command as a RESP2 array!
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try parseFrame(buf.items, arena.allocator());
    switch (out) {
        .incomplete => return error.TestUnexpectedResult,
        .complete => |c| {
            try std.testing.expectEqual(buf.items.len, c.consumed);
            try std.testing.expectEqual(@as(usize, 3), c.value.array.len);
            try std.testing.expectEqualStrings("SET", c.value.array[0].bulk_string);
            try std.testing.expectEqualStrings("mykey", c.value.array[1].bulk_string);
            try std.testing.expectEqualStrings("hello\r\nworld", c.value.array[2].bulk_string);
        },
    }
}

test "parseFrame handles all RESP2 types, fragmentation, and errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Simple string
    {
        const r = try parseFrame("+OK\r\n+PONG\r\n", alloc);
        try std.testing.expectEqualStrings("OK", r.complete.value.simple_string);
        try std.testing.expectEqual(@as(usize, 5), r.complete.consumed);
    }

    // Error
    {
        const r = try parseFrame("-ERR unknown command\r\n", alloc);
        try std.testing.expectEqualStrings("ERR unknown command", r.complete.value.err);
    }

    // Negative & positive integer
    {
        const r = try parseFrame(":-42\r\n", alloc);
        try std.testing.expectEqual(@as(i64, -42), r.complete.value.integer);
    }

    // Null bulk and null array
    {
        const r1 = try parseFrame("$-1\r\n", alloc);
        try std.testing.expect(r1.complete.value == .null_val);
        const r2 = try parseFrame("*-1\r\n", alloc);
        try std.testing.expect(r2.complete.value == .null_val);
    }

    // Nested array + byte-by-byte incomplete checks
    const nested = "*2\r\n*2\r\n$3\r\nfoo\r\n:7\r\n$-1\r\n";
    for (0..nested.len) |cut| {
        const inc = try parseFrame(nested[0..cut], alloc);
        try std.testing.expect(inc == .incomplete);
    }
    const full = try parseFrame(nested, alloc);
    try std.testing.expectEqual(nested.len, full.complete.consumed);
    try std.testing.expectEqual(@as(usize, 2), full.complete.value.array.len);
    try std.testing.expectEqualStrings("foo", full.complete.value.array[0].array[0].bulk_string);
    try std.testing.expectEqual(@as(i64, 7), full.complete.value.array[0].array[1].integer);
    try std.testing.expect(full.complete.value.array[1] == .null_val);

    // Protocol & bounds errors
    try std.testing.expectError(error.ProtocolError, parseFrame("?bad\r\n", alloc));
    try std.testing.expectError(error.ProtocolError, parseFrame("+OK\n", alloc));
    try std.testing.expectError(error.ProtocolError, parseFrame("$3\r\nabcXX", alloc));
    try std.testing.expectError(error.ProtocolError, parseFrame("$-2\r\n", alloc));
    try std.testing.expectError(error.BulkTooLarge, parseFrame("$99999999\r\n", alloc));
    try std.testing.expectError(error.ArrayTooLarge, parseFrame("*99999\r\n", alloc));

    // Depth limit enforcement (> MAX_DEPTH)
    var deep: [128]u8 = undefined;
    var pos: usize = 0;
    for (0..MAX_DEPTH + 1) |_| {
        @memcpy(deep[pos..][0..4], "*1\r\n");
        pos += 4;
    }
    @memcpy(deep[pos..][0..5], "+OK\r\n");
    pos += 5;
    try std.testing.expectError(error.DepthExceeded, parseFrame(deep[0..pos], alloc));
}

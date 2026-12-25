//! Zero-allocation hot-path regression tests, deterministic slot-pool
//! conservation stress tests, and negative-space boundary tests.

const std = @import("std");
const xev = @import("xev");
const CountingAllocator = @import("util/counting_allocator.zig").CountingAllocator;
const dns_wire = @import("net/dns_wire.zig");
const dns_native = @import("net/dns_native.zig");
const http_native = @import("net/http_native.zig");
const ws_native = @import("net/ws_native.zig");
const resp2 = @import("net/resp2.zig");
const udp_native = @import("net/udp_native.zig");
const tls = @import("net/tls.zig");
const timers = @import("event/timers.zig");
const readable_stream = @import("types/readable_stream.zig");
const writable_stream = @import("types/writable_stream.zig");
const ts_strip = @import("util/ts_strip.zig");
const semver = @import("commands/semver.zig");
const toml_native = @import("api/toml_native.zig");
const csv_native = @import("api/csv_native.zig");
const resilience = @import("api/resilience.zig");
const c = @import("c.zig").c;

test "zero-alloc hot paths: dns_wire, http_native, ws_native, ts_strip" {
    var ca: CountingAllocator = .{ .base = std.testing.allocator };
    _ = ca.allocator();

    // 1. DNS wire encode + parse
    var qbuf: [dns_wire.MAX_QUERY_LEN]u8 = undefined;
    const q = try dns_wire.encodeQuery(&qbuf, 0x1234, "api.example.com", .TXT);
    try std.testing.expect(q.len > 12);
    var resp: [128]u8 = @splat(0);
    std.mem.writeInt(u16, resp[0..2], 0x1234, .big);
    std.mem.writeInt(u16, resp[2..4], 0x8180, .big);
    std.mem.writeInt(u16, resp[4..6], 1, .big);
    std.mem.writeInt(u16, resp[6..8], 1, .big);
    const q_sec = "\x03api\x07example\x03com\x00\x00\x10\x00\x01";
    @memcpy(resp[12..][0..q_sec.len], q_sec);
    const ans = "\xc0\x0c\x00\x10\x00\x01\x00\x00\x00\x3c\x00\x0d\x0cv=spf1 ~all!";
    @memcpy(resp[12 + q_sec.len ..][0..ans.len], ans);
    var recs: [dns_wire.MAX_RECORDS]dns_wire.Record = undefined;
    var pool: [512]u8 = undefined;
    const pr = try dns_wire.parseResponse(resp[0 .. 12 + q_sec.len + ans.len], 0x1234, .TXT, "api.example.com", &recs, &pool);
    try std.testing.expectEqual(@as(usize, 1), pr.count);

    // 2. HTTP request parse
    const req_raw = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const parsed_req = http_native.parseRequest(req_raw, req_raw.len);
    try std.testing.expectEqualStrings("GET", parsed_req.method);

    // 3. WebSocket frame header parse
    const ws_raw = [_]u8{ 0x81, 0x05, 'h', 'e', 'l', 'l', 'o' };
    const ws_hdr = ws_native.parseHeader(&ws_raw).?;
    try std.testing.expectEqual(@as(u64, 5), ws_hdr.payload_len);

    // 4. TypeScript stripTypesInPlace
    var ts_buf = "const x: number = 42;".*;
    ts_strip.stripTypesInPlace(&ts_buf);

    // 5. RESP2 URL & integer frame parse
    const rurl = try resp2.parseUrl("redis://:secret@127.0.0.1:6379/2");
    try std.testing.expectEqual(@as(u16, 6379), rurl.port);
    const frame_out = try resp2.parseFrame(":42\r\n", ca.allocator());
    try std.testing.expect(frame_out == .complete);
    try std.testing.expectEqual(@as(usize, 5), frame_out.complete.consumed);

    // 6. Semver parseVersion
    const sv = try semver.parseVersion("1.2.3");
    try std.testing.expectEqual(@as(u32, 1), sv.major);

    // 7. Resilience CircuitBreakerState & computeRetryDelayMs
    var cb = resilience.CircuitBreakerState{ .failure_threshold = 2, .success_threshold = 1, .reset_timeout_ms = 100 };
    _ = cb.allow(10);
    cb.recordFailure(10);
    _ = cb.allow(20);
    cb.recordFailure(20);
    _ = cb.allow(150);
    cb.recordSuccess(155);
    const delay = resilience.computeRetryDelayMs(2, 100, 1000, true, 77);
    try std.testing.expect(delay <= 400);

    try std.testing.expectEqual(@as(usize, 0), ca.alloc_count);
    try std.testing.expectEqual(@as(usize, 0), ca.bytes_allocated);
}

test "pool invariants across udp_native, tls, streams, and TimerManager" {
    udp_native.init();
    udp_native.checkPoolInvariants();

    tls.checkPoolInvariants();

    readable_stream.init();
    readable_stream.checkPoolInvariants();

    writable_stream.init();
    writable_stream.checkPoolInvariants();

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var tm = timers.TimerManager.init(&loop);
    tm.checkInvariants();
    tm.cancelAll();
}

test "deterministic dns_native slot-pool conservation stress (2000 ops)" {
    dns_native.init();
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();

    var live: [dns_native.MAX_QUERIES]u16 = undefined;
    var live_len: usize = 0;

    for (0..2000) |_| {
        if (live_len == 0 or (live_len < dns_native.MAX_QUERIES and rand.boolean())) {
            if (dns_native.acquireSlotForTest()) |s| {
                live[live_len] = s;
                live_len += 1;
            }
        } else {
            const idx = rand.intRangeLessThan(usize, 0, live_len);
            const s = live[idx];
            live[idx] = live[live_len - 1];
            live_len -= 1;
            dns_native.releaseSlotForTest(s);
        }
        dns_native.checkPoolInvariants();
    }

    while (live_len > 0) {
        live_len -= 1;
        dns_native.releaseSlotForTest(live[live_len]);
        dns_native.checkPoolInvariants();
    }
}

test "negative-space boundaries: TOML depth limit, DNS compression OOB, CSV unclosed quote" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    // TOML depth > MAX_DEPTH (64) must fail closed without stack overflow
    const alloc = std.testing.allocator;
    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(alloc);
    try deep.appendSlice(alloc, "x = ");
    for (0..70) |_| try deep.append(alloc, '[');
    for (0..70) |_| try deep.append(alloc, ']');
    const bad_toml = toml_native.parseSlice(ctx, deep.items);
    try std.testing.expect(c.isException(bad_toml) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // CSV unclosed quote must fail closed
    const bad_csv = csv_native.parseSlice(ctx, "a,\"b\nc", .{});
    try std.testing.expect(c.isException(bad_csv) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // DNS header-pointing compression pointer (< 12) must fail closed
    var pkt: [24]u8 = @splat(0);
    pkt[12] = 0xC0;
    pkt[13] = 0x02;
    var name_out: [dns_wire.MAX_NAME_LEN + 1]u8 = undefined;
    try std.testing.expectError(error.BadCompression, dns_wire.decodeName(&pkt, 12, &name_out));
}

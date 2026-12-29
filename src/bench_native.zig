//! Native Zig micro-benchmark suite.
//!
//! Run in ReleaseFast: `zig build bench -Doptimize=ReleaseFast`
//! Measures:
//!   - Throughput (ops/sec)
//!   - Latency distribution (p50, p99, p99.9 in ns/us)
//!   - Allocation discipline via CountingAllocator (asserts 0 hot-path allocs
//!     for zero-alloc subsystems)

const std = @import("std");
const assert = std.debug.assert;
const CountingAllocator = @import("util/counting_allocator.zig").CountingAllocator;
const boringssl = @import("boringssl.zig");
const bssl = boringssl.bssl;
const tls_server = @import("net/tls_server.zig");
const tls_client = @import("net/tls_client.zig");
const dns_wire = @import("net/dns_wire.zig");
const ws_native = @import("net/ws_native.zig");
const resp2 = @import("net/resp2.zig");
const ts_strip = @import("util/ts_strip.zig");
const whatwg_url = @import("api/whatwg_url.zig");
const http_native = @import("net/http_native.zig");

const SAMPLES: usize = 512;

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @intCast(@as(i64, ts.sec) * std.time.ns_per_s + ts.nsec);
}

fn pct(sorted: []const u64, p: f64) u64 {
    const idx_f = p * @as(f64, @floatFromInt(sorted.len - 1));
    const idx: usize = @intFromFloat(idx_f);
    return sorted[idx];
}

fn report(
    name: []const u8,
    total_ns: u64,
    total_ops: usize,
    samples: []u64,
    allocs: usize,
    bytes: usize,
    assert_zero_alloc: bool,
) void {
    if (assert_zero_alloc) {
        assert(allocs == 0);
        assert(bytes == 0);
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const ops_s = @as(f64, @floatFromInt(total_ops)) / (@as(f64, @floatFromInt(total_ns)) / 1e9);
    const p50_us = @as(f64, @floatFromInt(pct(samples, 0.50))) / 1e3;
    const p99_us = @as(f64, @floatFromInt(pct(samples, 0.99))) / 1e3;
    const p999_us = @as(f64, @floatFromInt(pct(samples, 0.999))) / 1e3;
    std.debug.print(
        "{s: <22} | {d: >11.0} ops/s | p50={d: >7.2}us | p99={d: >7.2}us | p99.9={d: >7.2}us | allocs={d: >6} | bytes={d}\n",
        .{ name, ops_s, p50_us, p99_us, p999_us, allocs, bytes },
    );
}

fn pumpTlsPair(srv: *tls_server.Ctx, cli: *tls_client.TlsState) void {
    var iters: usize = 0;
    while (iters < 64) : (iters += 1) {
        var progress = false;
        const c_out = tls_client.sendRecReady(cli);
        if (c_out.len > 0) {
            const sp = tls_server.recvRecSpace(srv);
            const n = @min(c_out.len, sp.len);
            if (n > 0) {
                @memcpy(sp[0..n], c_out[0..n]);
                tls_client.sendRecAck(cli, n);
                tls_server.recvRecAck(srv, n);
                progress = true;
            }
        }
        const s_out = tls_server.sendRecReady(srv);
        if (s_out.len > 0) {
            const sp = tls_client.recvRecSpace(cli);
            const n = @min(s_out.len, sp.len);
            if (n > 0) {
                @memcpy(sp[0..n], s_out[0..n]);
                tls_server.sendRecAck(srv, n);
                tls_client.recvRecAck(cli, n);
                progress = true;
            }
        }
        if (!progress) break;
    }
}

fn genSelfSigned(alloc: std.mem.Allocator) !struct { cert: []u8, key: []u8 } {
    const pctx = bssl.EVP_PKEY_CTX_new_id(bssl.EVP_PKEY_EC, null) orelse return error.KeyGen;
    defer bssl.EVP_PKEY_CTX_free(pctx);
    if (bssl.EVP_PKEY_keygen_init(pctx) != 1) return error.KeyGen;
    if (bssl.EVP_PKEY_CTX_set_ec_paramgen_curve_nid(pctx, bssl.NID_X9_62_prime256v1) != 1) return error.KeyGen;
    var pkey: ?*bssl.EVP_PKEY = null;
    if (bssl.EVP_PKEY_keygen(pctx, &pkey) != 1 or pkey == null) return error.KeyGen;
    defer bssl.EVP_PKEY_free(pkey);

    const x = bssl.X509_new() orelse return error.X509New;
    defer bssl.X509_free(x);
    _ = bssl.X509_set_version(x, 2);
    _ = bssl.ASN1_INTEGER_set(bssl.X509_get_serialNumber(x), 1);
    _ = bssl.X509_gmtime_adj(bssl.X509_getm_notBefore(x), -60);
    _ = bssl.X509_gmtime_adj(bssl.X509_getm_notAfter(x), 3600);
    _ = bssl.X509_set_pubkey(x, pkey);
    const name = bssl.X509_get_subject_name(x);
    _ = bssl.X509_NAME_add_entry_by_txt(name, "CN", bssl.MBSTRING_ASC, "localhost", -1, -1, 0);
    _ = bssl.X509_set_issuer_name(x, name);
    if (bssl.X509V3_EXT_nconf_nid(null, null, bssl.NID_subject_alt_name, @constCast("DNS:localhost".ptr))) |ext| {
        _ = bssl.X509_add_ext(x, ext, -1);
        bssl.X509_EXTENSION_free(ext);
    }
    if (bssl.X509_sign(x, pkey, bssl.EVP_sha256()) == 0) return error.X509Sign;

    const cbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.Bio;
    defer _ = bssl.BIO_free(cbio);
    _ = bssl.PEM_write_bio_X509(cbio, x);
    var ptr: [*c]const u8 = null;
    var len: usize = 0;
    _ = bssl.BIO_mem_contents(cbio, &ptr, &len);
    const cert = try alloc.dupe(u8, ptr[0..len]);

    const kbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.Bio;
    defer _ = bssl.BIO_free(kbio);
    _ = bssl.PEM_write_bio_PKCS8PrivateKey(kbio, pkey, null, null, 0, null, null);
    _ = bssl.BIO_mem_contents(kbio, &ptr, &len);
    const key = try alloc.dupe(u8, ptr[0..len]);
    return .{ .cert = cert, .key = key };
}

pub fn main() !void {
    var ca: CountingAllocator = .{ .base = std.heap.smp_allocator };
    const alloc = ca.allocator();

    std.debug.print("\n=== Native Zig Benchmarks (ReleaseFast) ===\n", .{});
    std.debug.print("{s: <22} | {s: >17} | {s: >12} | {s: >12} | {s: >14} | {s: >13} | {s}\n", .{
        "Benchmark", "Throughput", "p50", "p99", "p99.9", "Allocs", "Bytes",
    });
    const sep: [112]u8 = @splat('-');
    std.debug.print("{s}\n", .{&sep});

    var samples: [SAMPLES]u64 = undefined;

    // 1. BoringSSL TLS 1.3 handshake + 16 KB encrypt/decrypt pump
    if (tls_server.available) {
        const pair = try genSelfSigned(std.heap.smp_allocator);
        defer {
            std.heap.smp_allocator.free(pair.cert);
            std.heap.smp_allocator.free(pair.key);
            tls_client.resetForTesting();
            tls_server.deinitServer();
        }
        try tls_server.initServer(pair.cert, pair.key);
        _ = try tls_client.loadAnchorsFromPem(pair.cert);
        tls_client.sealAnchors();

        var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
        const cli = try std.heap.smp_allocator.create(tls_client.TlsState);
        defer std.heap.smp_allocator.destroy(cli);

        ca.reset();
        const hs_n: usize = 512;
        const t0 = nowNs();
        for (0..hs_n) |i| {
            const s0 = nowNs();
            var srv: tls_server.Ctx = .{};
            assert(tls_server.slotInit(&srv, &srv_iobuf));
            cli.* = .{};
            assert(tls_client.initState(cli, "localhost"));
            pumpTlsPair(&srv, cli);
            assert(tls_client.handshakeDone(cli));
            tls_client.deinitState(cli);
            tls_server.slotDeinit(&srv);
            samples[i] = nowNs() - s0;
        }
        report("tls13_handshake", nowNs() - t0, hs_n, &samples, ca.alloc_count, ca.bytes_allocated, true);

        // Hot-path 16 KB encrypt/decrypt pump
        var srv: tls_server.Ctx = .{};
        assert(tls_server.slotInit(&srv, &srv_iobuf));
        defer tls_server.slotDeinit(&srv);
        cli.* = .{};
        assert(tls_client.initState(cli, "localhost"));
        defer tls_client.deinitState(cli);
        pumpTlsPair(&srv, cli);

        var msg: [16384]u8 = @splat(0x41);
        ca.reset();
        const pump_n: usize = SAMPLES;
        const tp0 = nowNs();
        for (0..pump_n) |i| {
            const s0 = nowNs();
            const fed = tls_client.sendAppFeed(cli, &msg);
            assert(fed == msg.len);
            pumpTlsPair(&srv, cli);
            var got: usize = 0;
            while (got < msg.len) {
                const app = tls_server.recvAppReady(&srv);
                if (app.len == 0) break;
                got += app.len;
                tls_server.recvAppAck(&srv, app.len);
            }
            assert(got == msg.len);
            samples[i] = nowNs() - s0;
        }
        report("tls13_pump_16k", nowNs() - tp0, pump_n, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 2. DNS wire encode + parseResponse (0 allocs)
    {
        var qbuf: [dns_wire.MAX_QUERY_LEN]u8 = undefined;
        var resp: [128]u8 = @splat(0);
        std.mem.writeInt(u16, resp[0..2], 0x1234, .big);
        std.mem.writeInt(u16, resp[2..4], 0x8180, .big);
        std.mem.writeInt(u16, resp[4..6], 1, .big);
        std.mem.writeInt(u16, resp[6..8], 1, .big);
        const q = "\x03api\x07example\x03com\x00\x00\x10\x00\x01";
        @memcpy(resp[12..][0..q.len], q);
        const aoff = 12 + q.len;
        const ans = "\xc0\x0c\x00\x10\x00\x01\x00\x00\x00\x3c\x00\x0d\x0cv=spf1 ~all!";
        @memcpy(resp[aoff..][0..ans.len], ans);
        const pkt = resp[0 .. aoff + ans.len];
        var recs: [dns_wire.MAX_RECORDS]dns_wire.Record = undefined;
        var pool: [1024]u8 = undefined;

        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                _ = try dns_wire.encodeQuery(&qbuf, 0x1234, "api.example.com", .TXT);
                const pr = try dns_wire.parseResponse(pkt, 0x1234, .TXT, "api.example.com", &recs, &pool);
                std.mem.doNotOptimizeAway(pr.count);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("dns_wire_txt_rt", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 3. HTTP/1.1 request parser (0 allocs)
    {
        const raw = "GET /api/v1/users?page=2&limit=50 HTTP/1.1\r\nHost: api.example.com\r\nAccept: application/json\r\nConnection: keep-alive\r\n\r\n";
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const req = http_native.parseRequest(raw, raw.len);
                std.mem.doNotOptimizeAway(req.method);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("http_parse_req", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 4. WebSocket frame header parse (0 allocs)
    {
        const frame = [_]u8{ 0x81, 0xfe, 0x01, 0x00, 0x12, 0x34, 0x56, 0x78 };
        ca.reset();
        const batch: usize = 128;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                const hdr = ws_native.parseHeader(&frame);
                std.mem.doNotOptimizeAway(hdr);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("ws_parse_hdr", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 5. TypeScript stripTypesInPlace (0 allocs)
    {
        const src = "export function add(a: number, b: number): number { return a + b; }\n";
        var work: [src.len]u8 = undefined;
        ca.reset();
        const batch: usize = 64;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                @memcpy(&work, src);
                ts_strip.stripTypesInPlace(&work);
                std.mem.doNotOptimizeAway(work[0]);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("ts_strip_inplace", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, true);
    }

    // 6. WHATWG URL parse (arena-backed)
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        ca.reset();
        const batch: usize = 16;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                _ = arena.reset(.retain_capacity);
                const u = try whatwg_url.parse(arena.allocator(), "https://user:pass@api.example.com:8443/v1/items?a=1&b=2#top", null);
                std.mem.doNotOptimizeAway(u.port);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("whatwg_url_parse", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, false);
    }

    // 7. RESP2 frame parse (arena-backed)
    {
        const raw = "*3\r\n$3\r\nSET\r\n$7\r\nmykey42\r\n$11\r\nhello_world\r\n";
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        ca.reset();
        const batch: usize = 32;
        const t0 = nowNs();
        for (0..SAMPLES) |i| {
            const s0 = nowNs();
            for (0..batch) |_| {
                _ = arena.reset(.retain_capacity);
                const out = try resp2.parseFrame(raw, arena.allocator());
                std.mem.doNotOptimizeAway(out);
            }
            samples[i] = (nowNs() - s0) / batch;
        }
        report("resp2_parse", nowNs() - t0, SAMPLES * batch, &samples, ca.alloc_count, ca.bytes_allocated, false);
    }
}

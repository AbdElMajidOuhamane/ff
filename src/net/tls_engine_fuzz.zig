const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const tls_engine = @import("tls_engine.zig");
const tls_server = @import("tls_server.zig");
const tls_client = @import("tls_client.zig");

// Deterministic TigerStyle fuzzer for the BoringSSL engine, server, and client.
// Exercises malformed wire records, fragmented framing, mid-handshake shutdown,
// wire bit-flips, and PEM/DER init paths under DebugAllocator leak detection.

pub const events_smoke: usize = 1_000;
pub const events_default: ?usize = null;

const Op = enum { server_wire, client_wire, loopback_chaos, init_pem };

// Valid throwaway self-signed EC P-256 cert + PKCS#8 key for loopback fuzzing.
const FUZZ_CERT_PEM =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBVTCB+6ADAgECAhR7OgC0kfUWO9nb3gU5IoMYVYZCkjAKBggqhkjOPQQDAjAS
    \\MRAwDgYDVQQDDAdmZi10ZXN0MB4XDTI2MTEwMTE1Mjc0MloXDTM2MTAyOTE1Mjc0
    \\MlowEjEQMA4GA1UEAwwHZmYtdGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
    \\BLPQPkK1qE1u7t3uVeOYzDbV3pncaiM5pEzAt0kaypbrvOkdydkAcj8rVO5Ya5p5
    \\i3eXGnfd6sX6OYOw5aYpHaqjLzAtMB0GA1UdDgQWBBTRpuCqlAro7M1lcSRTV0tR
    \\rzAQQzAMBgNVHRMBAf8EAjAAMAoGCCqGSM49BAMCA0kAMEYCIQCo7QflZqNbt9JD
    \\gzMISYGuLpBOeIFr9idh1IXmVoroiAIhAM/7VvRhL/LzZqb3NJaWQVqZmfy8Rdcc
    \\aTygJas8+pUN
    \\-----END CERTIFICATE-----
;

// Note: for loopback_chaos, we test server_wire/client_wire/init_pem with
// FUZZ_CERT_PEM and a mismatched key or real runtime-generated key if needed.
// To keep loopback_chaos fast per event, we generate one cert+key pair once
// at fuzzer startup via BoringSSL if available.

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    if (!tls_engine.available) return;

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    // Ensure server + client contexts are initialized once for wire/loopback ops.
    // Use a throwaway EC P-256 cert+key generated in-process so loopback_chaos
    // can complete real TLS 1.3 handshakes.
    const pair = try genFuzzCert(gpa);
    defer {
        gpa.free(pair.cert_pem);
        gpa.free(pair.key_pem);
        tls_client.resetForTesting();
        tls_server.deinitServer();
    }

    try tls_server.initServer(pair.cert_pem, pair.key_pem);
    _ = try tls_client.loadAnchorsFromPem(pair.cert_pem);
    tls_client.sealAnchors();

    var srv_iobuf: [tls_server.IOBUF_LEN]u8 = undefined;
    var wire_buf: [2048]u8 = undefined;
    var pem_buf: [1024]u8 = undefined;

    const cli = try gpa.create(tls_client.TlsState);
    defer gpa.destroy(cli);

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;
        switch (op) {
            .server_wire => fuzzServerWire(rand, &srv_iobuf, &wire_buf),
            .client_wire => fuzzClientWire(rand, cli, &wire_buf),
            .loopback_chaos => fuzzLoopbackChaos(rand, &srv_iobuf, cli, &wire_buf),
            .init_pem => {
                fuzzInitPem(rand, &pem_buf);
                // Restore valid server/client state for subsequent ops.
                try tls_server.initServer(pair.cert_pem, pair.key_pem);
            },
        }
    }
}

fn fuzzServerWire(
    rand: std.Random,
    srv_iobuf: *[tls_server.IOBUF_LEN]u8,
    wire_buf: *[2048]u8,
) void {
    var srv: tls_server.Ctx = .{};
    if (!tls_server.slotInit(&srv, srv_iobuf)) return;
    defer tls_server.slotDeinit(&srv);

    const rounds = rand.intRangeAtMost(usize, 1, 6);
    for (0..rounds) |_| {
        const sp = tls_server.recvRecSpace(&srv);
        if (sp.len == 0) break;
        const raw = fuzz.randomSlice(rand, wire_buf);
        const n = @min(sp.len, raw.len);
        if (n > 0) {
            @memcpy(sp[0..n], raw[0..n]);
            tls_server.recvRecAck(&srv, n);
        }
        const out = tls_server.sendRecReady(&srv);
        if (out.len > 0) tls_server.sendRecAck(&srv, out.len);
        const app = tls_server.recvAppReady(&srv);
        if (app.len > 0) tls_server.recvAppAck(&srv, app.len);
        if ((tls_server.curState(&srv) & tls_server.ST_CLOSED) != 0) break;
    }
}

fn fuzzClientWire(
    rand: std.Random,
    cli: *tls_client.TlsState,
    wire_buf: *[2048]u8,
) void {
    cli.* = .{};
    if (!tls_client.initState(cli, "localhost")) return;
    defer tls_client.deinitState(cli);

    const rounds = rand.intRangeAtMost(usize, 1, 6);
    for (0..rounds) |_| {
        const out = tls_client.sendRecReady(cli);
        if (out.len > 0) tls_client.sendRecAck(cli, out.len);
        const sp = tls_client.recvRecSpace(cli);
        if (sp.len == 0) break;
        const raw = fuzz.randomSlice(rand, wire_buf);
        const n = @min(sp.len, raw.len);
        if (n > 0) {
            @memcpy(sp[0..n], raw[0..n]);
            tls_client.recvRecAck(cli, n);
        }
        const app = tls_client.recvAppReady(cli);
        if (app.len > 0) tls_client.recvAppAck(cli, app.len);
        if ((tls_client.curState(cli) & tls_client.ST_CLOSED) != 0) break;
    }
}

fn fuzzLoopbackChaos(
    rand: std.Random,
    srv_iobuf: *[tls_server.IOBUF_LEN]u8,
    cli: *tls_client.TlsState,
    payload_buf: *[2048]u8,
) void {
    var srv: tls_server.Ctx = .{};
    if (!tls_server.slotInit(&srv, srv_iobuf)) return;
    defer tls_server.slotDeinit(&srv);

    cli.* = .{};
    if (!tls_client.initState(cli, "localhost")) return;
    defer tls_client.deinitState(cli);

    const corrupt_wire = rand.intRangeLessThan(u8, 0, 8) == 0;
    const early_shutdown = rand.intRangeLessThan(u8, 0, 8) == 0;
    const payload = fuzz.randomSlice(rand, payload_buf[0..512]);
    var sent: usize = 0;

    for (0..64) |step| {
        var progress = false;
        const chunk_cap = rand.intRangeAtMost(usize, 1, 4096);

        if (early_shutdown and step == 2) {
            tls_client.shutdown(cli);
        }

        const c_out = tls_client.sendRecReady(cli);
        if (c_out.len > 0) {
            const sp = tls_server.recvRecSpace(&srv);
            const n = @min(chunk_cap, @min(c_out.len, sp.len));
            if (n > 0) {
                @memcpy(sp[0..n], c_out[0..n]);
                if (corrupt_wire and step == 3) {
                    sp[rand.intRangeLessThan(usize, 0, n)] ^= 0x5a;
                }
                tls_client.sendRecAck(cli, n);
                tls_server.recvRecAck(&srv, n);
                progress = true;
            }
        }

        const s_out = tls_server.sendRecReady(&srv);
        if (s_out.len > 0) {
            const sp = tls_client.recvRecSpace(cli);
            const n = @min(chunk_cap, @min(s_out.len, sp.len));
            if (n > 0) {
                @memcpy(sp[0..n], s_out[0..n]);
                tls_server.sendRecAck(&srv, n);
                tls_client.recvRecAck(cli, n);
                progress = true;
            }
        }

        if (tls_client.handshakeDone(cli) and sent < payload.len) {
            sent += tls_client.sendAppFeed(cli, payload[sent..]);
            progress = true;
        }

        while (true) {
            const app = tls_server.recvAppReady(&srv);
            if (app.len == 0) break;
            tls_server.recvAppAck(&srv, app.len);
            progress = true;
        }

        if (!progress) break;
    }
}

fn fuzzInitPem(rand: std.Random, pem_buf: *[1024]u8) void {
    const cert_in = fuzz.randomSlice(rand, pem_buf[0..512]);
    const key_in = fuzz.randomSlice(rand, pem_buf[512..1024]);
    if (tls_server.initServer(cert_in, key_in)) |_| {} else |_| {}
    // Also exercise FUZZ_CERT_PEM with fuzzed key
    if (tls_server.initServer(FUZZ_CERT_PEM, key_in)) |_| {} else |_| {}
}

fn genFuzzCert(alloc: std.mem.Allocator) !struct { cert_pem: []u8, key_pem: []u8 } {
    const bssl = @import("../boringssl.zig").bssl;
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

    const cbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.BioNew;
    defer _ = bssl.BIO_free(cbio);
    if (bssl.PEM_write_bio_X509(cbio, x) != 1) return error.PemWrite;
    var ptr: [*c]const u8 = null;
    var len: usize = 0;
    if (bssl.BIO_mem_contents(cbio, &ptr, &len) != 1) return error.PemWrite;
    const cert_pem = try alloc.dupe(u8, ptr[0..len]);
    errdefer alloc.free(cert_pem);

    const kbio = bssl.BIO_new(bssl.BIO_s_mem()) orelse return error.BioNew;
    defer _ = bssl.BIO_free(kbio);
    if (bssl.PEM_write_bio_PKCS8PrivateKey(kbio, pkey, null, null, 0, null, null) != 1) return error.PemWrite;
    if (bssl.BIO_mem_contents(kbio, &ptr, &len) != 1) return error.PemWrite;
    const key_pem = try alloc.dupe(u8, ptr[0..len]);

    return .{ .cert_pem = cert_pem, .key_pem = key_pem };
}

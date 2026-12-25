const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const dns_wire = @import("dns_wire.zig");

// Deterministic fuzzer for the zero-alloc DNS wire codec.
// Covers encodeQuery, decodeName (compression loops/OOB), parseResponse,
// parseResolvConf, and parseServerSpec.

pub const events_smoke: usize = 20_000;
pub const events_default: ?usize = null;

const Op = enum { encode, parse_resp, decode_name, resolv_conf, server_spec };
const all_types = [_]dns_wire.RecordType{ .A, .NS, .CNAME, .PTR, .MX, .TXT, .AAAA, .SRV };

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 5);
    comptime assert(5 == @typeInfo(Op).@"enum".field_names.len);

    var inbuf: [1024]u8 = undefined;
    var qbuf: [dns_wire.MAX_QUERY_LEN]u8 = undefined;
    var name_buf: [dns_wire.MAX_NAME_LEN + 1]u8 = undefined;
    var recs: [dns_wire.MAX_RECORDS]dns_wire.Record = undefined;
    var pool: [2048]u8 = undefined;
    var ns_out: [dns_wire.MAX_NAMESERVERS]std.Io.net.IpAddress = undefined;
    var ip6_buf: [64]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;
        switch (op) {
            .encode => {
                const host = fuzz.randomSlice(rand, inbuf[0..300]);
                const qt = fuzz.pick(rand, dns_wire.RecordType, &all_types);
                _ = dns_wire.encodeQuery(&qbuf, rand.int(u16), host, qt) catch {};
            },
            .parse_resp => {
                const pkt = fuzz.randomSlice(rand, &inbuf);
                const id = if (pkt.len >= 2 and rand.boolean())
                    std.mem.readInt(u16, pkt[0..2], .big)
                else
                    rand.int(u16);
                const qt = fuzz.pick(rand, dns_wire.RecordType, &all_types);
                const exp_name: ?[]const u8 = if (rand.boolean()) "api.example.com" else null;
                const res = dns_wire.parseResponse(pkt, id, qt, exp_name, &recs, &pool) catch continue;
                assert(res.count <= dns_wire.MAX_RECORDS);
                for (recs[0..res.count]) |rec| {
                    if (rec == .AAAA) {
                        const s = dns_wire.formatIp6(rec.AAAA, &ip6_buf);
                        assert(s.len > 0);
                    }
                }
            },
            .decode_name => {
                const pkt = fuzz.randomSlice(rand, &inbuf);
                const off = if (pkt.len > 0) rand.intRangeLessThan(usize, 0, pkt.len) else 0;
                const dn = dns_wire.decodeName(pkt, off, &name_buf) catch continue;
                assert(dn.name.len <= dns_wire.MAX_NAME_LEN);
                assert(dn.next_off <= pkt.len);
            },
            .resolv_conf => {
                const conf = fuzz.randomSlice(rand, &inbuf);
                const n = dns_wire.parseResolvConf(conf, &ns_out);
                assert(n <= ns_out.len);
            },
            .server_spec => {
                const spec = fuzz.randomSlice(rand, inbuf[0..128]);
                _ = dns_wire.parseServerSpec(spec) catch {};
            },
        }
    }
}

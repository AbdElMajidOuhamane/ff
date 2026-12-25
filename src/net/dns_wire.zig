//! Pure-Zig, zero-allocation RFC 1035 / EDNS0 DNS wire codec.
//!
//! All encoding and decoding operates on caller-provided fixed buffers:
//!   - `encodeQuery` writes a 12-byte header + QNAME + QTYPE + QCLASS + EDNS0 OPT RR.
//!   - `decodeName` handles RFC 1035 labels and `0xC0` compression pointers with
//!     strict cycle (`MAX_PTR_JUMPS`) and bounds checks.
//!   - `parseResponse` extracts matching answer records into caller-owned
//!     `out_records` and `str_pool` slices without heap allocations.

const std = @import("std");

pub const MAX_RECORDS: usize = 64;
pub const MAX_NAME_LEN: usize = 255;
pub const MAX_LABEL_LEN: usize = 63;
pub const MAX_PTR_JUMPS: usize = 16;
pub const MAX_NAMESERVERS: usize = 4;
pub const MAX_QUERY_LEN: usize = 512;

pub const RecordType = enum(u16) {
    A = 1,
    NS = 2,
    CNAME = 5,
    PTR = 12,
    MX = 15,
    TXT = 16,
    AAAA = 28,
    SRV = 33,

    pub fn parse(s: []const u8) ?RecordType {
        if (std.ascii.eqlIgnoreCase(s, "A")) return .A;
        if (std.ascii.eqlIgnoreCase(s, "NS")) return .NS;
        if (std.ascii.eqlIgnoreCase(s, "CNAME")) return .CNAME;
        if (std.ascii.eqlIgnoreCase(s, "PTR")) return .PTR;
        if (std.ascii.eqlIgnoreCase(s, "MX")) return .MX;
        if (std.ascii.eqlIgnoreCase(s, "TXT")) return .TXT;
        if (std.ascii.eqlIgnoreCase(s, "AAAA")) return .AAAA;
        if (std.ascii.eqlIgnoreCase(s, "SRV")) return .SRV;
        return null;
    }
};

pub const Rcode = enum(u4) {
    no_error = 0,
    form_err = 1,
    serv_fail = 2,
    nx_domain = 3,
    not_imp = 4,
    refused = 5,
    _,
};

pub const MxRecord = struct {
    priority: u16,
    exchange: []const u8,
};

pub const SrvRecord = struct {
    priority: u16,
    weight: u16,
    port: u16,
    name: []const u8,
};

/// Packed `[u8 chunk_len][chunk_bytes...]` sequence in `str_pool` so
/// multi-chunk TXT records require zero heap allocations.
pub const TxtRecord = struct {
    packed_chunks: []const u8,
    chunk_count: u16,
};

pub const Record = union(RecordType) {
    A: [4]u8,
    NS: []const u8,
    CNAME: []const u8,
    PTR: []const u8,
    MX: MxRecord,
    TXT: TxtRecord,
    AAAA: [16]u8,
    SRV: SrvRecord,
};

comptime {
    std.debug.assert(@sizeOf(MxRecord) <= 24);
    std.debug.assert(@sizeOf(SrvRecord) <= 32);
    std.debug.assert(@sizeOf(TxtRecord) <= 24);
    std.debug.assert(@sizeOf(Record) <= 40);
    std.debug.assert(MAX_PTR_JUMPS <= 16);
}

pub const ParsedResponse = struct {
    rcode: Rcode,
    truncated: bool,
    count: usize,
};

pub const DecodedName = struct {
    name: []const u8,
    next_off: usize,
};

pub const WireError = error{
    InvalidName,
    BufferTooSmall,
    TruncatedPacket,
    NotAResponse,
    IdMismatch,
    QuestionMismatch,
    BadCompression,
    NameTooLong,
    PoolExhausted,
};

inline fn readU16(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .big);
}

inline fn writeU16(buf: []u8, off: usize, val: u16) void {
    std.mem.writeInt(u16, buf[off..][0..2], val, .big);
}

/// Encode a DNS query with RD=1 and an EDNS0 OPT record (4096-byte UDP payload).
pub fn encodeQuery(buf: []u8, id: u16, host_in: []const u8, qtype: RecordType) WireError![]u8 {
    // Strip optional trailing dot.
    const host = if (host_in.len > 0 and host_in[host_in.len - 1] == '.')
        host_in[0 .. host_in.len - 1]
    else
        host_in;

    if (host.len == 0 or host.len > 253) return error.InvalidName;
    for (host) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return error.InvalidName;
    }

    // 12 header + (host.len + 2) QNAME + 4 QTYPE/QCLASS + 11 EDNS0 OPT
    const total_need = 12 + host.len + 2 + 4 + 11;
    if (buf.len < total_need) return error.BufferTooSmall;

    // Header
    writeU16(buf, 0, id);
    writeU16(buf, 2, 0x0100); // RD=1
    writeU16(buf, 4, 1); // QDCOUNT=1
    writeU16(buf, 6, 0); // ANCOUNT=0
    writeU16(buf, 8, 0); // NSCOUNT=0
    writeU16(buf, 10, 1); // ARCOUNT=1 (EDNS0 OPT)

    var pos: usize = 12;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |lbl| {
        if (lbl.len == 0 or lbl.len > MAX_LABEL_LEN) return error.InvalidName;
        buf[pos] = @intCast(lbl.len);
        pos += 1;
        @memcpy(buf[pos..][0..lbl.len], lbl);
        pos += lbl.len;
    }
    buf[pos] = 0; // root label
    pos += 1;

    writeU16(buf, pos, @backingInt(qtype));
    pos += 2;
    writeU16(buf, pos, 1); // QCLASS = IN
    pos += 2;

    // EDNS0 OPT RR: root(0), TYPE=41(OPT), CLASS=4096, TTL=0, RDLEN=0
    buf[pos] = 0;
    pos += 1;
    writeU16(buf, pos, 41);
    pos += 2;
    writeU16(buf, pos, 4096);
    pos += 2;
    std.mem.writeInt(u32, buf[pos..][0..4], 0, .big);
    pos += 4;
    writeU16(buf, pos, 0);
    pos += 2;

    return buf[0..pos];
}

/// Decode an RFC 1035 domain name (supporting `0xC0` compression pointers).
pub fn decodeName(packet: []const u8, start_off: usize, out: *[MAX_NAME_LEN + 1]u8) WireError!DecodedName {
    var off = start_off;
    var out_len: usize = 0;
    var jumps: usize = 0;
    var jumped = false;
    var after_first_ptr: usize = 0;
    var min_ptr_target: usize = packet.len;
    var steps: usize = 0;
    const max_steps = MAX_NAME_LEN + MAX_PTR_JUMPS + 2;

    while (steps < max_steps) : (steps += 1) {
        std.debug.assert(off <= packet.len);
        std.debug.assert(out_len <= MAX_NAME_LEN);
        if (off >= packet.len) return error.TruncatedPacket;
        const len_byte = packet[off];
        const tag = len_byte & 0xC0;

        if (tag == 0xC0) {
            if (off + 1 >= packet.len) return error.TruncatedPacket;
            const ptr: usize = ((@as(usize, len_byte & 0x3F)) << 8) | packet[off + 1];
            // RFC 1035: pointers must point backwards to prior occurrences, and
            // cannot point into header (< 12) or loop.
            if (ptr >= off or ptr >= min_ptr_target or ptr < 12) return error.BadCompression;
            jumps += 1;
            if (jumps > MAX_PTR_JUMPS) return error.BadCompression;
            if (!jumped) {
                after_first_ptr = off + 2;
                jumped = true;
            }
            min_ptr_target = ptr;
            off = ptr;
            continue;
        } else if (tag != 0) {
            // Reserved 0x40 / 0x80 label types
            return error.BadCompression;
        }

        const lbl_len: usize = len_byte;
        off += 1;
        if (lbl_len == 0) {
            const next_off = if (jumped) after_first_ptr else off;
            return .{ .name = out[0..out_len], .next_off = next_off };
        }
        if (off + lbl_len > packet.len) return error.TruncatedPacket;
        if (out_len > 0) {
            if (out_len + 1 > MAX_NAME_LEN) return error.NameTooLong;
            out[out_len] = '.';
            out_len += 1;
        }
        if (out_len + lbl_len > MAX_NAME_LEN) return error.NameTooLong;
        @memcpy(out[out_len..][0..lbl_len], packet[off..][0..lbl_len]);
        out_len += lbl_len;
        off += lbl_len;
    }
    return error.BadCompression;
}

fn copyToPool(pool: []u8, pool_off: *usize, src: []const u8) WireError![]const u8 {
    if (pool_off.* + src.len > pool.len) return error.PoolExhausted;
    const dst = pool[pool_off.*..][0..src.len];
    @memcpy(dst, src);
    pool_off.* += src.len;
    return dst;
}

/// Parse a DNS response packet into `out_records` and `str_pool`.
/// When `expected_qname` is provided, requires `qdcount == 1` and validates
/// that QNAME (case-insensitive), QTYPE, and QCLASS (IN) match the query.
pub fn parseResponse(
    packet: []const u8,
    expected_id: u16,
    expected_qtype: RecordType,
    expected_qname: ?[]const u8,
    out_records: []Record,
    str_pool: []u8,
) WireError!ParsedResponse {
    if (packet.len < 12) return error.TruncatedPacket;
    const id = readU16(packet, 0);
    if (id != expected_id) return error.IdMismatch;
    const flags = readU16(packet, 2);
    if ((flags & 0x8000) == 0) return error.NotAResponse;

    const truncated = (flags & 0x0200) != 0;
    const rcode: Rcode = @fromBackingInt(@intCast(@as(u4, @truncate(flags & 0x000F))));
    const qdcount = readU16(packet, 4);
    const ancount = readU16(packet, 6);

    var off: usize = 12;
    var tmp_name: [MAX_NAME_LEN + 1]u8 = undefined;

    if (expected_qname) |raw_exp| {
        if (qdcount != 1) return error.QuestionMismatch;
        const exp_name = std.mem.trimEnd(u8, raw_exp, ".");
        const qn = try decodeName(packet, off, &tmp_name);
        off = qn.next_off;
        if (off + 4 > packet.len) return error.TruncatedPacket;
        const qtype = readU16(packet, off);
        const qclass = readU16(packet, off + 2);
        off += 4;
        if (!std.ascii.eqlIgnoreCase(qn.name, exp_name)) return error.QuestionMismatch;
        if (qtype != @backingInt(expected_qtype)) return error.QuestionMismatch;
        if (qclass != 1) return error.QuestionMismatch;
    } else {
        // Skip questions when caller does not supply an expected query name.
        for (0..qdcount) |_| {
            const qn = try decodeName(packet, off, &tmp_name);
            off = qn.next_off;
            if (off + 4 > packet.len) return error.TruncatedPacket;
            off += 4; // QTYPE + QCLASS
        }
    }

    var count: usize = 0;
    var pool_off: usize = 0;

    for (0..ancount) |_| {
        const an = try decodeName(packet, off, &tmp_name);
        off = an.next_off;
        if (off + 10 > packet.len) return error.TruncatedPacket;
        const rtype = readU16(packet, off);
        const rclass = readU16(packet, off + 2);
        const rdlength: usize = readU16(packet, off + 8);
        off += 10;
        if (off + rdlength > packet.len) return error.TruncatedPacket;
        const rdata_off = off;
        off += rdlength;

        if (rclass != 1 or rtype != @backingInt(expected_qtype)) continue;
        if (count >= out_records.len) continue;

        switch (expected_qtype) {
            .A => {
                if (rdlength != 4) return error.TruncatedPacket;
                var ip4: [4]u8 = undefined;
                @memcpy(&ip4, packet[rdata_off..][0..4]);
                out_records[count] = .{ .A = ip4 };
                count += 1;
            },
            .AAAA => {
                if (rdlength != 16) return error.TruncatedPacket;
                var ip6: [16]u8 = undefined;
                @memcpy(&ip6, packet[rdata_off..][0..16]);
                out_records[count] = .{ .AAAA = ip6 };
                count += 1;
            },
            .CNAME, .NS, .PTR => {
                const dn = try decodeName(packet, rdata_off, &tmp_name);
                if (dn.next_off != rdata_off + rdlength) return error.TruncatedPacket;
                const saved = try copyToPool(str_pool, &pool_off, dn.name);
                out_records[count] = switch (expected_qtype) {
                    .CNAME => .{ .CNAME = saved },
                    .NS => .{ .NS = saved },
                    .PTR => .{ .PTR = saved },
                    else => unreachable,
                };
                count += 1;
            },
            .MX => {
                if (rdlength < 3) return error.TruncatedPacket;
                const prio = readU16(packet, rdata_off);
                const dn = try decodeName(packet, rdata_off + 2, &tmp_name);
                if (dn.next_off != rdata_off + rdlength) return error.TruncatedPacket;
                const saved = try copyToPool(str_pool, &pool_off, dn.name);
                out_records[count] = .{ .MX = .{ .priority = prio, .exchange = saved } };
                count += 1;
            },
            .SRV => {
                if (rdlength < 7) return error.TruncatedPacket;
                const prio = readU16(packet, rdata_off);
                const weight = readU16(packet, rdata_off + 2);
                const port = readU16(packet, rdata_off + 4);
                const dn = try decodeName(packet, rdata_off + 6, &tmp_name);
                if (dn.next_off != rdata_off + rdlength) return error.TruncatedPacket;
                const saved = try copyToPool(str_pool, &pool_off, dn.name);
                out_records[count] = .{ .SRV = .{
                    .priority = prio,
                    .weight = weight,
                    .port = port,
                    .name = saved,
                } };
                count += 1;
            },
            .TXT => {
                const start_pool = pool_off;
                var roff = rdata_off;
                var chunks: u16 = 0;
                while (roff < rdata_off + rdlength) {
                    const clen: usize = packet[roff];
                    roff += 1;
                    if (roff + clen > rdata_off + rdlength) return error.TruncatedPacket;
                    if (pool_off + 1 + clen > str_pool.len) return error.PoolExhausted;
                    str_pool[pool_off] = @intCast(clen);
                    pool_off += 1;
                    @memcpy(str_pool[pool_off..][0..clen], packet[roff..][0..clen]);
                    pool_off += clen;
                    roff += clen;
                    chunks += 1;
                }
                out_records[count] = .{ .TXT = .{
                    .packed_chunks = str_pool[start_pool..pool_off],
                    .chunk_count = chunks,
                } };
                count += 1;
            },
        }
    }

    return .{
        .rcode = rcode,
        .truncated = truncated,
        .count = count,
    };
}

/// Parse `/etc/resolv.conf` `nameserver <ip>` lines into `out`.
pub fn parseResolvConf(content: []const u8, out: []std.Io.net.IpAddress) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        if (count >= out.len) break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (!std.mem.startsWith(u8, line, "nameserver")) continue;
        const rest = line["nameserver".len..];
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) continue;
        var val = std.mem.trimStart(u8, rest, " \t");
        // Strip inline comment or trailing tokens
        if (std.mem.indexOfAny(u8, val, " \t#;")) |sp| {
            val = val[0..sp];
        }
        if (val.len == 0) continue;
        // Strip IPv6 zone id (e.g. fe80::1%en0) which std.Io.net.IpAddress.parse rejects
        if (std.mem.indexOfScalar(u8, val, '%')) |_| continue;
        const ip = std.Io.net.IpAddress.parse(val, 53) catch continue;
        out[count] = ip;
        count += 1;
    }
    return count;
}

/// Parse `"1.2.3.4"`, `"1.2.3.4:5353"`, `"::1"`, or `"[::1]:5353"` (default port 53).
pub fn parseServerSpec(spec: []const u8) !std.Io.net.IpAddress {
    const s = std.mem.trim(u8, spec, " \t");
    if (s.len == 0) return error.InvalidServer;

    if (s[0] == '[') {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse return error.InvalidServer;
        const host = s[1..close];
        var port: u16 = 53;
        if (close + 1 < s.len) {
            if (s[close + 1] != ':') return error.InvalidServer;
            port = std.fmt.parseInt(u16, s[close + 2 ..], 10) catch return error.InvalidServer;
        }
        return std.Io.net.IpAddress.parseIp6(host, port) catch return error.InvalidServer;
    }

    // Plain IPv6 literal (contains >= 2 colons)
    if (std.mem.count(u8, s, ":") >= 2) {
        return std.Io.net.IpAddress.parseIp6(s, 53) catch return error.InvalidServer;
    }

    // IPv4 with optional :port
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return error.InvalidServer;
        return std.Io.net.IpAddress.parseIp4(s[0..colon], port) catch return error.InvalidServer;
    }
    return std.Io.net.IpAddress.parseIp4(s, 53) catch return error.InvalidServer;
}

pub fn formatIp4(bytes: [4]u8, out: *[16]u8) []const u8 {
    return std.fmt.bufPrint(out, "{}.{}.{}.{}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch unreachable;
}

pub fn formatIp6(bytes: [16]u8, out: *[64]u8) []const u8 {
    var groups: [8]u16 = undefined;
    for (0..8) |i| {
        groups[i] = (@as(u16, bytes[i * 2]) << 8) | bytes[i * 2 + 1];
    }
    var best_start: usize = 8;
    var best_len: usize = 0;
    var cur_start: usize = 0;
    var cur_len: usize = 0;
    for (0..8) |i| {
        if (groups[i] == 0) {
            if (cur_len == 0) cur_start = i;
            cur_len += 1;
            if (cur_len > best_len) {
                best_start = cur_start;
                best_len = cur_len;
            }
        } else {
            cur_len = 0;
        }
    }
    if (best_len < 2) best_start = 8;

    var pos: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (i == best_start) {
            out[pos] = ':';
            out[pos + 1] = ':';
            pos += 2;
            i += best_len;
            continue;
        }
        if (i > 0 and !(best_start < 8 and i == best_start + best_len)) {
            out[pos] = ':';
            pos += 1;
        }
        const s = std.fmt.bufPrint(out[pos..], "{x}", .{groups[i]}) catch unreachable;
        pos += s.len;
        i += 1;
    }
    return out[0..pos];
}

// ── Tests ────────────────────────────────────────────────────────────

test "RecordType.parse is case-insensitive and rejects unknown" {
    try std.testing.expectEqual(RecordType.TXT, RecordType.parse("txt").?);
    try std.testing.expectEqual(RecordType.MX, RecordType.parse("Mx").?);
    try std.testing.expectEqual(RecordType.CNAME, RecordType.parse("CNAME").?);
    try std.testing.expectEqual(RecordType.SRV, RecordType.parse("srv").?);
    try std.testing.expectEqual(RecordType.A, RecordType.parse("a").?);
    try std.testing.expectEqual(RecordType.AAAA, RecordType.parse("aaaa").?);
    try std.testing.expectEqual(RecordType.NS, RecordType.parse("ns").?);
    try std.testing.expectEqual(RecordType.PTR, RecordType.parse("ptr").?);
    try std.testing.expectEqual(@as(?RecordType, null), RecordType.parse("SOA"));
}

test "encodeQuery encodes labels, trailing dot, and rejects invalid names" {
    var buf: [MAX_QUERY_LEN]u8 = undefined;
    const pkt = try encodeQuery(&buf, 0x1234, "api.example.com.", .TXT);
    try std.testing.expectEqual(@as(u16, 0x1234), readU16(pkt, 0));
    try std.testing.expectEqual(@as(u16, 0x0100), readU16(pkt, 2)); // RD=1
    try std.testing.expectEqual(@as(u16, 1), readU16(pkt, 4)); // QDCOUNT=1
    try std.testing.expectEqual(@as(u16, 1), readU16(pkt, 10)); // ARCOUNT=1

    var name_buf: [MAX_NAME_LEN + 1]u8 = undefined;
    const dn = try decodeName(pkt, 12, &name_buf);
    try std.testing.expectEqualStrings("api.example.com", dn.name);
    try std.testing.expectEqual(@as(u16, @backingInt(RecordType.TXT)), readU16(pkt, dn.next_off));
    try std.testing.expectEqual(@as(u16, 1), readU16(pkt, dn.next_off + 2));

    try std.testing.expectError(error.InvalidName, encodeQuery(&buf, 1, "", .A));
    try std.testing.expectError(error.InvalidName, encodeQuery(&buf, 1, "a..b", .A));
    try std.testing.expectError(error.InvalidName, encodeQuery(&buf, 1, "bad host", .A));
    const long_lbl: [64]u8 = @splat('a');
    try std.testing.expectError(error.InvalidName, encodeQuery(&buf, 1, &long_lbl, .A));
    try std.testing.expectError(error.BufferTooSmall, encodeQuery(buf[0..10], 1, "a.b", .A));
}

test "parseResponse decodes A, AAAA, CNAME, MX, SRV, TXT with compression pointers" {
    // Build a synthetic response for qtype=TXT with 1 question and 1 multi-chunk TXT answer.
    var pkt: [256]u8 = undefined;
    @memset(&pkt, 0);
    writeU16(&pkt, 0, 0xABCD); // ID
    writeU16(&pkt, 2, 0x8180); // QR=1, RD=1, RA=1, NOERROR
    writeU16(&pkt, 4, 1); // QDCOUNT=1
    writeU16(&pkt, 6, 1); // ANCOUNT=1
    // Question: \x03foo\x03bar\x00 + TXT(16) + IN(1)
    var p: usize = 12;
    const qname = "\x03foo\x03bar\x00";
    @memcpy(pkt[p..][0..qname.len], qname);
    p += qname.len;
    writeU16(&pkt, p, @backingInt(RecordType.TXT));
    p += 2;
    writeU16(&pkt, p, 1);
    p += 2;
    // Answer: pointer to offset 12 (0xC00C), TXT(16), IN(1), TTL=60, RDLEN=10, chunks "hello" + "world"
    writeU16(&pkt, p, 0xC00C);
    p += 2;
    writeU16(&pkt, p, @backingInt(RecordType.TXT));
    p += 2;
    writeU16(&pkt, p, 1);
    p += 2;
    std.mem.writeInt(u32, pkt[p..][0..4], 60, .big);
    p += 4;
    writeU16(&pkt, p, 12);
    p += 2;
    const txt_rdata = "\x05hello\x05world";
    @memcpy(pkt[p..][0..txt_rdata.len], txt_rdata);
    p += txt_rdata.len;

    var recs: [MAX_RECORDS]Record = undefined;
    var pool: [1024]u8 = undefined;
    const res = try parseResponse(pkt[0..p], 0xABCD, .TXT, "FOO.bar.", &recs, &pool);
    try std.testing.expectEqual(Rcode.no_error, res.rcode);
    try std.testing.expect(!res.truncated);
    try std.testing.expectEqual(@as(usize, 1), res.count);
    try std.testing.expectEqual(@as(u16, 2), recs[0].TXT.chunk_count);
    try std.testing.expectEqualSlices(u8, txt_rdata, recs[0].TXT.packed_chunks);

    // Mismatched question name, type, class, or qdcount must fail with QuestionMismatch.
    try std.testing.expectError(error.QuestionMismatch, parseResponse(pkt[0..p], 0xABCD, .TXT, "other.bar", &recs, &pool));
    try std.testing.expectError(error.QuestionMismatch, parseResponse(pkt[0..p], 0xABCD, .A, "foo.bar", &recs, &pool));
    writeU16(&pkt, 12 + qname.len + 2, 3); // CH class
    try std.testing.expectError(error.QuestionMismatch, parseResponse(pkt[0..p], 0xABCD, .TXT, "foo.bar", &recs, &pool));
    writeU16(&pkt, 12 + qname.len + 2, 1); // restore IN class
    writeU16(&pkt, 4, 2); // QDCOUNT=2
    try std.testing.expectError(error.QuestionMismatch, parseResponse(pkt[0..p], 0xABCD, .TXT, "foo.bar", &recs, &pool));
    writeU16(&pkt, 4, 1); // restore QDCOUNT=1

    // Check SRV parsing
    writeU16(&pkt, 12 + qname.len, @backingInt(RecordType.SRV));
    const srv_ans_off = 12 + qname.len + 4;
    writeU16(&pkt, srv_ans_off + 2, @backingInt(RecordType.SRV));
    const srv_rdata = "\x00\x0a\x00\x14\x1f\x90\x03svc\xC0\x0c"; // prio=10, weight=20, port=8080, svc.foo.bar
    writeU16(&pkt, srv_ans_off + 10, srv_rdata.len);
    @memcpy(pkt[srv_ans_off + 12 ..][0..srv_rdata.len], srv_rdata);
    const srv_res = try parseResponse(pkt[0 .. srv_ans_off + 12 + srv_rdata.len], 0xABCD, .SRV, "foo.bar", &recs, &pool);
    try std.testing.expectEqual(@as(usize, 1), srv_res.count);
    try std.testing.expectEqual(@as(u16, 10), recs[0].SRV.priority);
    try std.testing.expectEqual(@as(u16, 20), recs[0].SRV.weight);
    try std.testing.expectEqual(@as(u16, 8080), recs[0].SRV.port);
    try std.testing.expectEqualStrings("svc.foo.bar", recs[0].SRV.name);
}

test "decodeName rejects compression loops and invalid pointers" {
    var pkt: [32]u8 = undefined;
    @memset(&pkt, 0);
    // Self-loop at offset 12: 0xC0 0x0C
    pkt[12] = 0xC0;
    pkt[13] = 0x0C;
    var out: [MAX_NAME_LEN + 1]u8 = undefined;
    try std.testing.expectError(error.BadCompression, decodeName(&pkt, 12, &out));

    // Forward pointer at offset 12 -> 14
    pkt[12] = 0xC0;
    pkt[13] = 0x0E;
    try std.testing.expectError(error.BadCompression, decodeName(&pkt, 12, &out));

    // Reserved 0x40 tag
    pkt[12] = 0x41;
    try std.testing.expectError(error.BadCompression, decodeName(&pkt, 12, &out));
}

test "parseResponse covers A, AAAA, CNAME, NS, PTR, MX, truncation, and IPv6 formatting" {
    var pkt: [256]u8 = undefined;
    var recs: [MAX_RECORDS]Record = undefined;
    var pool: [1024]u8 = undefined;

    // Truncated packet
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..4], 0, .A, "a.b", &recs, &pool));

    const makeHeader = struct {
        fn build(buf: []u8, qtype: RecordType, qname: []const u8, rdata: []const u8) usize {
            @memset(buf, 0);
            writeU16(buf, 0, 0x1234);
            writeU16(buf, 2, 0x8180);
            writeU16(buf, 4, 1);
            writeU16(buf, 6, 1);
            var p: usize = 12;
            @memcpy(buf[p..][0..qname.len], qname);
            p += qname.len;
            writeU16(buf, p, @backingInt(qtype));
            p += 2;
            writeU16(buf, p, 1);
            p += 2;
            writeU16(buf, p, 0xC00C);
            p += 2;
            writeU16(buf, p, @backingInt(qtype));
            p += 2;
            writeU16(buf, p, 1);
            p += 2;
            std.mem.writeInt(u32, buf[p..][0..4], 60, .big);
            p += 4;
            writeU16(buf, p, @intCast(rdata.len));
            p += 2;
            @memcpy(buf[p..][0..rdata.len], rdata);
            return p + rdata.len;
        }
    }.build;

    const qname = "\x01a\x01b\x00";

    // A record + invalid rdlength
    const a_len = makeHeader(&pkt, .A, qname, &[_]u8{ 93, 184, 216, 34 });
    const a_res = try parseResponse(pkt[0..a_len], 0x1234, .A, "a.b", &recs, &pool);
    try std.testing.expectEqual(@as(usize, 1), a_res.count);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 93, 184, 216, 34 }, &recs[0].A);
    const a_bad = makeHeader(&pkt, .A, qname, &[_]u8{ 1, 2, 3 });
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..a_bad], 0x1234, .A, "a.b", &recs, &pool));

    // AAAA record + invalid rdlength
    const aaaa_bytes = [_]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2 };
    const aaaa_len = makeHeader(&pkt, .AAAA, qname, &aaaa_bytes);
    const aaaa_res = try parseResponse(pkt[0..aaaa_len], 0x1234, .AAAA, "a.b", &recs, &pool);
    try std.testing.expectEqual(@as(usize, 1), aaaa_res.count);
    try std.testing.expectEqualSlices(u8, &aaaa_bytes, &recs[0].AAAA);
    const aaaa_bad = makeHeader(&pkt, .AAAA, qname, &[_]u8{ 0, 1 });
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..aaaa_bad], 0x1234, .AAAA, "a.b", &recs, &pool));

    // CNAME / NS / PTR + length mismatch
    for ([_]RecordType{ .CNAME, .NS, .PTR }) |rt| {
        const len = makeHeader(&pkt, rt, qname, "\x03tgt\x00");
        const res = try parseResponse(pkt[0..len], 0x1234, rt, "a.b", &recs, &pool);
        try std.testing.expectEqual(@as(usize, 1), res.count);
        const bad = makeHeader(&pkt, rt, qname, "\x03tgt\x00\x00");
        try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..bad], 0x1234, rt, "a.b", &recs, &pool));
    }

    // MX + short + trailing byte
    const mx_len = makeHeader(&pkt, .MX, qname, "\x00\x0a\x04mail\x00");
    const mx_res = try parseResponse(pkt[0..mx_len], 0x1234, .MX, "a.b", &recs, &pool);
    try std.testing.expectEqual(@as(usize, 1), mx_res.count);
    try std.testing.expectEqual(@as(u16, 10), recs[0].MX.priority);
    try std.testing.expectEqualStrings("mail", recs[0].MX.exchange);
    const mx_short = makeHeader(&pkt, .MX, qname, "\x00\x0a");
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..mx_short], 0x1234, .MX, "a.b", &recs, &pool));
    const mx_bad = makeHeader(&pkt, .MX, qname, "\x00\x0a\x04mail\x00\x00");
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0..mx_bad], 0x1234, .MX, "a.b", &recs, &pool));

    // Truncated question section
    @memset(&pkt, 0);
    writeU16(&pkt, 0, 0x1234);
    writeU16(&pkt, 2, 0x8180);
    writeU16(&pkt, 4, 1);
    @memcpy(pkt[12..][0..qname.len], qname);
    try std.testing.expectError(error.TruncatedPacket, parseResponse(pkt[0 .. 12 + qname.len + 2], 0x1234, .A, "a.b", &recs, &pool));

    // IPv6 formatting with colon-separated groups
    var ip6_buf: [64]u8 = undefined;
    const ip6_str = formatIp6(aaaa_bytes, &ip6_buf);
    try std.testing.expectEqualStrings("2001:db8::1:2", ip6_str);
}

test "parseResolvConf and parseServerSpec" {
    const conf =
        \\# comment
        \\search example.com
        \\nameserver 8.8.8.8 # inline comment
        \\nameserver 2001:4860:4860::8888
        \\nameserver fe80::1%en0
    ;
    var ns: [MAX_NAMESERVERS]std.Io.net.IpAddress = undefined;
    const n = parseResolvConf(conf, &ns);
    try std.testing.expectEqual(@as(usize, 2), n);

    const s1 = try parseServerSpec("127.0.0.1:5353");
    try std.testing.expectEqual(@as(u16, 5353), s1.getPort());
    const s2 = try parseServerSpec("[::1]:8053");
    try std.testing.expectEqual(@as(u16, 8053), s2.getPort());
    const s3 = try parseServerSpec("1.1.1.1");
    try std.testing.expectEqual(@as(u16, 53), s3.getPort());

    var b4: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1.2.3.4", formatIp4(.{ 1, 2, 3, 4 }, &b4));
    var b6: [64]u8 = undefined;
    try std.testing.expectEqualStrings("::1", formatIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, &b6));
}

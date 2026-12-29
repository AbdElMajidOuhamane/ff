//! Native S3 / Cloudflare R2 / MinIO Object Storage Client (AWS SigV4).
//! Pure-Zig SigV4 header signing & presigned URLs + async fetch() operations.

const std = @import("std");
const assert = std.debug.assert;
const crypto = std.crypto;
const c = @import("../c.zig").c;
const gpa = std.heap.smp_allocator;

pub const MAX_S3_KEY_BYTES: usize = 1024;
pub const MAX_PRESIGN_EXPIRES_SEC: u32 = 604_800;
pub const DEFAULT_PRESIGN_EXPIRES_SEC: u32 = 3600;

comptime {
    assert(MAX_S3_KEY_BYTES == 1024);
    assert(MAX_PRESIGN_EXPIRES_SEC == 604_800);
    assert(DEFAULT_PRESIGN_EXPIRES_SEC >= 1);
    assert(DEFAULT_PRESIGN_EXPIRES_SEC <= MAX_PRESIGN_EXPIRES_SEC);
}

pub const PresignOptions = struct {
    expires_sec: u32 = DEFAULT_PRESIGN_EXPIRES_SEC,
    session_token: []const u8 = "",
    content_type: []const u8 = "",
    content_disposition: []const u8 = "",
    cache_control: []const u8 = "",
    force_path_style: bool = true,
};

var s3_class_id: c.ClassID = 0;

pub const S3Config = struct {
    endpoint: []u8,
    region: []u8,
    bucket: []u8,
    access_key: []u8,
    secret_key: []u8,
    session_token: []u8,
    force_path_style: bool = true,

    fn deinit(self: *S3Config) void {
        gpa.free(self.endpoint);
        gpa.free(self.region);
        gpa.free(self.bucket);
        gpa.free(self.access_key);
        gpa.free(self.secret_key);
        gpa.free(self.session_token);
        gpa.destroy(self);
    }
};

fn hexLower(bytes: []const u8, out: []u8) []const u8 {
    assert(out.len >= bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0F];
    }
    return out[0 .. bytes.len * 2];
}

fn isUnreserved(ch: u8) bool {
    return (ch >= 'A' and ch <= 'Z') or
        (ch >= 'a' and ch <= 'z') or
        (ch >= '0' and ch <= '9') or
        ch == '-' or ch == '_' or ch == '.' or ch == '~';
}

fn uriEncodeAppend(alloc: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8, encode_slash: bool) !void {
    const hex = "0123456789ABCDEF";
    for (input) |ch| {
        if (isUnreserved(ch) or (!encode_slash and ch == '/')) {
            try out.append(alloc, ch);
        } else {
            try out.append(alloc, '%');
            try out.append(alloc, hex[ch >> 4]);
            try out.append(alloc, hex[ch & 0x0F]);
        }
    }
}

pub fn sha256Hex(data: []const u8, out: *[64]u8) []const u8 {
    var digest: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return hexLower(&digest, out);
}

fn hmacSha256(key: []const u8, msg: []const u8) [32]u8 {
    var mac: [32]u8 = undefined;
    crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, key);
    return mac;
}

pub fn deriveSigningKey(secret_key: []const u8, date_stamp: []const u8, region: []const u8, service: []const u8) [32]u8 {
    assert(date_stamp.len == 8);
    assert(region.len > 0);
    assert(service.len > 0);
    // RFC 2104: HMAC-SHA256 hashes keys longer than the 64-byte block size
    // with SHA-256 first. Stream "AWS4" + secret_key on the stack so secrets
    // of any length produce authentic keys with zero heap allocation.
    var k_date: [32]u8 = undefined;
    if (secret_key.len + 4 <= 64) {
        var kbuf: [64]u8 = undefined;
        @memcpy(kbuf[0..4], "AWS4");
        @memcpy(kbuf[4..][0..secret_key.len], secret_key);
        k_date = hmacSha256(kbuf[0 .. 4 + secret_key.len], date_stamp);
    } else {
        var hasher = crypto.hash.sha2.Sha256.init(.{});
        hasher.update("AWS4");
        hasher.update(secret_key);
        var key_digest: [32]u8 = undefined;
        hasher.final(&key_digest);
        k_date = hmacSha256(&key_digest, date_stamp);
    }

    const k_region = hmacSha256(&k_date, region);
    const k_service = hmacSha256(&k_region, service);
    return hmacSha256(&k_service, "aws4_request");
}

pub fn formatIsoTimestamp(unix_sec: i64, out: *[16]u8) []const u8 {
    const secs: u64 = @intCast(@max(0, unix_sec));
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const day_secs = epoch_secs.getDaySeconds();
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(out, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub const SigV4Result = struct {
    amz_date: [16]u8,
    payload_hash: [64]u8,
    authorization: []u8,
};

fn splitEndpointHostPath(endpoint: []const u8) struct { host: []const u8, base_path: []const u8 } {
    const after_scheme = if (std.mem.indexOf(u8, endpoint, "://")) |i| endpoint[i + 3 ..] else endpoint;
    const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return .{ .host = after_scheme, .base_path = "" };
    return .{ .host = after_scheme[0..slash], .base_path = after_scheme[slash..] };
}

pub fn signSigV4(
    alloc: std.mem.Allocator,
    method: []const u8,
    host: []const u8,
    canonical_uri: []const u8,
    canonical_query: []const u8,
    payload: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    session_token: []const u8,
    unix_sec: i64,
) !SigV4Result {
    assert(host.len > 0);
    assert(canonical_uri.len > 0);
    var res: SigV4Result = undefined;
    _ = formatIsoTimestamp(unix_sec, &res.amz_date);
    const date_stamp = res.amz_date[0..8];
    const p_hash = sha256Hex(payload, &res.payload_hash);

    const signed_headers = if (session_token.len > 0)
        "host;x-amz-content-sha256;x-amz-date;x-amz-security-token"
    else
        "host;x-amz-content-sha256;x-amz-date";

    const canon_hdrs = if (session_token.len > 0)
        try std.fmt.allocPrint(alloc, "host:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\nx-amz-security-token:{s}\n", .{ host, p_hash, &res.amz_date, session_token })
    else
        try std.fmt.allocPrint(alloc, "host:{s}\nx-amz-content-sha256:{s}\nx-amz-date:{s}\n", .{ host, p_hash, &res.amz_date });
    defer alloc.free(canon_hdrs);

    const canon_req = try std.fmt.allocPrint(alloc, "{s}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        method,
        canonical_uri,
        canonical_query,
        canon_hdrs,
        signed_headers,
        p_hash,
    });
    defer alloc.free(canon_req);

    var req_hash: [64]u8 = undefined;
    const req_hex = sha256Hex(canon_req, &req_hash);
    const scope = try std.fmt.allocPrint(alloc, "{s}/{s}/s3/aws4_request", .{ date_stamp, region });
    defer alloc.free(scope);

    const sts = try std.fmt.allocPrint(alloc, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ &res.amz_date, scope, req_hex });
    defer alloc.free(sts);

    const skey = deriveSigningKey(secret_key, date_stamp, region, "s3");
    const sig_raw = hmacSha256(&skey, sts);
    var sig_hex: [64]u8 = undefined;
    const sig = hexLower(&sig_raw, &sig_hex);

    res.authorization = try std.fmt.allocPrint(alloc, "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{
        access_key,
        scope,
        signed_headers,
        sig,
    });
    return res;
}

pub fn presignSigV4(
    alloc: std.mem.Allocator,
    method: []const u8,
    endpoint: []const u8,
    canonical_uri: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    expires_sec: u32,
    unix_sec: i64,
) ![]u8 {
    const ep = splitEndpointHostPath(endpoint);
    assert(ep.host.len > 0);
    var amz_date: [16]u8 = undefined;
    _ = formatIsoTimestamp(unix_sec, &amz_date);
    const date_stamp = amz_date[0..8];

    const scope = try std.fmt.allocPrint(alloc, "{s}/{s}/s3/aws4_request", .{ date_stamp, region });
    defer alloc.free(scope);
    const query = try std.fmt.allocPrint(
        alloc,
        "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential={s}%2F{s}%2F{s}%2Fs3%2Faws4_request&X-Amz-Date={s}&X-Amz-Expires={d}&X-Amz-SignedHeaders=host",
        .{ access_key, date_stamp, region, &amz_date, expires_sec },
    );
    defer alloc.free(query);

    const canon_req = try std.fmt.allocPrint(alloc, "{s}\n{s}\n{s}\nhost:{s}\n\nhost\nUNSIGNED-PAYLOAD", .{
        method,
        canonical_uri,
        query,
        ep.host,
    });
    defer alloc.free(canon_req);

    var req_hash: [64]u8 = undefined;
    const req_hex = sha256Hex(canon_req, &req_hash);
    const sts = try std.fmt.allocPrint(alloc, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ &amz_date, scope, req_hex });
    defer alloc.free(sts);

    const skey = deriveSigningKey(secret_key, date_stamp, region, "s3");
    const sig_raw = hmacSha256(&skey, sts);
    var sig_hex: [64]u8 = undefined;
    const sig = hexLower(&sig_raw, &sig_hex);

    const base = std.mem.trimEnd(u8, endpoint, "/");
    return try std.fmt.allocPrint(alloc, "{s}{s}?{s}&X-Amz-Signature={s}", .{ base, canonical_uri, query, sig });
}

pub fn presignSigV4WithOpts(
    alloc: std.mem.Allocator,
    method: []const u8,
    endpoint: []const u8,
    bucket: []const u8,
    key: []const u8,
    region: []const u8,
    access_key: []const u8,
    secret_key: []const u8,
    opts: PresignOptions,
    unix_sec: i64,
) ![]u8 {
    if (opts.expires_sec < 1 or opts.expires_sec > MAX_PRESIGN_EXPIRES_SEC) return error.InvalidExpires;
    if (key.len > MAX_S3_KEY_BYTES) return error.KeyTooLong;
    assert(bucket.len > 0);
    assert(region.len > 0);

    const ep = splitEndpointHostPath(endpoint);
    if (ep.host.len == 0) return error.InvalidEndpoint;

    const scheme = if (std.mem.indexOf(u8, endpoint, "://")) |i| endpoint[0..i] else "https";
    const host = if (opts.force_path_style)
        try alloc.dupe(u8, ep.host)
    else
        try std.fmt.allocPrint(alloc, "{s}.{s}", .{ bucket, ep.host });
    defer alloc.free(host);

    const base_url = if (opts.force_path_style)
        try alloc.dupe(u8, std.mem.trimEnd(u8, endpoint, "/"))
    else blk: {
        const trimmed_path = std.mem.trimEnd(u8, ep.base_path, "/");
        break :blk try std.fmt.allocPrint(alloc, "{s}://{s}.{s}{s}", .{ scheme, bucket, ep.host, trimmed_path });
    };
    defer alloc.free(base_url);

    var uri_buf: std.ArrayList(u8) = .empty;
    defer uri_buf.deinit(alloc);
    const clean_key = std.mem.trimStart(u8, key, "/");
    if (opts.force_path_style) {
        try uri_buf.append(alloc, '/');
        try uriEncodeAppend(alloc, &uri_buf, bucket, true);
        if (clean_key.len > 0) {
            try uri_buf.append(alloc, '/');
            try uriEncodeAppend(alloc, &uri_buf, clean_key, false);
        }
    } else {
        try uri_buf.append(alloc, '/');
        if (clean_key.len > 0) {
            try uriEncodeAppend(alloc, &uri_buf, clean_key, false);
        }
    }
    const canon_uri = uri_buf.items;

    var amz_date: [16]u8 = undefined;
    _ = formatIsoTimestamp(unix_sec, &amz_date);
    const date_stamp = amz_date[0..8];

    const scope = try std.fmt.allocPrint(alloc, "{s}/{s}/s3/aws4_request", .{ date_stamp, region });
    defer alloc.free(scope);

    const signed_headers = if (opts.content_type.len > 0) "content-type;host" else "host";
    const canon_hdrs = if (opts.content_type.len > 0)
        try std.fmt.allocPrint(alloc, "content-type:{s}\nhost:{s}\n", .{ opts.content_type, host })
    else
        try std.fmt.allocPrint(alloc, "host:{s}\n", .{host});
    defer alloc.free(canon_hdrs);

    // Canonical query parameters in strict lexicographical order:
    // X-Amz-Algorithm, X-Amz-Credential, X-Amz-Date, X-Amz-Expires,
    // [X-Amz-Security-Token], X-Amz-SignedHeaders,
    // [response-cache-control], [response-content-disposition]
    var q_buf: std.ArrayList(u8) = .empty;
    defer q_buf.deinit(alloc);
    try q_buf.appendSlice(alloc, "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=");
    try uriEncodeAppend(alloc, &q_buf, access_key, true);
    try q_buf.appendSlice(alloc, "%2F");
    try q_buf.appendSlice(alloc, date_stamp);
    try q_buf.appendSlice(alloc, "%2F");
    try uriEncodeAppend(alloc, &q_buf, region, true);
    try q_buf.appendSlice(alloc, "%2Fs3%2Faws4_request&X-Amz-Date=");
    try q_buf.appendSlice(alloc, &amz_date);
    var exp_buf: [16]u8 = undefined;
    const exp_str = std.fmt.bufPrint(&exp_buf, "{d}", .{opts.expires_sec}) catch unreachable;
    try q_buf.appendSlice(alloc, "&X-Amz-Expires=");
    try q_buf.appendSlice(alloc, exp_str);
    if (opts.session_token.len > 0) {
        try q_buf.appendSlice(alloc, "&X-Amz-Security-Token=");
        try uriEncodeAppend(alloc, &q_buf, opts.session_token, true);
    }
    try q_buf.appendSlice(alloc, "&X-Amz-SignedHeaders=");
    try uriEncodeAppend(alloc, &q_buf, signed_headers, true);
    if (opts.cache_control.len > 0) {
        try q_buf.appendSlice(alloc, "&response-cache-control=");
        try uriEncodeAppend(alloc, &q_buf, opts.cache_control, true);
    }
    if (opts.content_disposition.len > 0) {
        try q_buf.appendSlice(alloc, "&response-content-disposition=");
        try uriEncodeAppend(alloc, &q_buf, opts.content_disposition, true);
    }
    const query = q_buf.items;

    const canon_req = try std.fmt.allocPrint(alloc, "{s}\n{s}\n{s}\n{s}\n{s}\nUNSIGNED-PAYLOAD", .{
        method,
        canon_uri,
        query,
        canon_hdrs,
        signed_headers,
    });
    defer alloc.free(canon_req);

    var req_hash: [64]u8 = undefined;
    const req_hex = sha256Hex(canon_req, &req_hash);
    const sts = try std.fmt.allocPrint(alloc, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ &amz_date, scope, req_hex });
    defer alloc.free(sts);

    const skey = deriveSigningKey(secret_key, date_stamp, region, "s3");
    const sig_raw = hmacSha256(&skey, sts);
    var sig_hex: [64]u8 = undefined;
    const sig = hexLower(&sig_raw, &sig_hex);

    return try std.fmt.allocPrint(alloc, "{s}{s}?{s}&X-Amz-Signature={s}", .{ base_url, canon_uri, query, sig });
}

fn s3Finalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, s3_class_id) orelse return;
    const cfg: *S3Config = @ptrCast(@alignCast(ptr));
    cfg.deinit();
}

fn getS3Config(ctx: ?*c.Context, this_val: c.Value) ?*S3Config {
    const ptr = c.getOpaque2(ctx, this_val, s3_class_id) orelse {
        _ = c.throwTypeError(ctx, "Illegal invocation");
        return null;
    };
    return @ptrCast(@alignCast(ptr));
}

fn readReqStr(ctx: ?*c.Context, obj: c.Value, key: [*:0]const u8) ![]u8 {
    const v = c.getPropertyStr(ctx, obj, key);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isNull(v) != 0) return error.MissingField;
    var len: usize = 0;
    const cs = c.toCStringLen(ctx, &len, v) orelse return error.MissingField;
    defer c.freeCString(ctx, cs);
    return try gpa.dupe(u8, cs[0..len]);
}

fn readOptStr(ctx: ?*c.Context, obj: c.Value, key: [*:0]const u8, fallback: []const u8) ![]u8 {
    const v = c.getPropertyStr(ctx, obj, key);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isNull(v) != 0) return try gpa.dupe(u8, fallback);
    var len: usize = 0;
    const cs = c.toCStringLen(ctx, &len, v) orelse return error.OutOfMemory;
    defer c.freeCString(ctx, cs);
    return try gpa.dupe(u8, cs[0..len]);
}

fn parseS3Config(ctx: ?*c.Context, opts: c.Value) !*S3Config {
    assert(ctx != null);
    const endpoint = try readOptStr(ctx, opts, "endpoint", "https://s3.amazonaws.com");
    errdefer gpa.free(endpoint);
    const region = try readOptStr(ctx, opts, "region", "auto");
    errdefer gpa.free(region);
    const bucket = try readReqStr(ctx, opts, "bucket");
    errdefer gpa.free(bucket);
    const access_key = try readReqStr(ctx, opts, "accessKeyId");
    errdefer gpa.free(access_key);
    const secret_key = try readReqStr(ctx, opts, "secretAccessKey");
    errdefer gpa.free(secret_key);
    const session_token = try readOptStr(ctx, opts, "sessionToken", "");
    errdefer gpa.free(session_token);

    const cfg = try gpa.create(S3Config);
    cfg.* = .{
        .endpoint = endpoint,
        .region = region,
        .bucket = bucket,
        .access_key = access_key,
        .secret_key = secret_key,
        .session_token = session_token,
    };
    const fp = c.getPropertyStr(ctx, opts, "forcePathStyle");
    if (c.isUndefined(fp) == 0) cfg.force_path_style = c.toBool(ctx, fp) > 0;
    c.freeValue(ctx, fp);
    assert(cfg.bucket.len > 0);
    return cfg;
}

fn s3Ctor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    assert(ctx != null);
    if (c.isUndefined(new_target) != 0) return c.throwTypeError(ctx, "S3Client must be called with 'new'");
    if (argc < 1 or c.isObject(argv[0]) == 0) return c.throwTypeError(ctx, "S3Client requires options object");

    const cfg = parseS3Config(ctx, argv[0]) catch |err| switch (err) {
        error.MissingField => return c.throwTypeError(ctx, "S3Client requires 'bucket', 'accessKeyId', and 'secretAccessKey'"),
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };

    const proto = c.getClassProto(ctx, s3_class_id);
    defer c.freeValue(ctx, proto);
    const obj = c.newObjectProtoClass(ctx, proto, s3_class_id);
    if (c.isException(obj) != 0) {
        cfg.deinit();
        return obj;
    }
    c.setOpaque(obj, cfg);
    assert(c.getOpaque(obj, s3_class_id) != null);
    return obj;
}

fn buildObjectUri(cfg: *const S3Config, key: []const u8) ![]u8 {
    assert(cfg.bucket.len > 0);
    if (key.len > MAX_S3_KEY_BYTES) return error.KeyTooLong;
    const clean = std.mem.trimStart(u8, key, "/");
    const uri = if (clean.len == 0)
        try std.fmt.allocPrint(gpa, "/{s}", .{cfg.bucket})
    else
        try std.fmt.allocPrint(gpa, "/{s}/{s}", .{ cfg.bucket, clean });
    assert(uri.len >= 2);
    assert(uri[0] == '/');
    return uri;
}

fn nowSec() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

fn s3SignHeaders(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    assert(ctx != null);
    const cfg = getS3Config(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 2) return c.throwTypeError(ctx, "signHeaders(method, key, body?) requires method and key");
    var mlen: usize = 0;
    const mstr = c.toCStringLen(ctx, &mlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, mstr);
    var klen: usize = 0;
    const kstr = c.toCStringLen(ctx, &klen, argv[1]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kstr);

    var blen: usize = 0;
    var bstr: [*c]const u8 = null;
    if (argc >= 3 and c.isUndefined(argv[2]) == 0 and c.isNull(argv[2]) == 0) {
        bstr = c.toCStringLen(ctx, &blen, argv[2]) orelse return c.JS_EXCEPTION;
    }
    defer if (bstr != null) c.freeCString(ctx, bstr);
    const body = if (bstr) |p| p[0..blen] else "";

    const uri = buildObjectUri(cfg, kstr[0..klen]) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(uri);
    const ep = splitEndpointHostPath(cfg.endpoint);
    const signed = signSigV4(gpa, mstr[0..mlen], ep.host, uri, "", body, cfg.region, cfg.access_key, cfg.secret_key, cfg.session_token, nowSec()) catch
        return c.throwOutOfMemory(ctx);
    defer gpa.free(signed.authorization);

    const out = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, out, "authorization", c.newStringLen(ctx, signed.authorization.ptr, signed.authorization.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "x-amz-date", c.newStringLen(ctx, &signed.amz_date, 16), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "x-amz-content-sha256", c.newStringLen(ctx, &signed.payload_hash, 64), c.PROP_C_W_E);
    if (cfg.session_token.len > 0) {
        _ = c.definePropertyValueStr(ctx, out, "x-amz-security-token", c.newStringLen(ctx, cfg.session_token.ptr, cfg.session_token.len), c.PROP_C_W_E);
    }
    return out;
}

const ParsedJsPresignOpts = struct {
    expires_sec: u32 = DEFAULT_PRESIGN_EXPIRES_SEC,
    content_type: []u8 = &.{},
    content_disposition: []u8 = &.{},
    cache_control: []u8 = &.{},

    fn deinit(self: *ParsedJsPresignOpts) void {
        if (self.content_type.len > 0) gpa.free(self.content_type);
        if (self.content_disposition.len > 0) gpa.free(self.content_disposition);
        if (self.cache_control.len > 0) gpa.free(self.cache_control);
    }
};

fn parsePresignJsOpts(ctx: ?*c.Context, arg: c.Value) !ParsedJsPresignOpts {
    var out: ParsedJsPresignOpts = .{};
    errdefer out.deinit();

    if (c.isUndefined(arg) != 0 or c.isNull(arg) != 0) return out;
    if (c.isNumber(arg) != 0) {
        var exp_i: i64 = 0;
        if (c.toInt64(ctx, &exp_i, arg) != 0 or exp_i < 1 or exp_i > MAX_PRESIGN_EXPIRES_SEC) {
            return error.InvalidExpires;
        }
        out.expires_sec = @intCast(exp_i);
        return out;
    }
    if (c.isObject(arg) == 0) return error.InvalidExpires;

    const exp_in = c.getPropertyStr(ctx, arg, "expiresIn");
    defer c.freeValue(ctx, exp_in);
    if (c.isUndefined(exp_in) == 0 and c.isNull(exp_in) == 0) {
        var exp_i: i64 = 0;
        if (c.toInt64(ctx, &exp_i, exp_in) != 0 or exp_i < 1 or exp_i > MAX_PRESIGN_EXPIRES_SEC) {
            return error.InvalidExpires;
        }
        out.expires_sec = @intCast(exp_i);
    } else {
        const exp_alt = c.getPropertyStr(ctx, arg, "expires");
        defer c.freeValue(ctx, exp_alt);
        if (c.isUndefined(exp_alt) == 0 and c.isNull(exp_alt) == 0) {
            var exp_i: i64 = 0;
            if (c.toInt64(ctx, &exp_i, exp_alt) != 0 or exp_i < 1 or exp_i > MAX_PRESIGN_EXPIRES_SEC) {
                return error.InvalidExpires;
            }
            out.expires_sec = @intCast(exp_i);
        }
    }

    const ct = c.getPropertyStr(ctx, arg, "contentType");
    defer c.freeValue(ctx, ct);
    if (c.isUndefined(ct) == 0 and c.isNull(ct) == 0) {
        var len: usize = 0;
        const s = c.toCStringLen(ctx, &len, ct) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, s);
        out.content_type = try gpa.dupe(u8, s[0..len]);
    }

    const cd = c.getPropertyStr(ctx, arg, "contentDisposition");
    defer c.freeValue(ctx, cd);
    if (c.isUndefined(cd) == 0 and c.isNull(cd) == 0) {
        var len: usize = 0;
        const s = c.toCStringLen(ctx, &len, cd) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, s);
        out.content_disposition = try gpa.dupe(u8, s[0..len]);
    }

    const cc = c.getPropertyStr(ctx, arg, "cacheControl");
    defer c.freeValue(ctx, cc);
    if (c.isUndefined(cc) == 0 and c.isNull(cc) == 0) {
        var len: usize = 0;
        const s = c.toCStringLen(ctx, &len, cc) orelse return error.OutOfMemory;
        defer c.freeCString(ctx, s);
        out.cache_control = try gpa.dupe(u8, s[0..len]);
    }
    return out;
}

fn s3PresignWithMethod(ctx: ?*c.Context, cfg: *const S3Config, method: []const u8, key_val: c.Value, opts_val: c.Value) c.Value {
    var klen: usize = 0;
    const kstr = c.toCStringLen(ctx, &klen, key_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kstr);

    var parsed = parsePresignJsOpts(ctx, opts_val) catch |err| switch (err) {
        error.InvalidExpires => return c.throwRangeError(ctx, "S3 presign expiresIn must be between 1 and 604800 seconds"),
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };
    defer parsed.deinit();

    const url = presignSigV4WithOpts(
        gpa,
        method,
        cfg.endpoint,
        cfg.bucket,
        kstr[0..klen],
        cfg.region,
        cfg.access_key,
        cfg.secret_key,
        .{
            .expires_sec = parsed.expires_sec,
            .session_token = cfg.session_token,
            .content_type = parsed.content_type,
            .content_disposition = parsed.content_disposition,
            .cache_control = parsed.cache_control,
            .force_path_style = cfg.force_path_style,
        },
        nowSec(),
    ) catch |err| switch (err) {
        error.KeyTooLong => return c.throwRangeError(ctx, "S3 key exceeds maximum length"),
        error.InvalidExpires => return c.throwRangeError(ctx, "S3 presign expiresIn must be between 1 and 604800 seconds"),
        error.InvalidEndpoint => return c.throwTypeError(ctx, "S3Client invalid endpoint"),
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
    };
    defer gpa.free(url);
    return c.newStringLen(ctx, url.ptr, url.len);
}

fn s3Presign(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const cfg = getS3Config(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 2) return c.throwTypeError(ctx, "presign(method, key, optsOrExpires?) requires method and key");
    var mlen: usize = 0;
    const mstr = c.toCStringLen(ctx, &mlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, mstr);
    const opts_val = if (argc >= 3) argv[2] else c.JS_UNDEFINED;
    return s3PresignWithMethod(ctx, cfg, mstr[0..mlen], argv[1], opts_val);
}

fn s3PresignGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const cfg = getS3Config(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "presignGet(key, optsOrExpires?) requires key");
    const opts_val = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
    return s3PresignWithMethod(ctx, cfg, "GET", argv[0], opts_val);
}

fn s3PresignPut(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const cfg = getS3Config(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "presignPut(key, optsOrExpires?) requires key");
    const opts_val = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
    return s3PresignWithMethod(ctx, cfg, "PUT", argv[0], opts_val);
}

fn s3Request(ctx: ?*c.Context, this_val: c.Value, method: []const u8, key: c.Value, body_val: c.Value, query: []const u8) c.Value {
    const cfg = getS3Config(ctx, this_val) orelse return c.JS_EXCEPTION;
    var klen: usize = 0;
    const kstr = c.toCStringLen(ctx, &klen, key) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, kstr);
    const uri = buildObjectUri(cfg, kstr[0..klen]) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(uri);

    var blen: usize = 0;
    var bstr: [*c]const u8 = null;
    if (c.isUndefined(body_val) == 0 and c.isNull(body_val) == 0) {
        bstr = c.toCStringLen(ctx, &blen, body_val) orelse return c.JS_EXCEPTION;
    }
    defer if (bstr != null) c.freeCString(ctx, bstr);
    const body = if (bstr) |p| p[0..blen] else "";

    const ep = splitEndpointHostPath(cfg.endpoint);
    const signed = signSigV4(gpa, method, ep.host, uri, query, body, cfg.region, cfg.access_key, cfg.secret_key, cfg.session_token, nowSec()) catch
        return c.throwOutOfMemory(ctx);
    defer gpa.free(signed.authorization);

    const base = std.mem.trimEnd(u8, cfg.endpoint, "/");
    const full_url = if (query.len > 0)
        std.fmt.allocPrint(gpa, "{s}{s}?{s}", .{ base, uri, query }) catch return c.throwOutOfMemory(ctx)
    else
        std.fmt.allocPrint(gpa, "{s}{s}", .{ base, uri }) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(full_url);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const fetch_fn = c.getPropertyStr(ctx, global, "fetch");
    defer c.freeValue(ctx, fetch_fn);

    const hdrs = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, hdrs, "authorization", c.newStringLen(ctx, signed.authorization.ptr, signed.authorization.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, hdrs, "x-amz-date", c.newStringLen(ctx, &signed.amz_date, 16), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, hdrs, "x-amz-content-sha256", c.newStringLen(ctx, &signed.payload_hash, 64), c.PROP_C_W_E);

    const init_obj = c.newObject(ctx);
    defer c.freeValue(ctx, init_obj);
    _ = c.definePropertyValueStr(ctx, init_obj, "method", c.newStringLen(ctx, method.ptr, method.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, init_obj, "headers", hdrs, c.PROP_C_W_E);
    if (bstr != null) {
        _ = c.definePropertyValueStr(ctx, init_obj, "body", c.dupValue(ctx, body_val), c.PROP_C_W_E);
    }

    const url_js = c.newStringLen(ctx, full_url.ptr, full_url.len);
    defer c.freeValue(ctx, url_js);
    var fargs = [_]c.Value{ url_js, init_obj };
    return c.call(ctx, fetch_fn, global, 2, &fargs);
}

fn s3Get(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "S3Client.get(key) requires key");
    return s3Request(ctx, this_val, "GET", argv[0], c.JS_UNDEFINED, "");
}
fn s3Put(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "S3Client.put(key, body) requires key and body");
    return s3Request(ctx, this_val, "PUT", argv[0], argv[1], "");
}
fn s3Delete(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "S3Client.delete(key) requires key");
    return s3Request(ctx, this_val, "DELETE", argv[0], c.JS_UNDEFINED, "");
}
fn s3Head(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "S3Client.head(key) requires key");
    return s3Request(ctx, this_val, "HEAD", argv[0], c.JS_UNDEFINED, "");
}
fn s3List(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const empty_key = c.newStringLen(ctx, "", 0);
    defer c.freeValue(ctx, empty_key);
    return s3Request(ctx, this_val, "GET", empty_key, c.JS_UNDEFINED, "list-type=2");
}

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (s3_class_id == 0) _ = c.newClassID(rt, &s3_class_id);
    const def = c.ClassDef{ .class_name = "S3Client", .finalizer = s3Finalizer };
    _ = c.newClass(rt, s3_class_id, &def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "signHeaders", c.newCFunction(ctx, &s3SignHeaders, "signHeaders", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "presign", c.newCFunction(ctx, &s3Presign, "presign", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "presignGet", c.newCFunction(ctx, &s3PresignGet, "presignGet", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "presignPut", c.newCFunction(ctx, &s3PresignPut, "presignPut", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "get", c.newCFunction(ctx, &s3Get, "get", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "put", c.newCFunction(ctx, &s3Put, "put", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "delete", c.newCFunction(ctx, &s3Delete, "delete", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "head", c.newCFunction(ctx, &s3Head, "head", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "list", c.newCFunction(ctx, &s3List, "list", 0), c.PROP_C_W_E);

    c.setClassProto(ctx, s3_class_id, c.dupValue(ctx, proto));
    const ctor = c.newCFunction2(ctx, &s3Ctor, "S3Client", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.freeValue(ctx, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "S3Client", ctor, c.PROP_C_W_E);
}

test "SigV4 signing, presigned URL, and helpers edge cases" {
    const a = std.testing.allocator;
    const res = try signSigV4(a, "GET", "my-account.r2.cloudflarestorage.com", "/bucket/file.txt", "", "", "auto", "AKID", "SECRET", "TOK", 1700000000);
    defer a.free(res.authorization);
    try std.testing.expectEqualStrings("20231114T221320Z", &res.amz_date);
    try std.testing.expect(std.mem.startsWith(u8, res.authorization, "AWS4-HMAC-SHA256 Credential=AKID/20231114/auto/s3/aws4_request"));

    const pre = try presignSigV4(a, "GET", "https://s3.us-east-1.amazonaws.com", "/bucket/a.txt", "us-east-1", "AKID", "SECRET", 900, 1700000000);
    defer a.free(pre);
    try std.testing.expect(std.mem.indexOf(u8, pre, "X-Amz-Signature=") != null);
    try std.testing.expect(std.mem.indexOf(u8, pre, "X-Amz-Expires=900") != null);

    // Long secrets (> 252 bytes) must hash per RFC 2104, never collapse to zero.
    var big_a: [300]u8 = undefined;
    @memset(&big_a, 'a');
    var big_b: [300]u8 = undefined;
    @memset(&big_b, 'b');
    const ka = deriveSigningKey(&big_a, "20261206", "us-east-1", "s3");
    const kb = deriveSigningKey(&big_b, "20261206", "us-east-1", "s3");
    try std.testing.expect(!std.mem.eql(u8, &ka, &std.mem.zeroes([32]u8)));
    try std.testing.expect(!std.mem.eql(u8, &ka, &kb));
    const ref_key = try std.fmt.allocPrint(a, "AWS4{s}", .{big_a});
    defer a.free(ref_key);
    const ref_date = hmacSha256(ref_key, "20261206");
    const ref_reg = hmacSha256(&ref_date, "us-east-1");
    const ref_svc = hmacSha256(&ref_reg, "s3");
    const ref_final = hmacSha256(&ref_svc, "aws4_request");
    try std.testing.expectEqualSlices(u8, &ref_final, &ka);

    const ep = splitEndpointHostPath("http://127.0.0.1:9000/prefix/");
    try std.testing.expectEqualStrings("127.0.0.1:9000", ep.host);
    try std.testing.expectEqualStrings("/prefix/", ep.base_path);

    // presignSigV4WithOpts: percent-encoding, session token, response headers, virtual-hosted
    const pre_get = try presignSigV4WithOpts(
        a,
        "GET",
        "https://s3.us-east-1.amazonaws.com",
        "my-bucket",
        "my folder/hello world.txt",
        "us-east-1",
        "AKID",
        "SECRET",
        .{
            .expires_sec = 600,
            .session_token = "TOK/1",
            .content_disposition = "attachment; filename=\"hello.txt\"",
            .cache_control = "max-age=60",
            .force_path_style = false,
        },
        1700000000,
    );
    defer a.free(pre_get);
    try std.testing.expect(std.mem.startsWith(u8, pre_get, "https://my-bucket.s3.us-east-1.amazonaws.com/my%20folder/hello%20world.txt?"));
    try std.testing.expect(std.mem.indexOf(u8, pre_get, "X-Amz-Security-Token=TOK%2F1") != null);
    try std.testing.expect(std.mem.indexOf(u8, pre_get, "response-cache-control=max-age%3D60") != null);
    try std.testing.expect(std.mem.indexOf(u8, pre_get, "response-content-disposition=attachment") != null);

    try std.testing.expectError(error.InvalidExpires, presignSigV4WithOpts(a, "GET", "https://s3.amazonaws.com", "b", "k", "us-east-1", "ak", "sk", .{ .expires_sec = 0 }, 1700000000));
    try std.testing.expectError(error.InvalidExpires, presignSigV4WithOpts(a, "GET", "https://s3.amazonaws.com", "b", "k", "us-east-1", "ak", "sk", .{ .expires_sec = MAX_PRESIGN_EXPIRES_SEC + 1 }, 1700000000));
    try std.testing.expectError(error.InvalidEndpoint, presignSigV4WithOpts(a, "GET", "https://", "b", "k", "us-east-1", "ak", "sk", .{}, 1700000000));
    var long_key: [MAX_S3_KEY_BYTES + 1]u8 = undefined;
    @memset(&long_key, 'a');
    try std.testing.expectError(error.KeyTooLong, presignSigV4WithOpts(a, "GET", "https://s3.amazonaws.com", "b", &long_key, "us-east-1", "ak", "sk", .{}, 1700000000));
}

test "QuickJS S3Client signHeaders, presign, fetch methods, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  globalThis.fetch = (url, init) => ({ url, init });
        \\  const s3 = new S3Client({
        \\    endpoint: 'https://r2.example.com/',
        \\    region: 'auto',
        \\    bucket: 'bkt',
        \\    accessKeyId: 'ak',
        \\    secretAccessKey: 'sk',
        \\    sessionToken: 'st'
        \\  });
        \\  const h = s3.signHeaders('PUT', '/k.txt', 'hello');
        \\  const u = s3.presign('GET', 'k.txt', 120);
        \\  const uAlt = s3.presignGet('k.txt', { expires: 60 });
        \\  const ug = s3.presignGet('my dir/a b.txt', { expiresIn: 300, contentDisposition: 'inline', cacheControl: 'no-cache' });
        \\  const up = s3.presignPut('uploads/vid.mp4', { expiresIn: 900, contentType: 'video/mp4' });
        \\  const s3vh = new S3Client({ endpoint: 'https://s3.us-east-1.amazonaws.com', region: 'us-east-1', bucket: 'vb', accessKeyId: 'ak', secretAccessKey: 'sk', forcePathStyle: false });
        \\  const uvh = s3vh.presignGet('');
        \\  const g = s3.get('k.txt');
        \\  const p = s3.put('k.txt', 'payload');
        \\  const d = s3.delete('k.txt');
        \\  const hd = s3.head('k.txt');
        \\  const ls = s3.list();
        \\  let errs = 0;
        \\  try { new S3Client(); } catch (_) { errs++; }
        \\  try { s3.signHeaders('GET'); } catch (_) { errs++; }
        \\  try { s3.presign('GET'); } catch (_) { errs++; }
        \\  try { s3.get(); } catch (_) { errs++; }
        \\  try { s3.put('k'); } catch (_) { errs++; }
        \\  try { s3.delete(); } catch (_) { errs++; }
        \\  try { s3.head(); } catch (_) { errs++; }
        \\  try { new S3Client({ bucket: 'b' }); } catch (_) { errs++; }
        \\  try { S3Client.prototype.get.call({}, 'k'); } catch (_) { errs++; }
        \\  try { s3.presignGet('k', 0); } catch (_) { errs++; }
        \\  try { s3.presignPut('k', { expiresIn: 604801 }); } catch (_) { errs++; }
        \\  try { s3.presignGet('k', { expires: 0 }); } catch (_) { errs++; }
        \\  try { s3.presignGet('k', 'bad'); } catch (_) { errs++; }
        \\  try { s3.presignGet(); } catch (_) { errs++; }
        \\  try { s3.presignPut(); } catch (_) { errs++; }
        \\  try { s3.presignGet('a'.repeat(1025)); } catch (_) { errs++; }
        \\  return h['x-amz-security-token'] === 'st' &&
        \\    u.includes('X-Amz-Expires=120') &&
        \\    uAlt.includes('X-Amz-Expires=60') &&
        \\    uvh.startsWith('https://vb.s3.us-east-1.amazonaws.com/?') &&
        \\    ug.includes('/bkt/my%20dir/a%20b.txt?') &&
        \\    ug.includes('response-content-disposition=inline') &&
        \\    ug.includes('response-cache-control=no-cache') &&
        \\    up.includes('X-Amz-SignedHeaders=content-type%3Bhost') &&
        \\    g.init.method === 'GET' && g.url === 'https://r2.example.com/bkt/k.txt' &&
        \\    p.init.method === 'PUT' && p.init.body === 'payload' &&
        \\    d.init.method === 'DELETE' &&
        \\    hd.init.method === 'HEAD' &&
        \\    ls.url.includes('?list-type=2') &&
        \\    errs === 16;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

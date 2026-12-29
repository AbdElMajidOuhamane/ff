//! Native JWT (HS256 / HS384 / HS512) with constant-time HMAC verification
//! and standard claim checks (exp, nbf, iss, sub, aud, clockTolerance).

const std = @import("std");
const assert = std.debug.assert;
const crypto = std.crypto;
const c = @import("../c.zig").c;
const gpa = std.heap.smp_allocator;

pub const MAX_JWT_BYTES: usize = 64 * 1024;
const b64_enc = std.base64.url_safe_no_pad.Encoder;
const b64_dec = std.base64.url_safe_no_pad.Decoder;

pub const Alg = enum(u8) {
    hs256 = 0,
    hs384 = 1,
    hs512 = 2,

    pub fn fromSlice(s: []const u8) ?Alg {
        if (std.mem.eql(u8, s, "HS256")) return .hs256;
        if (std.mem.eql(u8, s, "HS384")) return .hs384;
        if (std.mem.eql(u8, s, "HS512")) return .hs512;
        return null;
    }

    pub fn name(self: Alg) []const u8 {
        return switch (self) {
            .hs256 => "HS256",
            .hs384 => "HS384",
            .hs512 => "HS512",
        };
    }

    pub fn macLen(self: Alg) usize {
        return switch (self) {
            .hs256 => 32,
            .hs384 => 48,
            .hs512 => 64,
        };
    }
};

pub fn computeHmac(alg: Alg, secret: []const u8, msg: []const u8, out: *[64]u8) []const u8 {
    assert(alg.macLen() <= out.len);
    const mac_slice: []const u8 = switch (alg) {
        .hs256 => blk: {
            var mac: [32]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, secret);
            @memcpy(out[0..32], &mac);
            break :blk out[0..32];
        },
        .hs384 => blk: {
            var mac: [48]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha384.create(&mac, msg, secret);
            @memcpy(out[0..48], &mac);
            break :blk out[0..48];
        },
        .hs512 => blk: {
            var mac: [64]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha512.create(&mac, msg, secret);
            @memcpy(out[0..64], &mac);
            break :blk out[0..64];
        },
    };
    assert(mac_slice.len == alg.macLen());
    return mac_slice;
}

pub fn verifySignature(alg: Alg, secret: []const u8, signing_input: []const u8, sig_b64: []const u8) bool {
    assert(signing_input.len <= MAX_JWT_BYTES);
    var expected_raw: [64]u8 = undefined;
    const expected = computeHmac(alg, secret, signing_input, &expected_raw);
    const need_dec = b64_dec.calcSizeForSlice(sig_b64) catch return false;
    if (need_dec != expected.len) return false;
    var actual_raw: [64]u8 = undefined;
    b64_dec.decode(actual_raw[0..need_dec], sig_b64) catch return false;
    return switch (alg) {
        .hs256 => crypto.timing_safe.eql([32]u8, expected[0..32].*, actual_raw[0..32].*),
        .hs384 => crypto.timing_safe.eql([48]u8, expected[0..48].*, actual_raw[0..48].*),
        .hs512 => crypto.timing_safe.eql([64]u8, expected[0..64].*, actual_raw[0..64].*),
    };
}

pub fn signRaw(alloc: std.mem.Allocator, alg: Alg, header_json: []const u8, payload_json: []const u8, secret: []const u8) ![]u8 {
    assert(header_json.len > 0);
    assert(payload_json.len > 0);
    const h_len = b64_enc.calcSize(header_json.len);
    const p_len = b64_enc.calcSize(payload_json.len);
    const s_len = b64_enc.calcSize(alg.macLen());
    const total = h_len + 1 + p_len + 1 + s_len;
    if (total > MAX_JWT_BYTES) return error.TokenTooLarge;

    const out = try alloc.alloc(u8, total);
    _ = b64_enc.encode(out[0..h_len], header_json);
    out[h_len] = '.';
    _ = b64_enc.encode(out[h_len + 1 ..][0..p_len], payload_json);
    var mac_buf: [64]u8 = undefined;
    const mac = computeHmac(alg, secret, out[0 .. h_len + 1 + p_len], &mac_buf);
    out[h_len + 1 + p_len] = '.';
    _ = b64_enc.encode(out[h_len + 1 + p_len + 1 ..][0..s_len], mac);
    assert(out.len == total);
    assert(total <= MAX_JWT_BYTES);
    return out;
}

pub const SplitToken = struct {
    header_b64: []const u8,
    payload_b64: []const u8,
    sig_b64: []const u8,
    signing_input: []const u8,
};

pub fn splitToken(token: []const u8) ?SplitToken {
    if (token.len == 0 or token.len > MAX_JWT_BYTES) return null;
    const dot1 = std.mem.indexOfScalar(u8, token, '.') orelse return null;
    const rest = token[dot1 + 1 ..];
    const dot2_rel = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const dot2 = dot1 + 1 + dot2_rel;
    if (std.mem.indexOfScalar(u8, token[dot2 + 1 ..], '.') != null) return null;
    if (dot1 == 0 or dot2_rel == 0 or dot2 + 1 >= token.len) return null;
    return .{
        .header_b64 = token[0..dot1],
        .payload_b64 = token[dot1 + 1 .. dot2],
        .sig_b64 = token[dot2 + 1 ..],
        .signing_input = token[0..dot2],
    };
}

fn decodeB64Json(ctx: ?*c.Context, b64: []const u8) ?c.Value {
    const dec_len = b64_dec.calcSizeForSlice(b64) catch return null;
    if (dec_len == 0 or dec_len > MAX_JWT_BYTES) return null;
    const buf = gpa.alloc(u8, dec_len + 1) catch return null;
    defer gpa.free(buf);
    b64_dec.decode(buf[0..dec_len], b64) catch return null;
    buf[dec_len] = 0;
    const val = c.parseJSON(ctx, buf.ptr, dec_len, "<jwt>");
    if (c.isException(val) != 0) {
        c.freeValue(ctx, c.getException(ctx));
        return null;
    }
    if (c.isObject(val) == 0 or c.isNull(val) != 0) {
        c.freeValue(ctx, val);
        return null;
    }
    return val;
}

fn extractBytesOrStr(ctx: ?*c.Context, val: c.Value, owned: *?[]u8) ?[]const u8 {
    var ab_len: usize = 0;
    if (c.getUint8Array(ctx, &ab_len, val)) |ptr| {
        if (ab_len == 0) return "";
        const copy = gpa.dupe(u8, ptr[0..ab_len]) catch return null;
        owned.* = copy;
        return copy;
    }
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
    var slen: usize = 0;
    const cstr = c.toCStringLen(ctx, &slen, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    const copy = gpa.dupe(u8, cstr[0..slen]) catch return null;
    owned.* = copy;
    return copy;
}

fn nowUnixSeconds() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

fn safeFloatToI64(f: f64) ?i64 {
    if (!std.math.isFinite(f)) return null;
    if (@abs(f) > 1.0e15) return null;
    return @intFromFloat(f);
}

fn applySignOptions(ctx: ?*c.Context, payload: c.Value, opts: c.Value, now: i64) bool {
    const iat_val = c.getPropertyStr(ctx, payload, "iat");
    const has_iat = c.isUndefined(iat_val) == 0;
    c.freeValue(ctx, iat_val);
    if (!has_iat) {
        _ = c.definePropertyValueStr(ctx, payload, "iat", c.newInt64(ctx, now), c.PROP_C_W_E);
    }
    if (c.isObject(opts) == 0) return true;

    const exp_in = c.getPropertyStr(ctx, opts, "expiresIn");
    defer c.freeValue(ctx, exp_in);
    if (c.isUndefined(exp_in) == 0) {
        var secs: f64 = 0;
        if (c.isNumber(exp_in) == 0 or c.toFloat64(ctx, &secs, exp_in) != 0) {
            _ = c.throwTypeError(ctx, "expiresIn must be a finite number");
            return false;
        }
        const delta = safeFloatToI64(secs) orelse {
            _ = c.throwTypeError(ctx, "expiresIn must be a finite number");
            return false;
        };
        _ = c.definePropertyValueStr(ctx, payload, "exp", c.newInt64(ctx, now +| delta), c.PROP_C_W_E);
    }
    const nbf_in = c.getPropertyStr(ctx, opts, "notBefore");
    defer c.freeValue(ctx, nbf_in);
    if (c.isUndefined(nbf_in) == 0) {
        var secs: f64 = 0;
        if (c.isNumber(nbf_in) == 0 or c.toFloat64(ctx, &secs, nbf_in) != 0) {
            _ = c.throwTypeError(ctx, "notBefore must be a finite number");
            return false;
        }
        const delta = safeFloatToI64(secs) orelse {
            _ = c.throwTypeError(ctx, "notBefore must be a finite number");
            return false;
        };
        _ = c.definePropertyValueStr(ctx, payload, "nbf", c.newInt64(ctx, now +| delta), c.PROP_C_W_E);
    }
    const map = [_]struct { opt: [*:0]const u8, claim: [*:0]const u8 }{
        .{ .opt = "issuer", .claim = "iss" },
        .{ .opt = "subject", .claim = "sub" },
        .{ .opt = "audience", .claim = "aud" },
        .{ .opt = "jwtid", .claim = "jti" },
    };
    for (map) |m| {
        const v = c.getPropertyStr(ctx, opts, m.opt);
        if (c.isUndefined(v) == 0) {
            _ = c.definePropertyValueStr(ctx, payload, m.claim, v, c.PROP_C_W_E);
        } else {
            c.freeValue(ctx, v);
        }
    }
    return true;
}

fn jsJwtSign(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    assert(ctx != null);
    if (argc < 2 or c.isObject(argv[0]) == 0) {
        return c.throwTypeError(ctx, "jwt.sign(payload, secret, options?) requires an object payload and secret");
    }
    var owned_sec: ?[]u8 = null;
    defer if (owned_sec) |s| gpa.free(s);
    const secret = extractBytesOrStr(ctx, argv[1], &owned_sec) orelse return c.JS_EXCEPTION;

    const opts = if (argc >= 3) argv[2] else c.JS_UNDEFINED;
    var alg: Alg = .hs256;
    if (c.isObject(opts) != 0) {
        const av = c.getPropertyStr(ctx, opts, "alg");
        defer c.freeValue(ctx, av);
        if (c.isUndefined(av) == 0) {
            const astr = c.toCString(ctx, av) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, astr);
            alg = Alg.fromSlice(std.mem.span(astr)) orelse
                return c.throwTypeError(ctx, "jwt.sign: unsupported alg (expected HS256, HS384, or HS512)");
        }
    }

    const payload = c.newObject(ctx);
    defer c.freeValue(ctx, payload);
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const obj_ctor = c.getPropertyStr(ctx, global, "Object");
    defer c.freeValue(ctx, obj_ctor);
    const assign_fn = c.getPropertyStr(ctx, obj_ctor, "assign");
    defer c.freeValue(ctx, assign_fn);
    var aargs = [_]c.Value{ payload, argv[0] };
    const ar = c.call(ctx, assign_fn, obj_ctor, 2, &aargs);
    if (c.isException(ar) != 0) return ar;
    c.freeValue(ctx, ar);

    if (!applySignOptions(ctx, payload, opts, nowUnixSeconds())) return c.JS_EXCEPTION;

    const hdr = c.newObject(ctx);
    defer c.freeValue(ctx, hdr);
    _ = c.definePropertyValueStr(ctx, hdr, "alg", c.newStringLen(ctx, alg.name().ptr, alg.name().len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, hdr, "typ", c.newStringLen(ctx, "JWT", 3), c.PROP_C_W_E);

    const hdr_json_val = c.jsonStringify(ctx, hdr, c.JS_UNDEFINED, c.JS_UNDEFINED);
    if (c.isException(hdr_json_val) != 0) return hdr_json_val;
    defer c.freeValue(ctx, hdr_json_val);
    const pay_json_val = c.jsonStringify(ctx, payload, c.JS_UNDEFINED, c.JS_UNDEFINED);
    if (c.isException(pay_json_val) != 0) return pay_json_val;
    defer c.freeValue(ctx, pay_json_val);

    var hlen: usize = 0;
    const hstr = c.toCStringLen(ctx, &hlen, hdr_json_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, hstr);
    var plen: usize = 0;
    const pstr = c.toCStringLen(ctx, &plen, pay_json_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pstr);

    const tok = signRaw(gpa, alg, hstr[0..hlen], pstr[0..plen], secret) catch
        return c.throwRangeError(ctx, "jwt.sign: token exceeds 64 KiB limit");
    defer gpa.free(tok);
    return c.newStringLen(ctx, tok.ptr, tok.len);
}

fn checkStringClaim(ctx: ?*c.Context, payload: c.Value, opts: c.Value, opt_key: [*:0]const u8, claim_key: [*:0]const u8) bool {
    if (c.isObject(opts) == 0) return true;
    const expected = c.getPropertyStr(ctx, opts, opt_key);
    defer c.freeValue(ctx, expected);
    if (c.isUndefined(expected) != 0) return true;
    const actual = c.getPropertyStr(ctx, payload, claim_key);
    defer c.freeValue(ctx, actual);
    const e_c = c.toCString(ctx, expected) orelse return false;
    defer c.freeCString(ctx, e_c);
    const a_c = c.toCString(ctx, actual) orelse return false;
    defer c.freeCString(ctx, a_c);
    if (c.isUndefined(actual) != 0 or !std.mem.eql(u8, std.mem.span(e_c), std.mem.span(a_c))) {
        _ = c.throwTypeError(ctx, "JWT claim mismatch");
        return false;
    }
    return true;
}

fn validateClaims(ctx: ?*c.Context, payload: c.Value, opts: c.Value) bool {
    const now = nowUnixSeconds();
    var tol: i64 = 0;
    if (c.isObject(opts) != 0) {
        const tv = c.getPropertyStr(ctx, opts, "clockTolerance");
        defer c.freeValue(ctx, tv);
        if (c.isUndefined(tv) == 0) {
            var tf: f64 = 0;
            if (c.isNumber(tv) == 0 or c.toFloat64(ctx, &tf, tv) != 0) {
                _ = c.throwTypeError(ctx, "clockTolerance must be a finite number");
                return false;
            }
            const t_int = safeFloatToI64(tf) orelse {
                _ = c.throwTypeError(ctx, "clockTolerance must be a finite number");
                return false;
            };
            tol = @max(@as(i64, 0), t_int);
        }
    }

    const exp_val = c.getPropertyStr(ctx, payload, "exp");
    defer c.freeValue(ctx, exp_val);
    if (c.isUndefined(exp_val) == 0) {
        var exp_f: f64 = 0;
        if (c.isNumber(exp_val) == 0 or c.toFloat64(ctx, &exp_f, exp_val) != 0) {
            _ = c.throwTypeError(ctx, "JWT expired");
            return false;
        }
        const exp_i = safeFloatToI64(exp_f) orelse {
            _ = c.throwTypeError(ctx, "JWT expired");
            return false;
        };
        if (now -| tol >= exp_i) {
            _ = c.throwTypeError(ctx, "JWT expired");
            return false;
        }
    }

    const nbf_val = c.getPropertyStr(ctx, payload, "nbf");
    defer c.freeValue(ctx, nbf_val);
    if (c.isUndefined(nbf_val) == 0) {
        var nbf_f: f64 = 0;
        if (c.isNumber(nbf_val) == 0 or c.toFloat64(ctx, &nbf_f, nbf_val) != 0) {
            _ = c.throwTypeError(ctx, "JWT not yet valid");
            return false;
        }
        const nbf_i = safeFloatToI64(nbf_f) orelse {
            _ = c.throwTypeError(ctx, "JWT not yet valid");
            return false;
        };
        if (now +| tol < nbf_i) {
            _ = c.throwTypeError(ctx, "JWT not yet valid");
            return false;
        }
    }

    if (!checkStringClaim(ctx, payload, opts, "issuer", "iss")) return false;
    if (!checkStringClaim(ctx, payload, opts, "subject", "sub")) return false;
    if (!checkStringClaim(ctx, payload, opts, "audience", "aud")) return false;
    return true;
}

fn jsJwtVerify(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "jwt.verify(token, secret, options?) requires token and secret");
    var tlen: usize = 0;
    const tstr = c.toCStringLen(ctx, &tlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, tstr);
    const parts = splitToken(tstr[0..tlen]) orelse return c.throwTypeError(ctx, "Invalid JWT format");

    var owned_sec: ?[]u8 = null;
    defer if (owned_sec) |s| gpa.free(s);
    const secret = extractBytesOrStr(ctx, argv[1], &owned_sec) orelse return c.JS_EXCEPTION;

    const hdr = decodeB64Json(ctx, parts.header_b64) orelse return c.throwTypeError(ctx, "Invalid JWT header");
    defer c.freeValue(ctx, hdr);
    const alg_val = c.getPropertyStr(ctx, hdr, "alg");
    defer c.freeValue(ctx, alg_val);
    const astr = c.toCString(ctx, alg_val) orelse return c.throwTypeError(ctx, "Invalid JWT alg");
    defer c.freeCString(ctx, astr);
    const alg = Alg.fromSlice(std.mem.span(astr)) orelse return c.throwTypeError(ctx, "Unsupported JWT algorithm");

    const opts = if (argc >= 3) argv[2] else c.JS_UNDEFINED;
    if (c.isObject(opts) != 0) {
        const exp_alg = c.getPropertyStr(ctx, opts, "alg");
        defer c.freeValue(ctx, exp_alg);
        if (c.isUndefined(exp_alg) == 0) {
            const eas = c.toCString(ctx, exp_alg) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, eas);
            if (!std.mem.eql(u8, std.mem.span(eas), alg.name())) {
                return c.throwTypeError(ctx, "JWT algorithm mismatch");
            }
        }
    }

    if (!verifySignature(alg, secret, parts.signing_input, parts.sig_b64)) {
        return c.throwTypeError(ctx, "Invalid JWT signature");
    }

    const payload = decodeB64Json(ctx, parts.payload_b64) orelse return c.throwTypeError(ctx, "Invalid JWT payload");
    if (!validateClaims(ctx, payload, opts)) {
        c.freeValue(ctx, payload);
        return c.JS_EXCEPTION;
    }
    return payload;
}

fn jsJwtDecode(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.JS_NULL;
    var tlen: usize = 0;
    const tstr = c.toCStringLen(ctx, &tlen, argv[0]) orelse return c.JS_NULL;
    defer c.freeCString(ctx, tstr);
    const parts = splitToken(tstr[0..tlen]) orelse return c.JS_NULL;
    const hdr = decodeB64Json(ctx, parts.header_b64) orelse return c.JS_NULL;
    const pay = decodeB64Json(ctx, parts.payload_b64) orelse {
        c.freeValue(ctx, hdr);
        return c.JS_NULL;
    };
    const out = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, out, "header", hdr, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "payload", pay, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "signature", c.newStringLen(ctx, parts.sig_b64.ptr, parts.sig_b64.len), c.PROP_C_W_E);
    return out;
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, obj, "sign", c.newCFunction(ctx, &jsJwtSign, "sign", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "verify", c.newCFunction(ctx, &jsJwtVerify, "verify", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "decode", c.newCFunction(ctx, &jsJwtDecode, "decode", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "jwt", obj, c.PROP_C_W_E);
}

test "JWT signRaw, splitToken, and verifySignature across HS256/384/512" {
    const a = std.testing.allocator;
    for ([_]Alg{ .hs256, .hs384, .hs512 }) |alg| {
        const hdr = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";
        const pay = "{\"sub\":\"u1\"}";
        const tok = try signRaw(a, alg, hdr, pay, "my-secret");
        defer a.free(tok);
        const parts = splitToken(tok).?;
        try std.testing.expect(verifySignature(alg, "my-secret", parts.signing_input, parts.sig_b64));
        try std.testing.expect(!verifySignature(alg, "wrong-secret", parts.signing_input, parts.sig_b64));
    }
    try std.testing.expect(splitToken("bad.token") == null);
    try std.testing.expect(Alg.fromSlice("none") == null);
}

test "QuickJS jwt.sign, jwt.verify, jwt.decode, Uint8Array, nbf, claims, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const key = new Uint8Array([1, 2, 3, 4, 5, 6]);
        \\  const t256 = jwt.sign({ userId: 42 }, key, {
        \\    expiresIn: 60, notBefore: 0, issuer: 'ff', subject: 'u1', audience: 'api', jwtid: 'j1'
        \\  });
        \\  const t384 = jwt.sign({ a: 1 }, 'sec384', { alg: 'HS384' });
        \\  const t512 = jwt.sign({ a: 2 }, 'sec512', { alg: 'HS512' });
        \\  const d = jwt.decode(t256);
        \\  if (!d || d.payload.userId !== 42 || d.header.alg !== 'HS256') return false;
        \\  const v = jwt.verify(t256, key, { issuer: 'ff', subject: 'u1', audience: 'api', alg: 'HS256' });
        \\  if (v.userId !== 42) return false;
        \\  if (jwt.verify(t384, 'sec384').a !== 1) return false;
        \\  if (jwt.verify(t512, 'sec512').a !== 2) return false;
        \\
        \\  // nbf + clockTolerance
        \\  const nbfTok = jwt.sign({ x: 1 }, 's', { notBefore: 5 });
        \\  let errs = 0;
        \\  try { jwt.verify(nbfTok, 's'); } catch { errs++; }
        \\  if (jwt.verify(nbfTok, 's', { clockTolerance: 10 }).x !== 1) return false;
        \\
        \\  // claim mismatches, wrong alg, invalid tokens/JSON, missing args
        \\  try { jwt.verify(t256, key, { issuer: 'other' }); } catch { errs++; }
        \\  try { jwt.verify(t256, key, { subject: 'other' }); } catch { errs++; }
        \\  try { jwt.verify(t256, key, { audience: 'other' }); } catch { errs++; }
        \\  try { jwt.verify(t256, key, { alg: 'HS512' }); } catch { errs++; }
        \\  try { jwt.verify(t256, new Uint8Array([9, 9])); } catch { errs++; }
        \\  const expTok = jwt.sign({ a: 1 }, 's', { expiresIn: -10 });
        \\  try { jwt.verify(expTok, 's'); } catch { errs++; }
        \\  try { jwt.verify('eyJhbGciOiJub25lIn0.eyJhIjoxfQ.sig', 's'); } catch { errs++; }
        \\  try { jwt.verify('not.valid.jwt', 's'); } catch { errs++; }
        \\  try { jwt.verify('eyJhbGciOiJIUzI1NiJ9.bnVsbA.sig', 's'); } catch { errs++; }
        \\  try { jwt.sign(); } catch { errs++; }
        \\  try { jwt.sign({}, 's', { alg: 'RS256' }); } catch { errs++; }
        \\  try { jwt.verify(); } catch { errs++; }
        \\  try { jwt.sign({}, 's', { expiresIn: Infinity }); } catch { errs++; }
        \\  try { jwt.sign({}, 's', { notBefore: NaN }); } catch { errs++; }
        \\  try { jwt.verify(expTok, 's', { clockTolerance: Infinity }); } catch { errs++; }
        \\  try { jwt.verify(expTok, 's', { clockTolerance: 1e30 }); } catch { errs++; }
        \\  if (jwt.decode() !== null) return false;
        \\  if (jwt.decode('eyJhbGciOiJIUzI1NiJ9.bnVsbA.sig') !== null) return false;
        \\  return errs === 17;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

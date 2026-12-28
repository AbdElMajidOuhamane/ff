const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const bcrypt_pool = @import("../crypto/bcrypt_pool.zig");
const thread_marker = @import("../worker/thread_marker.zig");
const web_events = @import("web_events.zig");
const webcrypto = @import("webcrypto.zig");

const gpa = std.heap.smp_allocator;

var crypto_key_class_id: c.ClassID = 0;

extern "c" fn arc4random_buf(buf: [*]u8, len: usize) void;

fn getRandomBytes(buf: []u8) void {
    switch (@import("builtin").os.tag) {
        .linux => {
            var off: usize = 0;
            while (off < buf.len) {
                const n = std.c.getrandom(buf.ptr + off, buf.len - off, 0);
                if (n < 0) {
                    if (std.posix.errno(n) == .INTR) continue;
                    std.Io.Threaded.global_single_threaded.io().random(buf[off..]);
                    return;
                }
                off += @intCast(n);
            }
        },
        else => arc4random_buf(buf.ptr, buf.len),
    }
}

const ExtractedStr = struct {
    slice: []const u8,
    heap: ?[]u8 = null,
    fn deinit(self: ExtractedStr) void {
        if (self.heap) |h| gpa.free(h);
    }
};

fn extractStringAuto(ctx: ?*c.Context, val: c.Value, stack_buf: []u8) ?ExtractedStr {
    var len: usize = 0;
    const cstr = c.toCStringLen(ctx, &len, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    if (len == 0) return .{ .slice = "" };
    if (len <= stack_buf.len) {
        @memcpy(stack_buf[0..len], cstr[0..len]);
        return .{ .slice = stack_buf[0..len] };
    }
    const heap_buf = gpa.alloc(u8, len) catch return null;
    @memcpy(heap_buf[0..len], cstr[0..len]);
    return .{ .slice = heap_buf, .heap = heap_buf };
}

fn isFloatTypedArray(ctx: ?*c.Context, val: c.Value) bool {
    const ctor = c.getPropertyStr(ctx, val, "constructor");
    defer c.freeValue(ctx, ctor);
    if (c.isObject(ctor) == 0) return false;
    const name = c.getPropertyStr(ctx, ctor, "name");
    defer c.freeValue(ctx, name);
    if (c.isString(name) == 0) return false;
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, name) orelse return false;
    defer c.freeCString(ctx, ptr);
    const s = ptr[0..len];
    return std.mem.eql(u8, s, "Float32Array") or
        std.mem.eql(u8, s, "Float64Array") or
        std.mem.eql(u8, s, "Float16Array");
}

fn getRandomValuesCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (argc < 1 or c.isObject(argv[0]) == 0) {
        _ = c.throwTypeError(ctx, "getRandomValues requires a TypedArray argument");
        return c.JS_EXCEPTION;
    }
    var byte_offset: usize = 0;
    var byte_length: usize = 0;
    var bytes_per_elem: usize = 0;
    const ab = c.getTypedArrayBuffer(ctx, argv[0], &byte_offset, &byte_length, &bytes_per_elem);
    if (c.isException(ab) != 0) return ab;
    defer c.freeValue(ctx, ab);

    if (isFloatTypedArray(ctx, argv[0])) {
        _ = c.throwTypeError(ctx, "getRandomValues does not support float TypedArrays");
        return c.JS_EXCEPTION;
    }
    if (byte_length > 65536) {
        _ = c.throwTypeError(ctx, "getRandomValues: max 65536 bytes");
        return c.JS_EXCEPTION;
    }
    if (byte_length == 0) return c.dupValue(ctx, argv[0]);

    var ab_size: usize = 0;
    const ab_ptr = c.getArrayBuffer(ctx, &ab_size, ab) orelse return c.JS_EXCEPTION;
    if (byte_offset + byte_length > ab_size) {
        _ = c.throwTypeError(ctx, "getRandomValues: TypedArray out of bounds");
        return c.JS_EXCEPTION;
    }
    getRandomBytes(ab_ptr[byte_offset..][0..byte_length]);
    return c.dupValue(ctx, argv[0]);
}

fn randomUUIDCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    _ = argc;
    _ = argv;
    var uuid_bytes: [16]u8 = undefined;
    getRandomBytes(&uuid_bytes);

    uuid_bytes[6] = (uuid_bytes[6] & 0x0f) | 0x40;
    uuid_bytes[8] = (uuid_bytes[8] & 0x3f) | 0x80;

    var uuid: [36]u8 = undefined;
    const hex = "0123456789abcdef";
    var i: usize = 0;
    var j: usize = 0;
    while (i < 16) : (i += 1) {
        uuid[j] = hex[uuid_bytes[i] >> 4];
        uuid[j + 1] = hex[uuid_bytes[i] & 0x0f];
        j += 2;
        if (i == 3 or i == 5 or i == 7 or i == 9) {
            uuid[j] = '-';
            j += 1;
        }
    }

    return c.newStringLen(ctx, &uuid, 36);
}

fn throwDomException(ctx: ?*c.Context, msg: []const u8, name: []const u8) c.Value {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ctor = c.getPropertyStr(ctx, global, "DOMException");
    defer c.freeValue(ctx, ctor);
    if (c.isFunction(ctx, ctor) != 0) {
        const msg_v = c.newStringLen(ctx, msg.ptr, msg.len);
        const name_v = c.newStringLen(ctx, name.ptr, name.len);
        defer c.freeValue(ctx, msg_v);
        defer c.freeValue(ctx, name_v);
        var args = [_]c.Value{ msg_v, name_v };
        const ex = c.callConstructor(ctx, ctor, 2, &args);
        if (c.isException(ex) == 0) {
            return c.throw(ctx, ex);
        }
        c.freeValue(ctx, c.getException(ctx));
    }
    return c.throwTypeError(ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr);
}

fn illegalCtorCallback(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    return c.throwTypeError(ctx, "Illegal constructor");
}

fn isAsciiWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\x0C' or ch == '\r';
}

fn base64CharVal(ch: u8) ?u8 {
    if (ch >= 'A' and ch <= 'Z') return ch - 'A';
    if (ch >= 'a' and ch <= 'z') return ch - 'a' + 26;
    if (ch >= '0' and ch <= '9') return ch - '0' + 52;
    if (ch == '+') return 62;
    if (ch == '/') return 63;
    return null;
}

fn btoaCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (argc < 1) return c.throwTypeError(ctx, "btoa requires 1 argument");
    var buf: [512]u8 = undefined;
    const input = extractStringAuto(ctx, argv[0], &buf) orelse return c.JS_EXCEPTION;
    defer input.deinit();

    // WHATWG btoa: input must contain only Latin-1 code points (U+0000..U+00FF).
    var latin1_stack: [512]u8 = undefined;
    var latin1_heap: ?[]u8 = null;
    defer if (latin1_heap) |h| gpa.free(h);
    var latin1_buf: []u8 = &latin1_stack;
    if (input.slice.len > latin1_stack.len) {
        latin1_heap = gpa.alloc(u8, input.slice.len) catch return c.throwOutOfMemory(ctx);
        latin1_buf = latin1_heap.?;
    }

    const view = std.unicode.Utf8View.init(input.slice) catch {
        return throwDomException(ctx, "The string to be encoded contains characters outside of the Latin1 range.", "InvalidCharacterError");
    };
    var it = view.iterator();
    var latin1_len: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp > 0xFF) {
            return throwDomException(ctx, "The string to be encoded contains characters outside of the Latin1 range.", "InvalidCharacterError");
        }
        assert(latin1_len < latin1_buf.len);
        latin1_buf[latin1_len] = @intCast(cp);
        latin1_len += 1;
    }

    const enc = std.base64.standard.Encoder;
    const out_len = enc.calcSize(latin1_len);
    var stack_out: [1024]u8 = undefined;
    if (out_len <= stack_out.len) {
        _ = enc.encode(stack_out[0..out_len], latin1_buf[0..latin1_len]);
        return c.newStringLen(ctx, stack_out[0..out_len].ptr, out_len);
    }
    const out = gpa.alloc(u8, out_len) catch return c.throwOutOfMemory(ctx);
    defer gpa.free(out);
    _ = enc.encode(out, latin1_buf[0..latin1_len]);
    return c.newStringLen(ctx, out.ptr, out_len);
}

fn atobCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (argc < 1) return c.throwTypeError(ctx, "atob requires 1 argument");
    var buf: [512]u8 = undefined;
    const input = extractStringAuto(ctx, argv[0], &buf) orelse return c.JS_EXCEPTION;
    defer input.deinit();

    // WHATWG forgiving-base64:
    // 1. Strip ASCII whitespace.
    var stripped_stack: [512]u8 = undefined;
    var stripped_heap: ?[]u8 = null;
    defer if (stripped_heap) |h| gpa.free(h);
    var stripped_buf: []u8 = &stripped_stack;
    if (input.slice.len > stripped_stack.len) {
        stripped_heap = gpa.alloc(u8, input.slice.len) catch return c.throwOutOfMemory(ctx);
        stripped_buf = stripped_heap.?;
    }
    var slen: usize = 0;
    for (input.slice) |ch| {
        if (!isAsciiWhitespace(ch)) {
            stripped_buf[slen] = ch;
            slen += 1;
        }
    }
    var data = stripped_buf[0..slen];
    // 2. If length % 4 == 0, remove at most two trailing '='.
    if (data.len % 4 == 0) {
        if (data.len > 0 and data[data.len - 1] == '=') data = data[0 .. data.len - 1];
        if (data.len > 0 and data[data.len - 1] == '=') data = data[0 .. data.len - 1];
    }
    // 3. Length % 4 == 1 is invalid.
    if (data.len % 4 == 1) {
        return throwDomException(ctx, "The string to be decoded is not correctly encoded.", "InvalidCharacterError");
    }

    // 4. Decode into UTF-8 representation of Latin-1 bytes (at most 2x decoded bytes).
    const dec_len = (data.len / 4) * 3 + switch (data.len % 4) {
        2 => @as(usize, 1),
        3 => @as(usize, 2),
        else => @as(usize, 0),
    };
    const utf8_cap = dec_len * 2;
    var utf8_stack: [1024]u8 = undefined;
    var utf8_heap: ?[]u8 = null;
    defer if (utf8_heap) |h| gpa.free(h);
    var utf8_buf: []u8 = &utf8_stack;
    if (utf8_cap > utf8_stack.len) {
        utf8_heap = gpa.alloc(u8, utf8_cap) catch return c.throwOutOfMemory(ctx);
        utf8_buf = utf8_heap.?;
    }

    var out_i: usize = 0;
    var acc: u32 = 0;
    var bits: u5 = 0;
    for (data) |ch| {
        const v = base64CharVal(ch) orelse {
            return throwDomException(ctx, "The string to be decoded contains characters outside of the base64 range.", "InvalidCharacterError");
        };
        acc = (acc << 6) | @as(u32, v);
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            const byte: u8 = @intCast((acc >> bits) & 0xFF);
            if (byte < 0x80) {
                utf8_buf[out_i] = byte;
                out_i += 1;
            } else {
                utf8_buf[out_i] = 0xC0 | (byte >> 6);
                utf8_buf[out_i + 1] = 0x80 | (byte & 0x3F);
                out_i += 2;
            }
        }
    }
    return c.newStringLen(ctx, utf8_buf[0..out_i].ptr, out_i);
}

fn rejectPromiseWithError(ctx: ?*c.Context, reject_fn: c.Value, msg: []const u8) void {
    const err = c.newError(ctx);
    if (c.isException(err) != 0) return;
    const msg_val = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.setPropertyStr(ctx, err, "message", msg_val);
    var args = [_]c.Value{err};
    const ret = c.call(ctx, reject_fn, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
    c.freeValue(ctx, err);
}

fn bcryptHashCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (thread_marker.isWorkerThread()) {
        _ = c.throwTypeError(ctx, "crypto.bcrypt is not available in workers");
        return c.JS_EXCEPTION;
    }
    if (argc < 1 or c.isString(argv[0]) == 0) {
        _ = c.throwTypeError(ctx, "crypto.bcrypt.hash requires a password string");
        return c.JS_EXCEPTION;
    }

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);

    var pw_buf: [128]u8 = undefined;
    const pw_ex = extractStringAuto(ctx, argv[0], &pw_buf) orelse {
        rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: out of memory");
        return promise;
    };
    defer pw_ex.deinit();

    if (pw_ex.slice.len > bcrypt_pool.MAX_PASSWORD) {
        rejectPromiseWithError(ctx, cap[1], "bcrypt: password exceeds 72 bytes");
        return promise;
    }

    var cost: u6 = bcrypt_pool.DEFAULT_COST;
    if (argc >= 2) {
        if (c.isObject(argv[1]) != 0) {
            const cost_val = c.getPropertyStr(ctx, argv[1], "cost");
            defer c.freeValue(ctx, cost_val);
            if (c.isUndefined(cost_val) == 0) {
                if (c.isNumber(cost_val) == 0) {
                    rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: cost must be an integer between 4 and 14");
                    return promise;
                }
                var parsed_cost: i32 = 0;
                if (c.toInt32(ctx, &parsed_cost, cost_val) != 0 or parsed_cost < bcrypt_pool.MIN_COST or parsed_cost > bcrypt_pool.MAX_COST) {
                    rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: cost must be an integer between 4 and 14");
                    return promise;
                }
                cost = @intCast(parsed_cost);
            }
        } else if (c.isNumber(argv[1]) != 0) {
            var parsed_cost: i32 = 0;
            if (c.toInt32(ctx, &parsed_cost, argv[1]) != 0 or parsed_cost < bcrypt_pool.MIN_COST or parsed_cost > bcrypt_pool.MAX_COST) {
                rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: cost must be an integer between 4 and 14");
                return promise;
            }
            cost = @intCast(parsed_cost);
        } else {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: options must be an object");
            return promise;
        }
    }

    bcrypt_pool.submitHash(ctx.?, pw_ex.slice, cost, cap[0], cap[1]) catch |err| switch (err) {
        error.QueueFull => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: queue full");
        },
        error.PasswordTooLong => {
            rejectPromiseWithError(ctx, cap[1], "bcrypt: password exceeds 72 bytes");
        },
        error.OutOfMemory => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: out of memory");
        },
        error.EntropyUnavailable => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: entropy unavailable");
        },
        else => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: submission failed");
        },
    };

    return promise;
}

fn bcryptVerifyCallback(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = this_val;
    if (thread_marker.isWorkerThread()) {
        _ = c.throwTypeError(ctx, "crypto.bcrypt is not available in workers");
        return c.JS_EXCEPTION;
    }
    if (argc < 2 or c.isString(argv[0]) == 0 or c.isString(argv[1]) == 0) {
        _ = c.throwTypeError(ctx, "crypto.bcrypt.verify requires (password, hash)");
        return c.JS_EXCEPTION;
    }

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;
    defer c.freeValue(ctx, cap[0]);
    defer c.freeValue(ctx, cap[1]);

    var pw_buf: [128]u8 = undefined;
    const pw_ex = extractStringAuto(ctx, argv[0], &pw_buf) orelse {
        rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: out of memory");
        return promise;
    };
    defer pw_ex.deinit();

    var h_buf: [128]u8 = undefined;
    const h_ex = extractStringAuto(ctx, argv[1], &h_buf) orelse {
        rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: out of memory");
        return promise;
    };
    defer h_ex.deinit();

    if (h_ex.slice.len > bcrypt_pool.MAX_HASH_STR) {
        var args = [_]c.Value{c.JS_FALSE};
        const ret = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &args);
        c.freeValue(ctx, ret);
        return promise;
    }

    bcrypt_pool.submitVerify(ctx.?, pw_ex.slice, h_ex.slice, cap[0], cap[1]) catch |err| switch (err) {
        error.QueueFull => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: queue full");
        },
        error.HashTooLong => {
            var args = [_]c.Value{c.JS_FALSE};
            const ret = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &args);
            c.freeValue(ctx, ret);
        },
        error.OutOfMemory => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: out of memory");
        },
        else => {
            rejectPromiseWithError(ctx, cap[1], "crypto.bcrypt: submission failed");
        },
    };

    return promise;
}

pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    if (crypto_key_class_id == 0 or !c.isRegisteredClass(rt, crypto_key_class_id)) {
        crypto_key_class_id = 0;
        var key_def = c.ClassDef{
            .class_name = "CryptoKey",
            .finalizer = webcrypto.keyFinalizer,
        };
        _ = c.newClassID(rt, &crypto_key_class_id);
        _ = c.newClass(rt, crypto_key_class_id, &key_def);
    }
    webcrypto.crypto_key_class_id = crypto_key_class_id;

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    // CryptoKey constructor + prototype
    const key_proto = c.newObject(ctx);
    web_events.setToStringTag(ctx, key_proto, "CryptoKey");
    const key_ctor = c.newCFunction2(ctx, illegalCtorCallback, "CryptoKey", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, key_ctor, key_proto);
    c.setClassProto(ctx, crypto_key_class_id, key_proto);
    _ = c.definePropertyValueStr(ctx, global, "CryptoKey", key_ctor, c.PROP_C_W_E);

    // SubtleCrypto constructor + prototype (full WebCrypto Level 2)
    const subtle_proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "digest", c.newCFunction(ctx, webcrypto.subtleDigest, "digest", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "generateKey", c.newCFunction(ctx, webcrypto.subtleGenerateKey, "generateKey", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "encrypt", c.newCFunction(ctx, webcrypto.subtleEncrypt, "encrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "decrypt", c.newCFunction(ctx, webcrypto.subtleDecrypt, "decrypt", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "sign", c.newCFunction(ctx, webcrypto.subtleSign, "sign", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "verify", c.newCFunction(ctx, webcrypto.subtleVerify, "verify", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "deriveBits", c.newCFunction(ctx, webcrypto.subtleDeriveBits, "deriveBits", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "deriveKey", c.newCFunction(ctx, webcrypto.subtleDeriveKey, "deriveKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "importKey", c.newCFunction(ctx, webcrypto.subtleImportKey, "importKey", 5), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "exportKey", c.newCFunction(ctx, webcrypto.subtleExportKey, "exportKey", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "wrapKey", c.newCFunction(ctx, webcrypto.subtleWrapKey, "wrapKey", 4), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, subtle_proto, "unwrapKey", c.newCFunction(ctx, webcrypto.subtleUnwrapKey, "unwrapKey", 7), c.PROP_C_W_E);
    web_events.setToStringTag(ctx, subtle_proto, "SubtleCrypto");
    const subtle_ctor = c.newCFunction2(ctx, illegalCtorCallback, "SubtleCrypto", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, subtle_ctor, subtle_proto);
    const subtle_obj = c.newObjectProto(ctx, subtle_proto);
    c.freeValue(ctx, subtle_proto);
    _ = c.definePropertyValueStr(ctx, global, "SubtleCrypto", subtle_ctor, c.PROP_C_W_E);

    // Crypto constructor + prototype
    const crypto_proto = c.newObject(ctx);
    const getRandomValues_fn = c.newCFunction(ctx, getRandomValuesCallback, "getRandomValues", 1);
    _ = c.definePropertyValueStr(ctx, crypto_proto, "getRandomValues", getRandomValues_fn, c.PROP_C_W_E);
    const randomUUID_fn = c.newCFunction(ctx, randomUUIDCallback, "randomUUID", 0);
    _ = c.definePropertyValueStr(ctx, crypto_proto, "randomUUID", randomUUID_fn, c.PROP_C_W_E);
    web_events.setToStringTag(ctx, crypto_proto, "Crypto");
    const crypto_ctor = c.newCFunction2(ctx, illegalCtorCallback, "Crypto", 0, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, crypto_ctor, crypto_proto);
    const crypto_obj = c.newObjectProto(ctx, crypto_proto);
    c.freeValue(ctx, crypto_proto);
    _ = c.definePropertyValueStr(ctx, crypto_obj, "subtle", subtle_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "Crypto", crypto_ctor, c.PROP_C_W_E);

    const bcrypt_obj = c.newObject(ctx);
    const bcrypt_hash_fn = c.newCFunction(ctx, bcryptHashCallback, "hash", 2);
    _ = c.definePropertyValueStr(ctx, bcrypt_obj, "hash", bcrypt_hash_fn, c.PROP_C_W_E);
    const bcrypt_verify_fn = c.newCFunction(ctx, bcryptVerifyCallback, "verify", 2);
    _ = c.definePropertyValueStr(ctx, bcrypt_obj, "verify", bcrypt_verify_fn, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, crypto_obj, "bcrypt", bcrypt_obj, c.PROP_C_W_E);

    const btoa_fn = c.newCFunction(ctx, btoaCallback, "btoa", 1);
    _ = c.definePropertyValueStr(ctx, global, "btoa", btoa_fn, c.PROP_C_W_E);

    const atob_fn = c.newCFunction(ctx, atobCallback, "atob", 1);
    _ = c.definePropertyValueStr(ctx, global, "atob", atob_fn, c.PROP_C_W_E);

    _ = c.definePropertyValueStr(ctx, global, "crypto", crypto_obj, c.PROP_C_W_E);
}

test "crypto.getRandomValues fills all bits of Uint32Array/Uint16Array and rejects Float32Array" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const u32 = new Uint32Array(16);
        \\  crypto.getRandomValues(u32);
        \\  let highBits = false;
        \\  for (let i = 0; i < u32.length; i++) {
        \\    if (u32[i] > 0xff) { highBits = true; break; }
        \\  }
        \\  const u16 = new Uint16Array(16);
        \\  crypto.getRandomValues(u16);
        \\  let high16 = false;
        \\  for (let i = 0; i < u16.length; i++) {
        \\    if (u16[i] > 0xff) { high16 = true; break; }
        \\  }
        \\  let floatErr = false;
        \\  try { crypto.getRandomValues(new Float32Array(4)); } catch { floatErr = true; }
        \\  let bigErr = false;
        \\  try { crypto.getRandomValues(new Uint32Array(16385)); } catch { bigErr = true; }
        \\  return highBits && high16 && floatErr && bigErr;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<crypto_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

test "btoa/atob WHATWG conformance and Crypto/SubtleCrypto/CryptoKey constructors" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    web_events.setup(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  if (!(crypto instanceof Crypto)) return "crypto-inst";
        \\  if (!(crypto.subtle instanceof SubtleCrypto)) return "subtle-inst";
        \\  if (Object.prototype.toString.call(crypto) !== "[object Crypto]") return "crypto-tag";
        \\  if (Object.prototype.toString.call(crypto.subtle) !== "[object SubtleCrypto]") return "subtle-tag";
        \\  let illegal = 0;
        \\  try { new Crypto(); } catch (e) { if (e instanceof TypeError) illegal++; }
        \\  try { new SubtleCrypto(); } catch (e) { if (e instanceof TypeError) illegal++; }
        \\  try { new CryptoKey(); } catch (e) { if (e instanceof TypeError) illegal++; }
        \\  if (illegal !== 3) return "illegal:" + illegal;
        \\
        \\  // Latin-1 btoa/atob round-trip + forgiving whitespace/padding
        \\  const bin = "\x00\x7f\x80\xff";
        \\  const enc = btoa(bin);
        \\  if (enc !== "AH+A/w==") return "enc:" + enc;
        \\  if (atob(" A H + \n A / w = = \t ") !== bin) return "dec-ws";
        \\  if (atob("AH+A/w") !== bin) return "dec-nopad";
        \\  if (atob("YQ") !== "a") return "dec-2";
        \\  if (atob("YWI") !== "ab") return "dec-3";
        \\
        \\  // Non-Latin-1 throws DOMException InvalidCharacterError
        \\  let badBtoa = "";
        \\  try { btoa("\u0100"); } catch (e) { badBtoa = e.name + ":" + (e instanceof DOMException); }
        \\  if (badBtoa !== "InvalidCharacterError:true") return "badBtoa:" + badBtoa;
        \\
        \\  // Bad base64 throws DOMException InvalidCharacterError
        \\  const badCases = ["a", "!!!", "ab=c", "a=b=", "ab==="];
        \\  for (const s of badCases) {
        \\    let n = "";
        \\    try { atob(s); } catch (e) { n = e.name + ":" + (e instanceof DOMException); }
        \\    if (n !== "InvalidCharacterError:true") return "badAtob:" + s + ":" + n;
        \\  }
        \\
        \\  // Missing arg throws TypeError
        \\  let miss = 0;
        \\  try { btoa(); } catch (e) { if (e instanceof TypeError) miss++; }
        \\  try { atob(); } catch (e) { if (e instanceof TypeError) miss++; }
        \\  if (miss !== 2) return "miss:" + miss;
        \\  return "ok";
        \\})()
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<btoa_atob_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    const cs = c.toCString(ctx, res) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
}

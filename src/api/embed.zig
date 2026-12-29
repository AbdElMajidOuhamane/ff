const std = @import("std");
const c = @import("../c.zig").c;
const embed_bundle = @import("embed_bundle.zig");

const EmbedBundle = embed_bundle.EmbedBundle;

const gpa = std.heap.smp_allocator;

var g_bundle: ?EmbedBundle = null;

pub fn setGlobalBundle(bundle: EmbedBundle) void {
    clearGlobalBundle();
    g_bundle = bundle;
}

pub fn clearGlobalBundle() void {
    if (g_bundle) |*b| {
        b.deinit();
        g_bundle = null;
    }
}

fn throwNotFound(ctx: ?*c.Context, path: []const u8) c.Value {
    var msg_buf: [600]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "embedded asset not found: {s}", .{path}) catch "embedded asset not found";
    const err_obj = c.newError(ctx);
    if (c.isException(err_obj) != 0) return err_obj;
    _ = c.definePropertyValueStr(ctx, err_obj, "message", c.newStringLen(ctx, msg.ptr, msg.len), c.PROP_C_W_E);
    return c.throw(ctx, err_obj);
}

fn jsEmbedRead(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "ff.embed.read(path, encoding?) requires a string path");
    }
    var plen: usize = 0;
    const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pptr);
    const path = pptr[0..plen];

    var binary = false;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isString(argv[1]) == 0) return c.throwTypeError(ctx, "ff.embed.read: encoding must be a string");
        var elen: usize = 0;
        const eptr = c.toCStringLen(ctx, &elen, argv[1]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, eptr);
        const enc = eptr[0..elen];
        if (std.mem.eql(u8, enc, "binary") or std.mem.eql(u8, enc, "bytes") or std.mem.eql(u8, enc, "buffer")) {
            binary = true;
        } else if (!std.mem.eql(u8, enc, "utf8") and !std.mem.eql(u8, enc, "text")) {
            return c.throwTypeError(ctx, "ff.embed.read: encoding must be 'utf8' or 'binary'");
        }
    }

    const bundle = g_bundle orelse return throwNotFound(ctx, path);
    const asset = bundle.get(path) orelse return throwNotFound(ctx, path);

    if (binary) {
        if (asset.data.len == 0) return c.newUint8ArrayCopy(ctx, "", 0);
        return c.newUint8ArrayCopy(ctx, asset.data.ptr, asset.data.len);
    }
    return c.newStringLen(ctx, asset.data.ptr, asset.data.len);
}

fn jsEmbedReadBytes(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "ff.embed.readBytes(path) requires a string path");
    }
    var plen: usize = 0;
    const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pptr);
    const path = pptr[0..plen];

    const bundle = g_bundle orelse return throwNotFound(ctx, path);
    const asset = bundle.get(path) orelse return throwNotFound(ctx, path);
    if (asset.data.len == 0) return c.newUint8ArrayCopy(ctx, "", 0);
    return c.newUint8ArrayCopy(ctx, asset.data.ptr, asset.data.len);
}

fn jsEmbedHas(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "ff.embed.has(path) requires a string path");
    }
    var plen: usize = 0;
    const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pptr);

    const bundle = g_bundle orelse return c.JS_FALSE;
    return if (bundle.get(pptr[0..plen]) != null) c.JS_TRUE else c.JS_FALSE;
}

fn jsEmbedList(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;

    const bundle = g_bundle orelse return arr;

    var pfx_owned: ?[]u8 = null;
    defer if (pfx_owned) |p| gpa.free(p);
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) {
            c.freeValue(ctx, arr);
            return c.throwTypeError(ctx, "ff.embed.list(prefix?) requires a string prefix");
        }
        var plen: usize = 0;
        const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse {
            c.freeValue(ctx, arr);
            return c.JS_EXCEPTION;
        };
        defer c.freeCString(ctx, pptr);
        pfx_owned = gpa.dupe(u8, pptr[0..plen]) catch {
            c.freeValue(ctx, arr);
            return c.throwOutOfMemory(ctx);
        };
    }

    const items = bundle.list(gpa, pfx_owned) catch {
        c.freeValue(ctx, arr);
        return c.throwOutOfMemory(ctx);
    };
    defer gpa.free(items);

    for (items, 0..) |p, i| {
        _ = c.setPropertyUint32(ctx, arr, @intCast(i), c.newStringLen(ctx, p.ptr, p.len));
    }
    return arr;
}

fn jsEmbedStat(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isString(argv[0]) == 0) {
        return c.throwTypeError(ctx, "ff.embed.stat(path) requires a string path");
    }
    var plen: usize = 0;
    const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pptr);

    const bundle = g_bundle orelse return c.JS_NULL;
    const asset = bundle.get(pptr[0..plen]) orelse return c.JS_NULL;

    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;
    _ = c.definePropertyValueStr(ctx, obj, "path", c.newStringLen(ctx, asset.path.ptr, asset.path.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "size", c.newInt64(ctx, @intCast(asset.data.len)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "crc32", c.newUint32(ctx, asset.crc32), c.PROP_C_W_E);
    const mime = embed_bundle.mimeTypeForPath(asset.path);
    _ = c.definePropertyValueStr(ctx, obj, "contentType", c.newStringLen(ctx, mime.ptr, mime.len), c.PROP_C_W_E);
    return obj;
}

pub fn setup(ctx: *c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const ff_val = c.getPropertyStr(ctx, global, "ff");
    defer c.freeValue(ctx, ff_val);

    const ff_obj = if (c.isObject(ff_val) != 0)
        c.dupValue(ctx, ff_val)
    else
        c.newObject(ctx);

    const embed_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, embed_obj, "read", c.newCFunction(ctx, jsEmbedRead, "read", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, embed_obj, "readBytes", c.newCFunction(ctx, jsEmbedReadBytes, "readBytes", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, embed_obj, "has", c.newCFunction(ctx, jsEmbedHas, "has", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, embed_obj, "list", c.newCFunction(ctx, jsEmbedList, "list", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, embed_obj, "stat", c.newCFunction(ctx, jsEmbedStat, "stat", 1), c.PROP_C_W_E);

    _ = c.definePropertyValueStr(ctx, ff_obj, "embed", embed_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "ff", ff_obj, c.PROP_C_W_E);
}

// ── Unit Tests ───────────────────────────────────────────────────────────

test "embed: QuickJS ff.embed API with and without bundle" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    defer clearGlobalBundle();

    setup(ctx);

    // Without bundle: has -> false, list -> [], stat -> null.
    const s0 = "ff.embed.has('a.txt') === false && ff.embed.list().length === 0 && ff.embed.stat('a.txt') === null";
    const r0 = c.eval(ctx, s0.ptr, s0.len, "<embed-test-0>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, r0);
    try std.testing.expect(c.isException(r0) == 0);
    try std.testing.expect(c.toBool(ctx, r0) == 1);

    // With bundle: read, readBytes, has, list, stat.
    const raw = try embed_bundle.encode(std.testing.allocator, &.{
        .{ .path = "public/index.html", .data = "<h1>hi</h1>" },
        .{ .path = "public/bin.dat", .data = &.{ 0, 42, 255 } },
        .{ .path = "public/empty.bin", .data = &.{} },
    });
    defer std.testing.allocator.free(raw);
    const bundle = try EmbedBundle.parseCopy(std.testing.allocator, raw);
    setGlobalBundle(bundle);

    const s1 =
        \\ff.embed.has('public/index.html') &&
        \\ff.embed.read('./public/index.html') === '<h1>hi</h1>' &&
        \\ff.embed.read('public/index.html', 'utf8') === '<h1>hi</h1>' &&
        \\ff.embed.read('public/index.html', 'text') === '<h1>hi</h1>' &&
        \\ff.embed.read('public/bin.dat', 'binary')[1] === 42 &&
        \\ff.embed.read('public/bin.dat', 'bytes')[2] === 255 &&
        \\ff.embed.read('public/bin.dat', 'buffer')[0] === 0 &&
        \\ff.embed.read('public/empty.bin', 'binary').length === 0 &&
        \\ff.embed.readBytes('public/empty.bin').length === 0 &&
        \\ff.embed.readBytes('public/bin.dat')[1] === 42 &&
        \\ff.embed.list().length === 3 &&
        \\ff.embed.list('public/').length === 3 &&
        \\ff.embed.stat('public/index.html').contentType === 'text/html; charset=utf-8' &&
        \\ff.embed.stat('missing') === null
    ;
    const r1 = c.eval(ctx, s1.ptr, s1.len, "<embed-test-1>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, r1);
    try std.testing.expect(c.isException(r1) == 0);
    try std.testing.expect(c.toBool(ctx, r1) == 1);

    // Error branches.
    const s2 =
        \\(() => {
        \\  const cases = [
        \\    () => ff.embed.read(),
        \\    () => ff.embed.read(123),
        \\    () => ff.embed.read('public/index.html', 123),
        \\    () => ff.embed.read('public/index.html', 'latin1'),
        \\    () => ff.embed.read('nope.txt'),
        \\    () => ff.embed.readBytes(),
        \\    () => ff.embed.readBytes('nope.txt'),
        \\    () => ff.embed.has(),
        \\    () => ff.embed.list(123),
        \\    () => ff.embed.stat(),
        \\  ];
        \\  for (const fn of cases) {
        \\    let threw = false;
        \\    try { fn(); } catch (_) { threw = true; }
        \\    if (!threw) return false;
        \\  }
        \\  return true;
        \\})()
    ;
    const r2 = c.eval(ctx, s2.ptr, s2.len, "<embed-test-2>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, r2);
    try std.testing.expect(c.isException(r2) == 0);
    try std.testing.expect(c.toBool(ctx, r2) == 1);
}

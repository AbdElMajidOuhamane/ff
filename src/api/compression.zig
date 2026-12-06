const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const c = @import("../c.zig").c;
const rs = @import("../types/readable_stream.zig");
const ws = @import("../types/writable_stream.zig");

const gpa = std.heap.smp_allocator;

pub const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;

pub const Format = enum(u8) {
    gzip = 0,
    deflate = 1,
    deflate_raw = 2,
    zstd = 3,

    pub fn fromSlice(s: []const u8) ?Format {
        if (std.mem.eql(u8, s, "gzip")) return .gzip;
        if (std.mem.eql(u8, s, "deflate")) return .deflate;
        if (std.mem.eql(u8, s, "deflate-raw")) return .deflate_raw;
        if (std.mem.eql(u8, s, "zstd")) return .zstd;
        return null;
    }

    fn toFlateContainer(self: Format) ?flate.Container {
        return switch (self) {
            .gzip => .gzip,
            .deflate => .zlib,
            .deflate_raw => .raw,
            .zstd => null,
        };
    }
};

// ── Pure Zig Helpers ────────────────────────────────────────────────────────

pub fn compressBytes(alloc: std.mem.Allocator, fmt: Format, input: []const u8) ![]u8 {
    assert(input.len <= MAX_OUTPUT_BYTES);
    const container = fmt.toFlateContainer() orelse return error.UnsupportedFormat;

    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 4096);
    errdefer out.deinit();

    const win_buf = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(win_buf);

    var comp = try flate.Compress.init(&out.writer, win_buf, container, .default);
    try comp.writer.writeAll(input);
    try comp.finish();

    if (out.written().len > MAX_OUTPUT_BYTES) return error.OutputTooLarge;
    return try out.toOwnedSlice();
}

pub fn decompressBytes(alloc: std.mem.Allocator, fmt: Format, input: []const u8) ![]u8 {
    assert(input.len <= MAX_OUTPUT_BYTES);
    if (input.len == 0) return error.InvalidCompressedData;
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 4096);
    errdefer out.deinit();

    var in_reader: std.Io.Reader = .fixed(input);
    if (fmt == .zstd) {
        var dec: zstd.Decompress = .init(&in_reader, &.{}, .{});
        _ = dec.reader.streamRemaining(&out.writer) catch return error.InvalidCompressedData;
    } else {
        const container = fmt.toFlateContainer().?;
        var dec: flate.Decompress = .init(&in_reader, container, &.{});
        _ = dec.reader.streamRemaining(&out.writer) catch return error.InvalidCompressedData;
    }
    if (in_reader.seek < input.len) return error.InvalidCompressedData;

    if (out.written().len > MAX_OUTPUT_BYTES) return error.OutputTooLarge;
    return try out.toOwnedSlice();
}

// ── Streaming JS State ──────────────────────────────────────────────────────

const CompressCtx = struct {
    out: std.Io.Writer.Allocating,
    win_buf: []u8,
    comp: flate.Compress,
    total_out: usize = 0,
    finished: bool = false,

    comptime {
        assert(@alignOf(CompressCtx) >= @alignOf(usize));
    }

    fn create(fmt: Format) !*CompressCtx {
        const container = fmt.toFlateContainer() orelse return error.UnsupportedFormat;
        const self = try gpa.create(CompressCtx);
        errdefer gpa.destroy(self);

        self.out = try .initCapacity(gpa, 4096);
        errdefer self.out.deinit();

        self.win_buf = try gpa.alloc(u8, flate.max_window_len);
        errdefer gpa.free(self.win_buf);

        self.comp = try flate.Compress.init(&self.out.writer, self.win_buf, container, .default);
        self.total_out = 0;
        self.finished = false;
        return self;
    }

    fn destroy(self: *CompressCtx) void {
        self.out.deinit();
        gpa.free(self.win_buf);
        gpa.destroy(self);
    }
};

const DecompressCtx = struct {
    fmt: Format,
    in_buf: std.ArrayList(u8) = .empty,
    finished: bool = false,

    comptime {
        assert(@sizeOf(DecompressCtx) <= 64);
    }

    fn create(fmt: Format) !*DecompressCtx {
        const self = try gpa.create(DecompressCtx);
        self.* = .{ .fmt = fmt };
        return self;
    }

    fn destroy(self: *DecompressCtx) void {
        self.in_buf.deinit(gpa);
        gpa.destroy(self);
    }
};

fn extractChunkBytes(ctx: ?*c.Context, chunk: c.Value) ?[]const u8 {
    var ab_len: usize = 0;
    if (c.getUint8Array(ctx, &ab_len, chunk)) |ptr| {
        return if (ab_len == 0) "" else ptr[0..ab_len];
    }
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
    var byte_offset: usize = 0;
    var byte_len: usize = 0;
    var bpe: usize = 0;
    const ab_val = c.getTypedArrayBuffer(ctx, chunk, &byte_offset, &byte_len, &bpe);
    if (c.isException(ab_val) == 0) {
        defer c.freeValue(ctx, ab_val);
        var total_len: usize = 0;
        if (c.getArrayBuffer(ctx, &total_len, ab_val)) |ptr| {
            return if (byte_len == 0) "" else ptr[byte_offset .. byte_offset + byte_len];
        }
    } else {
        c.freeValue(ctx, c.getException(ctx));
    }
    if (c.getArrayBuffer(ctx, &ab_len, chunk)) |ptr| {
        return if (ab_len == 0) "" else ptr[0..ab_len];
    }
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
    _ = c.throwTypeError(ctx, "Chunk must be a BufferSource");
    return null;
}

fn pushUint8ArrayChunk(ctx: ?*c.Context, r_slot: u16, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    const u8_arr = c.newUint8ArrayCopy(ctx, bytes.ptr, bytes.len);
    if (c.isException(u8_arr) != 0) return false;
    defer c.freeValue(ctx, u8_arr);
    return rs.pushChunk(ctx, r_slot, u8_arr);
}

fn compressWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable_slot: u16,
    chunk: c.Value,
) bool {
    const cc: *CompressCtx = @ptrCast(@alignCast(native_ctx orelse return false));
    if (cc.finished) return false;

    const bytes = extractChunkBytes(ctx, chunk) orelse return false;

    cc.comp.writer.writeAll(bytes) catch {
        _ = c.throwInternalError(ctx, "Compression failed");
        return false;
    };

    const produced = cc.out.written();
    if (produced.len > 0) {
        if (cc.total_out + produced.len > MAX_OUTPUT_BYTES) {
            _ = c.throwRangeError(ctx, "CompressionStream output exceeds 64 MiB limit");
            return false;
        }
        cc.total_out += produced.len;
        if (!pushUint8ArrayChunk(ctx, readable_slot, produced)) return false;
        cc.out.clearRetainingCapacity();
    }
    return true;
}

fn compressCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable_slot: u16,
    is_abort: bool,
) bool {
    const cc: *CompressCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer cc.destroy();
    if (cc.finished) return true;
    cc.finished = true;

    if (is_abort or ctx == null) {
        if (ctx != null) rs.closeStream(ctx, readable_slot);
        return true;
    }

    cc.comp.finish() catch {
        _ = c.throwInternalError(ctx, "Compression finish failed");
        return false;
    };

    const produced = cc.out.written();
    if (produced.len > 0) {
        if (cc.total_out + produced.len > MAX_OUTPUT_BYTES) {
            _ = c.throwRangeError(ctx, "CompressionStream output exceeds 64 MiB limit");
            return false;
        }
        if (!pushUint8ArrayChunk(ctx, readable_slot, produced)) return false;
    }
    rs.closeStream(ctx, readable_slot);
    return true;
}

fn decompressWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    _: u16,
    chunk: c.Value,
) bool {
    const dc: *DecompressCtx = @ptrCast(@alignCast(native_ctx orelse return false));
    if (dc.finished) return false;

    const bytes = extractChunkBytes(ctx, chunk) orelse return false;

    if (dc.in_buf.items.len + bytes.len > MAX_OUTPUT_BYTES) {
        _ = c.throwRangeError(ctx, "DecompressionStream input exceeds 64 MiB limit");
        return false;
    }
    dc.in_buf.appendSlice(gpa, bytes) catch {
        _ = c.throwOutOfMemory(ctx);
        return false;
    };
    return true;
}

fn decompressCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable_slot: u16,
    is_abort: bool,
) bool {
    const dc: *DecompressCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer dc.destroy();
    if (dc.finished) return true;
    dc.finished = true;

    if (is_abort or ctx == null) {
        if (ctx != null) rs.closeStream(ctx, readable_slot);
        return true;
    }

    const out = decompressBytes(gpa, dc.fmt, dc.in_buf.items) catch |err| {
        switch (err) {
            error.OutOfMemory => _ = c.throwOutOfMemory(ctx),
            error.OutputTooLarge => _ = c.throwRangeError(ctx, "DecompressionStream output exceeds 64 MiB limit"),
            else => _ = c.throwTypeError(ctx, "DecompressionStream: invalid compressed data"),
        }
        const exc = c.getException(ctx);
        rs.errorStream(ctx, readable_slot, exc);
        _ = c.throw(ctx, exc);
        return false;
    };
    defer gpa.free(out);

    if (!pushUint8ArrayChunk(ctx, readable_slot, out)) return false;
    rs.closeStream(ctx, readable_slot);
    return true;
}

fn parseFormatArg(ctx: ?*c.Context, argc: c_int, argv: [*c]c.Value, allow_zstd: bool) ?Format {
    if (argc < 1) {
        _ = c.throwTypeError(ctx, "Compression format is required");
        return null;
    }
    const cstr = c.toCString(ctx, argv[0]) orelse return null;
    defer c.freeCString(ctx, cstr);
    const fmt = Format.fromSlice(std.mem.span(cstr)) orelse {
        _ = c.throwTypeError(ctx, "Unsupported compression format");
        return null;
    };
    if (!allow_zstd and fmt == .zstd) {
        _ = c.throwTypeError(ctx, "CompressionStream supports 'gzip', 'deflate', 'deflate-raw'");
        return null;
    }
    return fmt;
}

fn compressionStreamConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const fmt = parseFormatArg(ctx, argc, argv, false) orelse return c.JS_EXCEPTION;
    const r_slot = rs.createStream(ctx, .native_push) orelse {
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    };
    const cc = CompressCtx.create(fmt) catch {
        rs.closeStream(ctx, r_slot);
        return c.throwOutOfMemory(ctx);
    };
    const w_obj = ws.createNativeWritable(ctx, compressWriteHook, compressCloseHook, cc, r_slot) orelse {
        cc.destroy();
        rs.closeStream(ctx, r_slot);
        return c.throwRangeError(ctx, "WritableStream limit exceeded");
    };
    const r_obj = rs.createJsStream(ctx, r_slot);

    const obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, obj, "readable", r_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "writable", w_obj, c.PROP_C_W_E);
    return obj;
}

fn decompressionStreamConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const fmt = parseFormatArg(ctx, argc, argv, true) orelse return c.JS_EXCEPTION;
    const r_slot = rs.createStream(ctx, .native_push) orelse {
        return c.throwRangeError(ctx, "ReadableStream limit exceeded");
    };
    const dc = DecompressCtx.create(fmt) catch {
        rs.closeStream(ctx, r_slot);
        return c.throwOutOfMemory(ctx);
    };
    const w_obj = ws.createNativeWritable(ctx, decompressWriteHook, decompressCloseHook, dc, r_slot) orelse {
        dc.destroy();
        rs.closeStream(ctx, r_slot);
        return c.throwRangeError(ctx, "WritableStream limit exceeded");
    };
    const r_obj = rs.createJsStream(ctx, r_slot);

    const obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, obj, "readable", r_obj, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "writable", w_obj, c.PROP_C_W_E);
    return obj;
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const cs_ctor = c.newCFunction2(ctx, compressionStreamConstructor, "CompressionStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, global, "CompressionStream", cs_ctor, c.PROP_C_W_E);

    const ds_ctor = c.newCFunction2(ctx, decompressionStreamConstructor, "DecompressionStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, global, "DecompressionStream", ds_ctor, c.PROP_C_W_E);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "compression: gzip, deflate, deflate-raw roundtrips and error handling" {
    const unit = "hello fairyfly compression! ";
    var sample: [unit.len * 10]u8 = undefined;
    for (0..10) |i| {
        @memcpy(sample[i * unit.len ..][0..unit.len], unit);
    }

    for ([_]Format{ .gzip, .deflate, .deflate_raw }) |fmt| {
        const comp = try compressBytes(std.testing.allocator, fmt, &sample);
        defer std.testing.allocator.free(comp);
        try std.testing.expect(comp.len < sample.len);

        const decomp = try decompressBytes(std.testing.allocator, fmt, comp);
        defer std.testing.allocator.free(decomp);
        try std.testing.expectEqualStrings(&sample, decomp);
    }

    try std.testing.expectError(
        error.InvalidCompressedData,
        decompressBytes(std.testing.allocator, .gzip, "not-valid-gzip"),
    );
}

test "compression: empty input, >64KiB multi-block, corrupt formats, and JS invalid format" {
    for ([_]Format{ .gzip, .deflate, .deflate_raw }) |fmt| {
        const comp_empty = try compressBytes(std.testing.allocator, fmt, "");
        defer std.testing.allocator.free(comp_empty);
        const decomp_empty = try decompressBytes(std.testing.allocator, fmt, comp_empty);
        defer std.testing.allocator.free(decomp_empty);
        try std.testing.expectEqual(@as(usize, 0), decomp_empty.len);
    }

    // Multi-block > 64 KiB payload
    const big = try std.testing.allocator.alloc(u8, 80_000);
    defer std.testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @intCast((i * 7 + (i >> 4)) & 0xff);

    for ([_]Format{ .gzip, .deflate, .deflate_raw }) |fmt| {
        const comp = try compressBytes(std.testing.allocator, fmt, big);
        defer std.testing.allocator.free(comp);
        const decomp = try decompressBytes(std.testing.allocator, fmt, comp);
        defer std.testing.allocator.free(decomp);
        try std.testing.expectEqualSlices(u8, big, decomp);
    }

    for ([_]Format{ .gzip, .deflate, .deflate_raw, .zstd }) |fmt| {
        try std.testing.expectError(
            error.InvalidCompressedData,
            decompressBytes(std.testing.allocator, fmt, "\x00\x01\x02\x03\x04"),
        );
    }

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    ws.setup(ctx);
    setup(ctx);

    const js =
        \\let bad = false;
        \\try { new CompressionStream('zstd'); } catch (e) { bad = true; }
        \\const chunks = [];
        \\const cs = new CompressionStream('gzip');
        \\const w = cs.writable.getWriter();
        \\w.write(new Uint8Array([65, 66, 67]));
        \\w.write(new Uint16Array([0x4445]));
        \\w.write(new Uint8Array([70, 71]).buffer);
        \\w.write(new Uint8Array(600).fill(72));
        \\w.close();
        \\const cr = cs.readable.getReader();
        \\const ds = new DecompressionStream('gzip');
        \\const dw = ds.writable.getWriter();
        \\cr.read().then(function pump(r) {
        \\  if (r.done) { dw.close(); return; }
        \\  dw.write(r.value);
        \\  return cr.read().then(pump);
        \\});
        \\const dr = ds.readable.getReader();
        \\dr.read().then(function drain(r) {
        \\  if (r.done) return;
        \\  chunks.push(r.value.length);
        \\  return dr.read().then(drain);
        \\});
        \\const csAbort = new CompressionStream('deflate');
        \\csAbort.writable.getWriter().abort('stop');
        \\const dsAbort = new DecompressionStream('deflate-raw');
        \\dsAbort.writable.getWriter().abort('stop');
        \\
        \\// Error and post-close paths
        \\let noArgC = false, noArgD = false, badD = false;
        \\try { new CompressionStream(); } catch (e) { noArgC = true; }
        \\try { new DecompressionStream(); } catch (e) { noArgD = true; }
        \\try { new DecompressionStream('bogus'); } catch (e) { badD = true; }
        \\const dsBad = new DecompressionStream('gzip');
        \\const dsBadW = dsBad.writable.getWriter();
        \\dsBadW.write(new Uint8Array([1, 2, 3, 4]));
        \\dsBadW.close().catch(() => {});
        \\const csDone = new CompressionStream('gzip');
        \\const csDoneW = csDone.writable.getWriter();
        \\csDoneW.close();
        \\csDoneW.write(new Uint8Array([1])).catch(() => {});
        \\bad && noArgC && noArgD && badD;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.toBool(ctx, res) == 1);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const check_js = "chunks.reduce((a, b) => a + b, 0);";
    const cres = c.eval(ctx, check_js.ptr, check_js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, cres);
    try std.testing.expectEqual(@as(i32, 3 + 2 + 2 + 600), cres.u.int32);
}

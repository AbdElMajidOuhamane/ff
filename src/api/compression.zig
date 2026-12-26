const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const c = @import("../c.zig").c;
const rs = @import("../types/readable_stream.zig");
const ws = @import("../types/writable_stream.zig");
const web_events = @import("web_events.zig");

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

fn isValidZlibHeader(input: []const u8) bool {
    if (input.len < 6) return false;
    const cmf = input[0];
    const flg = input[1];
    if ((cmf & 0x0F) != 8) return false;
    if ((cmf >> 4) > 7) return false;
    if ((flg & 0x20) != 0) return false;
    const check: u16 = (@as(u16, cmf) << 8) | @as(u16, flg);
    return (check % 31) == 0;
}

fn readLimited(
    reader: *std.Io.Reader,
    out: *std.Io.Writer.Allocating,
    max_output: usize,
) error{ InvalidCompressedData, OutputTooLarge, OutOfMemory }!void {
    const cap = std.math.add(usize, max_output, 1) catch return error.OutputTooLarge;
    var total: usize = 0;
    const max_iters = cap + 1;
    for (0..max_iters) |_| {
        if (total >= cap) return error.OutputTooLarge;
        const remaining = cap - total;
        const n = reader.stream(&out.writer, .limited(remaining)) catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return error.InvalidCompressedData,
            error.WriteFailed => return error.OutOfMemory,
        };
        total += n;
        if (total > max_output) return error.OutputTooLarge;
    }
    return error.OutputTooLarge;
}

pub fn decompressBytesLimited(
    alloc: std.mem.Allocator,
    fmt: Format,
    input: []const u8,
    max_output: usize,
) ![]u8 {
    assert(input.len <= MAX_OUTPUT_BYTES);
    if (input.len == 0) return error.InvalidCompressedData;
    if (fmt == .deflate and !isValidZlibHeader(input)) return error.InvalidCompressedData;
    if (fmt == .gzip and input.len < 18) return error.InvalidCompressedData;
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 4096);
    errdefer out.deinit();

    var in_reader: std.Io.Reader = .fixed(input);
    if (fmt == .zstd) {
        var dec: zstd.Decompress = .init(&in_reader, &.{}, .{});
        try readLimited(&dec.reader, &out, max_output);
    } else {
        const container = fmt.toFlateContainer().?;
        var dec: flate.Decompress = .init(&in_reader, container, &.{});
        try readLimited(&dec.reader, &out, max_output);
    }
    if (in_reader.seek < input.len) return error.InvalidCompressedData;

    const written = out.written();
    if (written.len > max_output) return error.OutputTooLarge;
    if (fmt == .deflate) {
        const expected_adler = std.mem.readInt(u32, input[input.len - 4 ..][0..4], .big);
        if (std.hash.Adler32.hash(written) != expected_adler) return error.InvalidCompressedData;
    } else if (fmt == .gzip) {
        const expected_crc = std.mem.readInt(u32, input[input.len - 8 ..][0..4], .little);
        const expected_isize = std.mem.readInt(u32, input[input.len - 4 ..][0..4], .little);
        if (std.hash.Crc32.hash(written) != expected_crc) return error.InvalidCompressedData;
        if (@as(u32, @truncate(written.len)) != expected_isize) return error.InvalidCompressedData;
    }
    return try out.toOwnedSlice();
}

pub fn decompressBytes(alloc: std.mem.Allocator, fmt: Format, input: []const u8) ![]u8 {
    return decompressBytesLimited(alloc, fmt, input, MAX_OUTPUT_BYTES);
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
    emitted: bool = false,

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

fn isDataView(ctx: ?*c.Context, arg: c.Value) bool {
    if (c.isObject(arg) == 0) return false;
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const dv_ctor = c.getPropertyStr(ctx, global, "DataView");
    defer c.freeValue(ctx, dv_ctor);
    if (c.isUndefined(dv_ctor) != 0) return false;
    return c.isInstanceOf(ctx, arg, dv_ctor) > 0;
}

fn clearPendingException(ctx: ?*c.Context) void {
    if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
}

fn extractChunkBytes(ctx: ?*c.Context, chunk: c.Value) ?[]const u8 {
    var ab_len: usize = 0;
    if (c.getUint8Array(ctx, &ab_len, chunk)) |ptr| {
        return if (ab_len == 0) "" else ptr[0..ab_len];
    }
    clearPendingException(ctx);
    var byte_offset: usize = 0;
    var byte_len: usize = 0;
    var bpe: usize = 0;
    const ab_val = c.getTypedArrayBuffer(ctx, chunk, &byte_offset, &byte_len, &bpe);
    if (c.isException(ab_val) == 0) {
        defer c.freeValue(ctx, ab_val);
        var total_len: usize = 0;
        if (c.getArrayBuffer(ctx, &total_len, ab_val)) |ptr| {
            if (byte_offset > total_len or byte_len > total_len - byte_offset) return "";
            return if (byte_len == 0) "" else ptr[byte_offset..][0..byte_len];
        }
    } else {
        clearPendingException(ctx);
    }
    if (c.getArrayBuffer(ctx, &ab_len, chunk)) |ptr| {
        return if (ab_len == 0) "" else ptr[0..ab_len];
    }
    clearPendingException(ctx);
    if (isDataView(ctx, chunk)) {
        const inner_buf = c.getPropertyStr(ctx, chunk, "buffer");
        defer c.freeValue(ctx, inner_buf);
        const off_val = c.getPropertyStr(ctx, chunk, "byteOffset");
        defer c.freeValue(ctx, off_val);
        const len_val = c.getPropertyStr(ctx, chunk, "byteLength");
        defer c.freeValue(ctx, len_val);
        var dv_off: i64 = 0;
        var dv_len: i64 = 0;
        if (c.toInt64(ctx, &dv_off, off_val) == 0 and c.toInt64(ctx, &dv_len, len_val) == 0 and
            dv_off >= 0 and dv_len >= 0)
        {
            var total_len: usize = 0;
            if (c.getArrayBuffer(ctx, &total_len, inner_buf)) |ptr| {
                const off_u: usize = @intCast(dv_off);
                const len_u: usize = @intCast(dv_len);
                if (off_u <= total_len and len_u <= total_len - off_u) {
                    return if (len_u == 0) "" else ptr[off_u..][0..len_u];
                }
            }
        }
        clearPendingException(ctx);
        return "";
    }
    _ = c.throwTypeError(ctx, "Chunk must be a BufferSource");
    return null;
}

fn pushUint8ArrayChunk(ctx: ?*c.Context, readable: rs.StreamHandle, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    const u8_arr = c.newUint8ArrayCopy(ctx, bytes.ptr, bytes.len);
    if (c.isException(u8_arr) != 0) return false;
    defer c.freeValue(ctx, u8_arr);
    return rs.pushChunkChecked(ctx, readable, u8_arr);
}

fn compressWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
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
        if (!pushUint8ArrayChunk(ctx, readable, produced)) return false;
        cc.out.clearRetainingCapacity();
    }
    return true;
}

fn compressCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    is_abort: bool,
) bool {
    const cc: *CompressCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer cc.destroy();
    if (cc.finished) return true;
    cc.finished = true;

    if (is_abort or ctx == null) {
        if (ctx != null) rs.closeStreamChecked(ctx, readable);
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
        if (!pushUint8ArrayChunk(ctx, readable, produced)) return false;
    }
    rs.closeStreamChecked(ctx, readable);
    return true;
}

fn decompressWriteHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    chunk: c.Value,
) bool {
    const dc: *DecompressCtx = @ptrCast(@alignCast(native_ctx orelse return false));
    if (dc.finished) return false;

    const bytes = extractChunkBytes(ctx, chunk) orelse return false;
    if (bytes.len == 0) return true;
    if (dc.emitted) {
        _ = c.throwTypeError(ctx, "DecompressionStream: trailing data after end of compressed stream");
        return false;
    }

    if (dc.in_buf.items.len + bytes.len > MAX_OUTPUT_BYTES) {
        _ = c.throwRangeError(ctx, "DecompressionStream input exceeds 64 MiB limit");
        return false;
    }
    dc.in_buf.appendSlice(gpa, bytes) catch {
        _ = c.throwOutOfMemory(ctx);
        return false;
    };

    // Eagerly emit once a complete valid compressed stream is buffered (needed when
    // callers await reader.read() before writer.close()).
    if (decompressBytes(gpa, dc.fmt, dc.in_buf.items)) |out| {
        defer gpa.free(out);
        if (!pushUint8ArrayChunk(ctx, readable, out)) return false;
        dc.in_buf.clearRetainingCapacity();
        dc.emitted = true;
    } else |err| switch (err) {
        error.OutputTooLarge => {
            _ = c.throwRangeError(ctx, "DecompressionStream output exceeds 64 MiB limit");
            return false;
        },
        else => {},
    }
    return true;
}

fn decompressCloseHook(
    ctx: ?*c.Context,
    native_ctx: ?*anyopaque,
    readable: rs.StreamHandle,
    is_abort: bool,
) bool {
    const dc: *DecompressCtx = @ptrCast(@alignCast(native_ctx orelse return true));
    defer dc.destroy();
    if (dc.finished) return true;
    dc.finished = true;

    if (is_abort or ctx == null) {
        if (ctx != null) rs.closeStreamChecked(ctx, readable);
        return true;
    }
    if (dc.emitted) {
        rs.closeStreamChecked(ctx, readable);
        return true;
    }

    const out = decompressBytes(gpa, dc.fmt, dc.in_buf.items) catch |err| {
        switch (err) {
            error.OutOfMemory => _ = c.throwOutOfMemory(ctx),
            error.OutputTooLarge => _ = c.throwRangeError(ctx, "DecompressionStream output exceeds 64 MiB limit"),
            else => _ = c.throwTypeError(ctx, "DecompressionStream: invalid compressed data"),
        }
        return false;
    };
    defer gpa.free(out);

    if (!pushUint8ArrayChunk(ctx, readable, out)) return false;
    rs.closeStreamChecked(ctx, readable);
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

    const cs_proto = c.newObject(ctx);
    web_events.setToStringTag(ctx, cs_proto, "CompressionStream");
    const cs_ctor = c.newCFunction2(ctx, compressionStreamConstructor, "CompressionStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, cs_ctor, cs_proto);
    c.freeValue(ctx, cs_proto);
    _ = c.definePropertyValueStr(ctx, global, "CompressionStream", cs_ctor, c.PROP_C_W_E);

    const ds_proto = c.newObject(ctx);
    web_events.setToStringTag(ctx, ds_proto, "DecompressionStream");
    const ds_ctor = c.newCFunction2(ctx, decompressionStreamConstructor, "DecompressionStream", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ds_ctor, ds_proto);
    c.freeValue(ctx, ds_proto);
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

test "compression: zlib header, Adler32/CRC32/ISIZE validation, DataView, and trailing data" {
    const a = std.testing.allocator;
    // Corrupt deflate headers & Adler-32
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, "\x78\x9c"));
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, "\x79\x9c\x00\x00\x00\x00"));
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, "\x88\x9c\x00\x00\x00\x00"));
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, "\x78\xbb\x00\x00\x00\x00"));
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, "\x78\x9d\x00\x00\x00\x00"));

    const def = try compressBytes(a, .deflate, "hello world");
    defer a.free(def);
    def[def.len - 1] ^= 0xFF;
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .deflate, def));

    // Corrupt gzip (< 18 bytes, bad CRC32, bad ISIZE)
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .gzip, "\x1f\x8b\x08\x00"));
    const gz = try compressBytes(a, .gzip, "hello world");
    defer a.free(gz);
    gz[gz.len - 6] ^= 0xFF; // corrupt CRC
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .gzip, gz));
    gz[gz.len - 6] ^= 0xFF;
    gz[gz.len - 1] ^= 0xFF; // corrupt ISIZE
    try std.testing.expectError(error.InvalidCompressedData, decompressBytes(a, .gzip, gz));

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    rs.setup(ctx);
    ws.setup(ctx);
    setup(ctx);

    const js =
        \\globalThis.__comp_ok = false;
        \\(async () => {
        \\  const cs = new CompressionStream('deflate');
        \\  const w = cs.writable.getWriter();
        \\  const ab = new Uint8Array([65, 66, 67, 68]).buffer;
        \\  await w.write(new DataView(ab, 1, 2));
        \\  await w.write({});
        \\})().catch(() => {});
        \\(async () => {
        \\  const cs = new CompressionStream('deflate');
        \\  const w = cs.writable.getWriter();
        \\  const ab = new Uint8Array([65, 66, 67, 68]).buffer;
        \\  await w.write(new DataView(ab, 1, 2));
        \\  await w.close();
        \\  const r = cs.readable.getReader();
        \\  const parts = [];
        \\  let total = 0;
        \\  while (true) {
        \\    const rr = await r.read();
        \\    if (rr.done) break;
        \\    parts.push(rr.value);
        \\    total += rr.value.length;
        \\  }
        \\  const comp = new Uint8Array(total);
        \\  let off = 0;
        \\  for (const p of parts) { comp.set(p, off); off += p.length; }
        \\
        \\  const ds = new DecompressionStream('deflate');
        \\  const dw = ds.writable.getWriter();
        \\  const dr = ds.readable.getReader();
        \\  await dw.write(new DataView(comp.buffer, comp.byteOffset, comp.byteLength));
        \\  const out = await dr.read();
        \\  if (out.value.length !== 2 || out.value[0] !== 66) return;
        \\  await dw.write(new Uint8Array([1])).catch(() => {});
        \\  await dw.close().catch(() => {});
        \\  await dr.closed.catch(() => {});
        \\
        \\  const dsBad = new DecompressionStream('gzip');
        \\  const bw = dsBad.writable.getWriter();
        \\  await bw.write({}).catch(() => {});
        \\  await bw.close().catch(() => {});
        \\
        \\  // DecompressionStream input > 64 MiB limit
        \\  const dsBig = new DecompressionStream('deflate-raw');
        \\  const bigW = dsBig.writable.getWriter();
        \\  const bigChunk = new Uint8Array(33 * 1024 * 1024);
        \\  await bigW.write(bigChunk);
        \\  await bigW.write(bigChunk).catch(() => {});
        \\  await bigW.close().catch(() => {});
        \\  globalThis.__comp_ok = true;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<comp2>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    var pctx: ?*c.Context = null;
    while (c.executePendingJob(rt, &pctx) > 0) {}

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ok_val = c.getPropertyStr(ctx, global, "__comp_ok");
    defer c.freeValue(ctx, ok_val);
    try std.testing.expect(c.toBool(ctx, ok_val) == 1);

    // Exhaust ReadableStream and WritableStream limits for CompressionStream / DecompressionStream / TransformStream
    const lim_js =
        \\(() => {
        \\  let rsList = [];
        \\  try { for (let i = 0; i < 1024; i++) rsList.push(new ReadableStream({})); } catch {}
        \\  let rHits = 0;
        \\  try { new ReadableStream({}); } catch { rHits++; }
        \\  try { new TransformStream(); } catch { rHits++; }
        \\  try { new CompressionStream('gzip'); } catch { rHits++; }
        \\  try { new DecompressionStream('gzip'); } catch { rHits++; }
        \\  rsList = null;
        \\  return rHits;
        \\})()
    ;
    const l1 = c.eval(ctx, lim_js.ptr, lim_js.len, "<lim1>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, l1);
    try std.testing.expectEqual(@as(i32, 4), l1.u.int32);
    c.runGC(rt);

    const wlim_js =
        \\(() => {
        \\  let wsList = [];
        \\  try { for (let i = 0; i < 512; i++) wsList.push(new WritableStream({})); } catch {}
        \\  let wHits = 0;
        \\  try { new TransformStream(); } catch { wHits++; }
        \\  try { new CompressionStream('gzip'); } catch { wHits++; }
        \\  try { new DecompressionStream('gzip'); } catch { wHits++; }
        \\  wsList = null;
        \\  return wHits;
        \\})()
    ;
    const l2 = c.eval(ctx, wlim_js.ptr, wlim_js.len, "<lim2>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, l2);
    try std.testing.expectEqual(@as(i32, 3), l2.u.int32);
    c.runGC(rt);

    for (0..8) |fail_idx| {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        if (compressBytes(fa.allocator(), .gzip, "hello world")) |out| fa.allocator().free(out) else |_| {}
        if (decompressBytes(fa.allocator(), .gzip, gz)) |out| fa.allocator().free(out) else |_| {}
    }
}

test "decompressBytesLimited stops streaming when output exceeds cap" {
    const a = std.testing.allocator;
    const zeroes = try a.alloc(u8, 256 * 1024);
    defer a.free(zeroes);
    @memset(zeroes, 0);

    const gz = try compressBytes(a, .gzip, zeroes);
    defer a.free(gz);
    try std.testing.expect(gz.len < 4096);

    try std.testing.expectError(error.OutputTooLarge, decompressBytesLimited(a, .gzip, gz, 4096));
    const ok = try decompressBytesLimited(a, .gzip, gz, 256 * 1024);
    defer a.free(ok);
    try std.testing.expectEqual(@as(usize, 256 * 1024), ok.len);
}

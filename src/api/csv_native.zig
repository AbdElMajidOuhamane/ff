//! Native batch & streaming RFC 4180 CSV parser and serializer:
//!   CSV.parse(input: string | Uint8Array, options?)
//!   CSV.stringify(rows, options?)
//!   new CSV.Parser(options?) -> { push(chunk), finish() }
//!
//! Zero external dependencies, bounded static limits, incremental byte-level
//! state machine (1-byte streaming produces identical output to batch parse),
//! and prototype-pollution safe (`definePropertyValue` with `newAtomLen`).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_FIELDS: usize = 10_000;
pub const MAX_FIELD_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;
pub const SCRATCH_RETAIN_MAX: usize = 16 * 1024;

pub var csv_parser_class_id: c.ClassID = 0;

threadlocal var tls_ser_scratch: std.ArrayList(u8) = .empty;
threadlocal var tls_ser_scratch_in_use: bool = false;

pub const HeadersMode = enum(u8) {
    none,
    first_row,
    custom,
};

pub const Options = struct {
    delimiter: u8 = ',',
    quote: u8 = '"',
    headers_mode: HeadersMode = .none,
    skip_empty_lines: bool = true,
    trim: bool = false,
    comment: ?u8 = null,
};

const ParseState = enum(u8) {
    field_start,
    unquoted,
    quoted,
    quote_in_quoted,
    cr_pending,
    comment_line,
};

pub const StreamParser = struct {
    opts: Options,
    state: ParseState = .field_start,
    bom_pos: u8 = 0,
    bom_done: bool = false,
    at_line_start: bool = true,
    row_has_data: bool = false,
    row_quoted: bool = false,
    field_start_off: usize = 0,
    row_buf: std.ArrayList(u8) = .empty,
    field_lens: std.ArrayList(u32) = .empty,
    headers: std.ArrayList([]u8) = .empty,
    headers_ready: bool = false,

    comptime {
        assert(MAX_FIELDS <= 65536);
    }

    pub fn init(opts: Options) StreamParser {
        return .{
            .opts = opts,
            .headers_ready = (opts.headers_mode == .custom),
        };
    }

    pub fn deinit(self: *StreamParser) void {
        self.row_buf.deinit(gpa);
        self.field_lens.deinit(gpa);
        for (self.headers.items) |h| gpa.free(h);
        self.headers.deinit(gpa);
    }

    pub fn checkInvariants(self: *const StreamParser) void {
        assert(self.field_start_off <= self.row_buf.items.len);
        assert(self.field_lens.items.len <= MAX_FIELDS);
        assert(self.bom_pos <= 3);
    }

    fn finishField(self: *StreamParser) !void {
        self.checkInvariants();
        if (self.field_lens.items.len >= MAX_FIELDS) return error.TooManyFields;
        var end = self.row_buf.items.len;
        if (self.opts.trim and !self.row_quoted) {
            const slice = self.row_buf.items[self.field_start_off..end];
            const trimmed = std.mem.trim(u8, slice, " \t");
            if (trimmed.len < slice.len) {
                const diff_front = @intFromPtr(trimmed.ptr) - @intFromPtr(slice.ptr);
                if (diff_front > 0) {
                    std.mem.copyForwards(u8, self.row_buf.items[self.field_start_off..][0..trimmed.len], trimmed);
                }
                end = self.field_start_off + trimmed.len;
                self.row_buf.items.len = end;
            }
        }
        const flen: u32 = @intCast(end - self.field_start_off);
        try self.field_lens.append(gpa, flen);
        self.field_start_off = end;
        self.row_quoted = false;
    }

    fn emitRow(self: *StreamParser, ctx: ?*c.Context, out_arr: c.Value, out_idx: *u32) !void {
        self.checkInvariants();
        if (comptime (builtin.mode == .debug or builtin.mode == .safe)) {
            var sum: usize = 0;
            for (self.field_lens.items) |flen| sum += flen;
            assert(sum == self.row_buf.items.len);
        }
        defer {
            self.row_buf.clearRetainingCapacity();
            self.field_lens.clearRetainingCapacity();
            self.field_start_off = 0;
            self.row_has_data = false;
            self.at_line_start = true;
        }

        if (self.opts.skip_empty_lines and self.field_lens.items.len == 1 and self.field_lens.items[0] == 0 and !self.row_has_data) {
            return;
        }

        if (self.opts.headers_mode == .first_row and !self.headers_ready) {
            self.headers_ready = true;
            var off: usize = 0;
            for (self.field_lens.items) |flen| {
                const h = try gpa.dupe(u8, self.row_buf.items[off..][0..flen]);
                try self.headers.append(gpa, h);
                off += flen;
            }
            return;
        }

        if (self.opts.headers_mode != .none and self.headers_ready) {
            const obj = c.newObject(ctx);
            if (c.isException(obj) != 0) return error.OutOfMemory;
            errdefer c.freeValue(ctx, obj);
            var off: usize = 0;
            for (self.field_lens.items, 0..) |flen, idx| {
                const val_s = self.row_buf.items[off..][0..flen];
                off += flen;
                if (idx >= self.headers.items.len) continue;
                const h = self.headers.items[idx];
                const atom = c.newAtomLen(ctx, h.ptr, h.len);
                if (atom == 0) return error.OutOfMemory;
                defer c.freeAtom(ctx, atom);
                const js_s = c.newStringLen(ctx, val_s.ptr, val_s.len);
                if (c.definePropertyValue(ctx, obj, atom, js_s, c.PROP_C_W_E) < 0) return error.OutOfMemory;
            }
            if (c.definePropertyValueUint32(ctx, out_arr, out_idx.*, obj, c.PROP_C_W_E) < 0) return error.OutOfMemory;
            out_idx.* += 1;
            return;
        }

        const arr = c.newArray(ctx);
        if (c.isException(arr) != 0) return error.OutOfMemory;
        errdefer c.freeValue(ctx, arr);
        var off: usize = 0;
        for (self.field_lens.items, 0..) |flen, idx| {
            const val_s = self.row_buf.items[off..][0..flen];
            off += flen;
            const js_s = c.newStringLen(ctx, val_s.ptr, val_s.len);
            if (c.definePropertyValueUint32(ctx, arr, @intCast(idx), js_s, c.PROP_C_W_E) < 0) return error.OutOfMemory;
        }
        if (c.definePropertyValueUint32(ctx, out_arr, out_idx.*, arr, c.PROP_C_W_E) < 0) return error.OutOfMemory;
        out_idx.* += 1;
    }

    fn appendFieldByte(self: *StreamParser, b: u8) !void {
        if (self.row_buf.items.len - self.field_start_off >= MAX_FIELD_BYTES) {
            return error.FieldTooLarge;
        }
        try self.row_buf.append(gpa, b);
    }

    pub fn pushChunk(self: *StreamParser, ctx: ?*c.Context, chunk: []const u8, out_arr: c.Value, out_idx: *u32) !void {
        var i: usize = 0;

        // Strip UTF-8 BOM (EF BB BF) across arbitrary chunk boundaries.
        if (!self.bom_done) {
            const bom = [_]u8{ 0xEF, 0xBB, 0xBF };
            while (i < chunk.len and self.bom_pos < 3) {
                if (chunk[i] == bom[self.bom_pos]) {
                    self.bom_pos += 1;
                    i += 1;
                } else {
                    const matched = self.bom_pos;
                    self.bom_done = true;
                    self.bom_pos = 0;
                    if (matched > 0) {
                        try self.feedBytes(ctx, bom[0..matched], out_arr, out_idx);
                    }
                    break;
                }
            }
            if (self.bom_pos == 3) {
                self.bom_done = true;
                self.bom_pos = 0;
            }
        }

        if (i < chunk.len) {
            try self.feedBytes(ctx, chunk[i..], out_arr, out_idx);
        }
    }

    fn feedBytes(self: *StreamParser, ctx: ?*c.Context, bytes: []const u8, out_arr: c.Value, out_idx: *u32) !void {
        const delim = self.opts.delimiter;
        const quote = self.opts.quote;

        for (bytes) |ch| {
            // Handle pending CR from CRLF
            if (self.state == .cr_pending) {
                self.state = .field_start;
                if (ch == '\n') continue;
            }

            switch (self.state) {
                .comment_line => {
                    if (ch == '\n') {
                        self.state = .field_start;
                        self.at_line_start = true;
                    } else if (ch == '\r') {
                        self.state = .cr_pending;
                        self.at_line_start = true;
                    }
                },
                .field_start => {
                    if (self.at_line_start) {
                        if (self.opts.comment) |cmt| {
                            if (ch == cmt) {
                                self.state = .comment_line;
                                continue;
                            }
                        }
                    }
                    if (ch == quote) {
                        self.state = .quoted;
                        self.row_quoted = true;
                        self.row_has_data = true;
                        self.at_line_start = false;
                    } else if (ch == delim) {
                        self.row_has_data = true;
                        self.at_line_start = false;
                        try self.finishField();
                    } else if (ch == '\r') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .cr_pending;
                    } else if (ch == '\n') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .field_start;
                    } else if (self.opts.trim and (ch == ' ' or ch == '\t') and self.at_line_start == false) {
                        // Keep leading space until we know whether it's quoted or unquoted
                        try self.appendFieldByte(ch);
                        self.state = .unquoted;
                        self.row_has_data = true;
                    } else {
                        try self.appendFieldByte(ch);
                        self.state = .unquoted;
                        self.row_has_data = true;
                        self.at_line_start = false;
                    }
                },
                .unquoted => {
                    if (ch == delim) {
                        try self.finishField();
                        self.state = .field_start;
                    } else if (ch == '\r') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .cr_pending;
                    } else if (ch == '\n') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .field_start;
                    } else {
                        try self.appendFieldByte(ch);
                    }
                },
                .quoted => {
                    if (ch == quote) {
                        self.state = .quote_in_quoted;
                    } else {
                        try self.appendFieldByte(ch);
                    }
                },
                .quote_in_quoted => {
                    if (ch == quote) {
                        // Escaped quote ""
                        try self.appendFieldByte(quote);
                        self.state = .quoted;
                    } else if (ch == delim) {
                        try self.finishField();
                        self.state = .field_start;
                    } else if (ch == '\r') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .cr_pending;
                    } else if (ch == '\n') {
                        try self.finishField();
                        try self.emitRow(ctx, out_arr, out_idx);
                        self.state = .field_start;
                    } else if (self.opts.trim and (ch == ' ' or ch == '\t')) {
                        // Trailing whitespace after closing quote when trim=true
                    } else {
                        return error.UnexpectedCharAfterQuote;
                    }
                },
                .cr_pending => unreachable,
            }
        }
    }

    pub fn finish(self: *StreamParser, ctx: ?*c.Context, out_arr: c.Value, out_idx: *u32) !void {
        if (!self.bom_done and self.bom_pos > 0) {
            const bom = [_]u8{ 0xEF, 0xBB, 0xBF };
            self.bom_done = true;
            try self.feedBytes(ctx, bom[0..self.bom_pos], out_arr, out_idx);
            self.bom_pos = 0;
        }
        switch (self.state) {
            .quoted => return error.UnterminatedQuote,
            .quote_in_quoted, .unquoted => {
                try self.finishField();
                try self.emitRow(ctx, out_arr, out_idx);
            },
            .field_start => {
                if (self.row_has_data or self.field_lens.items.len > 0) {
                    try self.finishField();
                    try self.emitRow(ctx, out_arr, out_idx);
                }
            },
            .cr_pending, .comment_line => {},
        }
        self.state = .field_start;
    }
};

fn parseOptions(ctx: ?*c.Context, opts_val: c.Value, custom_headers: ?*std.ArrayList([]u8)) ?Options {
    var opts: Options = .{};
    if (c.isUndefined(opts_val) != 0 or c.isNull(opts_val) != 0) return opts;
    if (c.isObject(opts_val) == 0) {
        _ = c.throwTypeError(ctx, "CSV: options must be an object");
        return null;
    }

    const dv = c.getPropertyStr(ctx, opts_val, "delimiter");
    defer c.freeValue(ctx, dv);
    if (c.isString(dv) != 0) {
        var len: usize = 0;
        const s = c.toCStringLen2(ctx, &len, dv, false) orelse return null;
        defer c.freeCString(ctx, s);
        if (len != 1) {
            _ = c.throwTypeError(ctx, "CSV: delimiter must be a single byte");
            return null;
        }
        opts.delimiter = s[0];
    }

    const qv = c.getPropertyStr(ctx, opts_val, "quote");
    defer c.freeValue(ctx, qv);
    if (c.isString(qv) != 0) {
        var len: usize = 0;
        const s = c.toCStringLen2(ctx, &len, qv, false) orelse return null;
        defer c.freeCString(ctx, s);
        if (len != 1) {
            _ = c.throwTypeError(ctx, "CSV: quote must be a single byte");
            return null;
        }
        opts.quote = s[0];
    }

    const cv = c.getPropertyStr(ctx, opts_val, "comment");
    defer c.freeValue(ctx, cv);
    if (c.isString(cv) != 0) {
        var len: usize = 0;
        const s = c.toCStringLen2(ctx, &len, cv, false) orelse return null;
        defer c.freeCString(ctx, s);
        if (len == 1) opts.comment = s[0];
    }

    const sv = c.getPropertyStr(ctx, opts_val, "skipEmptyLines");
    defer c.freeValue(ctx, sv);
    if (c.isUndefined(sv) == 0) opts.skip_empty_lines = c.toBool(ctx, sv) > 0;

    const tv = c.getPropertyStr(ctx, opts_val, "trim");
    defer c.freeValue(ctx, tv);
    if (c.isUndefined(tv) == 0) opts.trim = c.toBool(ctx, tv) > 0;

    const hv = c.getPropertyStr(ctx, opts_val, "headers");
    defer c.freeValue(ctx, hv);
    if (c.isBool(hv) != 0) {
        if (c.toBool(ctx, hv) > 0) opts.headers_mode = .first_row;
    } else if (c.isArray(ctx, hv) != 0) {
        opts.headers_mode = .custom;
        if (custom_headers) |hl| {
            const len_v = c.getPropertyStr(ctx, hv, "length");
            var n: i64 = 0;
            _ = c.toInt64(ctx, &n, len_v);
            c.freeValue(ctx, len_v);
            for (0..@as(usize, @intCast(n))) |idx| {
                const el = c.getPropertyUint32(ctx, hv, @intCast(idx));
                defer c.freeValue(ctx, el);
                var slen: usize = 0;
                const cs = c.toCStringLen2(ctx, &slen, el, false) orelse return null;
                defer c.freeCString(ctx, cs);
                const dup = gpa.dupe(u8, cs[0..slen]) catch return null;
                hl.append(gpa, dup) catch {
                    gpa.free(dup);
                    return null;
                };
            }
        }
    }

    return opts;
}

fn throwStreamErr(ctx: ?*c.Context, err: anyerror) c.Value {
    return switch (err) {
        error.UnterminatedQuote => c.throwSyntaxError(ctx, "CSV: unterminated quoted field"),
        error.UnexpectedCharAfterQuote => c.throwSyntaxError(ctx, "CSV: unexpected character after closing quote"),
        error.TooManyFields => c.throwRangeError(ctx, "CSV: too many fields in row"),
        error.FieldTooLarge => c.throwRangeError(ctx, "CSV: field exceeds maximum size"),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        else => c.throwSyntaxError(ctx, "CSV: parse error"),
    };
}

pub fn parseSlice(ctx: ?*c.Context, input: []const u8, opts: Options) c.Value {
    var sp = StreamParser.init(opts);
    defer sp.deinit();

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;
    var out_idx: u32 = 0;

    sp.pushChunk(ctx, input, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    sp.finish(ctx, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    return arr;
}

fn readInputBytes(ctx: ?*c.Context, val: c.Value, owned_cstr: *?[*:0]const u8) ?[]const u8 {
    owned_cstr.* = null;
    if (c.isString(val) != 0) {
        var len: usize = 0;
        const ptr = c.toCStringLen2(ctx, &len, val, false) orelse return null;
        owned_cstr.* = ptr;
        return ptr[0..len];
    }
    var ulen: usize = 0;
    if (c.getUint8Array(ctx, &ulen, val)) |ptr| {
        return ptr[0..ulen];
    }
    _ = c.throwTypeError(ctx, "CSV: expected string or Uint8Array");
    return null;
}

fn jsParse(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "CSV.parse: input required");
    // Validate input type before parsing options, without holding a borrowed
    // Uint8Array pointer across option getters (which could detach it).
    if (c.isString(argv[0]) == 0) {
        var probe_len: usize = 0;
        if (c.getUint8Array(ctx, &probe_len, argv[0]) == null) {
            if (c.hasException(ctx)) c.freeValue(ctx, c.getException(ctx));
            return c.throwTypeError(ctx, "CSV: expected string or Uint8Array");
        }
    }

    var custom_headers: std.ArrayList([]u8) = .empty;
    const opts = parseOptions(ctx, if (argc >= 2) argv[1] else c.JS_UNDEFINED, &custom_headers) orelse {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
        return c.JS_EXCEPTION;
    };

    var cstr: ?[*:0]const u8 = null;
    const input = readInputBytes(ctx, argv[0], &cstr) orelse {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
        return c.JS_EXCEPTION;
    };
    defer if (cstr) |p| c.freeCString(ctx, p);

    var sp = StreamParser.init(opts);
    sp.headers = custom_headers;
    defer sp.deinit();

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;
    var out_idx: u32 = 0;
    sp.pushChunk(ctx, input, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    sp.finish(ctx, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    return arr;
}

// ── CSV.stringify ────────────────────────────────────────────────────

fn appendCsvField(out: *std.ArrayList(u8), s: []const u8, delim: u8, quote: u8) !void {
    var needs_quote = false;
    for (s) |ch| {
        if (ch == delim or ch == quote or ch == '\n' or ch == '\r') {
            needs_quote = true;
            break;
        }
    }
    if (out.items.len + s.len + 4 > MAX_OUTPUT_BYTES) return error.OutputTooLarge;
    if (!needs_quote) {
        try out.appendSlice(gpa, s);
        return;
    }
    try out.append(gpa, quote);
    for (s) |ch| {
        if (ch == quote) try out.append(gpa, quote);
        try out.append(gpa, ch);
    }
    try out.append(gpa, quote);
}

fn appendJsField(ctx: ?*c.Context, out: *std.ArrayList(u8), val: c.Value, delim: u8, quote: u8) !void {
    if (c.isUndefined(val) != 0 or c.isNull(val) != 0) return;
    var len: usize = 0;
    const ptr = c.toCStringLen2(ctx, &len, val, false) orelse return error.OutOfMemory;
    defer c.freeCString(ctx, ptr);
    try appendCsvField(out, ptr[0..len], delim, quote);
}

fn jsStringify(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1 or c.isArray(ctx, argv[0]) == 0) {
        return c.throwTypeError(ctx, "CSV.stringify: array of rows required");
    }
    var custom_headers: std.ArrayList([]u8) = .empty;
    defer {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
    }
    const opts = parseOptions(ctx, if (argc >= 2) argv[1] else c.JS_UNDEFINED, &custom_headers) orelse return c.JS_EXCEPTION;

    const use_tls = !tls_ser_scratch_in_use;
    var local_buf: std.ArrayList(u8) = .empty;
    const out = if (use_tls) blk: {
        tls_ser_scratch_in_use = true;
        tls_ser_scratch.clearRetainingCapacity();
        break :blk &tls_ser_scratch;
    } else &local_buf;
    defer if (use_tls) {
        assert(tls_ser_scratch_in_use);
        tls_ser_scratch_in_use = false;
        if (out.capacity > SCRATCH_RETAIN_MAX) {
            out.deinit(gpa);
            out.* = .empty;
        } else {
            out.clearRetainingCapacity();
        }
    } else {
        local_buf.deinit(gpa);
    };

    const len_v = c.getPropertyStr(ctx, argv[0], "length");
    var n: i64 = 0;
    _ = c.toInt64(ctx, &n, len_v);
    c.freeValue(ctx, len_v);
    const nrows: usize = @intCast(@max(0, n));

    // Determine headers if object rows + headers: true
    if (opts.headers_mode == .first_row and nrows > 0) {
        const first = c.getPropertyUint32(ctx, argv[0], 0);
        defer c.freeValue(ctx, first);
        if (c.isObject(first) != 0 and c.isArray(ctx, first) == 0) {
            var ptab: [*c]c.PropertyEnum = null;
            var plen: u32 = 0;
            if (c.getOwnPropertyNames(ctx, &ptab, &plen, first, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) == 0) {
                defer c.freePropertyEnum(ctx, ptab, plen);
                for (0..plen) |i| {
                    const kcs = c.atomToCString(ctx, ptab[i].atom) orelse return c.throwOutOfMemory(ctx);
                    defer c.freeCString(ctx, kcs);
                    const dup = gpa.dupe(u8, std.mem.span(kcs)) catch return c.throwOutOfMemory(ctx);
                    custom_headers.append(gpa, dup) catch return c.throwOutOfMemory(ctx);
                }
            }
        }
    }

    if (custom_headers.items.len > 0) {
        for (custom_headers.items, 0..) |h, idx| {
            if (idx > 0) out.append(gpa, opts.delimiter) catch return c.throwOutOfMemory(ctx);
            appendCsvField(out, h, opts.delimiter, opts.quote) catch return c.throwRangeError(ctx, "CSV.stringify: output too large");
        }
        out.appendSlice(gpa, "\r\n") catch return c.throwOutOfMemory(ctx);
    }

    for (0..nrows) |ri| {
        const row = c.getPropertyUint32(ctx, argv[0], @intCast(ri));
        defer c.freeValue(ctx, row);

        if (c.isArray(ctx, row) != 0) {
            const rl_v = c.getPropertyStr(ctx, row, "length");
            var rn: i64 = 0;
            _ = c.toInt64(ctx, &rn, rl_v);
            c.freeValue(ctx, rl_v);
            for (0..@as(usize, @intCast(@max(0, rn)))) |ci| {
                if (ci > 0) out.append(gpa, opts.delimiter) catch return c.throwOutOfMemory(ctx);
                const cell = c.getPropertyUint32(ctx, row, @intCast(ci));
                defer c.freeValue(ctx, cell);
                appendJsField(ctx, out, cell, opts.delimiter, opts.quote) catch |e| {
                    if (e == error.OutputTooLarge) return c.throwRangeError(ctx, "CSV.stringify: output too large");
                    return c.throwOutOfMemory(ctx);
                };
            }
        } else if (c.isObject(row) != 0 and custom_headers.items.len > 0) {
            for (custom_headers.items, 0..) |h, ci| {
                if (ci > 0) out.append(gpa, opts.delimiter) catch return c.throwOutOfMemory(ctx);
                const atom = c.newAtomLen(ctx, h.ptr, h.len);
                if (atom == 0) return c.throwOutOfMemory(ctx);
                defer c.freeAtom(ctx, atom);
                const cell = c.getProperty(ctx, row, atom);
                defer c.freeValue(ctx, cell);
                appendJsField(ctx, out, cell, opts.delimiter, opts.quote) catch |e| {
                    if (e == error.OutputTooLarge) return c.throwRangeError(ctx, "CSV.stringify: output too large");
                    return c.throwOutOfMemory(ctx);
                };
            }
        }
        out.appendSlice(gpa, "\r\n") catch return c.throwOutOfMemory(ctx);
    }

    return c.newStringLen(ctx, out.items.ptr, out.items.len);
}

// ── new CSV.Parser(options?) ─────────────────────────────────────────

fn parserFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, csv_parser_class_id)) |ptr| {
        const sp: *StreamParser = @ptrCast(@alignCast(ptr));
        sp.deinit();
        gpa.destroy(sp);
    }
}

fn parserCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var custom_headers: std.ArrayList([]u8) = .empty;
    const opts = parseOptions(ctx, if (argc >= 1) argv[0] else c.JS_UNDEFINED, &custom_headers) orelse {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
        return c.JS_EXCEPTION;
    };

    const proto = c.getPropertyStr(ctx, new_target, "prototype");
    const obj = c.newObjectProtoClass(ctx, proto, csv_parser_class_id);
    c.freeValue(ctx, proto);
    if (c.isException(obj) != 0) {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
        return obj;
    }

    const sp = gpa.create(StreamParser) catch {
        for (custom_headers.items) |h| gpa.free(h);
        custom_headers.deinit(gpa);
        c.freeValue(ctx, obj);
        return c.throwOutOfMemory(ctx);
    };
    sp.* = StreamParser.init(opts);
    sp.headers = custom_headers;
    c.setOpaque(obj, sp);
    return obj;
}

fn parserPush(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, csv_parser_class_id) orelse
        return c.throwTypeError(ctx, "CSV.Parser: invalid receiver");
    const sp: *StreamParser = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.throwTypeError(ctx, "CSV.Parser.push: chunk required");

    var cstr: ?[*:0]const u8 = null;
    const chunk = readInputBytes(ctx, argv[0], &cstr) orelse return c.JS_EXCEPTION;
    defer if (cstr) |p| c.freeCString(ctx, p);

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;
    var out_idx: u32 = 0;
    sp.pushChunk(ctx, chunk, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    return arr;
}

fn parserFinish(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = argc;
    _ = argv;
    const ptr = c.getOpaque2(ctx, this_val, csv_parser_class_id) orelse
        return c.throwTypeError(ctx, "CSV.Parser: invalid receiver");
    const sp: *StreamParser = @ptrCast(@alignCast(ptr));

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;
    var out_idx: u32 = 0;
    sp.finish(ctx, arr, &out_idx) catch |err| {
        c.freeValue(ctx, arr);
        return throwStreamErr(ctx, err);
    };
    return arr;
}

pub fn setup(ctx: ?*c.Context) void {
    var def = c.ClassDef{
        .class_name = "CsvParser",
        .finalizer = parserFinalizer,
    };
    _ = c.newClassID(c.getRuntime(ctx), &csv_parser_class_id);
    _ = c.newClass(c.getRuntime(ctx), csv_parser_class_id, &def);

    const proto = c.newObject(ctx);
    const push_fn = c.newCFunction(ctx, &parserPush, "push", 1);
    const finish_fn = c.newCFunction(ctx, &parserFinish, "finish", 0);
    _ = c.definePropertyValueStr(ctx, proto, "push", push_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, proto, "finish", finish_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    c.setClassProto(ctx, csv_parser_class_id, proto);

    const ctor = c.newCFunction2(ctx, &parserCtor, "Parser", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const obj = c.newObject(ctx);
    const parse_fn = c.newCFunction(ctx, &jsParse, "parse", 2);
    const stringify_fn = c.newCFunction(ctx, &jsStringify, "stringify", 2);
    _ = c.definePropertyValueStr(ctx, obj, "parse", parse_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "stringify", stringify_fn, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "Parser", ctor, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, global, "CSV", obj, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
}

// ── Tests ────────────────────────────────────────────────────────────

test "CSV batch and 1-byte streaming equivalence with BOM, quotes, and headers" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const input = "\xEF\xBB\xBFname,note\r\n\"alice\",\"hello, \"\"world\"\"\nline2\"\r\nbob,plain";
    const batch = parseSlice(ctx, input, .{ .headers_mode = .first_row });
    try std.testing.expect(c.isException(batch) == 0);
    defer c.freeValue(ctx, batch);

    // 1-byte streaming must match batch output
    var sp = StreamParser.init(.{ .headers_mode = .first_row });
    defer sp.deinit();
    const streamed = c.newArray(ctx);
    defer c.freeValue(ctx, streamed);
    var idx: u32 = 0;
    for (0..input.len) |i| {
        try sp.pushChunk(ctx, input[i .. i + 1], streamed, &idx);
    }
    try sp.finish(ctx, streamed, &idx);
    try std.testing.expectEqual(@as(u32, 2), idx);

    const r0 = c.getPropertyUint32(ctx, streamed, 0);
    defer c.freeValue(ctx, r0);
    const note_v = c.getPropertyStr(ctx, r0, "note");
    defer c.freeValue(ctx, note_v);
    const ns = c.toCString(ctx, note_v).?;
    defer c.freeCString(ctx, ns);
    try std.testing.expectEqualStrings("hello, \"world\"\nline2", std.mem.span(ns));
}

test "CSV rejects unterminated quote" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    const bad = parseSlice(ctx, "a,\"unterminated", .{});
    try std.testing.expect(c.isException(bad) != 0);
    c.freeValue(ctx, c.getException(ctx));
}

test "QuickJS CSV.parse, CSV.stringify, CSV.Parser, and error paths" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  // 1. Basic & options parsing
        \\  const rows1 = CSV.parse("a,b\n1,2\r\n\n3,4");
        \\  if (rows1.length !== 3 || rows1[1][1] !== '2') return false;
        \\
        \\  const rows2 = CSV.parse("# comment\n a ;\"b;c\"; d \n", {
        \\    delimiter: ';',
        \\    comment: '#',
        \\    trim: true,
        \\    skipEmptyLines: true,
        \\  });
        \\  if (rows2.length !== 1 || rows2[0][0] !== 'a' || rows2[0][1] !== 'b;c' || rows2[0][2] !== 'd') return false;
        \\
        \\  const rowsNoSkip = CSV.parse("a,b\n\nc,d", { skipEmptyLines: false });
        \\  if (rowsNoSkip.length !== 3) return false;
        \\
        \\  // 2. Custom headers & ragged rows
        \\  const objs = CSV.parse("x\n1,2,3\n4", { headers: ['k1', 'k2'] });
        \\  if (objs.length !== 3 || objs[1].k1 !== '1' || objs[1].k2 !== '2' || objs[2].k2 !== undefined) return false;
        \\
        \\  // 3. Uint8Array input & UTF-8 BOM
        \\  const u8 = new Uint8Array([0xEF, 0xBB, 0xBF, 97, 44, 98, 10, 49, 44, 50]);
        \\  const u8rows = CSV.parse(u8, { headers: true });
        \\  if (u8rows.length !== 1 || u8rows[0].a !== '1' || u8rows[0].b !== '2') return false;
        \\
        \\  // 4. Streaming CSV.Parser with split BOM & split quotes
        \\  const p = new CSV.Parser({ headers: true, delimiter: ',' });
        \\  const out = [];
        \\  const chunks = ["\uFEFFh1,h2\r", "\n\"v\"\"", "1\",", "2\n3,", "4"];
        \\  for (const ch of chunks) out.push(...p.push(ch));
        \\  out.push(...p.finish());
        \\  if (out.length !== 2 || out[0].h1 !== 'v"1' || out[0].h2 !== '2' || out[1].h2 !== '4') return false;
        \\
        \\  // Partial BOM (< 3 bytes) and partial BOM followed by regular byte
        \\  const pBom = new CSV.Parser();
        \\  const bomOut = [...pBom.push(new Uint8Array([0xEF, 0xBB])), ...pBom.finish()];
        \\  if (bomOut.length !== 1) return false;
        \\  const pBom2 = new CSV.Parser();
        \\  const bomOut2 = [...pBom2.push(new Uint8Array([0xEF, 0xBB, 0x41, 44, 66])), ...pBom2.finish()];
        \\  if (bomOut2.length !== 1 || bomOut2[0][1] !== 'B') return false;
        \\
        \\  // Custom quote & bare CR line endings
        \\  const sq = CSV.parse("'a,b',c\rd,e\r", { quote: "'" });
        \\  if (sq.length !== 2 || sq[0][0] !== 'a,b' || sq[1][1] !== 'e') return false;
        \\
        \\  // 5. CSV.stringify arrays & objects
        \\  const sArr = CSV.stringify([['a,b', 'c"d', null, 42], ['x\ny', 'z\rz']]);
        \\  if (!sArr.includes('"a,b"') || !sArr.includes('"c""d"') || !sArr.includes('42')) return false;
        \\  const sObj = CSV.stringify([{ k1: 'v1', k2: 'v;2' }, { k1: 'v3', k2: undefined }], {
        \\    headers: true,
        \\    delimiter: ';',
        \\  });
        \\  if (!sObj.startsWith('k1;k2\r\n') || !sObj.includes('"v;2"')) return false;
        \\  const sCustom = CSV.stringify([{ a: 1, b: 2 }], { headers: ['b', 'a'] });
        \\  if (!sCustom.startsWith('b,a\r\n2,1')) return false;
        \\  const sReent = CSV.stringify([[{ toString() { CSV.stringify([[9]]); return 'X'; } }]]);
        \\  if (sReent !== 'X\r\n') return false;
        \\  const pCr = new CSV.Parser();
        \\  const crOut = [...pCr.push('a,b\r'), ...pCr.push('\n1,2'), ...pCr.finish()];
        \\  if (crOut.length !== 2 || crOut[1][0] !== '1') return false;
        \\  const sObjSemi = CSV.stringify([{ a: 1, b: 'x;y', c: null }], { headers: ['b', 'a', 'c'], delimiter: ';' });
        \\  if (!sObjSemi.startsWith('b;a;c\r\n"x;y";1;')) return false;
        \\
        \\  // 6. Error paths
        \\  let errs = 0;
        \\  try { CSV.parse(); } catch (_) { errs++; }
        \\  try { CSV.parse(123); } catch (_) { errs++; }
        \\  try { CSV.parse("a,b", 123); } catch (_) { errs++; }
        \\  try { CSV.parse("a,b", { delimiter: '::' }); } catch (_) { errs++; }
        \\  try { CSV.parse("a,b", { quote: '""' }); } catch (_) { errs++; }
        \\  try { CSV.parse('"a"x,b'); } catch (_) { errs++; }
        \\  try { CSV.stringify(); } catch (_) { errs++; }
        \\  try { CSV.stringify({}); } catch (_) { errs++; }
        \\  try { new CSV.Parser({ delimiter: 'ab' }); } catch (_) { errs++; }
        \\  try { CSV.Parser.prototype.push.call({}, 'a'); } catch (_) { errs++; }
        \\  try { CSV.Parser.prototype.finish.call({}); } catch (_) { errs++; }
        \\  const pBad = new CSV.Parser();
        \\  try { pBad.push(); } catch (_) { errs++; }
        \\  try { pBad.push('"unclosed'); pBad.finish(); } catch (_) { errs++; }
        \\  const pBad2 = new CSV.Parser();
        \\  try { pBad2.push('"a"b'); } catch (_) { errs++; }
        \\  return errs === 14;
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

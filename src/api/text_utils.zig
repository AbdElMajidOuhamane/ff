const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_HTML_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_GLOB_LEN: usize = 4096;
const SCRATCH_RETAIN_MAX: usize = 16 * 1024;
const SIMD_WIDTH: usize = 16;
const Vec16 = @Vector(SIMD_WIDTH, u8);

threadlocal var tls_html_scratch: std.ArrayList(u8) = .empty;

fn acquireScratch() *std.ArrayList(u8) {
    tls_html_scratch.clearRetainingCapacity();
    return &tls_html_scratch;
}

fn releaseScratch(buf: *std.ArrayList(u8)) void {
    assert(buf == &tls_html_scratch);
    if (buf.capacity > SCRATCH_RETAIN_MAX) {
        buf.deinit(gpa);
        buf.* = .empty;
    } else {
        buf.clearRetainingCapacity();
    }
}

/// SIMD-accelerated HTML escaping (`&`, `<`, `>`, `"`, `'`).
/// Returns `null` if no characters needed escaping (caller can zero-copy return input).
pub fn escapeHtmlSlice(alloc: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !bool {
    assert(input.len <= MAX_HTML_BYTES);

    const v_amp: Vec16 = @splat('&');
    const v_lt: Vec16 = @splat('<');
    const v_gt: Vec16 = @splat('>');
    const v_quot: Vec16 = @splat('"');
    const v_apos: Vec16 = @splat('\'');

    var i: usize = 0;
    var dirty = false;

    while (i + SIMD_WIDTH <= input.len) {
        const chunk: Vec16 = input[i..][0..SIMD_WIDTH].*;
        const mask_vec = (chunk == v_amp) | (chunk == v_lt) | (chunk == v_gt) | (chunk == v_quot) | (chunk == v_apos);
        const mask: u16 = @bitCast(mask_vec);
        if (mask == 0) {
            if (dirty) try out.appendSlice(alloc, input[i .. i + SIMD_WIDTH]);
            i += SIMD_WIDTH;
            continue;
        }
        const safe_len: usize = @ctz(mask);
        if (!dirty) {
            dirty = true;
            try out.ensureTotalCapacity(alloc, input.len + 16);
            try out.appendSlice(alloc, input[0 .. i + safe_len]);
        } else if (safe_len > 0) {
            try out.appendSlice(alloc, input[i .. i + safe_len]);
        }
        i += safe_len;
        try appendHtmlEscape(alloc, out, input[i]);
        i += 1;
    }

    var plain_start = i;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            '&', '<', '>', '"', '\'' => {
                if (!dirty) {
                    dirty = true;
                    try out.ensureTotalCapacity(alloc, input.len + 8);
                    try out.appendSlice(alloc, input[0..i]);
                } else if (i > plain_start) {
                    try out.appendSlice(alloc, input[plain_start..i]);
                }
                try appendHtmlEscape(alloc, out, input[i]);
                plain_start = i + 1;
            },
            else => {},
        }
    }
    if (dirty and input.len > plain_start) {
        try out.appendSlice(alloc, input[plain_start..input.len]);
    }
    return dirty;
}

fn appendHtmlEscape(alloc: std.mem.Allocator, out: *std.ArrayList(u8), ch: u8) !void {
    switch (ch) {
        '&' => try out.appendSlice(alloc, "&amp;"),
        '<' => try out.appendSlice(alloc, "&lt;"),
        '>' => try out.appendSlice(alloc, "&gt;"),
        '"' => try out.appendSlice(alloc, "&quot;"),
        '\'' => try out.appendSlice(alloc, "&#39;"),
        else => unreachable,
    }
}

/// Iterative bounded glob matcher supporting `*`, `**`, `?`, and `[abc]`/`[a-z]`.
/// `*` matches within a single path segment; `**` matches across `/`.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    if (pattern.len > MAX_GLOB_LEN or path.len > MAX_GLOB_LEN) return false;
    return matchGlobInner(pattern, path);
}

fn matchGlobInner(pat: []const u8, str: []const u8) bool {
    // Pure iterative two-checkpoint glob matcher:
    // - `*` checkpoint (`star_pi`/`star_si`) matches any char except `/`
    // - `**` checkpoint (`dstar_pi`/`dstar_si`) matches any char including `/`
    // Zero recursion, zero heap allocation, immune to exponential backtracking.
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    var dstar_pi: ?usize = null;
    var dstar_si: usize = 0;

    while (si < str.len) {
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            var next_pi = pi + 2;
            while (next_pi < pat.len and (pat[next_pi] == '*' or pat[next_pi] == '/')) : (next_pi += 1) {}
            dstar_pi = next_pi;
            dstar_si = si;
            star_pi = null;
            pi = next_pi;
            continue;
        }
        if (pi < pat.len and pat[pi] == '*') {
            pi += 1;
            star_pi = pi;
            star_si = si;
            continue;
        }
        if (pi < pat.len and pat[pi] == '?' and str[si] != '/') {
            pi += 1;
            si += 1;
            continue;
        }
        if (pi < pat.len and pat[pi] == '[') {
            if (matchCharClass(pat[pi..], str[si])) |consumed| {
                if (str[si] != '/') {
                    pi += consumed;
                    si += 1;
                    continue;
                }
            }
        }
        if (pi < pat.len and pat[pi] == str[si]) {
            pi += 1;
            si += 1;
            continue;
        }
        if (star_pi) |sp| {
            if (str[star_si] != '/') {
                star_si += 1;
                si = star_si;
                pi = sp;
                continue;
            }
            star_pi = null;
        }
        if (dstar_pi) |dp| {
            dstar_si += 1;
            si = dstar_si;
            pi = dp;
            continue;
        }
        return false;
    }

    while (pi < pat.len and (pat[pi] == '*' or (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '/'))) {
        pi += 1;
    }
    return pi == pat.len;
}

fn matchCharClass(pat: []const u8, ch: u8) ?usize {
    assert(pat.len > 0);
    assert(pat[0] == '[');
    var i: usize = 1;
    if (i >= pat.len) return null;
    const negate = (pat[i] == '!' or pat[i] == '^');
    if (negate) i += 1;

    var matched = false;
    while (i < pat.len and pat[i] != ']') : (i += 1) {
        if (i + 2 < pat.len and pat[i + 1] == '-' and pat[i + 2] != ']') {
            if (ch >= pat[i] and ch <= pat[i + 2]) matched = true;
            i += 2;
        } else if (pat[i] == ch) {
            matched = true;
        }
    }
    if (i >= pat.len or pat[i] != ']') return null;
    if (negate) matched = !matched;
    return if (matched) i + 1 else null;
}

// ── JS Callback (`escapeHtml`) ──────────────────────────────────────────────

fn escapeHtmlCallback(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.newStringLen(ctx, "", 0);
    var slen: usize = 0;
    const cstr = c.toCStringLen(ctx, &slen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, cstr);
    const input = cstr[0..slen];
    if (input.len == 0) return c.newStringLen(ctx, "", 0);
    if (input.len > MAX_HTML_BYTES) return c.throwRangeError(ctx, "escapeHtml input exceeds 64 MiB");

    const scratch = acquireScratch();
    defer releaseScratch(scratch);
    const changed = escapeHtmlSlice(gpa, scratch, input) catch return c.throwOutOfMemory(ctx);
    if (!changed) {
        if (c.isString(argv[0]) != 0) return c.dupValue(ctx, argv[0]);
        return c.newStringLen(ctx, input.ptr, input.len);
    }
    return c.newStringLen(ctx, scratch.items.ptr, scratch.items.len);
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const fn_val = c.newCFunction(ctx, escapeHtmlCallback, "escapeHtml", 1);
    _ = c.definePropertyValueStr(ctx, global, "escapeHtml", fn_val, c.PROP_C_W_E);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "text_utils: SIMD escapeHtml and glob matching" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    const clean = "abcdefghijklmnopqrstuvwxyz0123456789_clean_string";
    try std.testing.expect(!(try escapeHtmlSlice(std.testing.allocator, &out, clean)));

    out.clearRetainingCapacity();
    const dirty = "0123456789abcdef<script>alert(\"x\" & 'y')</script>";
    try std.testing.expect(try escapeHtmlSlice(std.testing.allocator, &out, dirty));
    try std.testing.expectEqualStrings(
        "0123456789abcdef&lt;script&gt;alert(&quot;x&quot; &amp; &#39;y&#39;)&lt;/script&gt;",
        out.items,
    );

    try std.testing.expect(matchGlob("*.zig", "main.zig"));
    try std.testing.expect(!matchGlob("*.zig", "src/main.zig"));
    try std.testing.expect(matchGlob("src/**/*.zig", "src/api/json_native.zig"));
    try std.testing.expect(matchGlob("src/[ab]?.zig", "src/a1.zig"));
    try std.testing.expect(!matchGlob("src/[ab]?.zig", "src/c1.zig"));
}

test "text_utils: SIMD escapeHtml boundaries and glob edge cases" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    for ([_]usize{ 15, 16, 17, 32, 33 }) |n| {
        var buf: [64]u8 = undefined;
        @memset(buf[0..n], 'a');
        buf[n] = '&';
        out.clearRetainingCapacity();
        try std.testing.expect(try escapeHtmlSlice(std.testing.allocator, &out, buf[0 .. n + 1]));
        try std.testing.expectEqual(n + 5, out.items.len);
        try std.testing.expect(std.mem.endsWith(u8, out.items, "&amp;"));
    }

    try std.testing.expect(matchGlob("", ""));
    try std.testing.expect(!matchGlob("", "a"));
    try std.testing.expect(matchGlob("**", "a/b/c"));
    try std.testing.expect(matchGlob("a/**/b", "a/b"));
    try std.testing.expect(matchGlob("a/**/b", "a/x/y/b"));
    try std.testing.expect(matchGlob("[!a-z]", "5"));
    try std.testing.expect(!matchGlob("[!a-z]", "m"));
    try std.testing.expect(!matchGlob("a?b", "a/b"));
    try std.testing.expect(!matchGlob("[unclosed", "u"));
    try std.testing.expect(!matchGlob("**/**/**/**/**/**/**/**/x", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(matchGlob("**/**/**/x", "a/b/c/d/e/f/g/x"));

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\`${escapeHtml()}:${escapeHtml('')}:${escapeHtml('plain')}:${escapeHtml('<a href="x">&\'</a>')}:${escapeHtml(123)}:${escapeHtml('x'.repeat(40) + '&').length}`;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings(
        "::plain:&lt;a href=&quot;x&quot;&gt;&amp;&#39;&lt;/a&gt;:123:45",
        std.mem.span(s),
    );
    const big_js = "escapeHtml('a<'.repeat(10000)).length";
    const bres = c.eval(ctx, big_js.ptr, big_js.len, "<big_esc>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, bres);
    try std.testing.expectEqual(@as(i32, 50000), bres.u.int32);
}

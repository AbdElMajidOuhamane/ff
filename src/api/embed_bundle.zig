const std = @import("std");
const assert = std.debug.assert;

// ── TigerStyle Compile-Time Limits ───────────────────────────────────────

pub const BUNDLE_MAGIC: [8]u8 = "FFEMB001".*;
pub const BUNDLE_VERSION: u32 = 1;
pub const BUNDLE_HEADER_SIZE: usize = 24;
pub const ENTRY_META_SIZE: usize = 24;

pub const TRAILER_V1_MAGIC: [8]u8 = "FFSTANDA".*;
pub const TRAILER_V2_MAGIC: [8]u8 = "FFSTNDA2".*;
pub const TRAILER_V1_SIZE: usize = 24;
pub const TRAILER_V2_SIZE: usize = 32;

pub const MAX_EMBED_FILES: u32 = 4096;
pub const MAX_EMBED_PATH_BYTES: u32 = 512;
pub const MAX_EMBED_FILE_BYTES: u32 = 16 * 1024 * 1024; // 16 MiB
pub const MAX_EMBED_TOTAL_BYTES: u32 = 64 * 1024 * 1024; // 64 MiB
pub const MAX_EMBED_ROOTS: u32 = 32;

comptime {
    assert(BUNDLE_HEADER_SIZE == 24);
    assert(ENTRY_META_SIZE == 24);
    assert(TRAILER_V1_SIZE == 24);
    assert(TRAILER_V2_SIZE == 32);
    assert(MAX_EMBED_FILES > 0);
    assert(MAX_EMBED_PATH_BYTES > 0);
    assert(MAX_EMBED_PATH_BYTES <= 4096);
    assert(MAX_EMBED_FILE_BYTES <= MAX_EMBED_TOTAL_BYTES);
    assert(MAX_EMBED_ROOTS > 0);
}

// ── Path Normalization & MIME Detection ──────────────────────────────────

pub fn normalizeAssetPath(raw: []const u8, out_buf: []u8) ![]const u8 {
    if (raw.len == 0) return error.InvalidPath;
    if (out_buf.len < MAX_EMBED_PATH_BYTES) return error.BufferTooSmall;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidPath;

    var len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        while (i < raw.len and (raw[i] == '/' or raw[i] == '\\')) : (i += 1) {}
        if (i >= raw.len) break;
        const seg_start = i;
        while (i < raw.len and raw[i] != '/' and raw[i] != '\\') : (i += 1) {}
        const seg = raw[seg_start..i];
        if (std.mem.eql(u8, seg, "..")) return error.InvalidPath;
        if (std.mem.eql(u8, seg, ".")) {
            if (len == 0) continue;
            return error.InvalidPath;
        }
        if (len > 0) {
            if (len + 1 > MAX_EMBED_PATH_BYTES) return error.PathTooLong;
            out_buf[len] = '/';
            len += 1;
        }
        if (len + seg.len > MAX_EMBED_PATH_BYTES) return error.PathTooLong;
        @memcpy(out_buf[len..][0..seg.len], seg);
        len += seg.len;
    }

    if (len == 0) return error.InvalidPath;
    assert(len <= MAX_EMBED_PATH_BYTES);
    return out_buf[0..len];
}

pub fn mimeTypeForPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
    if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".sql")) return "application/sql; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".xml")) return "application/xml; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".woff2")) return "font/woff2";
    if (std.ascii.eqlIgnoreCase(ext, ".woff")) return "font/woff";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    return "application/octet-stream";
}

// ── Binary Structures (Little-Endian) ────────────────────────────────────

pub const EntryMeta = struct {
    path_off: u32,
    path_len: u32,
    data_off: u32,
    data_len: u32,
    data_crc: u32,
    flags: u32 = 0,

    comptime {
        assert(@sizeOf(EntryMeta) == ENTRY_META_SIZE);
    }

    fn encode(self: EntryMeta, out: *[ENTRY_META_SIZE]u8) void {
        std.mem.writeInt(u32, out[0..4], self.path_off, .little);
        std.mem.writeInt(u32, out[4..8], self.path_len, .little);
        std.mem.writeInt(u32, out[8..12], self.data_off, .little);
        std.mem.writeInt(u32, out[12..16], self.data_len, .little);
        std.mem.writeInt(u32, out[16..20], self.data_crc, .little);
        std.mem.writeInt(u32, out[20..24], self.flags, .little);
    }

    fn decode(raw: *const [ENTRY_META_SIZE]u8) EntryMeta {
        return .{
            .path_off = std.mem.readInt(u32, raw[0..4], .little),
            .path_len = std.mem.readInt(u32, raw[4..8], .little),
            .data_off = std.mem.readInt(u32, raw[8..12], .little),
            .data_len = std.mem.readInt(u32, raw[12..16], .little),
            .data_crc = std.mem.readInt(u32, raw[16..20], .little),
            .flags = std.mem.readInt(u32, raw[20..24], .little),
        };
    }
};

pub const InputAsset = struct {
    path: []const u8,
    data: []const u8,
};

pub const AssetView = struct {
    path: []const u8,
    data: []const u8,
    crc32: u32,
};

// ── Encoder ──────────────────────────────────────────────────────────────

pub fn encode(allocator: std.mem.Allocator, inputs: []const InputAsset) ![]u8 {
    if (inputs.len > MAX_EMBED_FILES) return error.TooManyFiles;

    const NormItem = struct {
        norm_path: []u8,
        data: []const u8,
    };

    var items = try allocator.alloc(NormItem, inputs.len);
    var init_count: usize = 0;
    defer {
        for (items[0..init_count]) |it| allocator.free(it.norm_path);
        allocator.free(items);
    }

    var path_buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
    var payload_bytes: u64 = 0;
    for (inputs, 0..) |inp, i| {
        if (inp.data.len > MAX_EMBED_FILE_BYTES) return error.FileTooLarge;
        const norm = try normalizeAssetPath(inp.path, &path_buf);
        const duped = try allocator.dupe(u8, norm);
        items[i] = .{ .norm_path = duped, .data = inp.data };
        init_count += 1;
        payload_bytes += norm.len + inp.data.len;
    }

    const index_bytes = @as(u64, inputs.len) * ENTRY_META_SIZE;
    const total_u64 = BUNDLE_HEADER_SIZE + index_bytes + payload_bytes;
    if (total_u64 > MAX_EMBED_TOTAL_BYTES) return error.BundleTooLarge;

    const SortCtx = struct {
        fn lessThan(_: void, a: NormItem, b: NormItem) bool {
            return std.mem.order(u8, a.norm_path, b.norm_path) == .lt;
        }
    };
    std.mem.sort(NormItem, items, {}, SortCtx.lessThan);

    // Reject duplicate normalized paths.
    if (items.len > 1) {
        for (items[0 .. items.len - 1], items[1..]) |a, b| {
            if (std.mem.eql(u8, a.norm_path, b.norm_path)) return error.DuplicatePath;
        }
    }

    const out = try allocator.alloc(u8, @intCast(total_u64));
    errdefer allocator.free(out);

    // Write header prefix (0..16), reserving 16..24 for checksum + reserved.
    @memcpy(out[0..8], &BUNDLE_MAGIC);
    std.mem.writeInt(u32, out[8..12], BUNDLE_VERSION, .little);
    std.mem.writeInt(u32, out[12..16], @intCast(items.len), .little);
    std.mem.writeInt(u32, out[16..20], 0, .little);
    std.mem.writeInt(u32, out[20..24], 0, .little);

    var cur_off: usize = BUNDLE_HEADER_SIZE + @as(usize, @intCast(index_bytes));
    for (items, 0..) |it, i| {
        const path_off: u32 = @intCast(cur_off);
        @memcpy(out[cur_off..][0..it.norm_path.len], it.norm_path);
        cur_off += it.norm_path.len;

        const data_off: u32 = @intCast(cur_off);
        if (it.data.len > 0) {
            @memcpy(out[cur_off..][0..it.data.len], it.data);
            cur_off += it.data.len;
        }

        const meta = EntryMeta{
            .path_off = path_off,
            .path_len = @intCast(it.norm_path.len),
            .data_off = data_off,
            .data_len = @intCast(it.data.len),
            .data_crc = std.hash.Crc32.hash(it.data),
            .flags = 0,
        };
        const meta_off = BUNDLE_HEADER_SIZE + i * ENTRY_META_SIZE;
        meta.encode(out[meta_off..][0..ENTRY_META_SIZE]);
    }
    assert(cur_off == out.len);

    // Overall bundle checksum covers header[0..16] + index + payload.
    var hasher = std.hash.Crc32.init();
    hasher.update(out[0..16]);
    hasher.update(out[BUNDLE_HEADER_SIZE..]);
    std.mem.writeInt(u32, out[16..20], hasher.final(), .little);

    return out;
}

// ── Zero-Copy Bundle Reader ──────────────────────────────────────────────

pub const EmbedBundle = struct {
    allocator: std.mem.Allocator,
    raw: []u8,
    entries: []EntryMeta,

    pub fn parseCopy(allocator: std.mem.Allocator, bytes: []const u8) !EmbedBundle {
        const owned = try allocator.dupe(u8, bytes);
        errdefer allocator.free(owned);
        return try parseOwned(allocator, owned);
    }

    pub fn parseOwned(allocator: std.mem.Allocator, raw: []u8) !EmbedBundle {
        if (raw.len < BUNDLE_HEADER_SIZE or raw.len > MAX_EMBED_TOTAL_BYTES) return error.CorruptBundle;
        if (!std.mem.eql(u8, raw[0..8], &BUNDLE_MAGIC)) return error.CorruptBundle;

        const version = std.mem.readInt(u32, raw[8..12], .little);
        if (version != BUNDLE_VERSION) return error.CorruptBundle;

        const file_count = std.mem.readInt(u32, raw[12..16], .little);
        if (file_count > MAX_EMBED_FILES) return error.CorruptBundle;

        const expected_crc = std.mem.readInt(u32, raw[16..20], .little);
        const index_end = BUNDLE_HEADER_SIZE + @as(usize, file_count) * ENTRY_META_SIZE;
        if (index_end > raw.len) return error.CorruptBundle;

        var hasher = std.hash.Crc32.init();
        hasher.update(raw[0..16]);
        hasher.update(raw[BUNDLE_HEADER_SIZE..]);
        if (hasher.final() != expected_crc) return error.CorruptBundle;

        const entries = try allocator.alloc(EntryMeta, file_count);
        errdefer allocator.free(entries);

        var prev_path: ?[]const u8 = null;
        var norm_buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
        for (0..file_count) |i| {
            const off = BUNDLE_HEADER_SIZE + i * ENTRY_META_SIZE;
            const meta = EntryMeta.decode(raw[off..][0..ENTRY_META_SIZE]);
            if (meta.path_len == 0 or meta.path_len > MAX_EMBED_PATH_BYTES) return error.CorruptBundle;
            if (meta.data_len > MAX_EMBED_FILE_BYTES) return error.CorruptBundle;
            const p_end = std.math.add(usize, meta.path_off, meta.path_len) catch return error.CorruptBundle;
            const d_end = std.math.add(usize, meta.data_off, meta.data_len) catch return error.CorruptBundle;
            if (meta.path_off < index_end or p_end > raw.len) return error.CorruptBundle;
            if (meta.data_off < index_end or d_end > raw.len) return error.CorruptBundle;

            const path = raw[meta.path_off..p_end];
            const norm = normalizeAssetPath(path, &norm_buf) catch return error.CorruptBundle;
            if (!std.mem.eql(u8, path, norm)) return error.CorruptBundle;

            if (prev_path) |pp| {
                if (std.mem.order(u8, pp, path) != .lt) return error.CorruptBundle;
            }
            prev_path = path;

            const data = raw[meta.data_off..d_end];
            if (std.hash.Crc32.hash(data) != meta.data_crc) return error.CorruptBundle;

            entries[i] = meta;
        }

        return .{
            .allocator = allocator,
            .raw = raw,
            .entries = entries,
        };
    }

    pub fn deinit(self: *EmbedBundle) void {
        self.allocator.free(self.entries);
        self.allocator.free(self.raw);
    }

    pub fn count(self: *const EmbedBundle) usize {
        return self.entries.len;
    }

    fn entryPath(self: *const EmbedBundle, meta: EntryMeta) []const u8 {
        return self.raw[meta.path_off..][0..meta.path_len];
    }

    fn entryData(self: *const EmbedBundle, meta: EntryMeta) []const u8 {
        return self.raw[meta.data_off..][0..meta.data_len];
    }

    pub fn get(self: *const EmbedBundle, raw_path: []const u8) ?AssetView {
        var norm_buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
        const norm = normalizeAssetPath(raw_path, &norm_buf) catch return null;

        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const meta = self.entries[mid];
            const p = self.entryPath(meta);
            switch (std.mem.order(u8, norm, p)) {
                .lt => hi = mid,
                .gt => lo = mid + 1,
                .eq => return .{
                    .path = p,
                    .data = self.entryData(meta),
                    .crc32 = meta.data_crc,
                },
            }
        }
        return null;
    }

    pub fn list(self: *const EmbedBundle, allocator: std.mem.Allocator, prefix: ?[]const u8) ![][]const u8 {
        var norm_pfx: ?[]const u8 = null;
        var pfx_buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
        if (prefix) |p| {
            if (p.len > 0) {
                norm_pfx = normalizeAssetPath(p, &pfx_buf) catch return try allocator.alloc([]const u8, 0);
            }
        }

        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.entries) |meta| {
            const ep = self.entryPath(meta);
            if (norm_pfx) |pfx| {
                if (!std.mem.startsWith(u8, ep, pfx)) continue;
            }
            try out.append(allocator, ep);
        }
        return try out.toOwnedSlice(allocator);
    }
};

// ── Unit Tests ───────────────────────────────────────────────────────────

test "embed_bundle: normalizeAssetPath and mimeTypeForPath" {
    var buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
    try std.testing.expectEqualStrings("public/app.js", try normalizeAssetPath("./public//app.js/", &buf));
    try std.testing.expectEqualStrings("a/b/c.html", try normalizeAssetPath("/a\\b/c.html", &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("", &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("../secret", &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("a/../b", &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("a/./b", &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("a\x00b", &buf));

    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeTypeForPath("index.html"));
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", mimeTypeForPath("app.js"));
    try std.testing.expectEqualStrings("application/octet-stream", mimeTypeForPath("data.bin"));
}

test "embed_bundle: encode, parse, get, list, and corruption detection" {
    const raw = try encode(std.testing.allocator, &.{
        .{ .path = "z/last.txt", .data = "last" },
        .{ .path = "./public/index.html", .data = "<h1>hi</h1>" },
        .{ .path = "public/bin.dat", .data = &.{ 0, 1, 2, 255 } },
    });
    defer std.testing.allocator.free(raw);

    var bundle = try EmbedBundle.parseCopy(std.testing.allocator, raw);
    defer bundle.deinit();

    try std.testing.expectEqual(@as(usize, 3), bundle.count());
    const idx = bundle.get("/public/index.html").?;
    try std.testing.expectEqualStrings("<h1>hi</h1>", idx.data);
    try std.testing.expectEqualStrings("public/index.html", idx.path);

    const bin = bundle.get("public/bin.dat").?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, bin.data);
    try std.testing.expect(bundle.get("missing.txt") == null);

    const listed = try bundle.list(std.testing.allocator, "public/");
    defer std.testing.allocator.free(listed);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqualStrings("public/bin.dat", listed[0]);
    try std.testing.expectEqualStrings("public/index.html", listed[1]);

    // Duplicate path must fail encode.
    try std.testing.expectError(error.DuplicatePath, encode(std.testing.allocator, &.{
        .{ .path = "a.txt", .data = "1" },
        .{ .path = "./a.txt", .data = "2" },
    }));

    // Bit flip in payload must fail parseCopy with CorruptBundle.
    var bad = try std.testing.allocator.dupe(u8, raw);
    defer std.testing.allocator.free(bad);
    bad[bad.len - 1] ^= 0xff;
    try std.testing.expectError(error.CorruptBundle, EmbedBundle.parseCopy(std.testing.allocator, bad));
}

test "embed_bundle: all MIME types, path bounds, and corrupt header branches" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeTypeForPath("a.htm"));
    try std.testing.expectEqualStrings("text/css; charset=utf-8", mimeTypeForPath("a.css"));
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", mimeTypeForPath("a.mjs"));
    try std.testing.expectEqualStrings("application/json; charset=utf-8", mimeTypeForPath("a.json"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeTypeForPath("a.svg"));
    try std.testing.expectEqualStrings("image/png", mimeTypeForPath("a.png"));
    try std.testing.expectEqualStrings("image/jpeg", mimeTypeForPath("a.jpg"));
    try std.testing.expectEqualStrings("image/jpeg", mimeTypeForPath("a.jpeg"));
    try std.testing.expectEqualStrings("image/gif", mimeTypeForPath("a.gif"));
    try std.testing.expectEqualStrings("image/webp", mimeTypeForPath("a.webp"));
    try std.testing.expectEqualStrings("image/x-icon", mimeTypeForPath("a.ico"));
    try std.testing.expectEqualStrings("application/wasm", mimeTypeForPath("a.wasm"));
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", mimeTypeForPath("a.txt"));
    try std.testing.expectEqualStrings("application/sql; charset=utf-8", mimeTypeForPath("a.sql"));
    try std.testing.expectEqualStrings("application/xml; charset=utf-8", mimeTypeForPath("a.xml"));
    try std.testing.expectEqualStrings("font/woff2", mimeTypeForPath("a.woff2"));
    try std.testing.expectEqualStrings("font/woff", mimeTypeForPath("a.woff"));
    try std.testing.expectEqualStrings("application/pdf", mimeTypeForPath("a.pdf"));

    var small_buf: [4]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, normalizeAssetPath("a", &small_buf));

    var buf: [MAX_EMBED_PATH_BYTES]u8 = undefined;
    var long_path: [MAX_EMBED_PATH_BYTES + 5]u8 = @splat('a');
    try std.testing.expectError(error.PathTooLong, normalizeAssetPath(&long_path, &buf));
    try std.testing.expectError(error.InvalidPath, normalizeAssetPath("///", &buf));

    // Empty bundle (0 files) + list(null) / list("") / list("../bad").
    const empty_raw = try encode(std.testing.allocator, &.{});
    defer std.testing.allocator.free(empty_raw);
    var empty_b = try EmbedBundle.parseCopy(std.testing.allocator, empty_raw);
    defer empty_b.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_b.count());
    const l_null = try empty_b.list(std.testing.allocator, null);
    defer std.testing.allocator.free(l_null);
    const l_empty = try empty_b.list(std.testing.allocator, "");
    defer std.testing.allocator.free(l_empty);
    const l_bad = try empty_b.list(std.testing.allocator, "../bad");
    defer std.testing.allocator.free(l_bad);
    try std.testing.expectEqual(@as(usize, 0), l_null.len + l_empty.len + l_bad.len);

    // Corrupt header branches.
    try std.testing.expectError(error.CorruptBundle, EmbedBundle.parseCopy(std.testing.allocator, "short"));
    var bad_ver = try std.testing.allocator.dupe(u8, empty_raw);
    defer std.testing.allocator.free(bad_ver);
    std.mem.writeInt(u32, bad_ver[8..12], 99, .little);
    try std.testing.expectError(error.CorruptBundle, EmbedBundle.parseCopy(std.testing.allocator, bad_ver));

    var bad_cnt = try std.testing.allocator.dupe(u8, empty_raw);
    defer std.testing.allocator.free(bad_cnt);
    std.mem.writeInt(u32, bad_cnt[12..16], MAX_EMBED_FILES + 1, .little);
    try std.testing.expectError(error.CorruptBundle, EmbedBundle.parseCopy(std.testing.allocator, bad_cnt));

    // FailingAllocator sweep over encode, parseCopy, and list.
    const entries = [_]InputAsset{.{ .path = "index.html", .data = "<h1>hi</h1>" }};
    const encoded = try encode(std.testing.allocator, &entries);
    defer std.testing.allocator.free(encoded);
    for (0..12) |fail_idx| {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        if (encode(fa.allocator(), &entries)) |b| fa.allocator().free(b) else |_| {}
        var fa2 = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        if (EmbedBundle.parseCopy(fa2.allocator(), encoded)) |b_ok| {
            var b = b_ok;
            defer b.deinit();
            if (b.list(fa2.allocator(), null)) |l| fa2.allocator().free(l) else |_| {}
        } else |_| {}
    }
}

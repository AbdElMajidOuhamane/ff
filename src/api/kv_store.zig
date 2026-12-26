const std = @import("std");
const assert = std.debug.assert;

// ── TigerStyle Compile-Time Limits & Invariants ─────────────────────────
// Explicit bounds on every resource: key, value, batch, list, entry count,
// and WAL record size. Comptime assertions enforce layout and bounds.

pub const MAGIC: [8]u8 = "FFKV0001".*;
pub const FORMAT_VERSION: u32 = 1;
pub const FILE_HEADER_SIZE: usize = 32;
pub const FRAME_HEADER_SIZE: usize = 24;
pub const PUT_META_SIZE: usize = 16;
pub const DELETE_META_SIZE: usize = 4;

pub const MAX_KEY_BYTES: u32 = 1024;
pub const MAX_VALUE_BYTES: u32 = 1 * 1024 * 1024; // 1 MiB
pub const MAX_BATCH_OPS: u32 = 256;
pub const MAX_LIST_LIMIT: u32 = 10_000;
pub const MAX_ENTRIES_DEFAULT: u32 = 65_536;
pub const MAX_ENTRIES_HARD: u32 = 1_048_576;
pub const MAX_RECORD_BYTES: u32 = 4 * 1024 * 1024; // 4 MiB
pub const COMPACT_MIN_DEAD_BYTES: u64 = 64 * 1024;

comptime {
    assert(MAX_KEY_BYTES > 0);
    assert(MAX_KEY_BYTES <= std.math.maxInt(u16));
    assert(MAX_VALUE_BYTES > 0);
    assert(MAX_VALUE_BYTES < MAX_RECORD_BYTES);
    assert(MAX_BATCH_OPS > 0);
    assert(MAX_BATCH_OPS <= std.math.maxInt(u16));
    assert(MAX_LIST_LIMIT > 0);
    assert(MAX_ENTRIES_DEFAULT <= MAX_ENTRIES_HARD);
    assert(FILE_HEADER_SIZE == 32);
    assert(FRAME_HEADER_SIZE == 24);
}

pub const SyncMode = enum(u8) {
    full = 0,
    none = 1,
};

pub const ValueTag = enum(u8) {
    bytes = 0,
    string = 1,
    json = 2,
    int64 = 3,

    fn fromU8(raw: u8) ?ValueTag {
        return switch (raw) {
            0 => .bytes,
            1 => .string,
            2 => .json,
            3 => .int64,
            else => null,
        };
    }
};

pub const FrameKind = enum(u8) {
    put = 1,
    delete = 2,
    batch = 3,
    clear = 4,

    fn fromU8(raw: u8) ?FrameKind {
        return switch (raw) {
            1 => .put,
            2 => .delete,
            3 => .batch,
            4 => .clear,
            else => null,
        };
    }
};

// Fixed-size 32-byte on-disk file header (little-endian).
const FileHeader = struct {
    magic: [8]u8 = MAGIC,
    version: u32 = FORMAT_VERSION,
    flags: u32 = 0,
    reserved: u64 = 0,
    checksum: u32 = 0,
    _pad: u32 = 0,

    comptime {
        assert(@sizeOf(FileHeader) == FILE_HEADER_SIZE);
    }

    fn encode(self: FileHeader, out: *[FILE_HEADER_SIZE]u8) void {
        @memcpy(out[0..8], &self.magic);
        std.mem.writeInt(u32, out[8..12], self.version, .little);
        std.mem.writeInt(u32, out[12..16], self.flags, .little);
        std.mem.writeInt(u64, out[16..24], self.reserved, .little);
        const crc = std.hash.Crc32.hash(out[0..24]);
        std.mem.writeInt(u32, out[24..28], crc, .little);
        std.mem.writeInt(u32, out[28..32], 0, .little);
    }

    fn decode(raw: *const [FILE_HEADER_SIZE]u8) !FileHeader {
        if (!std.mem.eql(u8, raw[0..8], &MAGIC)) return error.CorruptHeader;
        const version = std.mem.readInt(u32, raw[8..12], .little);
        if (version != FORMAT_VERSION) return error.CorruptHeader;
        const flags = std.mem.readInt(u32, raw[12..16], .little);
        const reserved = std.mem.readInt(u64, raw[16..24], .little);
        const expected_crc = std.mem.readInt(u32, raw[24..28], .little);
        const actual_crc = std.hash.Crc32.hash(raw[0..24]);
        if (expected_crc != actual_crc) return error.CorruptHeader;
        return .{
            .magic = raw[0..8].*,
            .version = version,
            .flags = flags,
            .reserved = reserved,
            .checksum = expected_crc,
            ._pad = 0,
        };
    }
};

// Fixed-size 24-byte WAL frame header (little-endian).
const FrameHeader = struct {
    checksum: u32,
    payload_len: u32,
    version: u64,
    kind: u8,
    _pad0: u8 = 0,
    op_count: u16,
    reserved: u32 = 0,

    comptime {
        assert(@sizeOf(FrameHeader) == FRAME_HEADER_SIZE);
    }

    fn encode(self: FrameHeader, payload: []const u8, out: *[FRAME_HEADER_SIZE]u8) void {
        assert(payload.len <= MAX_RECORD_BYTES);
        std.mem.writeInt(u32, out[4..8], self.payload_len, .little);
        std.mem.writeInt(u64, out[8..16], self.version, .little);
        out[16] = self.kind;
        out[17] = 0;
        std.mem.writeInt(u16, out[18..20], self.op_count, .little);
        std.mem.writeInt(u32, out[20..24], self.reserved, .little);

        var hasher = std.hash.Crc32.init();
        hasher.update(out[4..24]);
        hasher.update(payload);
        const crc = hasher.final();
        std.mem.writeInt(u32, out[0..4], crc, .little);
    }

    fn decodeHeader(raw: *const [FRAME_HEADER_SIZE]u8) ?FrameHeader {
        const checksum = std.mem.readInt(u32, raw[0..4], .little);
        const payload_len = std.mem.readInt(u32, raw[4..8], .little);
        const version = std.mem.readInt(u64, raw[8..16], .little);
        const kind = raw[16];
        const op_count = std.mem.readInt(u16, raw[18..20], .little);
        const reserved = std.mem.readInt(u32, raw[20..24], .little);
        if (payload_len > MAX_RECORD_BYTES) return null;
        if (FrameKind.fromU8(kind) == null) return null;
        return .{
            .checksum = checksum,
            .payload_len = payload_len,
            .version = version,
            .kind = kind,
            ._pad0 = 0,
            .op_count = op_count,
            .reserved = reserved,
        };
    }

    fn verifyPayload(raw_hdr: *const [FRAME_HEADER_SIZE]u8, expected_crc: u32, payload: []const u8) bool {
        var hasher = std.hash.Crc32.init();
        hasher.update(raw_hdr[4..24]);
        hasher.update(payload);
        return hasher.final() == expected_crc;
    }
};

// ── Data-Oriented In-Memory Slot ─────────────────────────────────────────
// 32-byte dense slot. Keys and values live in a single contiguous `data_buf`
// so `index` stores `u32` slot indices instead of heap pointers or slices.
pub const EntrySlot = struct {
    key_off: u32,
    val_off: u32,
    val_len: u32,
    key_len: u16,
    value_tag: ValueTag,
    alive: bool,
    version: u64,
    expires_at_ms: i64, // 0 = no expiry

    comptime {
        assert(@sizeOf(EntrySlot) == 32);
    }
};

const SlotContext = struct {
    entries: *const std.ArrayListUnmanaged(EntrySlot),
    data_buf: *const std.ArrayListUnmanaged(u8),

    pub fn hash(ctx: @This(), slot_idx: u32) u64 {
        const s = ctx.entries.items[slot_idx];
        assert(s.alive);
        const key = ctx.data_buf.items[s.key_off..][0..s.key_len];
        return std.hash.Wyhash.hash(0, key);
    }

    pub fn eql(ctx: @This(), a_idx: u32, b_idx: u32) bool {
        if (a_idx == b_idx) return true;
        const sa = ctx.entries.items[a_idx];
        const sb = ctx.entries.items[b_idx];
        const ka = ctx.data_buf.items[sa.key_off..][0..sa.key_len];
        const kb = ctx.data_buf.items[sb.key_off..][0..sb.key_len];
        return std.mem.eql(u8, ka, kb);
    }
};

const KeyLookupContext = struct {
    entries: *const std.ArrayListUnmanaged(EntrySlot),
    data_buf: *const std.ArrayListUnmanaged(u8),

    pub fn hash(_: @This(), key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }

    pub fn eql(ctx: @This(), key: []const u8, slot_idx: u32) bool {
        const s = ctx.entries.items[slot_idx];
        assert(s.alive);
        const slot_key = ctx.data_buf.items[s.key_off..][0..s.key_len];
        return std.mem.eql(u8, key, slot_key);
    }
};

// ── Public API Types ─────────────────────────────────────────────────────

pub const OpenOptions = struct {
    max_entries: u32 = MAX_ENTRIES_DEFAULT,
    sync_mode: SyncMode = .full,
    auto_compact: bool = true,
};

pub const EntryView = struct {
    key: []const u8,
    value: []const u8,
    tag: ValueTag,
    version: u64,
    expires_at_ms: i64,
};

pub const ListOptions = struct {
    prefix: ?[]const u8 = null,
    start: ?[]const u8 = null,
    end: ?[]const u8 = null,
    limit: u32 = 1000,
    reverse: bool = false,
};

pub const ListItem = struct {
    key: []u8,
    value: []u8,
    tag: ValueTag,
    version: u64,
    expires_at_ms: i64,
};

pub const BatchOp = union(enum) {
    check: struct {
        key: []const u8,
        expected_version: u64, // 0 => must not exist (or must be expired)
    },
    set: struct {
        key: []const u8,
        value: []const u8,
        tag: ValueTag,
        ttl_ms: i64 = 0, // 0 => no expiry
    },
    delete: struct {
        key: []const u8,
    },
    incr: struct {
        key: []const u8,
        delta: i64,
        ttl_ms: i64 = 0,
    },
};

pub const BatchResult = struct {
    ok: bool,
    version: u64,
};

pub const CompactStats = struct {
    live_entries: u32,
    bytes_before: u64,
    bytes_after: u64,
};

pub const StoreStats = struct {
    entries: u32,
    live_bytes: u64,
    total_bytes: u64,
    dead_bytes: u64,
    version: u64,
    closed: bool,
};

// ── Pluggable Storage Backends ───────────────────────────────────────────

pub const SimDisk = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) SimDisk {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SimDisk) void {
        self.data.deinit(self.allocator);
    }

    pub fn len(self: *const SimDisk) u64 {
        return self.data.items.len;
    }

    pub fn bytes(self: *const SimDisk) []const u8 {
        return self.data.items;
    }

    pub fn append(self: *SimDisk, chunk: []const u8) !void {
        try self.data.appendSlice(self.allocator, chunk);
    }

    pub fn truncate(self: *SimDisk, new_len: u64) void {
        if (new_len < self.data.items.len) {
            self.data.items.len = @intCast(new_len);
        }
    }

    pub fn replaceAll(self: *SimDisk, new_bytes: []const u8) !void {
        self.data.clearRetainingCapacity();
        try self.data.appendSlice(self.allocator, new_bytes);
    }

    pub fn corruptByte(self: *SimDisk, offset: usize, xor_mask: u8) void {
        if (offset < self.data.items.len) {
            self.data.items[offset] ^= xor_mask;
        }
    }

    pub fn truncateTail(self: *SimDisk, cut_bytes: usize) void {
        if (cut_bytes >= self.data.items.len) {
            self.data.items.len = 0;
        } else {
            self.data.items.len -= cut_bytes;
        }
    }
};

const safe_open = @import("../security/safe_open.zig");
const perm = @import("../security/permissions.zig");

const FileBackend = struct {
    dir_fd: std.posix.fd_t,
    fd: std.posix.fd_t,
    leaf_z: [:0]u8,
    tmp_leaf_z: [:0]u8,

    fn open(allocator: std.mem.Allocator, path: []const u8) !FileBackend {
        var canon_buf: [perm.max_path]u8 = undefined;
        const canon = perm.canonicalizeInput(path, &canon_buf) catch return error.OpenFailed;
        return openCanon(allocator, canon);
    }

    /// Open a pre-canonicalized absolute path without re-resolving symlinks.
    fn openCanon(allocator: std.mem.Allocator, canon: []const u8) !FileBackend {
        if (canon.len == 0 or canon[0] != '/') return error.InvalidPath;
        var parent = safe_open.openParentDirPinned(canon) catch return error.OpenFailed;
        errdefer parent.close();

        const leaf = parent.leaf();
        if (leaf.len + 4 > safe_open.MAX_COMPONENT_LEN) return error.NameTooLong;

        const leaf_z = try allocator.allocSentinel(u8, leaf.len, 0);
        errdefer allocator.free(leaf_z);
        @memcpy(leaf_z, leaf);

        const tmp_leaf_z = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp", .{leaf}, 0);
        errdefer allocator.free(tmp_leaf_z);

        const fd = try openatRetry(parent.dir_fd, leaf_z.ptr, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
        return .{
            .dir_fd = parent.dir_fd,
            .fd = fd,
            .leaf_z = leaf_z,
            .tmp_leaf_z = tmp_leaf_z,
        };
    }

    fn closeAndFree(self: *FileBackend, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.dir_fd >= 0) {
            _ = std.c.close(self.dir_fd);
            self.dir_fd = -1;
        }
        allocator.free(self.leaf_z);
        allocator.free(self.tmp_leaf_z);
    }

    fn fileSize(self: *const FileBackend) !u64 {
        const off = std.c.lseek(self.fd, 0, std.c.SEEK.END);
        if (off < 0) return error.IoFailed;
        return @intCast(off);
    }

    fn readAll(self: *const FileBackend, allocator: std.mem.Allocator) ![]u8 {
        const size = try self.fileSize();
        if (size == 0) return try allocator.alloc(u8, 0);
        const buf = try allocator.alloc(u8, @intCast(size));
        errdefer allocator.free(buf);
        var done: usize = 0;
        while (done < buf.len) {
            const rc = std.c.pread(self.fd, buf[done..].ptr, buf.len - done, @intCast(done));
            if (rc < 0) {
                if (std.posix.errno(rc) == .INTR) continue;
                return error.IoFailed;
            }
            if (rc == 0) break;
            done += @intCast(rc);
        }
        return buf[0..done];
    }

    fn writeAt(fd: std.posix.fd_t, offset: u64, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) {
            const rc = std.c.pwrite(fd, data[done..].ptr, data.len - done, @intCast(offset + done));
            if (rc < 0) {
                if (std.posix.errno(rc) == .INTR) continue;
                return error.IoFailed;
            }
            if (rc == 0) return error.IoFailed;
            done += @intCast(rc);
        }
    }

    fn syncFd(fd: std.posix.fd_t) !void {
        for (0..64) |_| {
            const rc = std.c.fsync(fd);
            if (rc == 0) return;
            if (std.posix.errno(rc) == .INTR) continue;
            return error.IoFailed;
        }
        return error.IoFailed;
    }

    fn truncateFd(fd: std.posix.fd_t, size: u64) !void {
        for (0..64) |_| {
            const rc = std.c.ftruncate(fd, @intCast(size));
            if (rc == 0) return;
            if (std.posix.errno(rc) == .INTR) continue;
            return error.IoFailed;
        }
        return error.IoFailed;
    }

    fn openatRetry(dir_fd: std.posix.fd_t, leaf: [*:0]const u8, flags: std.posix.O, mode: std.posix.mode_t) !std.posix.fd_t {
        for (0..64) |_| {
            return std.posix.openatZ(dir_fd, leaf, flags, mode) catch |err| switch (err) {
                error.SymLinkLoop => return error.OpenFailed,
                else => return error.OpenFailed,
            };
        }
        return error.OpenFailed;
    }

    fn replaceViaTemp(self: *FileBackend, data: []const u8, sync_mode: SyncMode) !void {
        _ = std.c.unlinkat(self.dir_fd, self.tmp_leaf_z.ptr, 0);
        const tmp_fd = try openatRetry(self.dir_fd, self.tmp_leaf_z.ptr, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .TRUNC = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
        errdefer {
            _ = std.c.close(tmp_fd);
            _ = std.c.unlinkat(self.dir_fd, self.tmp_leaf_z.ptr, 0);
        }
        try writeAt(tmp_fd, 0, data);
        if (sync_mode == .full) {
            try syncFd(tmp_fd);
        }
        _ = std.c.close(tmp_fd);

        if (std.c.renameat(self.dir_fd, self.tmp_leaf_z.ptr, self.dir_fd, self.leaf_z.ptr) != 0) {
            _ = std.c.unlinkat(self.dir_fd, self.tmp_leaf_z.ptr, 0);
            return error.IoFailed;
        }
        _ = std.c.close(self.fd);
        self.fd = try openatRetry(self.dir_fd, self.leaf_z.ptr, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
    }
};

const Backend = union(enum) {
    memory,
    file: FileBackend,
    sim: *SimDisk,
};

// ── KvStore ──────────────────────────────────────────────────────────────

pub const KvStore = struct {
    allocator: std.mem.Allocator,
    backend: Backend,
    entries: std.ArrayListUnmanaged(EntrySlot) = .empty,
    free_slots: std.ArrayListUnmanaged(u32) = .empty,
    data_buf: std.ArrayListUnmanaged(u8) = .empty,
    index: std.HashMapUnmanaged(u32, void, SlotContext, 80) = .{},
    io_buf: std.ArrayListUnmanaged(u8) = .empty,
    live_count: u32 = 0,
    dead_data_bytes: u64 = 0,
    file_bytes: u64 = 0,
    dead_file_bytes: u64 = 0,
    version: u64 = 0,
    max_entries: u32 = MAX_ENTRIES_DEFAULT,
    sync_mode: SyncMode = .full,
    auto_compact: bool = true,
    closed: bool = false,

    pub fn openMemory(allocator: std.mem.Allocator, opts: OpenOptions) !KvStore {
        if (opts.max_entries == 0 or opts.max_entries > MAX_ENTRIES_HARD) return error.InvalidOptions;
        return .{
            .allocator = allocator,
            .backend = .memory,
            .max_entries = opts.max_entries,
            .sync_mode = opts.sync_mode,
            .auto_compact = opts.auto_compact,
        };
    }

    pub fn openSim(allocator: std.mem.Allocator, disk: *SimDisk, opts: OpenOptions) !KvStore {
        return openSimAt(allocator, disk, opts, 0);
    }

    pub fn openSimAt(allocator: std.mem.Allocator, disk: *SimDisk, opts: OpenOptions, now_ms: i64) !KvStore {
        if (opts.max_entries == 0 or opts.max_entries > MAX_ENTRIES_HARD) return error.InvalidOptions;
        var store = KvStore{
            .allocator = allocator,
            .backend = .{ .sim = disk },
            .max_entries = opts.max_entries,
            .sync_mode = opts.sync_mode,
            .auto_compact = opts.auto_compact,
        };
        errdefer store.deinit();
        try store.recoverFromDisk(now_ms);
        return store;
    }

    pub fn openFile(allocator: std.mem.Allocator, path: []const u8, opts: OpenOptions) !KvStore {
        return openFileAt(allocator, path, opts, 0);
    }

    pub fn openFileAt(allocator: std.mem.Allocator, path: []const u8, opts: OpenOptions, now_ms: i64) !KvStore {
        return openFileImpl(allocator, path, opts, now_ms, false);
    }

    /// Open a pre-canonicalized absolute path without re-resolving symlinks.
    pub fn openFileCanonAt(allocator: std.mem.Allocator, canon_path: []const u8, opts: OpenOptions, now_ms: i64) !KvStore {
        return openFileImpl(allocator, canon_path, opts, now_ms, true);
    }

    fn openFileImpl(allocator: std.mem.Allocator, path: []const u8, opts: OpenOptions, now_ms: i64, already_canon: bool) !KvStore {
        if (opts.max_entries == 0 or opts.max_entries > MAX_ENTRIES_HARD) return error.InvalidOptions;
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const fb = if (already_canon)
            try FileBackend.openCanon(allocator, path)
        else
            try FileBackend.open(allocator, path);
        var store = KvStore{
            .allocator = allocator,
            .backend = .{ .file = fb },
            .max_entries = opts.max_entries,
            .sync_mode = opts.sync_mode,
            .auto_compact = opts.auto_compact,
        };
        errdefer store.deinit();
        try store.recoverFromDisk(now_ms);
        return store;
    }

    pub fn close(self: *KvStore) void {
        if (self.closed) return;
        self.closed = true;
        switch (self.backend) {
            .memory, .sim => {},
            .file => |*fb| {
                if (fb.fd >= 0) {
                    _ = std.c.close(fb.fd);
                    fb.fd = -1;
                }
            },
        }
    }

    pub fn deinit(self: *KvStore) void {
        self.close();
        switch (self.backend) {
            .memory, .sim => {},
            .file => |*fb| fb.closeAndFree(self.allocator),
        }
        self.backend = .memory;
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        self.free_slots.deinit(self.allocator);
        self.free_slots = .empty;
        self.data_buf.deinit(self.allocator);
        self.data_buf = .empty;
        self.index.deinit(self.allocator);
        self.index = .{};
        self.io_buf.deinit(self.allocator);
        self.io_buf = .empty;
    }

    fn slotCtx(self: *const KvStore) SlotContext {
        return .{ .entries = &self.entries, .data_buf = &self.data_buf };
    }

    fn lookupCtx(self: *const KvStore) KeyLookupContext {
        return .{ .entries = &self.entries, .data_buf = &self.data_buf };
    }

    fn assertInvariants(self: *const KvStore) void {
        assert(self.live_count == self.index.count());
        assert(self.live_count <= self.max_entries);
        assert(self.dead_data_bytes <= self.data_buf.items.len);
    }

    fn slotKey(self: *const KvStore, slot_idx: u32) []const u8 {
        const s = self.entries.items[slot_idx];
        assert(s.alive);
        assert(@as(usize, s.key_off) + s.key_len <= self.data_buf.items.len);
        return self.data_buf.items[s.key_off..][0..s.key_len];
    }

    fn slotValue(self: *const KvStore, slot_idx: u32) []const u8 {
        const s = self.entries.items[slot_idx];
        assert(s.alive);
        assert(@as(usize, s.val_off) + s.val_len <= self.data_buf.items.len);
        return self.data_buf.items[s.val_off..][0..s.val_len];
    }

    fn isExpired(slot: EntrySlot, now_ms: i64) bool {
        return slot.expires_at_ms > 0 and now_ms >= slot.expires_at_ms;
    }

    fn computeExpiresAt(now_ms: i64, ttl_ms: i64) !i64 {
        if (ttl_ms < 0) return error.InvalidTtl;
        if (ttl_ms == 0) return 0;
        const sum = std.math.add(i64, now_ms, ttl_ms) catch return std.math.maxInt(i64);
        return if (sum <= 0) 1 else sum;
    }

    fn validateKey(key: []const u8) !void {
        if (key.len == 0 or key.len > MAX_KEY_BYTES) return error.InvalidKey;
    }

    fn validateValue(value: []const u8) !void {
        if (value.len > MAX_VALUE_BYTES) return error.ValueTooLarge;
    }

    fn findSlot(self: *const KvStore, key: []const u8) ?u32 {
        return self.index.getKeyAdapted(key, self.lookupCtx());
    }

    fn removeSlot(self: *KvStore, slot_idx: u32) void {
        const s = &self.entries.items[slot_idx];
        assert(s.alive);
        const key_slice = self.data_buf.items[s.key_off..][0..s.key_len];
        const removed = self.index.removeAdapted(key_slice, self.lookupCtx());
        assert(removed);
        self.dead_data_bytes += @as(u64, s.key_len) + @as(u64, s.val_len);
        self.dead_file_bytes += FRAME_HEADER_SIZE + PUT_META_SIZE + @as(u64, s.key_len) + @as(u64, s.val_len);
        s.alive = false;
        self.live_count -= 1;
        self.free_slots.append(self.allocator, slot_idx) catch |err| {
            std.debug.print("kv_store: free_slots append failed: {s}\n", .{@errorName(err)});
        };
    }

    fn applyPutInMemory(
        self: *KvStore,
        key: []const u8,
        value: []const u8,
        tag: ValueTag,
        version: u64,
        expires_at_ms: i64,
    ) !void {
        assert(key.len > 0);
        assert(key.len <= MAX_KEY_BYTES);
        assert(value.len <= MAX_VALUE_BYTES);

        if (self.findSlot(key)) |existing_idx| {
            const existing = &self.entries.items[existing_idx];
            assert(existing.alive);
            // Only the old value bytes become dead; key bytes are reused in-place.
            self.dead_data_bytes += existing.val_len;
            self.dead_file_bytes += FRAME_HEADER_SIZE + PUT_META_SIZE + @as(u64, existing.key_len) + @as(u64, existing.val_len);

            const val_off: u32 = @intCast(self.data_buf.items.len);
            try self.data_buf.appendSlice(self.allocator, value);

            existing.val_off = val_off;
            existing.val_len = @intCast(value.len);
            existing.value_tag = tag;
            existing.version = version;
            existing.expires_at_ms = expires_at_ms;
        } else {
            if (self.live_count >= self.max_entries) return error.StoreFull;

            const key_off: u32 = @intCast(self.data_buf.items.len);
            try self.data_buf.appendSlice(self.allocator, key);
            const val_off: u32 = @intCast(self.data_buf.items.len);
            try self.data_buf.appendSlice(self.allocator, value);

            const slot_idx: u32 = if (self.free_slots.items.len > 0)
                self.free_slots.pop().?
            else blk: {
                const idx: u32 = @intCast(self.entries.items.len);
                try self.entries.append(self.allocator, undefined);
                break :blk idx;
            };

            self.entries.items[slot_idx] = .{
                .key_off = key_off,
                .val_off = val_off,
                .val_len = @intCast(value.len),
                .key_len = @intCast(key.len),
                .value_tag = tag,
                .alive = true,
                .version = version,
                .expires_at_ms = expires_at_ms,
            };
            try self.index.putContext(self.allocator, slot_idx, {}, self.slotCtx());
            self.live_count += 1;
        }

        if (self.auto_compact and self.dead_data_bytes >= COMPACT_MIN_DEAD_BYTES and
            self.dead_data_bytes * 2 > self.data_buf.items.len)
        {
            self.compactDataBuf() catch |err| {
                std.debug.print("kv_store: auto compactDataBuf failed: {s}\n", .{@errorName(err)});
            };
        }
        self.assertInvariants();
    }

    fn applyDeleteInMemory(self: *KvStore, key: []const u8) bool {
        if (self.findSlot(key)) |slot_idx| {
            self.removeSlot(slot_idx);
            self.assertInvariants();
            return true;
        }
        return false;
    }

    fn applyClearInMemory(self: *KvStore) void {
        self.entries.clearRetainingCapacity();
        self.free_slots.clearRetainingCapacity();
        self.data_buf.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        self.live_count = 0;
        self.dead_data_bytes = 0;
        self.dead_file_bytes = 0;
        self.assertInvariants();
    }

    fn compactDataBuf(self: *KvStore) !void {
        var new_buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer new_buf.deinit(self.allocator);

        var live_bytes: usize = 0;
        for (self.entries.items) |s| {
            if (s.alive) live_bytes += @as(usize, s.key_len) + @as(usize, s.val_len);
        }
        try new_buf.ensureTotalCapacity(self.allocator, live_bytes);

        for (self.entries.items) |*s| {
            if (!s.alive) continue;
            const old_key = self.data_buf.items[s.key_off..][0..s.key_len];
            const old_val = self.data_buf.items[s.val_off..][0..s.val_len];
            const new_key_off: u32 = @intCast(new_buf.items.len);
            new_buf.appendSliceAssumeCapacity(old_key);
            const new_val_off: u32 = @intCast(new_buf.items.len);
            new_buf.appendSliceAssumeCapacity(old_val);
            s.key_off = new_key_off;
            s.val_off = new_val_off;
        }

        self.data_buf.deinit(self.allocator);
        self.data_buf = new_buf;
        self.dead_data_bytes = 0;
        self.assertInvariants();
    }

    // ── WAL Serialization & Persistence ──────────────────────────────────

    fn appendPutPayload(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, tag: ValueTag, key: []const u8, value: []const u8, expires_at_ms: i64) !void {
        var meta: [PUT_META_SIZE]u8 = undefined;
        meta[0] = @backingInt(tag);
        meta[1] = 0;
        std.mem.writeInt(u16, meta[2..4], @intCast(key.len), .little);
        std.mem.writeInt(u32, meta[4..8], @intCast(value.len), .little);
        std.mem.writeInt(i64, meta[8..16], expires_at_ms, .little);
        try buf.appendSlice(allocator, &meta);
        try buf.appendSlice(allocator, key);
        try buf.appendSlice(allocator, value);
    }

    fn appendDeletePayload(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, key: []const u8) !void {
        var meta: [DELETE_META_SIZE]u8 = undefined;
        std.mem.writeInt(u16, meta[0..2], @intCast(key.len), .little);
        std.mem.writeInt(u16, meta[2..4], 0, .little);
        try buf.appendSlice(allocator, &meta);
        try buf.appendSlice(allocator, key);
    }

    fn writeFrame(self: *KvStore, kind: FrameKind, op_count: u16, version: u64, payload: []const u8) !void {
        if (self.backend == .memory) return;
        if (payload.len > MAX_RECORD_BYTES) return error.RecordTooLarge;

        var hdr_bytes: [FRAME_HEADER_SIZE]u8 = undefined;
        const hdr = FrameHeader{
            .checksum = 0,
            .payload_len = @intCast(payload.len),
            .version = version,
            .kind = @backingInt(kind),
            .op_count = op_count,
        };
        hdr.encode(payload, &hdr_bytes);

        switch (self.backend) {
            .memory => unreachable,
            .sim => |disk| {
                try disk.append(&hdr_bytes);
                try disk.append(payload);
                self.file_bytes = disk.len();
            },
            .file => |*fb| {
                try FileBackend.writeAt(fb.fd, self.file_bytes, &hdr_bytes);
                if (payload.len > 0) {
                    try FileBackend.writeAt(fb.fd, self.file_bytes + FRAME_HEADER_SIZE, payload);
                }
                if (self.sync_mode == .full) {
                    try FileBackend.syncFd(fb.fd);
                }
                self.file_bytes += FRAME_HEADER_SIZE + payload.len;
            },
        }
    }

    fn recoverFromDisk(self: *KvStore, now_ms: i64) !void {
        const raw: []u8 = switch (self.backend) {
            .memory => return,
            .sim => |disk| try self.allocator.dupe(u8, disk.bytes()),
            .file => |*fb| try fb.readAll(self.allocator),
        };
        defer self.allocator.free(raw);

        if (raw.len == 0) {
            var fhdr: [FILE_HEADER_SIZE]u8 = undefined;
            (FileHeader{}).encode(&fhdr);
            switch (self.backend) {
                .memory => unreachable,
                .sim => |disk| try disk.append(&fhdr),
                .file => |*fb| {
                    try FileBackend.writeAt(fb.fd, 0, &fhdr);
                    if (self.sync_mode == .full) try FileBackend.syncFd(fb.fd);
                },
            }
            self.file_bytes = FILE_HEADER_SIZE;
            return;
        }

        if (raw.len < FILE_HEADER_SIZE) return error.CorruptHeader;
        const fhdr = try FileHeader.decode(raw[0..FILE_HEADER_SIZE]);
        self.version = @max(self.version, fhdr.reserved);

        var pos: usize = FILE_HEADER_SIZE;
        var truncated = false;

        while (pos < raw.len) {
            if (raw.len - pos < FRAME_HEADER_SIZE) {
                truncated = true;
                break;
            }
            const hdr_ptr: *const [FRAME_HEADER_SIZE]u8 = @ptrCast(raw[pos..][0..FRAME_HEADER_SIZE].ptr);
            const hdr = FrameHeader.decodeHeader(hdr_ptr) orelse {
                truncated = true;
                break;
            };
            const frame_end = pos + FRAME_HEADER_SIZE + hdr.payload_len;
            if (frame_end > raw.len) {
                truncated = true;
                break;
            }
            const payload = raw[pos + FRAME_HEADER_SIZE .. frame_end];
            if (!FrameHeader.verifyPayload(hdr_ptr, hdr.checksum, payload)) {
                truncated = true;
                break;
            }

            const kind = FrameKind.fromU8(hdr.kind) orelse return error.CorruptRecord;
            try self.replayFrame(kind, hdr.op_count, hdr.version, payload, now_ms);
            self.version = @max(self.version, hdr.version);
            pos = frame_end;
        }

        if (truncated) {
            switch (self.backend) {
                .memory => unreachable,
                .sim => |disk| disk.truncate(pos),
                .file => |*fb| {
                    try FileBackend.truncateFd(fb.fd, pos);
                    if (self.sync_mode == .full) try FileBackend.syncFd(fb.fd);
                },
            }
        }
        self.file_bytes = pos;
        self.assertInvariants();
    }

    fn replayFrame(self: *KvStore, kind: FrameKind, op_count: u16, version: u64, payload: []const u8, now_ms: i64) !void {
        switch (kind) {
            .put => {
                var off: usize = 0;
                try self.replayPutAt(payload, &off, version, now_ms);
                if (off != payload.len) return error.CorruptRecord;
            },
            .delete => {
                var off: usize = 0;
                try self.replayDeleteAt(payload, &off);
                if (off != payload.len) return error.CorruptRecord;
            },
            .batch => {
                if (op_count > MAX_BATCH_OPS) return error.CorruptRecord;
                var off: usize = 0;
                var i: u16 = 0;
                while (i < op_count) : (i += 1) {
                    if (off >= payload.len) return error.CorruptRecord;
                    const sub = FrameKind.fromU8(payload[off]) orelse return error.CorruptRecord;
                    off += 1;
                    switch (sub) {
                        .put => try self.replayPutAt(payload, &off, version, now_ms),
                        .delete => try self.replayDeleteAt(payload, &off),
                        else => return error.CorruptRecord,
                    }
                }
                if (off != payload.len) return error.CorruptRecord;
            },
            .clear => {
                if (payload.len != 0) return error.CorruptRecord;
                self.applyClearInMemory();
            },
        }
    }

    fn replayPutAt(self: *KvStore, payload: []const u8, off: *usize, version: u64, now_ms: i64) !void {
        if (off.* + PUT_META_SIZE > payload.len) return error.CorruptRecord;
        const meta = payload[off.*..][0..PUT_META_SIZE];
        off.* += PUT_META_SIZE;

        const tag = ValueTag.fromU8(meta[0]) orelse return error.CorruptRecord;
        const key_len = std.mem.readInt(u16, meta[2..4], .little);
        const val_len = std.mem.readInt(u32, meta[4..8], .little);
        const expires_at_ms = std.mem.readInt(i64, meta[8..16], .little);
        if (key_len == 0 or key_len > MAX_KEY_BYTES or val_len > MAX_VALUE_BYTES) return error.CorruptRecord;
        if (off.* + key_len + val_len > payload.len) return error.CorruptRecord;

        const key = payload[off.*..][0..key_len];
        off.* += key_len;
        const val = payload[off.*..][0..val_len];
        off.* += val_len;
        if (now_ms > 0 and expires_at_ms > 0 and now_ms >= expires_at_ms) {
            _ = self.applyDeleteInMemory(key);
            return;
        }
        try self.applyPutInMemory(key, val, tag, version, expires_at_ms);
    }

    fn replayDeleteAt(self: *KvStore, payload: []const u8, off: *usize) !void {
        if (off.* + DELETE_META_SIZE > payload.len) return error.CorruptRecord;
        const meta = payload[off.*..][0..DELETE_META_SIZE];
        off.* += DELETE_META_SIZE;

        const key_len = std.mem.readInt(u16, meta[0..2], .little);
        if (key_len == 0 or key_len > MAX_KEY_BYTES) return error.CorruptRecord;
        if (off.* + key_len > payload.len) return error.CorruptRecord;

        const key = payload[off.*..][0..key_len];
        off.* += key_len;
        _ = self.applyDeleteInMemory(key);
    }

    // ── Core Deterministic Operations ────────────────────────────────────

    pub fn getAt(self: *KvStore, key: []const u8, now_ms: i64) !?EntryView {
        if (self.closed) return error.StoreClosed;
        try validateKey(key);
        const slot_idx = self.findSlot(key) orelse return null;
        const slot = self.entries.items[slot_idx];
        if (isExpired(slot, now_ms)) {
            self.removeSlot(slot_idx);
            return null;
        }
        return .{
            .key = self.slotKey(slot_idx),
            .value = self.slotValue(slot_idx),
            .tag = slot.value_tag,
            .version = slot.version,
            .expires_at_ms = slot.expires_at_ms,
        };
    }

    pub fn hasAt(self: *KvStore, key: []const u8, now_ms: i64) !bool {
        if (self.closed) return error.StoreClosed;
        try validateKey(key);
        const slot_idx = self.findSlot(key) orelse return false;
        if (isExpired(self.entries.items[slot_idx], now_ms)) {
            self.removeSlot(slot_idx);
            return false;
        }
        return true;
    }

    pub fn setAt(
        self: *KvStore,
        key: []const u8,
        value: []const u8,
        tag: ValueTag,
        ttl_ms: i64,
        now_ms: i64,
    ) !u64 {
        if (self.closed) return error.StoreClosed;
        try validateKey(key);
        try validateValue(value);
        const expires_at_ms = try computeExpiresAt(now_ms, ttl_ms);

        // Check capacity before mutating WAL if inserting a new key.
        if (self.findSlot(key) == null and self.live_count >= self.max_entries) {
            return error.StoreFull;
        }

        const next_version = self.version + 1;
        if (self.backend != .memory) {
            self.io_buf.clearRetainingCapacity();
            try appendPutPayload(&self.io_buf, self.allocator, tag, key, value, expires_at_ms);
            try self.writeFrame(.put, 1, next_version, self.io_buf.items);
        }

        self.version = next_version;
        try self.applyPutInMemory(key, value, tag, next_version, expires_at_ms);
        return next_version;
    }

    pub fn deleteAt(self: *KvStore, key: []const u8, now_ms: i64) !bool {
        if (self.closed) return error.StoreClosed;
        try validateKey(key);

        const slot_idx = self.findSlot(key) orelse return false;
        const was_expired = isExpired(self.entries.items[slot_idx], now_ms);

        const next_version = self.version + 1;
        if (self.backend != .memory) {
            self.io_buf.clearRetainingCapacity();
            try appendDeletePayload(&self.io_buf, self.allocator, key);
            try self.writeFrame(.delete, 1, next_version, self.io_buf.items);
        }

        self.version = next_version;
        self.removeSlot(slot_idx);
        self.assertInvariants();
        return !was_expired;
    }

    pub fn incrAt(self: *KvStore, key: []const u8, delta: i64, ttl_ms: i64, now_ms: i64) !i64 {
        if (self.closed) return error.StoreClosed;
        try validateKey(key);
        const expires_at_ms = try computeExpiresAt(now_ms, ttl_ms);

        var cur: i64 = 0;
        var has_live = false;
        if (self.findSlot(key)) |slot_idx| {
            const slot = self.entries.items[slot_idx];
            if (!isExpired(slot, now_ms)) {
                if (slot.value_tag != .int64 or slot.val_len != 8) return error.TypeMismatch;
                cur = std.mem.readInt(i64, self.slotValue(slot_idx)[0..8], .little);
                has_live = true;
            }
        }
        if (!has_live and self.findSlot(key) == null and self.live_count >= self.max_entries) {
            return error.StoreFull;
        }

        const next_val = std.math.add(i64, cur, delta) catch return error.Overflow;
        var val_bytes: [8]u8 = undefined;
        std.mem.writeInt(i64, &val_bytes, next_val, .little);

        const next_version = self.version + 1;
        if (self.backend != .memory) {
            self.io_buf.clearRetainingCapacity();
            try appendPutPayload(&self.io_buf, self.allocator, .int64, key, &val_bytes, expires_at_ms);
            try self.writeFrame(.put, 1, next_version, self.io_buf.items);
        }

        self.version = next_version;
        try self.applyPutInMemory(key, &val_bytes, .int64, next_version, expires_at_ms);
        return next_val;
    }

    pub fn batchAt(self: *KvStore, ops: []const BatchOp, now_ms: i64) !BatchResult {
        if (self.closed) return error.StoreClosed;
        if (ops.len > MAX_BATCH_OPS) return error.BatchTooLarge;
        if (ops.len == 0) return .{ .ok = true, .version = self.version };

        // Phase 1: validate all ops, check CAS preconditions, simulate incr & capacity.
        var write_count: u16 = 0;
        var new_keys_est: u32 = 0;
        var incr_vals: [MAX_BATCH_OPS]i64 = undefined;

        for (ops, 0..) |op, idx| {
            switch (op) {
                .check => |chk| {
                    try validateKey(chk.key);
                    const live_ver: u64 = if (self.findSlot(chk.key)) |si| blk: {
                        const s = self.entries.items[si];
                        break :blk if (isExpired(s, now_ms)) 0 else s.version;
                    } else 0;
                    if (live_ver != chk.expected_version) {
                        return .{ .ok = false, .version = 0 };
                    }
                },
                .set => |s| {
                    try validateKey(s.key);
                    try validateValue(s.value);
                    _ = try computeExpiresAt(now_ms, s.ttl_ms);
                    if (self.findSlot(s.key) == null) new_keys_est += 1;
                    write_count += 1;
                },
                .delete => |d| {
                    try validateKey(d.key);
                    write_count += 1;
                },
                .incr => |inc| {
                    try validateKey(inc.key);
                    _ = try computeExpiresAt(now_ms, inc.ttl_ms);
                    var cur: i64 = 0;
                    // Also check earlier ops in the same batch for the same key.
                    var found_in_batch = false;
                    var j = idx;
                    while (j > 0) {
                        j -= 1;
                        switch (ops[j]) {
                            .set => |prev_s| if (std.mem.eql(u8, prev_s.key, inc.key)) {
                                if (prev_s.tag != .int64 or prev_s.value.len != 8) return error.TypeMismatch;
                                cur = std.mem.readInt(i64, prev_s.value[0..8], .little);
                                found_in_batch = true;
                                break;
                            },
                            .delete => |prev_d| if (std.mem.eql(u8, prev_d.key, inc.key)) {
                                cur = 0;
                                found_in_batch = true;
                                break;
                            },
                            .incr => |prev_i| if (std.mem.eql(u8, prev_i.key, inc.key)) {
                                cur = incr_vals[j];
                                found_in_batch = true;
                                break;
                            },
                            .check => {},
                        }
                    }
                    if (!found_in_batch) {
                        if (self.findSlot(inc.key)) |si| {
                            const s = self.entries.items[si];
                            if (!isExpired(s, now_ms)) {
                                if (s.value_tag != .int64 or s.val_len != 8) return error.TypeMismatch;
                                cur = std.mem.readInt(i64, self.slotValue(si)[0..8], .little);
                            }
                        } else {
                            new_keys_est += 1;
                        }
                    }
                    incr_vals[idx] = std.math.add(i64, cur, inc.delta) catch return error.Overflow;
                    write_count += 1;
                },
            }
        }

        if (self.live_count + new_keys_est > self.max_entries) return error.StoreFull;
        if (write_count == 0) return .{ .ok = true, .version = self.version };

        // Phase 2: serialize single WAL batch frame and commit atomically.
        const next_version = self.version + 1;
        if (self.backend != .memory) {
            self.io_buf.clearRetainingCapacity();
            for (ops, 0..) |op, idx| {
                switch (op) {
                    .check => {},
                    .set => |s| {
                        const exp = try computeExpiresAt(now_ms, s.ttl_ms);
                        try self.io_buf.append(self.allocator, @backingInt(FrameKind.put));
                        try appendPutPayload(&self.io_buf, self.allocator, s.tag, s.key, s.value, exp);
                    },
                    .delete => |d| {
                        try self.io_buf.append(self.allocator, @backingInt(FrameKind.delete));
                        try appendDeletePayload(&self.io_buf, self.allocator, d.key);
                    },
                    .incr => |inc| {
                        const exp = try computeExpiresAt(now_ms, inc.ttl_ms);
                        var vb: [8]u8 = undefined;
                        std.mem.writeInt(i64, &vb, incr_vals[idx], .little);
                        try self.io_buf.append(self.allocator, @backingInt(FrameKind.put));
                        try appendPutPayload(&self.io_buf, self.allocator, .int64, inc.key, &vb, exp);
                    },
                }
            }
            try self.writeFrame(.batch, write_count, next_version, self.io_buf.items);
        }

        self.version = next_version;
        for (ops, 0..) |op, idx| {
            switch (op) {
                .check => {},
                .set => |s| {
                    const exp = try computeExpiresAt(now_ms, s.ttl_ms);
                    try self.applyPutInMemory(s.key, s.value, s.tag, next_version, exp);
                },
                .delete => |d| {
                    _ = self.applyDeleteInMemory(d.key);
                },
                .incr => |inc| {
                    const exp = try computeExpiresAt(now_ms, inc.ttl_ms);
                    var vb: [8]u8 = undefined;
                    std.mem.writeInt(i64, &vb, incr_vals[idx], .little);
                    try self.applyPutInMemory(inc.key, &vb, .int64, next_version, exp);
                },
            }
        }
        return .{ .ok = true, .version = next_version };
    }

    pub fn listAt(self: *KvStore, allocator: std.mem.Allocator, opts: ListOptions, now_ms: i64) ![]ListItem {
        if (self.closed) return error.StoreClosed;
        const limit = @min(opts.limit, MAX_LIST_LIMIT);
        if (limit == 0) return try allocator.alloc(ListItem, 0);

        var matched: std.ArrayListUnmanaged(u32) = .empty;
        defer matched.deinit(allocator);

        var it = self.index.keyIterator();
        while (it.next()) |slot_ptr| {
            const slot_idx = slot_ptr.*;
            const slot = self.entries.items[slot_idx];
            if (isExpired(slot, now_ms)) continue;
            const k = self.slotKey(slot_idx);
            if (opts.prefix) |pfx| {
                if (!std.mem.startsWith(u8, k, pfx)) continue;
            }
            if (opts.start) |s| {
                if (std.mem.order(u8, k, s) == .lt) continue;
            }
            if (opts.end) |e| {
                if (std.mem.order(u8, k, e) != .lt) continue;
            }
            try matched.append(allocator, slot_idx);
        }

        const SortCtx = struct {
            store: *const KvStore,
            reverse: bool,
            fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const ord = std.mem.order(u8, ctx.store.slotKey(a), ctx.store.slotKey(b));
                return if (ctx.reverse) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(u32, matched.items, SortCtx{ .store = self, .reverse = opts.reverse }, SortCtx.lessThan);

        const count = @min(matched.items.len, limit);
        var out = try allocator.alloc(ListItem, count);
        var initialized: usize = 0;
        errdefer {
            for (out[0..initialized]) |item| {
                allocator.free(item.key);
                allocator.free(item.value);
            }
            allocator.free(out);
        }

        for (matched.items[0..count], 0..) |slot_idx, i| {
            const slot = self.entries.items[slot_idx];
            const k = try allocator.dupe(u8, self.slotKey(slot_idx));
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, self.slotValue(slot_idx));
            out[i] = .{
                .key = k,
                .value = v,
                .tag = slot.value_tag,
                .version = slot.version,
                .expires_at_ms = slot.expires_at_ms,
            };
            initialized += 1;
        }
        return out;
    }

    pub fn freeListItems(allocator: std.mem.Allocator, items: []ListItem) void {
        for (items) |item| {
            allocator.free(item.key);
            allocator.free(item.value);
        }
        allocator.free(items);
    }

    pub fn clearAt(self: *KvStore) !void {
        if (self.closed) return error.StoreClosed;
        const next_version = self.version + 1;
        if (self.backend != .memory) {
            try self.writeFrame(.clear, 0, next_version, &.{});
        }
        self.version = next_version;
        self.applyClearInMemory();
    }

    pub fn compactAt(self: *KvStore, now_ms: i64) !CompactStats {
        if (self.closed) return error.StoreClosed;
        const bytes_before: u64 = switch (self.backend) {
            .memory => self.data_buf.items.len,
            .sim, .file => self.file_bytes,
        };

        // Prune expired entries before snapshotting.
        var to_remove: std.ArrayListUnmanaged(u32) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.index.keyIterator();
        while (it.next()) |slot_ptr| {
            const idx = slot_ptr.*;
            if (isExpired(self.entries.items[idx], now_ms)) {
                try to_remove.append(self.allocator, idx);
            }
        }
        for (to_remove.items) |idx| {
            self.removeSlot(idx);
        }

        try self.compactDataBuf();

        if (self.backend != .memory) {
            self.io_buf.clearRetainingCapacity();
            var fhdr: [FILE_HEADER_SIZE]u8 = undefined;
            (FileHeader{ .reserved = self.version }).encode(&fhdr);
            try self.io_buf.appendSlice(self.allocator, &fhdr);

            var payload_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer payload_buf.deinit(self.allocator);

            var live_it = self.index.keyIterator();
            while (live_it.next()) |slot_ptr| {
                const idx = slot_ptr.*;
                const slot = self.entries.items[idx];
                payload_buf.clearRetainingCapacity();
                try appendPutPayload(
                    &payload_buf,
                    self.allocator,
                    slot.value_tag,
                    self.slotKey(idx),
                    self.slotValue(idx),
                    slot.expires_at_ms,
                );
                var hdr_bytes: [FRAME_HEADER_SIZE]u8 = undefined;
                const hdr = FrameHeader{
                    .checksum = 0,
                    .payload_len = @intCast(payload_buf.items.len),
                    .version = slot.version,
                    .kind = @backingInt(FrameKind.put),
                    .op_count = 1,
                };
                hdr.encode(payload_buf.items, &hdr_bytes);
                try self.io_buf.appendSlice(self.allocator, &hdr_bytes);
                try self.io_buf.appendSlice(self.allocator, payload_buf.items);
            }

            switch (self.backend) {
                .memory => unreachable,
                .sim => |disk| try disk.replaceAll(self.io_buf.items),
                .file => |*fb| try fb.replaceViaTemp(self.io_buf.items, self.sync_mode),
            }
            self.file_bytes = self.io_buf.items.len;
            self.dead_file_bytes = 0;
        }

        const bytes_after: u64 = switch (self.backend) {
            .memory => self.data_buf.items.len,
            .sim, .file => self.file_bytes,
        };
        self.assertInvariants();
        return .{
            .live_entries = self.live_count,
            .bytes_before = bytes_before,
            .bytes_after = bytes_after,
        };
    }

    pub fn stats(self: *const KvStore) StoreStats {
        const total = self.data_buf.items.len;
        const live: u64 = total - self.dead_data_bytes;
        return .{
            .entries = self.live_count,
            .live_bytes = live,
            .total_bytes = total,
            .dead_bytes = self.dead_data_bytes,
            .version = self.version,
            .closed = self.closed,
        };
    }
};

// ── Unit Tests ──────────────────────────────────────────────────────────

test "kv_store: memory CRUD, overwrite, TTL boundary, and stats" {
    var store = try KvStore.openMemory(std.testing.allocator, .{});
    defer store.deinit();

    const v1 = try store.setAt("alpha", "one", .string, 0, 1000);
    try std.testing.expectEqual(@as(u64, 1), v1);
    const e1 = (try store.getAt("alpha", 1000)).?;
    try std.testing.expectEqualStrings("one", e1.value);
    try std.testing.expectEqual(ValueTag.string, e1.tag);
    try std.testing.expectEqual(@as(u64, 1), e1.version);

    // Overwrite updates value & increments version.
    const v2 = try store.setAt("alpha", "two", .string, 500, 1000);
    try std.testing.expectEqual(@as(u64, 2), v2);
    const e2 = (try store.getAt("alpha", 1499)).?;
    try std.testing.expectEqualStrings("two", e2.value);
    // Exact boundary now_ms == expires_at_ms is expired.
    try std.testing.expect((try store.getAt("alpha", 1500)) == null);
    try std.testing.expect(!(try store.hasAt("alpha", 1500)));

    _ = try store.setAt("beta", "2", .bytes, 0, 1500);
    try std.testing.expect(try store.deleteAt("beta", 1500));
    try std.testing.expect(!(try store.deleteAt("beta", 1500)));
}

test "kv_store: incr, type mismatch, and overflow" {
    var store = try KvStore.openMemory(std.testing.allocator, .{});
    defer store.deinit();

    try std.testing.expectEqual(@as(i64, 1), try store.incrAt("hits", 1, 0, 100));
    try std.testing.expectEqual(@as(i64, 6), try store.incrAt("hits", 5, 0, 100));
    try std.testing.expectEqual(@as(i64, 4), try store.incrAt("hits", -2, 0, 100));

    _ = try store.setAt("str", "hello", .string, 0, 100);
    try std.testing.expectError(error.TypeMismatch, store.incrAt("str", 1, 0, 100));

    var max_bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &max_bytes, std.math.maxInt(i64), .little);
    _ = try store.setAt("max", &max_bytes, .int64, 0, 100);
    try std.testing.expectError(error.Overflow, store.incrAt("max", 1, 0, 100));
}

test "kv_store: list prefix, range, reverse, and limit" {
    var store = try KvStore.openMemory(std.testing.allocator, .{});
    defer store.deinit();

    _ = try store.setAt("user:3", "c", .string, 0, 10);
    _ = try store.setAt("user:1", "a", .string, 0, 10);
    _ = try store.setAt("user:2", "b", .string, 0, 10);
    _ = try store.setAt("item:1", "x", .string, 0, 10);

    const items = try store.listAt(std.testing.allocator, .{
        .prefix = "user:",
        .start = "user:1",
        .end = "user:3",
        .reverse = true,
        .limit = 10,
    }, 10);
    defer KvStore.freeListItems(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("user:2", items[0].key);
    try std.testing.expectEqualStrings("user:1", items[1].key);
}

test "kv_store: atomic batch CAS check, commit, and rollback" {
    var disk = SimDisk.init(std.testing.allocator);
    defer disk.deinit();

    var store = try KvStore.openSim(std.testing.allocator, &disk, .{});
    defer store.deinit();

    const v1 = try store.setAt("acct:a", "100", .json, 0, 10);
    const bytes_before_fail = disk.len();

    // Failing check must leave store and disk untouched.
    const fail_res = try store.batchAt(&.{
        .{ .check = .{ .key = "acct:a", .expected_version = v1 + 99 } },
        .{ .set = .{ .key = "acct:a", .value = "200", .tag = .json } },
        .{ .incr = .{ .key = "tx_count", .delta = 1 } },
    }, 10);
    try std.testing.expect(!fail_res.ok);
    try std.testing.expectEqual(bytes_before_fail, disk.len());
    try std.testing.expectEqualStrings("100", (try store.getAt("acct:a", 10)).?.value);
    try std.testing.expect((try store.getAt("tx_count", 10)) == null);

    // Passing check commits all ops under a single version.
    const ok_res = try store.batchAt(&.{
        .{ .check = .{ .key = "acct:a", .expected_version = v1 } },
        .{ .check = .{ .key = "tx_count", .expected_version = 0 } },
        .{ .set = .{ .key = "acct:a", .value = "200", .tag = .json } },
        .{ .incr = .{ .key = "tx_count", .delta = 1 } },
    }, 10);
    try std.testing.expect(ok_res.ok);
    try std.testing.expectEqual(v1 + 1, ok_res.version);
    try std.testing.expectEqualStrings("200", (try store.getAt("acct:a", 10)).?.value);
}

test "kv_store: SimDisk crash recovery, torn tail truncation, and header corruption" {
    var disk = SimDisk.init(std.testing.allocator);
    defer disk.deinit();

    {
        var store = try KvStore.openSim(std.testing.allocator, &disk, .{});
        defer store.deinit();
        _ = try store.setAt("k1", "v1", .string, 0, 100);
        _ = try store.setAt("k2", "v2", .string, 0, 100);
        _ = try store.setAt("k3", "v3", .string, 0, 100);
    }

    // Truncate half of the last frame (simulating torn tail write).
    const full_len = disk.len();
    disk.truncateTail(10);
    try std.testing.expect(disk.len() < full_len);

    {
        var store = try KvStore.openSim(std.testing.allocator, &disk, .{});
        defer store.deinit();
        try std.testing.expectEqualStrings("v1", (try store.getAt("k1", 100)).?.value);
        try std.testing.expectEqualStrings("v2", (try store.getAt("k2", 100)).?.value);
        try std.testing.expect((try store.getAt("k3", 100)) == null);
    }

    // Corrupt FileHeader magic -> must fail with CorruptHeader.
    disk.corruptByte(0, 0xff);
    try std.testing.expectError(error.CorruptHeader, KvStore.openSim(std.testing.allocator, &disk, .{}));
}

test "kv_store: FileBackend persistence, compaction, and max_entries" {
    const path = "/tmp/ff-kv-unit-test.kv";
    var path_z: [path.len + 1]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    _ = std.c.unlink(@ptrCast(&path_z));
    defer _ = std.c.unlink(@ptrCast(&path_z));

    {
        var store = try KvStore.openFile(std.testing.allocator, path, .{ .max_entries = 4, .sync_mode = .full });
        defer store.deinit();
        _ = try store.setAt("a", "1111", .string, 0, 100);
        _ = try store.setAt("a", "2222", .string, 0, 100);
        _ = try store.setAt("b", "temp", .string, 50, 100);
        _ = try store.setAt("c", "3333", .string, 0, 100);
        _ = try store.setAt("d", "4444", .string, 0, 100);
        try std.testing.expectError(error.StoreFull, store.setAt("e", "5555", .string, 0, 100));

        // Compact at now_ms = 200 drops expired "b" and reclaims dead WAL bytes.
        const cs = try store.compactAt(200);
        try std.testing.expectEqual(@as(u32, 3), cs.live_entries);
        try std.testing.expect(cs.bytes_after < cs.bytes_before);
    }

    {
        var store = try KvStore.openFile(std.testing.allocator, path, .{ .max_entries = 4 });
        defer store.deinit();
        try std.testing.expectEqualStrings("2222", (try store.getAt("a", 200)).?.value);
        try std.testing.expect((try store.getAt("b", 200)) == null);
        try std.testing.expectEqualStrings("3333", (try store.getAt("c", 200)).?.value);
        try std.testing.expectEqualStrings("4444", (try store.getAt("d", 200)).?.value);
        try store.clearAt();
    }

    // Torn-tail truncation on real file + reopen.
    {
        var store = try KvStore.openFile(std.testing.allocator, path, .{ .sync_mode = .none });
        defer store.deinit();
        _ = try store.setAt("keep", "ok", .string, 0, 300);
        _ = try store.setAt("torn", "will_be_cut", .string, 0, 300);
    }
    {
        const fd = std.c.open(@ptrCast(&path_z), .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
        try std.testing.expect(fd >= 0);
        const sz = std.c.lseek(fd, 0, std.c.SEEK.END);
        _ = std.c.ftruncate(fd, sz - 6);
        _ = std.c.close(fd);
    }
    {
        var store = try KvStore.openFile(std.testing.allocator, path, .{});
        defer store.deinit();
        try std.testing.expectEqualStrings("ok", (try store.getAt("keep", 300)).?.value);
        try std.testing.expect((try store.getAt("torn", 300)) == null);
    }
}

test "kv_store: autoCompact, batch edge cases, validation, and closed errors" {
    try std.testing.expectError(error.InvalidOptions, KvStore.openMemory(std.testing.allocator, .{ .max_entries = 0 }));
    try std.testing.expectError(error.InvalidPath, KvStore.openFile(std.testing.allocator, "", .{}));

    var store = try KvStore.openMemory(std.testing.allocator, .{ .max_entries = 4, .auto_compact = true });
    defer store.deinit();

    // Trigger autoCompact by overwriting a 4 KiB value 20 times (> 64 KiB dead bytes).
    var big_val: [4096]u8 = @splat('x');
    for (0..20) |_| {
        _ = try store.setAt("hot", &big_val, .bytes, 0, 10);
    }
    try std.testing.expect(store.stats().dead_bytes < COMPACT_MIN_DEAD_BYTES);

    // hasAt lazy eviction on expired key.
    _ = try store.setAt("ttl", "v", .string, 5, 10);
    try std.testing.expect(!(try store.hasAt("ttl", 15)));

    // Batch edge cases: empty, check-only, same-key set+incr, delete+incr, incr+incr.
    try std.testing.expect((try store.batchAt(&.{}, 20)).ok);
    const r_chk = try store.batchAt(&.{.{ .check = .{ .key = "missing", .expected_version = 0 } }}, 20);
    try std.testing.expect(r_chk.ok);

    var i8_buf: [8]u8 = undefined;
    std.mem.writeInt(i64, &i8_buf, 10, .little);
    const r_mix = try store.batchAt(&.{
        .{ .set = .{ .key = "c1", .value = &i8_buf, .tag = .int64 } },
        .{ .incr = .{ .key = "c1", .delta = 5 } },
        .{ .incr = .{ .key = "c1", .delta = 2 } },
        .{ .set = .{ .key = "c2", .value = "abc", .tag = .string } },
        .{ .delete = .{ .key = "c2" } },
        .{ .incr = .{ .key = "c2", .delta = 3 } },
    }, 20);
    try std.testing.expect(r_mix.ok);
    try std.testing.expectEqual(@as(i64, 17), std.mem.readInt(i64, (try store.getAt("c1", 20)).?.value[0..8], .little));
    try std.testing.expectEqual(@as(i64, 3), std.mem.readInt(i64, (try store.getAt("c2", 20)).?.value[0..8], .little));

    // TypeMismatch inside batch.
    _ = try store.setAt("str", "abc", .string, 0, 20);
    try std.testing.expectError(error.TypeMismatch, store.batchAt(&.{.{ .incr = .{ .key = "str", .delta = 1 } }}, 20));
    try std.testing.expectError(error.TypeMismatch, store.batchAt(&.{
        .{ .set = .{ .key = "c1", .value = "abc", .tag = .string } },
        .{ .incr = .{ .key = "c1", .delta = 1 } },
    }, 20));

    // Validation & StoreFull.
    try std.testing.expectError(error.InvalidKey, store.setAt("", "v", .string, 0, 20));
    try std.testing.expectError(error.InvalidTtl, store.setAt("k", "v", .string, -1, 20));
    try std.testing.expectError(error.StoreFull, store.incrAt("extra", 1, 0, 20));

    var too_many: [MAX_BATCH_OPS + 1]BatchOp = undefined;
    for (&too_many) |*op| op.* = .{ .delete = .{ .key = "x" } };
    try std.testing.expectError(error.BatchTooLarge, store.batchAt(&too_many, 20));

    // Closed store errors.
    store.close();
    store.close();
    try std.testing.expectError(error.StoreClosed, store.getAt("hot", 20));
    try std.testing.expectError(error.StoreClosed, store.hasAt("hot", 20));
    try std.testing.expectError(error.StoreClosed, store.setAt("hot", "1", .string, 0, 20));
    try std.testing.expectError(error.StoreClosed, store.deleteAt("hot", 20));
    try std.testing.expectError(error.StoreClosed, store.incrAt("c1", 1, 0, 20));
    try std.testing.expectError(error.StoreClosed, store.batchAt(&.{}, 20));
    try std.testing.expectError(error.StoreClosed, store.listAt(std.testing.allocator, .{}, 20));
    try std.testing.expectError(error.StoreClosed, store.clearAt());
    try std.testing.expectError(error.StoreClosed, store.compactAt(20));
}

test "kv_store: clock-aware WAL recovery prunes expired keys before max_entries" {
    var disk = SimDisk.init(std.testing.allocator);
    defer disk.deinit();

    {
        var store = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 2 }, 100);
        defer store.deinit();
        _ = try store.setAt("t1", "v1", .string, 10, 100);
        _ = try store.setAt("t2", "v2", .string, 10, 100);
        // Lazily evict expired t1 and t2 at t=200, then fill both slots with live keys.
        try std.testing.expect((try store.getAt("t1", 200)) == null);
        try std.testing.expect((try store.getAt("t2", 200)) == null);
        _ = try store.setAt("live1", "a", .string, 0, 200);
        _ = try store.setAt("live2", "b", .string, 0, 200);
    }

    var reopened = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 2 }, 200);
    defer reopened.deinit();
    try std.testing.expectEqualStrings("a", (try reopened.getAt("live1", 200)).?.value);
    try std.testing.expectEqualStrings("b", (try reopened.getAt("live2", 200)).?.value);
    try std.testing.expect((try reopened.getAt("t1", 200)) == null);
    // Double deinit must be safe.
    reopened.deinit();
}

test "kv_store: WAL replay of delete, batch, and SimDisk compact" {
    var disk = SimDisk.init(std.testing.allocator);
    defer disk.deinit();

    {
        var store = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 16 }, 100);
        defer store.deinit();
        _ = try store.setAt("k1", "v1", .string, 0, 100);
        _ = try store.setAt("k2", "v2", .string, 0, 100);
        try std.testing.expect(try store.deleteAt("k1", 105));
        const br = try store.batchAt(&.{
            .{ .set = .{ .key = "k3", .value = "v3", .tag = .string } },
            .{ .delete = .{ .key = "k2" } },
            .{ .incr = .{ .key = "cnt", .delta = 7 } },
        }, 110);
        try std.testing.expect(br.ok);
    }

    {
        var reopened = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 16 }, 120);
        defer reopened.deinit();
        try std.testing.expect((try reopened.getAt("k1", 120)) == null);
        try std.testing.expect((try reopened.getAt("k2", 120)) == null);
        try std.testing.expectEqualStrings("v3", (try reopened.getAt("k3", 120)).?.value);
        try std.testing.expectEqual(@as(i64, 7), std.mem.readInt(i64, (try reopened.getAt("cnt", 120)).?.value[0..8], .little));
        _ = try reopened.compactAt(125);
        try std.testing.expectEqualStrings("v3", (try reopened.getAt("k3", 125)).?.value);
    }

    // Truncated frame header & truncated frame payload recovery.
    disk.truncateTail(disk.len());
    try std.testing.expectEqual(@as(u64, 0), disk.len());
    {
        var store = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 16 }, 200);
        defer store.deinit();
        _ = try store.setAt("keep", "yes", .string, 0, 200);
    }
    const good_len = disk.len();
    try disk.append(&[_]u8{ 0xFF, 0xFE, 0xFD }); // partial header
    {
        var reopened = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 16 }, 210);
        defer reopened.deinit();
        try std.testing.expectEqualStrings("yes", (try reopened.getAt("keep", 210)).?.value);
    }
    try std.testing.expectEqual(good_len, disk.len());

    // Valid frame header claiming payload larger than file -> truncated = true.
    var trunc_hdr: [FRAME_HEADER_SIZE]u8 = @splat(0);
    const fhdr = FrameHeader{
        .checksum = 0,
        .payload_len = 512,
        .version = 1,
        .kind = @backingInt(FrameKind.put),
        .op_count = 1,
    };
    fhdr.encode(&.{}, &trunc_hdr);
    try disk.append(&trunc_hdr);
    {
        var reopened = try KvStore.openSimAt(std.testing.allocator, &disk, .{ .max_entries = 16 }, 220);
        defer reopened.deinit();
        try std.testing.expectEqualStrings("yes", (try reopened.getAt("keep", 220)).?.value);
    }

    // Trigger KeyContext.eql (same & different indices) and FailingAllocator on listAt / compact.
    var store_mem = try KvStore.openMemory(std.testing.allocator, .{ .max_entries = 64 });
    defer store_mem.deinit();
    var kbuf: [16]u8 = undefined;
    for (0..40) |i| {
        const k = std.fmt.bufPrint(&kbuf, "key-{d}", .{i}) catch unreachable;
        _ = try store_mem.setAt(k, "val", .string, 0, 300);
    }
    _ = try store_mem.incrAt("counter", 5, 0, 300);
    for (0..24) |fail_idx| {
        var fa_state = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        const fa = fa_state.allocator();
        if (store_mem.listAt(fa, .{}, 300)) |items| {
            KvStore.freeListItems(fa, items);
        } else |_| {}
    }
}

test "kv_store: openFileCanonAt rejects symlink without re-resolving" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const base = "/tmp/ff_kv_canon_symlink_test";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var canon_base_buf: [perm.max_path]u8 = undefined;
    const canon_base = try perm.canonicalizeInput(base, &canon_base_buf);
    const target_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/target.kv", .{canon_base});
    defer std.testing.allocator.free(target_path);
    const link_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/link.kv", .{canon_base});
    defer std.testing.allocator.free(link_path);

    {
        var real_store = try KvStore.openFileCanonAt(std.testing.allocator, target_path, .{}, 100);
        defer real_store.deinit();
        _ = try real_store.setAt("k", "v", .string, 0, 100);
    }
    try std.Io.Dir.cwd().symLink(io, target_path, link_path, .{});
    try std.testing.expectError(error.OpenFailed, KvStore.openFileCanonAt(std.testing.allocator, link_path, .{}, 100));
}

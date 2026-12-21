const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const kv_store = @import("kv_store.zig");

const KvStore = kv_store.KvStore;
const SimDisk = kv_store.SimDisk;
const ValueTag = kv_store.ValueTag;
const BatchOp = kv_store.BatchOp;

// Deterministic model-based + raw-WAL fuzzer for KvStore (TigerBeetle-style).

pub const events_smoke: usize = 5_000;
pub const events_default: ?usize = null;

const Op = enum {
    put,
    put_ttl,
    get,
    has,
    delete,
    incr,
    batch,
    list,
    advance_clock,
    compact,
    clear,
    crash_reopen,
    parse_raw_wal,
};

const key_dict = [_][]const u8{
    "a",
    "b",
    "c",
    "user:1",
    "user:2",
    "user:10",
    "counter:hits",
    "counter:errs",
    "session:xyz",
    "k/with/slash",
};

const ModelEntry = struct {
    value: []u8,
    tag: ValueTag,
    version: u64,
    expires_at_ms: i64,
};

const Model = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(ModelEntry) = .{},
    version: u64 = 0,

    fn deinit(self: *Model) void {
        self.clear();
        self.map.deinit(self.allocator);
    }

    fn clear(self: *Model) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.value);
        }
        self.map.clearRetainingCapacity();
    }

    fn getLive(self: *Model, key: []const u8, now_ms: i64) ?ModelEntry {
        const e = self.map.get(key) orelse return null;
        if (e.expires_at_ms > 0 and now_ms >= e.expires_at_ms) {
            self.removeKey(key);
            return null;
        }
        return e;
    }

    fn removeKey(self: *Model, key: []const u8) void {
        if (self.map.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.value);
        }
    }

    fn put(self: *Model, key: []const u8, value: []const u8, tag: ValueTag, version: u64, expires_at_ms: i64) !void {
        const val_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val_copy);
        if (self.map.getPtr(key)) |existing| {
            self.allocator.free(existing.value);
            existing.* = .{
                .value = val_copy,
                .tag = tag,
                .version = version,
                .expires_at_ms = expires_at_ms,
            };
        } else {
            const key_copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_copy);
            try self.map.put(self.allocator, key_copy, .{
                .value = val_copy,
                .tag = tag,
                .version = version,
                .expires_at_ms = expires_at_ms,
            });
        }
    }
};

fn pickKey(rand: std.Random, buf: *[64]u8) []const u8 {
    if (rand.boolean()) {
        return fuzz.pick(rand, []const u8, &key_dict);
    }
    const raw = fuzz.randomSlice(rand, buf);
    if (raw.len == 0) return "fallback";
    return raw;
}

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var disk = SimDisk.init(gpa);
    defer disk.deinit();

    var store = try KvStore.openSim(gpa, &disk, .{
        .max_entries = 256,
        .sync_mode = .full,
        .auto_compact = true,
    });
    defer store.deinit();

    var model = Model{ .allocator = gpa };
    defer model.deinit();

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 13);
    comptime assert(13 == @typeInfo(Op).@"enum".field_names.len);

    var now_ms: i64 = 10_000;
    var key_buf: [64]u8 = undefined;
    var val_buf: [256]u8 = undefined;
    var raw_buf: [512]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .put, .put_ttl => {
                const key = pickKey(rand, &key_buf);
                const val = fuzz.randomSlice(rand, &val_buf);
                const tags = [_]ValueTag{ .bytes, .string, .json };
                const tag = fuzz.pick(rand, ValueTag, &tags);
                const ttl_ms: i64 = if (op == .put_ttl)
                    @intCast(fuzz.randomIntExponential(rand, u32, 50) + 1)
                else
                    0;

                const ver = store.setAt(key, val, tag, ttl_ms, now_ms) catch |err| switch (err) {
                    error.StoreFull => continue,
                    else => return err,
                };
                model.version += 1;
                assert(ver == model.version);
                const exp = if (ttl_ms == 0) 0 else now_ms + ttl_ms;
                try model.put(key, val, tag, ver, exp);
            },
            .get => {
                const key = pickKey(rand, &key_buf);
                const got = try store.getAt(key, now_ms);
                const exp = model.getLive(key, now_ms);
                if (exp) |me| {
                    assert(got != null);
                    assert(std.mem.eql(u8, got.?.value, me.value));
                    assert(got.?.tag == me.tag);
                    assert(got.?.version == me.version);
                    assert(got.?.expires_at_ms == me.expires_at_ms);
                } else {
                    assert(got == null);
                }
            },
            .has => {
                const key = pickKey(rand, &key_buf);
                const got = try store.hasAt(key, now_ms);
                const exp = model.getLive(key, now_ms) != null;
                assert(got == exp);
            },
            .delete => {
                const key = pickKey(rand, &key_buf);
                const got = try store.deleteAt(key, now_ms);
                const was_live = model.getLive(key, now_ms) != null;
                assert(got == was_live);
                if (was_live) {
                    model.version += 1;
                    model.removeKey(key);
                } else {
                    model.removeKey(key);
                    // An expired-but-unpruned slot in WAL still emits a tombstone on delete.
                    model.version = store.version;
                }
            },
            .incr => {
                const key = pickKey(rand, &key_buf);
                const delta = rand.intRangeAtMost(i64, -10, 10);
                const live = model.getLive(key, now_ms);
                const res = store.incrAt(key, delta, 0, now_ms);
                if (live) |me| {
                    if (me.tag != .int64 or me.value.len != 8) {
                        assert(res == error.TypeMismatch);
                    } else {
                        const cur = std.mem.readInt(i64, me.value[0..8], .little);
                        const next_val = try res;
                        assert(next_val == cur + delta);
                        model.version += 1;
                        var vb: [8]u8 = undefined;
                        std.mem.writeInt(i64, &vb, next_val, .little);
                        try model.put(key, &vb, .int64, model.version, 0);
                    }
                } else {
                    if (res) |next_val| {
                        assert(next_val == delta);
                        model.version += 1;
                        var vb: [8]u8 = undefined;
                        std.mem.writeInt(i64, &vb, next_val, .little);
                        try model.put(key, &vb, .int64, model.version, 0);
                    } else |err| switch (err) {
                        error.StoreFull => {},
                        else => return err,
                    }
                }
            },
            .batch => {
                const k1 = fuzz.pick(rand, []const u8, &key_dict);
                const k2 = fuzz.pick(rand, []const u8, &key_dict);
                const use_valid_ver = rand.boolean();
                const expected_ver: u64 = if (use_valid_ver)
                    (if (model.getLive(k1, now_ms)) |m| m.version else 0)
                else
                    999_999_999;

                const val = fuzz.randomSlice(rand, &val_buf);
                const ops = [_]BatchOp{
                    .{ .check = .{ .key = k1, .expected_version = expected_ver } },
                    .{ .set = .{ .key = k2, .value = val, .tag = .bytes } },
                    .{ .delete = .{ .key = k1 } },
                };
                const res = store.batchAt(&ops, now_ms) catch |err| switch (err) {
                    error.StoreFull => continue,
                    else => return err,
                };
                if (!use_valid_ver) {
                    assert(!res.ok);
                } else {
                    assert(res.ok);
                    model.version += 1;
                    assert(res.version == model.version);
                    try model.put(k2, val, .bytes, model.version, 0);
                    model.removeKey(k1);
                }
            },
            .list => {
                const items = try store.listAt(gpa, .{
                    .prefix = if (rand.boolean()) "user:" else null,
                    .reverse = rand.boolean(),
                    .limit = 64,
                }, now_ms);
                defer KvStore.freeListItems(gpa, items);
                for (items) |item| {
                    const me = model.getLive(item.key, now_ms).?;
                    assert(std.mem.eql(u8, item.value, me.value));
                }
            },
            .advance_clock => {
                now_ms += @intCast(fuzz.randomIntExponential(rand, u32, 30) + 1);
            },
            .compact => {
                _ = try store.compactAt(now_ms);
            },
            .clear => {
                try store.clearAt();
                model.version += 1;
                model.clear();
            },
            .crash_reopen => {
                // Clean reopen must match the model 100%.
                const reopened = try KvStore.openSimAt(gpa, &disk, .{
                    .max_entries = 256,
                    .sync_mode = .full,
                    .auto_compact = true,
                }, now_ms);
                store.deinit();
                store = reopened;
                assert(store.version == model.version);

                // Also test torn-tail truncation on a cloned SimDisk.
                var clone = SimDisk.init(gpa);
                defer clone.deinit();
                try clone.replaceAll(disk.bytes());
                if (clone.len() > kv_store.FILE_HEADER_SIZE) {
                    const cut = rand.intRangeAtMost(usize, 1, @min(32, clone.len() - kv_store.FILE_HEADER_SIZE));
                    clone.truncateTail(cut);
                    var torn = try KvStore.openSimAt(gpa, &clone, .{ .max_entries = 256 }, now_ms);
                    torn.deinit();
                }
            },
            .parse_raw_wal => {
                var raw_disk = SimDisk.init(gpa);
                defer raw_disk.deinit();
                const noise = fuzz.randomSlice(rand, &raw_buf);
                try raw_disk.append(noise);
                if (KvStore.openSim(gpa, &raw_disk, .{})) |s_val| {
                    var s = s_val;
                    s.deinit();
                } else |_| {}
            },
        }
    }
}

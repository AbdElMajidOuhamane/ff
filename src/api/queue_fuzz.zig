const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const queue_store = @import("queue_store.zig");

const QueueStore = queue_store.QueueStore;
const JobStatus = queue_store.JobStatus;

// Deterministic model-based fuzzer for SQLite-backed QueueStore.

pub const events_smoke: usize = 5_000;
pub const events_default: ?usize = null;

const Op = enum {
    enqueue,
    enqueue_delayed,
    enqueue_idempotent,
    claim,
    complete,
    fail,
    advance_clock,
    retry_dead,
    purge_completed,
    check_stats,
    check_backoff,
};

const ModelJob = struct {
    id: i64,
    name: []u8,
    status: JobStatus,
    priority: i32,
    attempts: u32,
    max_retries: u32,
    run_at: i64,
    lease_until: i64,
    idem_key: ?[]u8,
};

const queue_names = [_][]const u8{ "email", "webhook", "billing" };
const idem_keys = [_][]const u8{ "k1", "k2", "k3", "k4" };

const BASE_BACKOFF: u64 = 100;
const MAX_BACKOFF: u64 = 1000;
const VISIBILITY_TIMEOUT: u64 = 500;

fn freeModel(allocator: std.mem.Allocator, jobs: *std.ArrayListUnmanaged(ModelJob)) void {
    for (jobs.items) |j| {
        allocator.free(j.name);
        if (j.idem_key) |ik| allocator.free(ik);
    }
    jobs.deinit(allocator);
}

fn findModelJob(jobs: []ModelJob, id: i64) ?*ModelJob {
    for (jobs) |*j| {
        if (j.id == id) return j;
    }
    return null;
}

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var store = try QueueStore.open(gpa, ":memory:", .{
        .default_max_retries = 3,
        .base_backoff_ms = BASE_BACKOFF,
        .max_backoff_ms = MAX_BACKOFF,
        .visibility_timeout_ms = VISIBILITY_TIMEOUT,
    });
    defer store.deinit();

    var model_jobs: std.ArrayListUnmanaged(ModelJob) = .empty;
    defer freeModel(gpa, &model_jobs);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 11);
    comptime assert(11 == @typeInfo(Op).@"enum".field_names.len);

    var now_ms: i64 = 10_000;
    var payload_buf: [128]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        switch (op) {
            .enqueue, .enqueue_delayed, .enqueue_idempotent => {
                const name = fuzz.pick(rand, []const u8, &queue_names);
                const delay_ms: i64 = if (op == .enqueue_delayed)
                    @intCast(fuzz.randomIntExponential(rand, u32, 150) + 1)
                else
                    0;
                const priority = rand.intRangeAtMost(i32, -5, 10);
                const max_retries = rand.intRangeAtMost(u32, 0, 4);
                const ik: ?[]const u8 = if (op == .enqueue_idempotent)
                    fuzz.pick(rand, []const u8, &idem_keys)
                else
                    null;

                const raw_p = fuzz.randomSlice(rand, &payload_buf);
                _ = raw_p;
                const id = try store.enqueueAt(name, "{\"ok\":true}", .{
                    .delay_ms = delay_ms,
                    .max_retries = max_retries,
                    .priority = priority,
                    .idempotency_key = ik,
                }, now_ms);

                if (ik) |key| {
                    var found = false;
                    for (model_jobs.items) |mj| {
                        if (std.mem.eql(u8, mj.name, name) and mj.idem_key != null and std.mem.eql(u8, mj.idem_key.?, key)) {
                            assert(mj.id == id);
                            found = true;
                            break;
                        }
                    }
                    if (found) continue;
                }

                const name_copy = try gpa.dupe(u8, name);
                errdefer gpa.free(name_copy);
                const ik_copy = if (ik) |k| try gpa.dupe(u8, k) else null;
                try model_jobs.append(gpa, .{
                    .id = id,
                    .name = name_copy,
                    .status = .pending,
                    .priority = priority,
                    .attempts = 0,
                    .max_retries = max_retries,
                    .run_at = now_ms + delay_ms,
                    .lease_until = 0,
                    .idem_key = ik_copy,
                });
            },
            .claim => {
                const name = fuzz.pick(rand, []const u8, &queue_names);
                // Reclaim expired leases in model first.
                for (model_jobs.items) |*mj| {
                    if (std.mem.eql(u8, mj.name, name) and mj.status == .running and mj.lease_until > 0 and mj.lease_until <= now_ms) {
                        if (mj.attempts > mj.max_retries) {
                            mj.status = .dead;
                            mj.lease_until = 0;
                        } else {
                            const b = queue_store.computeBackoffMs(@max(1, mj.attempts), BASE_BACKOFF, MAX_BACKOFF);
                            mj.status = .pending;
                            mj.run_at = now_ms + @as(i64, @intCast(b));
                            mj.lease_until = 0;
                        }
                    }
                }

                // Find expected best candidate in model.
                var best: ?*ModelJob = null;
                for (model_jobs.items) |*mj| {
                    if (!std.mem.eql(u8, mj.name, name)) continue;
                    if (mj.status != .pending or mj.run_at > now_ms) continue;
                    if (best) |b| {
                        const better = (mj.priority > b.priority) or
                            (mj.priority == b.priority and mj.run_at < b.run_at) or
                            (mj.priority == b.priority and mj.run_at == b.run_at and mj.id < b.id);
                        if (better) best = mj;
                    } else {
                        best = mj;
                    }
                }

                const got_opt = try store.claimNextAt(gpa, name, now_ms);
                if (best) |b| {
                    assert(got_opt != null);
                    var got = got_opt.?;
                    defer got.deinit(gpa);
                    assert(got.id == b.id);
                    b.status = .running;
                    b.attempts += 1;
                    b.lease_until = now_ms + @as(i64, @intCast(VISIBILITY_TIMEOUT));
                    assert(got.attempts == b.attempts);
                } else {
                    assert(got_opt == null);
                }
            },
            .complete => {
                if (model_jobs.items.len == 0) continue;
                const mj = &model_jobs.items[rand.uintLessThan(usize, model_jobs.items.len)];
                const ok = try store.completeAt(mj.id, now_ms);
                if (mj.status == .running) {
                    assert(ok);
                    mj.status = .completed;
                    mj.lease_until = 0;
                } else {
                    assert(!ok);
                }
            },
            .fail => {
                if (model_jobs.items.len == 0) continue;
                const mj = &model_jobs.items[rand.uintLessThan(usize, model_jobs.items.len)];
                const res = try store.failAt(mj.id, "fuzz failure", now_ms);
                if (mj.status != .running) {
                    assert(res == .not_running);
                } else if (mj.attempts > mj.max_retries) {
                    assert(res == .dead);
                    mj.status = .dead;
                    mj.lease_until = 0;
                } else {
                    const b = queue_store.computeBackoffMs(@max(1, mj.attempts), BASE_BACKOFF, MAX_BACKOFF);
                    const next_run = now_ms + @as(i64, @intCast(b));
                    assert(res == .retry_at);
                    assert(res.retry_at == next_run);
                    mj.status = .pending;
                    mj.run_at = next_run;
                    mj.lease_until = 0;
                }
            },
            .advance_clock => {
                now_ms += @intCast(fuzz.randomIntExponential(rand, u32, 200) + 1);
            },
            .retry_dead => {
                if (model_jobs.items.len == 0) continue;
                const mj = &model_jobs.items[rand.uintLessThan(usize, model_jobs.items.len)];
                const ok = try store.retryDeadAt(mj.id, now_ms);
                if (mj.status == .dead) {
                    assert(ok);
                    mj.status = .pending;
                    mj.attempts = 0;
                    mj.run_at = now_ms;
                    mj.lease_until = 0;
                } else {
                    assert(!ok);
                }
            },
            .purge_completed => {
                const name = fuzz.pick(rand, []const u8, &queue_names);
                const removed = try store.purge(.completed, name);
                var expected: u64 = 0;
                var i: usize = 0;
                while (i < model_jobs.items.len) {
                    const mj = model_jobs.items[i];
                    if (mj.status == .completed and std.mem.eql(u8, mj.name, name)) {
                        gpa.free(mj.name);
                        if (mj.idem_key) |ik| gpa.free(ik);
                        _ = model_jobs.swapRemove(i);
                        expected += 1;
                    } else {
                        i += 1;
                    }
                }
                assert(removed == expected);
            },
            .check_stats => {
                const st = try store.stats(null);
                var p: u64 = 0;
                var r: u64 = 0;
                var c: u64 = 0;
                var d: u64 = 0;
                for (model_jobs.items) |mj| {
                    switch (mj.status) {
                        .pending => p += 1,
                        .running => r += 1,
                        .completed => c += 1,
                        .dead => d += 1,
                    }
                }
                assert(st.pending == p);
                assert(st.running == r);
                assert(st.completed == c);
                assert(st.dead == d);
                assert(st.total == model_jobs.items.len);
            },
            .check_backoff => {
                const att = rand.intRangeAtMost(u32, 1, 100);
                const base = rand.intRangeAtMost(u64, 1, 5000);
                const max_b = base + rand.intRangeAtMost(u64, 0, 100_000);
                const out = queue_store.computeBackoffMs(att, base, max_b);
                assert(out >= base);
                assert(out <= max_b);
            },
        }
    }
}

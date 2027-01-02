const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");
const loop_mod = @import("../event/loop.zig");
const microtasks = @import("../event/microtasks.zig");
const queue_store = @import("queue_store.zig");

const QueueStore = queue_store.QueueStore;
const JobStatus = queue_store.JobStatus;
const JobRecord = queue_store.JobRecord;

const gpa = std.heap.smp_allocator;

var queue_class_id: c.ClassID = 0;
var queue_class_registered: bool = false;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn nextConsumerGen(cur: u32) u32 {
    const n = cur +% 1;
    return if (n == 0) 1 else n;
}

const Consumer = struct {
    active: bool = false,
    gen: u32 = 0,
    name_buf: [queue_store.MAX_NAME_BYTES]u8 = undefined,
    name_len: u8 = 0,
    handler: c.Value = c.JS_UNDEFINED,
    concurrency: u32 = 1,
    in_flight: u32 = 0,
    poll_interval_ms: u64 = queue_store.DEFAULT_POLL_INTERVAL_MS,
    timer_slot: ?usize = null,
    initial_timer_slot: ?usize = null,

    fn nameSlice(self: *const Consumer) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const QueueWrap = struct {
    store: QueueStore,
    consumers: [queue_store.MAX_CONSUMERS_PER_QUEUE]Consumer = @splat(.{}),
    is_memory: bool = true,
    canon_buf: [perm.max_path]u8 = undefined,
    canon_len: usize = 0,

    fn canonPath(self: *const QueueWrap) []const u8 {
        return self.canon_buf[0..self.canon_len];
    }

    fn stopConsumerChecked(self: *QueueWrap, ctx: ?*c.Context, rt: ?*c.Runtime, idx: usize, expected_gen: u32) void {
        if (idx >= self.consumers.len) return;
        if (!self.consumers[idx].active) return;
        if (self.consumers[idx].gen != expected_gen) return;
        self.stopConsumer(ctx, rt, idx);
    }

    fn stopConsumer(self: *QueueWrap, ctx: ?*c.Context, rt: ?*c.Runtime, idx: usize) void {
        if (idx >= self.consumers.len) return;
        const con = &self.consumers[idx];
        if (!con.active) return;
        con.active = false;
        con.gen = nextConsumerGen(con.gen);
        if (loop_mod.timer_mgr) |tm| {
            if (con.timer_slot) |slot| {
                tm.clear(slot);
                con.timer_slot = null;
            }
            if (con.initial_timer_slot) |slot| {
                tm.clear(slot);
                con.initial_timer_slot = null;
            }
        }
        if (c.isUndefined(con.handler) == 0) {
            if (ctx) |cx| {
                c.freeValue(cx, con.handler);
            } else if (rt) |r| {
                c.freeValueRT(r, con.handler);
            }
            con.handler = c.JS_UNDEFINED;
        }
    }

    fn stopAll(self: *QueueWrap, ctx: ?*c.Context, rt: ?*c.Runtime) void {
        for (0..self.consumers.len) |i| {
            self.stopConsumer(ctx, rt, i);
        }
    }
};

fn checkQueuePerm(ctx: ?*c.Context, wrap: *const QueueWrap, need_write: bool) bool {
    if (wrap.is_memory) return true;
    const p = wrap.canonPath();
    if (need_write) {
        if (perm.global().checkPathCanon(.write, p) == .denied) {
            _ = deny.throw(ctx, "Queue", .write, p);
            return false;
        }
    } else {
        if (perm.global().checkPathCanon(.read, p) == .denied) {
            _ = deny.throw(ctx, "Queue", .read, p);
            return false;
        }
    }
    return true;
}

fn throwQueueErr(ctx: ?*c.Context, err: anyerror) c.Value {
    return switch (err) {
        error.StoreClosed => c.throwTypeError(ctx, "Queue is closed"),
        error.InvalidName => c.throwTypeError(ctx, "Queue job name must be 1..128 bytes"),
        error.PayloadTooLarge => c.throwRangeError(ctx, "Queue payload exceeds 1 MiB limit"),
        error.InvalidDelay => c.throwRangeError(ctx, "Queue delayMs must be >= 0"),
        error.InvalidRetries => c.throwRangeError(ctx, "Queue maxRetries must be between 0 and 100"),
        error.InvalidIdempotencyKey => c.throwTypeError(ctx, "Queue idempotencyKey must be 1..128 bytes"),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        else => blk: {
            const msg = @errorName(err);
            const mv = c.newStringLen(ctx, msg.ptr, msg.len);
            break :blk c.throw(ctx, mv);
        },
    };
}

fn getWrapOpaque(ctx: ?*c.Context, this_val: c.Value) ?*QueueWrap {
    const ptr = c.getOpaque2(ctx, this_val, queue_class_id) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn queueGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, queue_class_id) orelse return;
    const wrap: *QueueWrap = @ptrCast(@alignCast(ptr));
    for (&wrap.consumers) |*con| {
        if (con.active and c.isUndefined(con.handler) == 0) {
            c.markValue(rt, con.handler, mark_func);
        }
    }
}

fn queueFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, queue_class_id) orelse return;
    const wrap: *QueueWrap = @ptrCast(@alignCast(ptr));
    wrap.stopAll(null, rt);
    wrap.store.deinit();
    gpa.destroy(wrap);
}

fn buildJobObject(ctx: ?*c.Context, job: *const JobRecord) c.Value {
    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;

    _ = c.definePropertyValueStr(ctx, obj, "id", c.newInt64(ctx, job.id), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "name", c.newStringLen(ctx, job.name.ptr, job.name.len), c.PROP_C_W_E);

    const pz = gpa.allocSentinel(u8, job.payload.len, 0) catch {
        c.freeValue(ctx, obj);
        return c.throwOutOfMemory(ctx);
    };
    defer gpa.free(pz);
    @memcpy(pz, job.payload);
    const parsed = c.parseJSON(ctx, pz.ptr, job.payload.len, "<queue>");
    if (c.isException(parsed) != 0) {
        c.freeValue(ctx, obj);
        return c.JS_EXCEPTION;
    }
    _ = c.definePropertyValueStr(ctx, obj, "payload", parsed, c.PROP_C_W_E);

    const st_str = job.status.toStr();
    _ = c.definePropertyValueStr(ctx, obj, "status", c.newStringLen(ctx, st_str.ptr, st_str.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "priority", c.newInt32(ctx, job.priority), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "attempts", c.newUint32(ctx, job.attempts), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "maxRetries", c.newUint32(ctx, job.max_retries), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "runAt", c.newInt64(ctx, job.run_at), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "createdAt", c.newInt64(ctx, job.created_at), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, obj, "updatedAt", c.newInt64(ctx, job.updated_at), c.PROP_C_W_E);
    if (job.last_error) |err_s| {
        _ = c.definePropertyValueStr(ctx, obj, "lastError", c.newStringLen(ctx, err_s.ptr, err_s.len), c.PROP_C_W_E);
    } else {
        _ = c.definePropertyValueStr(ctx, obj, "lastError", c.JS_NULL, c.PROP_C_W_E);
    }
    return obj;
}

fn extractExceptionMsg(ctx: ?*c.Context, val: c.Value, buf: []u8) []const u8 {
    const str_v = c.toString(ctx, val);
    if (c.isException(str_v) != 0) {
        c.freeValue(ctx, c.getException(ctx));
        return "job failed";
    }
    defer c.freeValue(ctx, str_v);
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, str_v) orelse return "job failed";
    defer c.freeCString(ctx, ptr);
    const n = @min(len, buf.len);
    @memcpy(buf[0..n], ptr[0..n]);
    return buf[0..n];
}

// ── Async Job Settlement Callbacks ───────────────────────────────────────

fn onJobResolve(
    ctx: ?*c.Context,
    _: c.Value,
    _: c_int,
    _: [*c]c.Value,
    _: c_int,
    func_data: [*c]c.Value,
) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, func_data[0]) orelse return c.JS_UNDEFINED;
    var job_id: i64 = 0;
    var con_idx_i: i32 = 0;
    var con_gen_i: i64 = 0;
    _ = c.toInt64(ctx, &job_id, func_data[1]);
    _ = c.toInt32(ctx, &con_idx_i, func_data[2]);
    _ = c.toInt64(ctx, &con_gen_i, func_data[3]);
    const con_gen: u32 = if (con_gen_i > 0) @truncate(@as(u64, @intCast(con_gen_i))) else 0;

    if (con_idx_i >= 0 and con_idx_i < wrap.consumers.len) {
        const idx: usize = @intCast(con_idx_i);
        const same_gen = con_gen != 0 and wrap.consumers[idx].gen == con_gen;
        if (same_gen and wrap.consumers[idx].in_flight > 0) wrap.consumers[idx].in_flight -= 1;
        if (!wrap.store.closed) {
            _ = wrap.store.completeAt(job_id, nowMs()) catch |err| {
                std.debug.print("queue: completeAt failed for job {d}: {s}\n", .{ job_id, @errorName(err) });
            };
            if (same_gen and wrap.consumers[idx].active) {
                drainConsumer(ctx.?, func_data[0], wrap, idx);
            }
        }
    }
    return c.JS_UNDEFINED;
}

fn onJobReject(
    ctx: ?*c.Context,
    _: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
    _: c_int,
    func_data: [*c]c.Value,
) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, func_data[0]) orelse return c.JS_UNDEFINED;
    var job_id: i64 = 0;
    var con_idx_i: i32 = 0;
    var con_gen_i: i64 = 0;
    _ = c.toInt64(ctx, &job_id, func_data[1]);
    _ = c.toInt32(ctx, &con_idx_i, func_data[2]);
    _ = c.toInt64(ctx, &con_gen_i, func_data[3]);
    const con_gen: u32 = if (con_gen_i > 0) @truncate(@as(u64, @intCast(con_gen_i))) else 0;

    var err_buf: [queue_store.MAX_ERROR_BYTES]u8 = undefined;
    const msg = if (argc >= 1) extractExceptionMsg(ctx, argv[0], &err_buf) else "rejected";

    if (con_idx_i >= 0 and con_idx_i < wrap.consumers.len) {
        const idx: usize = @intCast(con_idx_i);
        const same_gen = con_gen != 0 and wrap.consumers[idx].gen == con_gen;
        if (same_gen and wrap.consumers[idx].in_flight > 0) wrap.consumers[idx].in_flight -= 1;
        if (!wrap.store.closed) {
            _ = wrap.store.failAt(job_id, msg, nowMs()) catch |err| {
                std.debug.print("queue: failAt failed for job {d}: {s}\n", .{ job_id, @errorName(err) });
            };
            if (same_gen and wrap.consumers[idx].active) {
                drainConsumer(ctx.?, func_data[0], wrap, idx);
            }
        }
    }
    return c.JS_UNDEFINED;
}

fn drainConsumer(ctx: *c.Context, queue_obj: c.Value, wrap: *QueueWrap, con_idx: usize) void {
    const con = &wrap.consumers[con_idx];
    while (con.active and !wrap.store.closed and con.in_flight < con.concurrency) {
        if (!wrap.is_memory and perm.global().checkPathCanon(.write, wrap.canonPath()) == .denied) break;
        const job_opt = wrap.store.claimNextAt(gpa, con.nameSlice(), nowMs()) catch |err| {
            std.debug.print("queue '{s}': claimNextAt failed: {s}\n", .{ con.nameSlice(), @errorName(err) });
            break;
        };
        var job = job_opt orelse break;
        defer job.deinit(gpa);

        const job_obj = buildJobObject(ctx, &job);
        if (c.isException(job_obj) != 0) {
            c.freeValue(ctx, c.getException(ctx));
            _ = wrap.store.failAt(job.id, "failed to decode job payload", nowMs()) catch |err| {
                std.debug.print("queue: failAt failed for job {d}: {s}\n", .{ job.id, @errorName(err) });
            };
            continue;
        }
        defer c.freeValue(ctx, job_obj);

        con.in_flight += 1;
        var args = [_]c.Value{job_obj};
        const res = c.call(ctx, con.handler, c.JS_UNDEFINED, 1, &args);

        if (c.isException(res) != 0) {
            const exc = c.getException(ctx);
            defer c.freeValue(ctx, exc);
            var err_buf: [queue_store.MAX_ERROR_BYTES]u8 = undefined;
            const msg = extractExceptionMsg(ctx, exc, &err_buf);
            if (con.in_flight > 0) con.in_flight -= 1;
            if (!wrap.store.closed) {
                _ = wrap.store.failAt(job.id, msg, nowMs()) catch |err| {
                    std.debug.print("queue: failAt failed for job {d}: {s}\n", .{ job.id, @errorName(err) });
                };
            }
            continue;
        }
        defer c.freeValue(ctx, res);

        if (c.isObject(res) != 0) {
            const then_fn = c.getPropertyStr(ctx, res, "then");
            defer c.freeValue(ctx, then_fn);
            if (c.isFunction(ctx, then_fn) != 0) {
                var data = [_]c.Value{
                    queue_obj,
                    c.newInt64(ctx, job.id),
                    c.newInt32(ctx, @intCast(con_idx)),
                    c.newInt64(ctx, @intCast(con.gen)),
                };
                const resolve_cb = c.newCFunctionData(ctx, onJobResolve, 1, 0, 4, &data);
                const reject_cb = c.newCFunctionData(ctx, onJobReject, 1, 0, 4, &data);
                defer {
                    c.freeValue(ctx, resolve_cb);
                    c.freeValue(ctx, reject_cb);
                }
                var then_args = [_]c.Value{ resolve_cb, reject_cb };
                const then_res = c.call(ctx, then_fn, res, 2, &then_args);
                if (c.isException(then_res) != 0) {
                    microtasks.reportUncaught(ctx, "Uncaught (in queue)");
                    if (con.in_flight > 0) con.in_flight -= 1;
                    if (!wrap.store.closed) {
                        _ = wrap.store.failAt(job.id, "then() threw", nowMs()) catch |err| {
                            std.debug.print("queue: failAt failed for job {d}: {s}\n", .{ job.id, @errorName(err) });
                        };
                    }
                } else {
                    c.freeValue(ctx, then_res);
                }
                continue;
            }
        }

        // Synchronous completion.
        if (con.in_flight > 0) con.in_flight -= 1;
        if (!wrap.store.closed) {
            _ = wrap.store.completeAt(job.id, nowMs()) catch |err| {
                std.debug.print("queue: completeAt failed for job {d}: {s}\n", .{ job.id, @errorName(err) });
            };
        }
    }
}

fn pollTrampoline(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return c.JS_UNDEFINED;
    const wrap = getWrapOpaque(ctx, argv[0]) orelse return c.JS_UNDEFINED;
    var con_idx_i: i32 = 0;
    var con_gen_i: i64 = 0;
    if (c.toInt32(ctx, &con_idx_i, argv[1]) != 0 or con_idx_i < 0 or con_idx_i >= wrap.consumers.len) {
        return c.JS_UNDEFINED;
    }
    if (c.toInt64(ctx, &con_gen_i, argv[2]) != 0 or con_gen_i <= 0) return c.JS_UNDEFINED;
    const idx: usize = @intCast(con_idx_i);
    const expected_gen: u32 = @truncate(@as(u64, @intCast(con_gen_i)));
    if (!wrap.consumers[idx].active or wrap.consumers[idx].gen != expected_gen) return c.JS_UNDEFINED;
    wrap.consumers[idx].initial_timer_slot = null;
    drainConsumer(ctx.?, argv[0], wrap, idx);
    return c.JS_UNDEFINED;
}

// ── Static Constructor: Queue.open(path?, options?) ──────────────────────

fn jsQueueOpen(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var path_owned: ?[]u8 = null;
    defer if (path_owned) |p| gpa.free(p);

    var path: []const u8 = ":memory:";
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "Queue.open: path must be a string");
        var plen: usize = 0;
        const pptr = c.toCStringLen(ctx, &plen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, pptr);
        const s = pptr[0..plen];
        if (s.len == 0) return c.throwTypeError(ctx, "Queue.open: empty path");
        if (std.mem.indexOfScalar(u8, s, 0) != null) return c.throwTypeError(ctx, "Queue.open: path contains a NUL byte");
        if (std.mem.startsWith(u8, s, "file:")) return c.throwTypeError(ctx, "Queue.open: URI filenames are not supported");
        path_owned = gpa.dupe(u8, s) catch return c.throwOutOfMemory(ctx);
        path = path_owned.?;
    }

    var opts: queue_store.OpenOptions = .{};
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isObject(argv[1]) == 0) return c.throwTypeError(ctx, "Queue.open: options must be an object");

        const poll_v = c.getPropertyStr(ctx, argv[1], "pollIntervalMs");
        defer c.freeValue(ctx, poll_v);
        if (c.isUndefined(poll_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, poll_v) != 0 or v < queue_store.MIN_POLL_INTERVAL_MS or v > queue_store.MAX_POLL_INTERVAL_MS) {
                return c.throwRangeError(ctx, "Queue.open: pollIntervalMs must be between 5 and 60000");
            }
            opts.poll_interval_ms = @intCast(v);
        }

        const mr_v = c.getPropertyStr(ctx, argv[1], "defaultMaxRetries");
        defer c.freeValue(ctx, mr_v);
        if (c.isUndefined(mr_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, mr_v) != 0 or v < 0 or v > queue_store.MAX_RETRIES_HARD) {
                return c.throwRangeError(ctx, "Queue.open: defaultMaxRetries must be between 0 and 100");
            }
            opts.default_max_retries = @intCast(v);
        }

        const bb_v = c.getPropertyStr(ctx, argv[1], "baseBackoffMs");
        defer c.freeValue(ctx, bb_v);
        if (c.isUndefined(bb_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, bb_v) != 0 or v < 1 or v > queue_store.MAX_BASE_BACKOFF_MS) {
                return c.throwRangeError(ctx, "Queue.open: baseBackoffMs must be >= 1");
            }
            opts.base_backoff_ms = @intCast(v);
        }

        const mb_v = c.getPropertyStr(ctx, argv[1], "maxBackoffMs");
        defer c.freeValue(ctx, mb_v);
        if (c.isUndefined(mb_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, mb_v) != 0 or v < opts.base_backoff_ms or v > queue_store.MAX_MAX_BACKOFF_MS) {
                return c.throwRangeError(ctx, "Queue.open: maxBackoffMs must be >= baseBackoffMs");
            }
            opts.max_backoff_ms = @intCast(v);
        }

        const vt_v = c.getPropertyStr(ctx, argv[1], "visibilityTimeoutMs");
        defer c.freeValue(ctx, vt_v);
        if (c.isUndefined(vt_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, vt_v) != 0 or v < queue_store.MIN_VISIBILITY_TIMEOUT_MS or v > queue_store.MAX_VISIBILITY_TIMEOUT_MS) {
                return c.throwRangeError(ctx, "Queue.open: visibilityTimeoutMs must be >= 100");
            }
            opts.visibility_timeout_ms = @intCast(v);
        }
    }

    const is_memory = std.mem.eql(u8, path, ":memory:");
    var canon_buf: [perm.max_path]u8 = undefined;
    const open_path: []const u8 = if (is_memory) path else blk: {
        const canon = perm.canonicalizeInput(path, &canon_buf) catch |err| {
            if (perm.global().checkPath(.read, path) == .denied)
                return deny.throw(ctx, "Queue.open", .read, path);
            if (perm.global().checkPath(.write, path) == .denied)
                return deny.throw(ctx, "Queue.open", .write, path);
            return throwQueueErr(ctx, err);
        };
        if (perm.global().checkPathCanon(.read, canon) == .denied)
            return deny.throw(ctx, "Queue.open", .read, canon);
        if (perm.global().checkPathCanon(.write, canon) == .denied)
            return deny.throw(ctx, "Queue.open", .write, canon);
        const parent = std.fs.path.dirname(canon) orelse "/";
        if (perm.global().checkPathCanon(.write, parent) == .denied)
            return deny.throw(ctx, "Queue.open", .write, parent);
        break :blk canon;
    };

    const wrap = gpa.create(QueueWrap) catch return c.throwOutOfMemory(ctx);
    wrap.* = .{
        .store = (if (is_memory)
            QueueStore.open(gpa, ":memory:", opts)
        else
            QueueStore.openCanon(gpa, open_path, opts)) catch |err| {
            gpa.destroy(wrap);
            return throwQueueErr(ctx, err);
        },
        .is_memory = is_memory,
    };
    if (!is_memory) {
        const n = @min(open_path.len, wrap.canon_buf.len);
        @memcpy(wrap.canon_buf[0..n], open_path[0..n]);
        wrap.canon_len = n;
    }

    const obj = c.newObjectClass(ctx, queue_class_id);
    if (c.isException(obj) != 0) {
        wrap.store.deinit();
        gpa.destroy(wrap);
        return obj;
    }
    c.setOpaque(obj, wrap);
    return obj;
}

// ── Prototype Methods ────────────────────────────────────────────────────

fn jsQueueEnqueue(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    if (argc < 2 or c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "Queue.enqueue(name, payload, options?) requires name and payload");

    var nlen: usize = 0;
    const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, nptr);

    if (c.isUndefined(argv[1]) != 0 or c.isSymbol(argv[1]) != 0 or c.isFunction(ctx, argv[1]) != 0) {
        return c.throwTypeError(ctx, "Queue.enqueue: payload must be JSON-serializable");
    }
    const json_val = c.jsonStringify(ctx, argv[1], c.JS_UNDEFINED, c.JS_UNDEFINED);
    if (c.isException(json_val) != 0) return c.JS_EXCEPTION;
    defer c.freeValue(ctx, json_val);
    if (c.isUndefined(json_val) != 0) return c.throwTypeError(ctx, "Queue.enqueue: payload must be JSON-serializable");

    var plen: usize = 0;
    const pptr = c.toCStringLen(ctx, &plen, json_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pptr);

    var opts: queue_store.EnqueueOptions = .{};
    var idem_owned: ?[]u8 = null;
    defer if (idem_owned) |ik| gpa.free(ik);

    if (argc >= 3 and c.isUndefined(argv[2]) == 0 and c.isNull(argv[2]) == 0) {
        if (c.isObject(argv[2]) == 0) return c.throwTypeError(ctx, "Queue.enqueue: options must be an object");

        const dl_v = c.getPropertyStr(ctx, argv[2], "delayMs");
        defer c.freeValue(ctx, dl_v);
        if (c.isUndefined(dl_v) == 0) {
            var d: i64 = 0;
            if (c.toInt64(ctx, &d, dl_v) != 0 or d < 0) return c.throwRangeError(ctx, "Queue.enqueue: delayMs must be >= 0");
            opts.delay_ms = d;
        }

        const mr_v = c.getPropertyStr(ctx, argv[2], "maxRetries");
        defer c.freeValue(ctx, mr_v);
        if (c.isUndefined(mr_v) == 0) {
            var mr: i64 = 0;
            if (c.toInt64(ctx, &mr, mr_v) != 0 or mr < 0 or mr > queue_store.MAX_RETRIES_HARD) {
                return c.throwRangeError(ctx, "Queue.enqueue: maxRetries must be between 0 and 100");
            }
            opts.max_retries = @intCast(mr);
        }

        const pr_v = c.getPropertyStr(ctx, argv[2], "priority");
        defer c.freeValue(ctx, pr_v);
        if (c.isUndefined(pr_v) == 0) {
            var pr: i32 = 0;
            if (c.toInt32(ctx, &pr, pr_v) != 0) return c.throwTypeError(ctx, "Queue.enqueue: priority must be an integer");
            opts.priority = pr;
        }

        const ik_v = c.getPropertyStr(ctx, argv[2], "idempotencyKey");
        defer c.freeValue(ctx, ik_v);
        if (c.isUndefined(ik_v) == 0 and c.isNull(ik_v) == 0) {
            if (c.isString(ik_v) == 0) return c.throwTypeError(ctx, "Queue.enqueue: idempotencyKey must be a string");
            var ilen: usize = 0;
            const iptr = c.toCStringLen(ctx, &ilen, ik_v) orelse return c.JS_EXCEPTION;
            defer c.freeCString(ctx, iptr);
            idem_owned = gpa.dupe(u8, iptr[0..ilen]) catch return c.throwOutOfMemory(ctx);
            opts.idempotency_key = idem_owned;
        }
    }

    const id = wrap.store.enqueueAt(nptr[0..nlen], pptr[0..plen], opts, nowMs()) catch |err| return throwQueueErr(ctx, err);
    return c.newInt64(ctx, id);
}

fn jsConsumerStop(
    ctx: ?*c.Context,
    _: c.Value,
    _: c_int,
    _: [*c]c.Value,
    _: c_int,
    func_data: [*c]c.Value,
) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, func_data[0]) orelse return c.JS_UNDEFINED;
    var con_idx_i: i32 = 0;
    var con_gen_i: i64 = 0;
    if (c.toInt32(ctx, &con_idx_i, func_data[1]) == 0 and c.toInt64(ctx, &con_gen_i, func_data[2]) == 0 and con_idx_i >= 0 and con_idx_i < wrap.consumers.len and con_gen_i > 0) {
        const expected_gen: u32 = @truncate(@as(u64, @intCast(con_gen_i)));
        wrap.stopConsumerChecked(ctx, c.getRuntime(ctx), @intCast(con_idx_i), expected_gen);
    }
    return c.JS_UNDEFINED;
}

fn jsQueueConsume(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    if (wrap.store.closed) return c.throwTypeError(ctx, "Queue is closed");
    if (argc < 2 or c.isString(argv[0]) == 0 or c.isFunction(ctx, argv[1]) == 0) {
        return c.throwTypeError(ctx, "Queue.consume(name, handler, options?) requires name and handler function");
    }

    var nlen: usize = 0;
    const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, nptr);
    if (nlen == 0 or nlen > queue_store.MAX_NAME_BYTES) return c.throwTypeError(ctx, "Queue job name must be 1..128 bytes");

    var concurrency: u32 = 1;
    var poll_ms: u64 = wrap.store.opts.poll_interval_ms;
    if (argc >= 3 and c.isUndefined(argv[2]) == 0 and c.isNull(argv[2]) == 0) {
        if (c.isObject(argv[2]) == 0) return c.throwTypeError(ctx, "Queue.consume: options must be an object");
        const conc_v = c.getPropertyStr(ctx, argv[2], "concurrency");
        defer c.freeValue(ctx, conc_v);
        if (c.isUndefined(conc_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, conc_v) != 0 or v < 1 or v > queue_store.MAX_CONCURRENCY) {
                return c.throwRangeError(ctx, "Queue.consume: concurrency must be between 1 and 16");
            }
            concurrency = @intCast(v);
        }
        const poll_v = c.getPropertyStr(ctx, argv[2], "pollIntervalMs");
        defer c.freeValue(ctx, poll_v);
        if (c.isUndefined(poll_v) == 0) {
            var v: i64 = 0;
            if (c.toInt64(ctx, &v, poll_v) != 0 or v < queue_store.MIN_POLL_INTERVAL_MS or v > queue_store.MAX_POLL_INTERVAL_MS) {
                return c.throwRangeError(ctx, "Queue.consume: pollIntervalMs must be between 5 and 60000");
            }
            poll_ms = @intCast(v);
        }
    }

    const free_idx: usize = for (wrap.consumers, 0..) |con, i| {
        if (!con.active) break i;
    } else return c.throwRangeError(ctx, "Queue: maximum 32 active consumers exceeded");

    const tm = loop_mod.timer_mgr orelse return c.throwTypeError(ctx, "Queue: event loop timer manager not initialized");
    const tramp_fn = c.newCFunction(ctx, pollTrampoline, "queuePoll", 3);
    defer c.freeValue(ctx, tramp_fn);

    const gen = nextConsumerGen(wrap.consumers[free_idx].gen);
    var tramp_args = [_]c.Value{
        this_val,
        c.newInt32(ctx, @intCast(free_idx)),
        c.newInt64(ctx, @intCast(gen)),
    };
    const interval_slot = tm.setInterval(ctx.?, tramp_fn, poll_ms, &tramp_args) catch {
        return c.throwRangeError(ctx, "Queue: timer table full");
    };
    const init_slot = tm.setTimeout(ctx.?, tramp_fn, 0, &tramp_args) catch null;

    const con = &wrap.consumers[free_idx];
    con.* = .{
        .active = true,
        .gen = gen,
        .name_len = @intCast(nlen),
        .handler = c.dupValue(ctx, argv[1]),
        .concurrency = concurrency,
        .in_flight = 0,
        .poll_interval_ms = poll_ms,
        .timer_slot = interval_slot,
        .initial_timer_slot = init_slot,
    };
    @memcpy(con.name_buf[0..nlen], nptr[0..nlen]);

    const handle = c.newObject(ctx);
    if (c.isException(handle) != 0) {
        wrap.stopConsumer(ctx, c.getRuntime(ctx), free_idx);
        return handle;
    }
    var stop_data = [_]c.Value{
        this_val,
        c.newInt32(ctx, @intCast(free_idx)),
        c.newInt64(ctx, @intCast(gen)),
    };
    const stop_fn = c.newCFunctionData(ctx, jsConsumerStop, 0, 0, 3, &stop_data);
    _ = c.definePropertyValueStr(ctx, handle, "stop", stop_fn, c.PROP_C_W_E);
    return handle;
}

fn jsQueueGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "Queue.get(jobId) requires jobId");
    var id: i64 = 0;
    if (c.toInt64(ctx, &id, argv[0]) != 0) return c.throwTypeError(ctx, "Queue.get: jobId must be an integer");

    var job = (wrap.store.getJob(gpa, id) catch |err| return throwQueueErr(ctx, err)) orelse return c.JS_NULL;
    defer job.deinit(gpa);
    return buildJobObject(ctx, &job);
}

fn jsQueueStats(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    var name_owned: ?[]u8 = null;
    defer if (name_owned) |n| gpa.free(n);

    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "Queue.stats: name must be a string");
        var nlen: usize = 0;
        const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, nptr);
        name_owned = gpa.dupe(u8, nptr[0..nlen]) catch return c.throwOutOfMemory(ctx);
    }

    const st = wrap.store.stats(name_owned) catch |err| return throwQueueErr(ctx, err);
    const out = c.newObject(ctx);
    if (c.isException(out) != 0) return out;
    _ = c.definePropertyValueStr(ctx, out, "pending", c.newInt64(ctx, @intCast(st.pending)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "running", c.newInt64(ctx, @intCast(st.running)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "completed", c.newInt64(ctx, @intCast(st.completed)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "dead", c.newInt64(ctx, @intCast(st.dead)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "total", c.newInt64(ctx, @intCast(st.total)), c.PROP_C_W_E);
    return out;
}

fn jsQueueDeadLetters(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, false)) return c.JS_EXCEPTION;
    var name_owned: ?[]u8 = null;
    defer if (name_owned) |n| gpa.free(n);

    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "Queue.deadLetters: name must be a string");
        var nlen: usize = 0;
        const nptr = c.toCStringLen(ctx, &nlen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, nptr);
        name_owned = gpa.dupe(u8, nptr[0..nlen]) catch return c.throwOutOfMemory(ctx);
    }

    var limit: u32 = 100;
    if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
        var lim: i64 = 0;
        if (c.toInt64(ctx, &lim, argv[1]) != 0 or lim < 0) return c.throwRangeError(ctx, "Queue.deadLetters: limit must be >= 0");
        limit = @intCast(@min(lim, queue_store.MAX_LIST_LIMIT));
    }

    const jobs = wrap.store.listDead(gpa, name_owned, limit) catch |err| return throwQueueErr(ctx, err);
    defer QueueStore.freeJobs(gpa, jobs);

    const arr = c.newArray(ctx);
    if (c.isException(arr) != 0) return arr;
    for (jobs, 0..) |*j, i| {
        const jo = buildJobObject(ctx, j);
        if (c.isException(jo) != 0) {
            c.freeValue(ctx, arr);
            return c.JS_EXCEPTION;
        }
        _ = c.setPropertyUint32(ctx, arr, @intCast(i), jo);
    }
    return arr;
}

fn jsQueueRetryDead(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, true)) return c.JS_EXCEPTION;
    if (argc < 1) return c.throwTypeError(ctx, "Queue.retryDead(jobId) requires jobId");
    var id: i64 = 0;
    if (c.toInt64(ctx, &id, argv[0]) != 0) return c.throwTypeError(ctx, "Queue.retryDead: jobId must be an integer");
    const ok = wrap.store.retryDeadAt(id, nowMs()) catch |err| return throwQueueErr(ctx, err);
    return if (ok) c.JS_TRUE else c.JS_FALSE;
}

fn jsQueuePurge(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    if (!checkQueuePerm(ctx, wrap, true)) return c.JS_EXCEPTION;

    var status: JobStatus = .completed;
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isString(argv[0]) == 0) return c.throwTypeError(ctx, "Queue.purge: status must be a string");
        var slen: usize = 0;
        const sptr = c.toCStringLen(ctx, &slen, argv[0]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, sptr);
        status = JobStatus.fromStr(sptr[0..slen]) orelse return c.throwTypeError(ctx, "Queue.purge: invalid status");
    }

    var name_owned: ?[]u8 = null;
    defer if (name_owned) |n| gpa.free(n);
    if (argc >= 2 and c.isUndefined(argv[1]) == 0 and c.isNull(argv[1]) == 0) {
        if (c.isString(argv[1]) == 0) return c.throwTypeError(ctx, "Queue.purge: name must be a string");
        var nlen: usize = 0;
        const nptr = c.toCStringLen(ctx, &nlen, argv[1]) orelse return c.JS_EXCEPTION;
        defer c.freeCString(ctx, nptr);
        name_owned = gpa.dupe(u8, nptr[0..nlen]) catch return c.throwOutOfMemory(ctx);
    }

    const removed = wrap.store.purge(status, name_owned) catch |err| return throwQueueErr(ctx, err);
    return c.newInt64(ctx, @intCast(removed));
}

fn jsQueueClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const wrap = getWrapOpaque(ctx, this_val) orelse return c.JS_EXCEPTION;
    wrap.stopAll(ctx, c.getRuntime(ctx));
    wrap.store.close();
    return c.JS_UNDEFINED;
}

// ── Setup ────────────────────────────────────────────────────────────────

pub fn setup(ctx: *c.Context) void {
    const rt = c.getRuntime(ctx);
    if (!queue_class_registered) {
        _ = c.newClassID(rt, &queue_class_id);
        queue_class_registered = true;
    }

    var q_def = c.ClassDef{
        .class_name = "Queue",
        .finalizer = queueFinalizer,
        .gc_mark = queueGcMark,
    };
    _ = c.newClass(rt, queue_class_id, &q_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "enqueue", c.newCFunction(ctx, jsQueueEnqueue, "enqueue", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "consume", c.newCFunction(ctx, jsQueueConsume, "consume", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "get", c.newCFunction(ctx, jsQueueGet, "get", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "stats", c.newCFunction(ctx, jsQueueStats, "stats", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "deadLetters", c.newCFunction(ctx, jsQueueDeadLetters, "deadLetters", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "retryDead", c.newCFunction(ctx, jsQueueRetryDead, "retryDead", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "purge", c.newCFunction(ctx, jsQueuePurge, "purge", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "close", c.newCFunction(ctx, jsQueueClose, "close", 0), c.PROP_C_W_E);
    c.setClassProto(ctx, queue_class_id, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const q_static = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, q_static, "open", c.newCFunction(ctx, jsQueueOpen, "open", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "Queue", q_static, c.PROP_C_W_E);
}

// ── Unit Tests ───────────────────────────────────────────────────────────

test "queue: QuickJS binding comprehensive round-trip and errors" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    setup(ctx);

    const script =
        \\(() => {
        \\  const q = Queue.open(":memory:", {
        \\    pollIntervalMs: 20,
        \\    defaultMaxRetries: 2,
        \\    baseBackoffMs: 10,
        \\    maxBackoffMs: 100,
        \\    visibilityTimeoutMs: 500,
        \\  });
        \\  const id1 = q.enqueue("email", { to: "a@b.com" }, { delayMs: 0, maxRetries: 1, priority: 5, idempotencyKey: "k1" });
        \\  const id2 = q.enqueue("email", { to: "a@b.com" }, { idempotencyKey: "k1" });
        \\  if (id1 !== id2) return false;
        \\  const j = q.get(id1);
        \\  if (!j || j.payload.to !== "a@b.com" || j.priority !== 5 || j.lastError !== null) return false;
        \\  if (q.get(999999) !== null) return false;
        \\  const stAll = q.stats();
        \\  const stOne = q.stats("email");
        \\  if (stAll.pending !== 1 || stOne.pending !== 1) return false;
        \\  if (q.deadLetters().length !== 0 || q.deadLetters("email", 5).length !== 0) return false;
        \\  if (q.retryDead(id1) !== false) return false;
        \\  if (q.purge() !== 0 || q.purge("pending", "email") !== 1) return false;
        \\  q.close();
        \\  const errs = [
        \\    () => Queue.open(""),
        \\    () => Queue.open("file:x"),
        \\    () => Queue.open("a\0b"),
        \\    () => Queue.open(123),
        \\    () => Queue.open(":memory:", 123),
        \\    () => Queue.open(":memory:", { pollIntervalMs: 1 }),
        \\    () => Queue.open(":memory:", { defaultMaxRetries: 101 }),
        \\    () => Queue.open(":memory:", { baseBackoffMs: 0 }),
        \\    () => Queue.open(":memory:", { baseBackoffMs: 100, maxBackoffMs: 10 }),
        \\    () => Queue.open(":memory:", { visibilityTimeoutMs: 10 }),
        \\    () => q.enqueue("x", {}),
        \\    () => q.enqueue(123, {}),
        \\    () => q.enqueue("x", undefined),
        \\    () => q.enqueue("x", {}, 123),
        \\    () => q.enqueue("x", {}, { delayMs: -1 }),
        \\    () => q.enqueue("x", {}, { maxRetries: 101 }),
        \\    () => q.enqueue("x", {}, { priority: "bad" }),
        \\    () => q.enqueue("x", {}, { idempotencyKey: 123 }),
        \\    () => q.consume("x", () => {}),
        \\    () => q.get(),
        \\    () => q.get("bad"),
        \\    () => q.stats(123),
        \\    () => q.deadLetters(123),
        \\    () => q.deadLetters("x", -1),
        \\    () => q.retryDead(),
        \\    () => q.purge(123),
        \\    () => q.purge("bogus"),
        \\    () => q.purge("completed", 123),
        \\  ];
        \\  for (const fn of errs) {
        \\    let threw = false;
        \\    try { fn(); } catch (_) { threw = true; }
        \\    if (!threw) return false;
        \\  }
        \\  return true;
        \\})()
    ;
    const res = c.eval(ctx, script.ptr, script.len, "<queue-test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
    c.runGC(rt);

    // Exercise nextConsumerGen wraparound, QueueWrap.stopConsumer + GC mark, and throwQueueErr fallback
    try std.testing.expectEqual(@as(u32, 1), nextConsumerGen(std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 2), nextConsumerGen(1));
    const err_val = throwQueueErr(ctx, error.Unexpected);
    try std.testing.expect(c.isException(err_val) != 0);
    c.freeValue(ctx, c.getException(ctx));

    // File-backed open hits permission check path when policy is default/restrictive
    const file_js =
        \\(() => {
        \\  try { const fq = Queue.open("/tmp/ff-cov-queue-test.db"); fq.close(); return "opened"; }
        \\  catch (e) { return "denied"; }
        \\})()
    ;
    const fres = c.eval(ctx, file_js.ptr, file_js.len, "<queue-file>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, fres);
    try std.testing.expect(c.isException(fres) == 0);
    // Clean up if test harness ran with open read/write perms
    _ = std.c.unlink("/tmp/ff-cov-queue-test.db");

    // Exercise active consumer slot cleanup and queueGcMark
    const wrap = try gpa.create(QueueWrap);
    wrap.* = .{ .store = try QueueStore.open(gpa, ":memory:", .{}) };
    const qobj = c.newObjectClass(ctx, queue_class_id);
    c.setOpaque(qobj, wrap);
    const noop = c.eval(ctx, "() => {}", 8, "<noop>", c.EVAL_TYPE_GLOBAL);
    wrap.consumers[0] = .{
        .active = true,
        .gen = 1,
        .name_len = 1,
        .handler = noop,
    };
    wrap.consumers[0].name_buf[0] = 'j';
    const g = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, g);
    _ = c.setPropertyStr(ctx, g, "__qmark", qobj);
    c.runGC(rt);
    wrap.stopConsumer(ctx, rt, 0);
    _ = c.setPropertyStr(ctx, g, "__qmark", c.JS_UNDEFINED);
    c.runGC(rt);
}

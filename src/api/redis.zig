//! QuickJS bindings for the native RESP2 Redis client (`Redis` + `redis` + `RedisPipeline`).
//! Enforces `--allow-net` at pool creation, coerces JS strings/numbers/booleans/
//! bigints/TypedArrays/ArrayBuffers into RESP2 bulk strings, and stages commands
//! onto Job arenas or pipeline buffers.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const resp2 = @import("../net/resp2.zig");
const redis_client = @import("../net/redis_client.zig");
const perm = @import("../security/permissions.zig");
const deny = @import("../security/deny.zig");

const gpa = std.heap.smp_allocator;

var redis_class_id: c.ClassID = 0;
var pipeline_class_id: c.ClassID = 0;
var default_pool: ?*redis_client.Pool = null;

const Pipeline = struct {
    pool: *redis_client.Pool,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    cmd_count: u32 = 0,
    executed: bool = false,

    fn destroy(self: *Pipeline) void {
        self.buf.deinit(gpa);
        self.pool.release();
        gpa.destroy(self);
    }
};

fn attachMethods(ctx: ?*c.Context, target: c.Value, is_pipeline: bool) void {
    const MethodDef = struct {
        name: [:0]const u8,
        func: *const fn (?*c.Context, c.Value, c_int, [*c]c.Value) callconv(.c) c.Value,
        argc: c_int,
    };
    const common = [_]MethodDef{
        .{ .name = "send", .func = jsSend, .argc = 1 },
        .{ .name = "ping", .func = jsPing, .argc = 1 },
        .{ .name = "get", .func = jsGet, .argc = 1 },
        .{ .name = "set", .func = jsSet, .argc = 3 },
        .{ .name = "del", .func = jsDel, .argc = 1 },
        .{ .name = "exists", .func = jsExists, .argc = 1 },
        .{ .name = "incr", .func = jsIncr, .argc = 1 },
        .{ .name = "decr", .func = jsDecr, .argc = 1 },
        .{ .name = "expire", .func = jsExpire, .argc = 2 },
        .{ .name = "ttl", .func = jsTtl, .argc = 1 },
        .{ .name = "mget", .func = jsMget, .argc = 1 },
        .{ .name = "mset", .func = jsMset, .argc = 2 },
        .{ .name = "hget", .func = jsHget, .argc = 2 },
        .{ .name = "hset", .func = jsHset, .argc = 3 },
        .{ .name = "hdel", .func = jsHdel, .argc = 2 },
        .{ .name = "hgetall", .func = jsHgetall, .argc = 1 },
        .{ .name = "lpush", .func = jsLpush, .argc = 2 },
        .{ .name = "rpush", .func = jsRpush, .argc = 2 },
        .{ .name = "lpop", .func = jsLpop, .argc = 1 },
        .{ .name = "rpop", .func = jsRpop, .argc = 1 },
        .{ .name = "lrange", .func = jsLrange, .argc = 3 },
        .{ .name = "sadd", .func = jsSadd, .argc = 2 },
        .{ .name = "srem", .func = jsSrem, .argc = 2 },
        .{ .name = "smembers", .func = jsSmembers, .argc = 1 },
    };
    for (common) |m| {
        const f = c.newCFunction(ctx, m.func, m.name.ptr, m.argc);
        _ = c.definePropertyValueStr(ctx, target, m.name.ptr, f, c.PROP_C_W_E);
    }
    if (is_pipeline) {
        const exec_fn = c.newCFunction(ctx, jsPipelineExec, "exec", 0);
        _ = c.definePropertyValueStr(ctx, target, "exec", exec_fn, c.PROP_C_W_E);
    } else {
        const pipe_fn = c.newCFunction(ctx, jsPipeline, "pipeline", 0);
        _ = c.definePropertyValueStr(ctx, target, "pipeline", pipe_fn, c.PROP_C_W_E);
        const conn_fn = c.newCFunction(ctx, jsConnect, "connect", 0);
        _ = c.definePropertyValueStr(ctx, target, "connect", conn_fn, c.PROP_C_W_E);
        const close_fn = c.newCFunction(ctx, jsClose, "close", 0);
        _ = c.definePropertyValueStr(ctx, target, "close", close_fn, c.PROP_C_W_E);
    }
}

pub fn setup(ctx: ?*c.Context) void {
    if (ctx) |c0| redis_client.setCtx(c0);

    {
        var def = c.ClassDef{
            .class_name = "Redis",
            .finalizer = redisFinalizer,
        };
        _ = c.newClassID(c.getRuntime(ctx), &redis_class_id);
        _ = c.newClass(c.getRuntime(ctx), redis_class_id, &def);
        const proto = c.newObject(ctx);
        attachMethods(ctx, proto, false);
        c.setClassProto(ctx, redis_class_id, proto);
    }

    {
        var pdef = c.ClassDef{
            .class_name = "RedisPipeline",
            .finalizer = pipelineFinalizer,
        };
        _ = c.newClassID(c.getRuntime(ctx), &pipeline_class_id);
        _ = c.newClass(c.getRuntime(ctx), pipeline_class_id, &pdef);
        const pproto = c.newObject(ctx);
        attachMethods(ctx, pproto, true);
        c.setClassProto(ctx, pipeline_class_id, pproto);
    }

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const redis_obj = c.newObject(ctx);
    attachMethods(ctx, redis_obj, false);
    _ = c.definePropertyValueStr(ctx, global, "redis", redis_obj, c.PROP_C_W_E);

    const ctor_fn = c.newCFunction2(ctx, redisCtor, "Redis", 1, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, global, "Redis", ctor_fn, c.PROP_C_W_E);
}

pub fn deinit() void {
    if (default_pool) |p| {
        p.destroy();
        default_pool = null;
    }
}

fn redisFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, redis_class_id) orelse return;
    const pool: *redis_client.Pool = @ptrCast(@alignCast(ptr));
    pool.destroyFromFinalizer(rt);
}

fn pipelineFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, pipeline_class_id) orelse return;
    const pipe: *Pipeline = @ptrCast(@alignCast(ptr));
    pipe.destroy();
}

// ── Config & Pool Creation ───────────────────────────────────────────────────

fn checkNetPerm(ctx: ?*c.Context, host: []const u8, port: u16) bool {
    if (perm.global().checkNet(host, port) == .denied) {
        var detail_buf: [300]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "{s}:{d}", .{ host, port }) catch host;
        _ = deny.throw(ctx, "Redis", .net, detail);
        return false;
    }
    return true;
}

fn dupPropStr(ctx: ?*c.Context, obj: c.Value, name: [*:0]const u8) !?[]u8 {
    const val = c.getPropertyStr(ctx, obj, name);
    defer c.freeValue(ctx, val);
    if (c.isUndefined(val) != 0 or c.isNull(val) != 0) return null;
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, val) orelse return error.InvalidArg;
    defer c.freeCString(ctx, ptr);
    return try gpa.dupe(u8, ptr[0..len]);
}

fn configFromJs(ctx: ?*c.Context, arg: c.Value) !redis_client.Config {
    if (c.isUndefined(arg) != 0 or c.isNull(arg) != 0) {
        const env_url = std.c.getenv("REDIS_URL");
        const raw: []const u8 = if (env_url) |p| std.mem.span(p) else "redis://127.0.0.1:6379";
        return configFromUrl(raw, redis_client.DEFAULT_POOL_CONNS);
    }
    if (c.isString(arg) != 0) {
        var len: usize = 0;
        const ptr = c.toCStringLen(ctx, &len, arg) orelse return error.InvalidArg;
        defer c.freeCString(ctx, ptr);
        return configFromUrl(ptr[0..len], redis_client.DEFAULT_POOL_CONNS);
    }
    if (c.isObject(arg) != 0) {
        const url_val = c.getPropertyStr(ctx, arg, "url");
        defer c.freeValue(ctx, url_val);

        var max_conns: usize = redis_client.DEFAULT_POOL_CONNS;
        const max_val = c.getPropertyStr(ctx, arg, "max");
        defer c.freeValue(ctx, max_val);
        if (c.isNumber(max_val) != 0) {
            var m: i32 = 0;
            if (c.toInt32(ctx, &m, max_val) == 0 and m >= 1) {
                max_conns = @min(@as(usize, @intCast(m)), redis_client.MAX_POOL_CONNS);
            }
        }

        if (c.isString(url_val) != 0) {
            var len: usize = 0;
            const ptr = c.toCStringLen(ctx, &len, url_val) orelse return error.InvalidArg;
            defer c.freeCString(ctx, ptr);
            return configFromUrl(ptr[0..len], max_conns);
        }

        const host = (try dupPropStr(ctx, arg, "host")) orelse try gpa.dupe(u8, "127.0.0.1");
        errdefer gpa.free(host);
        if (host.len == 0 or host.len > resp2.MAX_HOST_LEN) return error.InvalidUrl;

        var port: u16 = resp2.DEFAULT_PORT;
        const port_val = c.getPropertyStr(ctx, arg, "port");
        defer c.freeValue(ctx, port_val);
        if (c.isNumber(port_val) != 0) {
            var p_i32: i32 = 0;
            if (c.toInt32(ctx, &p_i32, port_val) != 0 or p_i32 < 1 or p_i32 > 65535) {
                return error.InvalidUrl;
            }
            port = @intCast(p_i32);
        }

        var db: u8 = 0;
        const db_val = c.getPropertyStr(ctx, arg, "db");
        defer c.freeValue(ctx, db_val);
        if (c.isNumber(db_val) != 0) {
            var db_i32: i32 = 0;
            if (c.toInt32(ctx, &db_i32, db_val) != 0 or db_i32 < 0 or db_i32 > resp2.MAX_DB) {
                return error.InvalidUrl;
            }
            db = @intCast(db_i32);
        }

        const tls_val = c.getPropertyStr(ctx, arg, "tls");
        defer c.freeValue(ctx, tls_val);
        const tls = c.toBool(ctx, tls_val) > 0;

        const username = try dupPropStr(ctx, arg, "username");
        errdefer if (username) |u| gpa.free(u);
        const password = try dupPropStr(ctx, arg, "password");

        return .{
            .host = host,
            .port = port,
            .username = username,
            .password = password,
            .db = db,
            .tls = tls,
            .max_conns = max_conns,
        };
    }
    return error.InvalidArg;
}

fn configFromUrl(raw: []const u8, max_conns: usize) !redis_client.Config {
    const parsed = try resp2.parseUrl(raw);
    const host = try gpa.dupe(u8, parsed.host);
    errdefer gpa.free(host);
    const username = if (parsed.username) |u| try gpa.dupe(u8, u) else null;
    errdefer if (username) |u| gpa.free(u);
    const password = if (parsed.password) |p| try gpa.dupe(u8, p) else null;
    return .{
        .host = host,
        .port = parsed.port,
        .username = username,
        .password = password,
        .db = parsed.db,
        .tls = parsed.tls,
        .max_conns = max_conns,
    };
}

fn getOrCreateDefaultPool(ctx: ?*c.Context) ?*redis_client.Pool {
    if (default_pool) |p| return p;
    var cfg = configFromJs(ctx, c.JS_UNDEFINED) catch {
        _ = c.throwTypeError(ctx, "invalid REDIS_URL");
        return null;
    };
    if (!checkNetPerm(ctx, cfg.host, cfg.port)) {
        cfg.deinit();
        return null;
    }
    const pool = redis_client.Pool.create(cfg) catch {
        cfg.deinit();
        _ = c.throwOutOfMemory(ctx);
        return null;
    };
    default_pool = pool;
    return pool;
}

const Target = union(enum) {
    pool: *redis_client.Pool,
    pipe: *Pipeline,
};

fn resolveTarget(ctx: ?*c.Context, this_val: c.Value) ?Target {
    if (c.isObject(this_val) != 0) {
        if (c.getOpaque2(ctx, this_val, pipeline_class_id)) |p| {
            return .{ .pipe = @ptrCast(@alignCast(p)) };
        }
        if (c.getOpaque2(ctx, this_val, redis_class_id)) |p| {
            return .{ .pool = @ptrCast(@alignCast(p)) };
        }
    }
    const pool = getOrCreateDefaultPool(ctx) orelse return null;
    return .{ .pool = pool };
}

fn redisCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    _ = new_target;
    const arg0 = if (argc >= 1) argv[0] else c.JS_UNDEFINED;
    var cfg = configFromJs(ctx, arg0) catch {
        return c.throwTypeError(ctx, "invalid Redis URL or options");
    };
    if (!checkNetPerm(ctx, cfg.host, cfg.port)) {
        cfg.deinit();
        return c.JS_EXCEPTION;
    }
    const pool = redis_client.Pool.create(cfg) catch {
        cfg.deinit();
        return c.throwOutOfMemory(ctx);
    };
    const obj = c.newObjectClass(ctx, redis_class_id);
    if (c.isException(obj) != 0) {
        pool.destroy();
        return obj;
    }
    _ = c.setOpaque(obj, pool);
    return obj;
}

// ── Argument Coercion & Command Dispatch ─────────────────────────────────────

fn jsArgToBytes(
    ctx: ?*c.Context,
    val: c.Value,
    alloc: std.mem.Allocator,
) ![]const u8 {
    // TypedArray (Uint8Array, Buffer, etc.)
    {
        var byte_off: usize = 0;
        var byte_len: usize = 0;
        var bpe: usize = 0;
        const ab_val = c.getTypedArrayBuffer(ctx, val, &byte_off, &byte_len, &bpe);
        if (c.isException(ab_val) != 0) {
            const exc = c.getException(ctx);
            c.freeValue(ctx, exc);
        } else {
            defer c.freeValue(ctx, ab_val);
            var total_len: usize = 0;
            if (c.getArrayBuffer(ctx, &total_len, ab_val)) |ptr| {
                return try alloc.dupe(u8, ptr[byte_off .. byte_off + byte_len]);
            }
        }
    }
    // Raw ArrayBuffer
    {
        var total_len: usize = 0;
        if (c.getArrayBuffer(ctx, &total_len, val)) |ptr| {
            return try alloc.dupe(u8, ptr[0..total_len]);
        } else {
            const exc = c.getException(ctx);
            if (c.isUndefined(exc) == 0) c.freeValue(ctx, exc);
        }
    }
    // Fallback: string / number / boolean / bigint -> ToString
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, val) orelse return error.InvalidArg;
    defer c.freeCString(ctx, ptr);
    return try alloc.dupe(u8, ptr[0..len]);
}

fn dispatchSlices(
    ctx: ?*c.Context,
    this_val: c.Value,
    args: []const []const u8,
    hgetall_obj: bool,
) c.Value {
    const target = resolveTarget(ctx, this_val) orelse return c.JS_EXCEPTION;
    switch (target) {
        .pipe => |pipe| {
            if (pipe.executed) {
                return c.throwTypeError(ctx, "pipeline already executed");
            }
            resp2.encodeCommand(&pipe.buf, gpa, args) catch {
                return c.throwOutOfMemory(ctx);
            };
            pipe.cmd_count += 1;
            return c.dupValue(ctx, this_val);
        },
        .pool => |pool| {
            if (pool.closed or pool.destroyed) {
                return c.throwTypeError(ctx, "Redis client is closed");
            }
            var cap: [2]c.Value = undefined;
            const promise = c.newPromiseCapability(ctx, &cap);
            if (c.isException(promise) != 0) return promise;

            if (perm.global().checkNet(pool.config.host, pool.config.port) == .denied) {
                const msg = "PermissionDenied: redis requires --allow-net";
                var err_arg = [_]c.Value{c.newStringLen(ctx, msg.ptr, msg.len)};
                const ret = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &err_arg);
                c.freeValue(ctx, ret);
                c.freeValue(ctx, err_arg[0]);
                c.freeValue(ctx, cap[0]);
                c.freeValue(ctx, cap[1]);
                return promise;
            }

            const job = pool.acquireJob() catch {
                c.freeValue(ctx, cap[0]);
                c.freeValue(ctx, cap[1]);
                c.freeValue(ctx, promise);
                return c.throwOutOfMemory(ctx);
            };
            job.resolve = cap[0];
            job.reject = cap[1];
            job.hgetall_obj = hgetall_obj;

            var enc: std.ArrayListUnmanaged(u8) = .empty;
            resp2.encodeCommand(&enc, job.arena.allocator(), args) catch {
                pool.releaseJob(job);
                c.freeValue(ctx, promise);
                return c.throwOutOfMemory(ctx);
            };
            job.encoded = enc.items;
            job.expected_replies = 1;
            pool.submit(job);
            return promise;
        },
    }
}

fn dispatchCmdJs(
    ctx: ?*c.Context,
    this_val: c.Value,
    cmd: []const u8,
    argc: c_int,
    argv: [*c]c.Value,
    hgetall_obj: bool,
) c.Value {
    const n: usize = @intCast(@max(@as(c_int, 0), argc));
    if (n + 1 > resp2.MAX_ARRAY_LEN) {
        return c.throwRangeError(ctx, "too many Redis arguments");
    }

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const alloc = scratch.allocator();

    const args = alloc.alloc([]const u8, n + 1) catch return c.throwOutOfMemory(ctx);
    args[0] = cmd;
    for (0..n) |i| {
        args[i + 1] = jsArgToBytes(ctx, argv[i], alloc) catch {
            return c.throwTypeError(ctx, "invalid Redis argument");
        };
    }
    return dispatchSlices(ctx, this_val, args, hgetall_obj);
}

// ── JS Methods ───────────────────────────────────────────────────────────────

fn jsConnect(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const target = resolveTarget(ctx, this_val) orelse return c.JS_EXCEPTION;
    switch (target) {
        .pool => |pool| {
            if (perm.global().checkNet(pool.config.host, pool.config.port) == .denied) {
                return deny.throw(ctx, "redis.connect", .net, pool.config.host);
            }
            pool.warmConnect() catch return c.throwTypeError(ctx, "failed to connect");
            return c.JS_UNDEFINED;
        },
        .pipe => return c.throwTypeError(ctx, "connect() not supported on pipeline"),
    }
}

fn jsClose(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const target = resolveTarget(ctx, this_val) orelse return c.JS_EXCEPTION;
    switch (target) {
        .pool => |pool| {
            pool.close();
            return c.JS_UNDEFINED;
        },
        .pipe => return c.throwTypeError(ctx, "close() not supported on pipeline"),
    }
}

fn jsPipeline(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const target = resolveTarget(ctx, this_val) orelse return c.JS_EXCEPTION;
    const pool = switch (target) {
        .pool => |p| p,
        .pipe => return c.throwTypeError(ctx, "cannot nest pipelines"),
    };
    const pipe = gpa.create(Pipeline) catch return c.throwOutOfMemory(ctx);
    pool.retain();
    pipe.* = .{ .pool = pool };
    const obj = c.newObjectClass(ctx, pipeline_class_id);
    if (c.isException(obj) != 0) {
        pipe.destroy();
        return obj;
    }
    _ = c.setOpaque(obj, pipe);
    return obj;
}

fn jsPipelineExec(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, pipeline_class_id) orelse
        return c.throwTypeError(ctx, "not a RedisPipeline");
    const pipe: *Pipeline = @ptrCast(@alignCast(ptr));
    if (pipe.executed) return c.throwTypeError(ctx, "pipeline already executed");
    pipe.executed = true;

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return promise;

    if (pipe.cmd_count == 0) {
        const empty = c.newArray(ctx);
        var args = [_]c.Value{empty};
        const ret = c.call(ctx, cap[0], c.JS_UNDEFINED, 1, &args);
        c.freeValue(ctx, ret);
        c.freeValue(ctx, empty);
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        return promise;
    }

    const pool = pipe.pool;
    if (perm.global().checkNet(pool.config.host, pool.config.port) == .denied) {
        const msg = "PermissionDenied: redis.pipeline requires --allow-net";
        var err_arg = [_]c.Value{c.newStringLen(ctx, msg.ptr, msg.len)};
        const ret = c.call(ctx, cap[1], c.JS_UNDEFINED, 1, &err_arg);
        c.freeValue(ctx, ret);
        c.freeValue(ctx, err_arg[0]);
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        return promise;
    }
    const job = pool.acquireJob() catch {
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        c.freeValue(ctx, promise);
        return c.throwOutOfMemory(ctx);
    };
    job.resolve = cap[0];
    job.reject = cap[1];
    job.is_pipeline = true;
    job.expected_replies = pipe.cmd_count;
    job.encoded = job.dupe(pipe.buf.items) catch {
        pool.releaseJob(job);
        c.freeValue(ctx, promise);
        return c.throwOutOfMemory(ctx);
    };
    pool.submit(job);
    return promise;
}

fn jsSend(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "send() requires at least 1 argument");
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, ptr);
    return dispatchCmdJs(ctx, this_val, ptr[0..len], argc - 1, argv + 1, false);
}

fn jsPing(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    return dispatchCmdJs(ctx, this_val, "PING", @min(argc, 1), argv, false);
}

fn jsGet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "get() requires key");
    return dispatchCmdJs(ctx, this_val, "GET", 1, argv, false);
}

fn jsSet(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "set() requires key and value");
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const alloc = scratch.allocator();

    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    list.append(alloc, "SET") catch return c.throwOutOfMemory(ctx);
    list.append(alloc, jsArgToBytes(ctx, argv[0], alloc) catch return c.throwTypeError(ctx, "invalid key")) catch return c.throwOutOfMemory(ctx);
    list.append(alloc, jsArgToBytes(ctx, argv[1], alloc) catch return c.throwTypeError(ctx, "invalid value")) catch return c.throwOutOfMemory(ctx);

    if (argc >= 3 and c.isObject(argv[2]) != 0) {
        const opts = argv[2];
        const ex_val = c.getPropertyStr(ctx, opts, "ex");
        defer c.freeValue(ctx, ex_val);
        if (c.isUndefined(ex_val) == 0 and c.isNull(ex_val) == 0) {
            list.append(alloc, "EX") catch return c.throwOutOfMemory(ctx);
            list.append(alloc, jsArgToBytes(ctx, ex_val, alloc) catch return c.throwTypeError(ctx, "invalid ex")) catch return c.throwOutOfMemory(ctx);
        }
        const px_val = c.getPropertyStr(ctx, opts, "px");
        defer c.freeValue(ctx, px_val);
        if (c.isUndefined(px_val) == 0 and c.isNull(px_val) == 0) {
            list.append(alloc, "PX") catch return c.throwOutOfMemory(ctx);
            list.append(alloc, jsArgToBytes(ctx, px_val, alloc) catch return c.throwTypeError(ctx, "invalid px")) catch return c.throwOutOfMemory(ctx);
        }
        const nx_val = c.getPropertyStr(ctx, opts, "nx");
        defer c.freeValue(ctx, nx_val);
        if (c.toBool(ctx, nx_val) > 0) {
            list.append(alloc, "NX") catch return c.throwOutOfMemory(ctx);
        }
        const xx_val = c.getPropertyStr(ctx, opts, "xx");
        defer c.freeValue(ctx, xx_val);
        if (c.toBool(ctx, xx_val) > 0) {
            list.append(alloc, "XX") catch return c.throwOutOfMemory(ctx);
        }
    }
    return dispatchSlices(ctx, this_val, list.items, false);
}

fn jsDel(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "del() requires at least 1 key");
    return dispatchCmdJs(ctx, this_val, "DEL", argc, argv, false);
}

fn jsExists(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "exists() requires at least 1 key");
    return dispatchCmdJs(ctx, this_val, "EXISTS", argc, argv, false);
}

fn jsIncr(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "incr() requires key");
    return dispatchCmdJs(ctx, this_val, "INCR", 1, argv, false);
}

fn jsDecr(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "decr() requires key");
    return dispatchCmdJs(ctx, this_val, "DECR", 1, argv, false);
}

fn jsExpire(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "expire() requires key and seconds");
    return dispatchCmdJs(ctx, this_val, "EXPIRE", 2, argv, false);
}

fn jsTtl(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "ttl() requires key");
    return dispatchCmdJs(ctx, this_val, "TTL", 1, argv, false);
}

fn jsMget(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "mget() requires at least 1 key");
    return dispatchCmdJs(ctx, this_val, "MGET", argc, argv, false);
}

fn jsMset(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2 or @mod(argc, 2) != 0) return c.throwTypeError(ctx, "mset() requires key/value pairs");
    return dispatchCmdJs(ctx, this_val, "MSET", argc, argv, false);
}

fn jsHget(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "hget() requires key and field");
    return dispatchCmdJs(ctx, this_val, "HGET", 2, argv, false);
}

fn jsHset(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3 or @mod(argc - 1, 2) != 0) return c.throwTypeError(ctx, "hset() requires key and field/value pairs");
    return dispatchCmdJs(ctx, this_val, "HSET", argc, argv, false);
}

fn jsHdel(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "hdel() requires key and at least 1 field");
    return dispatchCmdJs(ctx, this_val, "HDEL", argc, argv, false);
}

fn jsHgetall(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "hgetall() requires key");
    return dispatchCmdJs(ctx, this_val, "HGETALL", 1, argv, true);
}

fn jsLpush(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "lpush() requires key and at least 1 value");
    return dispatchCmdJs(ctx, this_val, "LPUSH", argc, argv, false);
}

fn jsRpush(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "rpush() requires key and at least 1 value");
    return dispatchCmdJs(ctx, this_val, "RPUSH", argc, argv, false);
}

fn jsLpop(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "lpop() requires key");
    return dispatchCmdJs(ctx, this_val, "LPOP", 1, argv, false);
}

fn jsRpop(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "rpop() requires key");
    return dispatchCmdJs(ctx, this_val, "RPOP", 1, argv, false);
}

fn jsLrange(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return c.throwTypeError(ctx, "lrange() requires key, start, stop");
    return dispatchCmdJs(ctx, this_val, "LRANGE", 3, argv, false);
}

fn jsSadd(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "sadd() requires key and at least 1 member");
    return dispatchCmdJs(ctx, this_val, "SADD", argc, argv, false);
}

fn jsSrem(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "srem() requires key and at least 1 member");
    return dispatchCmdJs(ctx, this_val, "SREM", argc, argv, false);
}

fn jsSmembers(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "smembers() requires key");
    return dispatchCmdJs(ctx, this_val, "SMEMBERS", 1, argv, false);
}

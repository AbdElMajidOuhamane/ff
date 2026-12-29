//! Built-in CircuitBreaker and exponential-backoff retry primitives.
//! Pure-Zig state machines with compile-time bounds and debug/safe invariants,
//! paired with QuickJS bindings for `CircuitBreaker` and `retry()`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const gpa = std.heap.smp_allocator;

pub const MAX_RETRIES_CAP: u32 = 100;
pub const DEFAULT_RETRIES: u32 = 3;
pub const DEFAULT_BASE_DELAY_MS: u64 = 100;
pub const DEFAULT_MAX_DELAY_MS: u64 = 30_000;
pub const MAX_DELAY_CAP_MS: u64 = 3_600_000;

pub const State = enum(u8) {
    closed = 0,
    open = 1,
    half_open = 2,

    pub fn asStr(self: State) []const u8 {
        return switch (self) {
            .closed => "closed",
            .open => "open",
            .half_open => "half-open",
        };
    }
};

pub const CircuitBreakerState = struct {
    state: State = .closed,
    failure_threshold: u32 = 5,
    success_threshold: u32 = 2,
    reset_timeout_ms: i64 = 30_000,
    half_open_max_calls: u32 = 1,
    failure_count: u32 = 0,
    success_count: u32 = 0,
    half_open_in_flight: u32 = 0,
    opened_at_ms: i64 = 0,
    total_calls: u64 = 0,
    total_failures: u64 = 0,
    total_rejected: u64 = 0,

    pub fn checkInvariants(self: *const CircuitBreakerState) void {
        if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
        assert(self.failure_threshold >= 1);
        assert(self.success_threshold >= 1);
        assert(self.reset_timeout_ms >= 1);
        assert(self.half_open_max_calls >= 1);
        assert(self.half_open_in_flight <= self.half_open_max_calls);
        switch (self.state) {
            .closed => {
                assert(self.failure_count < self.failure_threshold);
                assert(self.success_count == 0);
                assert(self.half_open_in_flight == 0);
            },
            .open => {
                assert(self.half_open_in_flight == 0);
                assert(self.success_count == 0);
            },
            .half_open => {
                assert(self.success_count < self.success_threshold);
            },
        }
    }

    pub fn effectiveState(self: *const CircuitBreakerState, now_ms: i64) State {
        self.checkInvariants();
        if (self.state == .open and now_ms >= self.opened_at_ms and
            (now_ms - self.opened_at_ms) >= self.reset_timeout_ms)
        {
            return .half_open;
        }
        return self.state;
    }

    pub fn allow(self: *CircuitBreakerState, now_ms: i64) bool {
        self.checkInvariants();
        defer self.checkInvariants();
        self.total_calls += 1;

        switch (self.state) {
            .closed => return true,
            .open => {
                if (now_ms >= self.opened_at_ms and (now_ms - self.opened_at_ms) >= self.reset_timeout_ms) {
                    self.state = .half_open;
                    self.failure_count = 0;
                    self.success_count = 0;
                    self.half_open_in_flight = 1;
                    return true;
                }
                self.total_rejected += 1;
                return false;
            },
            .half_open => {
                if (self.half_open_in_flight < self.half_open_max_calls) {
                    self.half_open_in_flight += 1;
                    return true;
                }
                self.total_rejected += 1;
                return false;
            },
        }
    }

    pub fn recordSuccess(self: *CircuitBreakerState, _: i64) void {
        self.checkInvariants();
        defer self.checkInvariants();

        switch (self.state) {
            .closed => {
                self.failure_count = 0;
            },
            .open => {},
            .half_open => {
                if (self.half_open_in_flight > 0) self.half_open_in_flight -= 1;
                self.success_count += 1;
                if (self.success_count >= self.success_threshold) {
                    self.state = .closed;
                    self.failure_count = 0;
                    self.success_count = 0;
                    self.half_open_in_flight = 0;
                }
            },
        }
    }

    pub fn recordFailure(self: *CircuitBreakerState, now_ms: i64) void {
        self.checkInvariants();
        defer self.checkInvariants();
        self.total_failures += 1;

        switch (self.state) {
            .closed => {
                self.failure_count += 1;
                if (self.failure_count >= self.failure_threshold) {
                    self.state = .open;
                    self.opened_at_ms = now_ms;
                    self.failure_count = 0;
                    self.success_count = 0;
                    self.half_open_in_flight = 0;
                }
            },
            .half_open => {
                self.state = .open;
                self.opened_at_ms = now_ms;
                self.failure_count = 0;
                self.success_count = 0;
                self.half_open_in_flight = 0;
            },
            .open => {
                self.opened_at_ms = now_ms;
            },
        }
    }

    pub fn reset(self: *CircuitBreakerState) void {
        self.checkInvariants();
        defer self.checkInvariants();
        self.state = .closed;
        self.failure_count = 0;
        self.success_count = 0;
        self.half_open_in_flight = 0;
        self.opened_at_ms = 0;
    }
};

comptime {
    assert(@sizeOf(State) == 1);
    assert(@sizeOf(CircuitBreakerState) <= 96);
    assert(MAX_RETRIES_CAP == 100);
    assert(DEFAULT_RETRIES <= MAX_RETRIES_CAP);
    assert(DEFAULT_BASE_DELAY_MS <= DEFAULT_MAX_DELAY_MS);
    assert(DEFAULT_MAX_DELAY_MS <= MAX_DELAY_CAP_MS);
}

pub fn computeRetryDelayMs(attempt: u32, base_ms: u64, max_ms: u64, jitter: bool, rand_u64: u64) u64 {
    const shift: u6 = @intCast(@min(attempt, 30));
    const mult = @as(u64, 1) << shift;
    const raw = base_ms *| mult;
    const capped = @min(raw, max_ms);
    const out = if (jitter and capped > 0) rand_u64 % (capped + 1) else capped;
    assert(out <= max_ms);
    return out;
}

fn monotonicNowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn randomU64() u64 {
    var buf: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&buf);
    return std.mem.readInt(u64, &buf, .little);
}

// ── QuickJS Bindings ────────────────────────────────────────────────────────

var cb_class_id: c.ClassID = 0;

fn cbFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, cb_class_id) orelse return;
    const st: *CircuitBreakerState = @ptrCast(@alignCast(ptr));
    gpa.destroy(st);
}

fn getCbState(ctx: ?*c.Context, this_val: c.Value) ?*CircuitBreakerState {
    const ptr = c.getOpaque2(ctx, this_val, cb_class_id) orelse {
        _ = c.throwTypeError(ctx, "Illegal invocation");
        return null;
    };
    return @ptrCast(@alignCast(ptr));
}

fn readPosU32Opt(ctx: ?*c.Context, obj: c.Value, key: [*:0]const u8, default_val: u32, err_msg: [*:0]const u8) !u32 {
    const v = c.getPropertyStr(ctx, obj, key);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isNull(v) != 0) return default_val;
    var n: i64 = 0;
    if (c.toInt64(ctx, &n, v) != 0 or n < 1 or n > std.math.maxInt(u32)) {
        _ = c.throwRangeError(ctx, err_msg);
        return error.JsException;
    }
    return @intCast(n);
}

fn cbCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "CircuitBreaker must be called with 'new'");
    }
    var st = CircuitBreakerState{};
    if (argc >= 1 and c.isUndefined(argv[0]) == 0 and c.isNull(argv[0]) == 0) {
        if (c.isObject(argv[0]) == 0) {
            return c.throwTypeError(ctx, "CircuitBreaker options must be an object");
        }
        st.failure_threshold = readPosU32Opt(ctx, argv[0], "failureThreshold", 5, "failureThreshold must be >= 1") catch return c.JS_EXCEPTION;
        st.success_threshold = readPosU32Opt(ctx, argv[0], "successThreshold", 2, "successThreshold must be >= 1") catch return c.JS_EXCEPTION;
        const rt_v = c.getPropertyStr(ctx, argv[0], "resetTimeoutMs");
        defer c.freeValue(ctx, rt_v);
        if (c.isUndefined(rt_v) == 0 and c.isNull(rt_v) == 0) {
            var rt_ms: i64 = 0;
            if (c.toInt64(ctx, &rt_ms, rt_v) != 0 or rt_ms < 1) {
                return c.throwRangeError(ctx, "resetTimeoutMs must be >= 1");
            }
            st.reset_timeout_ms = rt_ms;
        }
        st.half_open_max_calls = readPosU32Opt(ctx, argv[0], "halfOpenMaxCalls", 1, "halfOpenMaxCalls must be >= 1") catch return c.JS_EXCEPTION;
    }
    st.checkInvariants();

    const ptr = gpa.create(CircuitBreakerState) catch return c.throwOutOfMemory(ctx);
    ptr.* = st;

    const proto = c.getPropertyStr(ctx, new_target, "prototype");
    const use_proto = if (c.isException(proto) != 0 or c.isObject(proto) == 0) blk: {
        c.freeValue(ctx, proto);
        break :blk c.getClassProto(ctx, cb_class_id);
    } else proto;
    defer c.freeValue(ctx, use_proto);

    const obj = c.newObjectProtoClass(ctx, use_proto, cb_class_id);
    if (c.isException(obj) != 0) {
        gpa.destroy(ptr);
        return obj;
    }
    c.setOpaque(obj, ptr);
    return obj;
}

fn cbCanExecute(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    return if (st.allow(monotonicNowMs())) c.JS_TRUE else c.JS_FALSE;
}

fn cbRecordSuccess(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    st.recordSuccess(monotonicNowMs());
    return c.JS_UNDEFINED;
}

fn cbRecordFailure(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    st.recordFailure(monotonicNowMs());
    return c.JS_UNDEFINED;
}

fn cbReset(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    st.reset();
    return c.JS_UNDEFINED;
}

fn cbGetState(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    const s = st.effectiveState(monotonicNowMs()).asStr();
    return c.newStringLen(ctx, s.ptr, s.len);
}

fn cbStats(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const st = getCbState(ctx, this_val) orelse return c.JS_EXCEPTION;
    const eff = st.effectiveState(monotonicNowMs()).asStr();
    const out = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, out, "state", c.newStringLen(ctx, eff.ptr, eff.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "failures", c.newUint32(ctx, st.failure_count), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "successes", c.newUint32(ctx, st.success_count), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "totalCalls", c.newInt64(ctx, @intCast(st.total_calls)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "totalFailures", c.newInt64(ctx, @intCast(st.total_failures)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, out, "totalRejected", c.newInt64(ctx, @intCast(st.total_rejected)), c.PROP_C_W_E);
    return out;
}

fn jsRetryDelay(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 4) return c.throwTypeError(ctx, "__ff_retry_delay requires 4 args");
    var attempt: i64 = 0;
    var base_ms: i64 = 0;
    var max_ms: i64 = 0;
    if (c.toInt64(ctx, &attempt, argv[0]) != 0 or attempt < 0) return c.throwRangeError(ctx, "invalid attempt");
    if (c.toInt64(ctx, &base_ms, argv[1]) != 0 or base_ms < 0) return c.throwRangeError(ctx, "invalid baseDelayMs");
    if (c.toInt64(ctx, &max_ms, argv[2]) != 0 or max_ms < 0) return c.throwRangeError(ctx, "invalid maxDelayMs");
    const jitter = c.toBool(ctx, argv[3]) > 0;
    const delay = computeRetryDelayMs(@intCast(@min(attempt, 30)), @intCast(base_ms), @intCast(max_ms), jitter, randomU64());
    return c.newInt64(ctx, @intCast(delay));
}

const cb_class_def = c.ClassDef{
    .class_name = "CircuitBreaker",
    .finalizer = cbFinalizer,
    .gc_mark = null,
    .call = null,
    .exotic = null,
};

const JS_HELPERS =
    \\(() => {
    \\  CircuitBreaker.prototype.exec = async function exec(fn) {
    \\    if (typeof fn !== 'function') throw new TypeError('CircuitBreaker.exec requires a function');
    \\    if (!this.canExecute()) {
    \\      const err = new Error('Circuit breaker is open');
    \\      err.code = 'CIRCUIT_OPEN';
    \\      throw err;
    \\    }
    \\    try {
    \\      const res = await fn();
    \\      this.recordSuccess();
    \\      return res;
    \\    } catch (err) {
    \\      this.recordFailure();
    \\      throw err;
    \\    }
    \\  };
    \\
    \\  function abortError(signal) {
    \\    if (signal && signal.reason !== undefined) return signal.reason;
    \\    const e = new Error('The operation was aborted');
    \\    e.name = 'AbortError';
    \\    return e;
    \\  }
    \\
    \\  function sleepMs(ms, signal) {
    \\    if (ms <= 0) return Promise.resolve();
    \\    return new Promise((resolve, reject) => {
    \\      if (signal && signal.aborted) { reject(abortError(signal)); return; }
    \\      let tid = null;
    \\      const onAbort = () => {
    \\        if (tid !== null) clearTimeout(tid);
    \\        reject(abortError(signal));
    \\      };
    \\      if (signal && typeof signal.addEventListener === 'function') {
    \\        signal.addEventListener('abort', onAbort, { once: true });
    \\      }
    \\      tid = setTimeout(() => {
    \\        if (signal && typeof signal.removeEventListener === 'function') {
    \\          signal.removeEventListener('abort', onAbort);
    \\        }
    \\        resolve();
    \\      }, ms);
    \\    });
    \\  }
    \\
    \\  globalThis.retry = async function retry(fn, opts = {}) {
    \\    if (typeof fn !== 'function') throw new TypeError('retry requires a function');
    \\    const retries = opts.retries !== undefined ? opts.retries : 3;
    \\    if (!Number.isInteger(retries) || retries < 0 || retries > 100) {
    \\      throw new RangeError('retries must be an integer between 0 and 100');
    \\    }
    \\    const baseDelayMs = opts.baseDelayMs !== undefined ? opts.baseDelayMs : 100;
    \\    const maxDelayMs = opts.maxDelayMs !== undefined ? opts.maxDelayMs : 30000;
    \\    if (typeof baseDelayMs !== 'number' || baseDelayMs < 0 || baseDelayMs > 3600000) {
    \\      throw new RangeError('baseDelayMs must be between 0 and 3600000');
    \\    }
    \\    if (typeof maxDelayMs !== 'number' || maxDelayMs < 0 || maxDelayMs > 3600000) {
    \\      throw new RangeError('maxDelayMs must be between 0 and 3600000');
    \\    }
    \\    const jitter = opts.jitter !== undefined ? !!opts.jitter : true;
    \\    const signal = opts.signal;
    \\    const shouldRetry = opts.shouldRetry;
    \\    const onRetry = opts.onRetry;
    \\    for (let attempt = 0; attempt <= retries; attempt++) {
    \\      if (signal && signal.aborted) throw abortError(signal);
    \\      try {
    \\        return await fn(attempt);
    \\      } catch (err) {
    \\        if (attempt >= retries) throw err;
    \\        if (shouldRetry && !shouldRetry(err, attempt)) throw err;
    \\        const delayMs = __ff_retry_delay(attempt, baseDelayMs, maxDelayMs, jitter);
    \\        if (onRetry) await onRetry(err, attempt, delayMs);
    \\        await sleepMs(delayMs, signal);
    \\      }
    \\    }
    \\  };
    \\})();
;

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (cb_class_id == 0) _ = c.newClassID(rt, &cb_class_id);
    _ = c.newClass(rt, cb_class_id, &cb_class_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "canExecute", c.newCFunction(ctx, cbCanExecute, "canExecute", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "recordSuccess", c.newCFunction(ctx, cbRecordSuccess, "recordSuccess", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "recordFailure", c.newCFunction(ctx, cbRecordFailure, "recordFailure", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "reset", c.newCFunction(ctx, cbReset, "reset", 0), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "stats", c.newCFunction(ctx, cbStats, "stats", 0), c.PROP_C_W_E);
    const state_atom = c.newAtom(ctx, "state");
    defer c.freeAtom(ctx, state_atom);
    _ = c.definePropertyGetSet(
        ctx,
        proto,
        state_atom,
        c.newCFunction(ctx, cbGetState, "get state", 0),
        c.JS_UNDEFINED,
        c.PROP_CONFIGURABLE,
    );
    c.setClassProto(ctx, cb_class_id, c.dupValue(ctx, proto));

    const ctor = c.newCFunction2(ctx, cbCtor, "CircuitBreaker", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.freeValue(ctx, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "CircuitBreaker", ctor, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "__ff_retry_delay", c.newCFunction(ctx, jsRetryDelay, "__ff_retry_delay", 4), c.PROP_C_W_E);

    const res = c.eval(ctx, JS_HELPERS.ptr, JS_HELPERS.len, "<resilience>", c.EVAL_TYPE_GLOBAL);
    assert(c.isException(res) == 0);
    c.freeValue(ctx, res);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "CircuitBreakerState lifecycle and invariants" {
    var cb = CircuitBreakerState{
        .failure_threshold = 3,
        .success_threshold = 2,
        .reset_timeout_ms = 1000,
        .half_open_max_calls = 1,
    };
    cb.checkInvariants();

    // Closed -> Open after 3 failures
    try std.testing.expect(cb.allow(100));
    cb.recordFailure(100);
    try std.testing.expect(cb.allow(110));
    cb.recordFailure(110);
    try std.testing.expectEqual(State.closed, cb.effectiveState(110));
    try std.testing.expect(cb.allow(120));
    cb.recordFailure(120);
    try std.testing.expectEqual(State.open, cb.effectiveState(120));

    // Rejected while open before resetTimeoutMs
    try std.testing.expect(!cb.allow(500));
    try std.testing.expect(!cb.allow(1119));
    try std.testing.expectEqual(@as(u64, 2), cb.total_rejected);

    // Open -> Half-open after resetTimeoutMs (only 1 concurrent probe)
    try std.testing.expectEqual(State.half_open, cb.effectiveState(1120));
    try std.testing.expect(cb.allow(1120));
    try std.testing.expect(!cb.allow(1121));

    // Probe failure trips back to open
    cb.recordFailure(1125);
    try std.testing.expectEqual(State.open, cb.effectiveState(1125));
    try std.testing.expect(!cb.allow(1500));

    // Second recovery: 2 successes -> closed
    try std.testing.expect(cb.allow(2125));
    cb.recordSuccess(2130);
    try std.testing.expectEqual(State.half_open, cb.effectiveState(2130));
    try std.testing.expect(cb.allow(2130));
    cb.recordSuccess(2135);
    try std.testing.expectEqual(State.closed, cb.effectiveState(2135));

    // Reset restores closed
    cb.recordFailure(2200);
    cb.reset();
    try std.testing.expectEqual(State.closed, cb.state);
    try std.testing.expectEqual(@as(u32, 0), cb.failure_count);

    // Open-state recordSuccess (no-op) & recordFailure (refreshes opened_at_ms)
    cb.recordFailure(3000);
    cb.recordFailure(3000);
    cb.recordFailure(3000);
    try std.testing.expectEqual(State.open, cb.state);
    cb.recordSuccess(3010);
    try std.testing.expectEqual(State.open, cb.state);
    cb.recordFailure(3500);
    try std.testing.expectEqual(@as(i64, 3500), cb.opened_at_ms);

    // half_open_max_calls > 1
    var cb2 = CircuitBreakerState{ .failure_threshold = 1, .success_threshold = 2, .reset_timeout_ms = 50, .half_open_max_calls = 2 };
    cb2.recordFailure(100);
    try std.testing.expect(cb2.allow(150));
    try std.testing.expect(cb2.allow(150));
    try std.testing.expect(!cb2.allow(150));
}

test "computeRetryDelayMs exponential growth, saturation, and jitter" {
    try std.testing.expectEqual(@as(u64, 100), computeRetryDelayMs(0, 100, 1000, false, 0));
    try std.testing.expectEqual(@as(u64, 200), computeRetryDelayMs(1, 100, 1000, false, 0));
    try std.testing.expectEqual(@as(u64, 400), computeRetryDelayMs(2, 100, 1000, false, 0));
    try std.testing.expectEqual(@as(u64, 1000), computeRetryDelayMs(10, 100, 1000, false, 0));
    try std.testing.expectEqual(@as(u64, 0), computeRetryDelayMs(5, 0, 1000, true, 999));

    const j = computeRetryDelayMs(2, 100, 1000, true, 12345);
    try std.testing.expect(j <= 400);
}

test "QuickJS CircuitBreaker and validation errors" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const cb = new CircuitBreaker({ failureThreshold: 2, successThreshold: 1, resetTimeoutMs: 5 });
        \\  if (cb.state !== 'closed') return false;
        \\  if (!cb.canExecute()) return false;
        \\  cb.recordSuccess();
        \\  cb.recordFailure();
        \\  if (cb.state !== 'closed') return false;
        \\  cb.recordFailure();
        \\  if (cb.state !== 'open') return false;
        \\  if (cb.canExecute()) return false;
        \\  const t0 = Date.now();
        \\  while (Date.now() - t0 < 10) {}
        \\  if (cb.state !== 'half-open') return false;
        \\  const st = cb.stats();
        \\  if (st.totalFailures !== 2 || st.totalRejected !== 1) return false;
        \\  cb.reset();
        \\  if (cb.state !== 'closed') return false;
        \\  if (__ff_retry_delay(1, 10, 100, false) !== 20) return false;
        \\  Reflect.construct(CircuitBreaker, [], Object.assign(function(){}, { prototype: 123 }));
        \\  let errs = 0;
        \\  try { CircuitBreaker(); } catch (_) { errs++; }
        \\  try { new CircuitBreaker({ failureThreshold: 0 }); } catch (_) { errs++; }
        \\  try { new CircuitBreaker({ successThreshold: 0 }); } catch (_) { errs++; }
        \\  try { new CircuitBreaker({ resetTimeoutMs: 0 }); } catch (_) { errs++; }
        \\  try { new CircuitBreaker({ halfOpenMaxCalls: 0 }); } catch (_) { errs++; }
        \\  try { new CircuitBreaker(42); } catch (_) { errs++; }
        \\  try { CircuitBreaker.prototype.stats.call({}); } catch (_) { errs++; }
        \\  try { __ff_retry_delay(1); } catch (_) { errs++; }
        \\  try { __ff_retry_delay(-1, 10, 100, false); } catch (_) { errs++; }
        \\  try { __ff_retry_delay(1, -1, 100, false); } catch (_) { errs++; }
        \\  try { __ff_retry_delay(1, 10, -1, false); } catch (_) { errs++; }
        \\  return errs === 11 && typeof retry === 'function';
        \\})();
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    try std.testing.expect(c.isException(res) == 0);
    try std.testing.expect(c.toBool(ctx, res) == 1);
}

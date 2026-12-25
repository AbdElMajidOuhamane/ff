const std = @import("std");
const assert = std.debug.assert;

// Pure-Zig TigerStyle PubSub / BroadcastChannel broker.
// Zero QuickJS/C dependencies, thread-safe, bounded fixed-capacity pools,
// iterative O(N+M) wildcard matching, and bounded per-endpoint ring buffers.

pub const MAX_ENDPOINTS: usize = 16;
pub const MAX_SUBSCRIPTIONS: usize = 256;
pub const MAX_PENDING_PER_ENDPOINT: usize = 256;
pub const MAX_TOPIC_BYTES: usize = 128;
pub const MAX_PAYLOAD_BYTES: usize = 1024 * 1024;

pub const Mutex = struct {
    state: std.atomic.Value(u32) = .{ .raw = 0 },

    pub fn lock(self: *Mutex) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

pub const BrokerError = error{
    TooManyEndpoints,
    InvalidEndpoint,
    TooManySubscriptions,
    InvalidTopic,
    PayloadTooLarge,
    OutOfMemory,
};

pub const PublishResult = struct {
    delivered: u32 = 0,
    dropped: u32 = 0,
    endpoints_mask: u16 = 0,
};

pub const Stats = struct {
    endpoints: u16 = 0,
    subscriptions: u16 = 0,
    published: u64 = 0,
    delivered: u64 = 0,
    dropped: u64 = 0,
};

pub const PayloadKind = enum(u8) {
    undefined_val = 0,
    null_val = 1,
    bool_val = 2,
    int32_val = 3,
    float64_val = 4,
    string_val = 5,
    bytes_val = 6,
    structured = 7,
};

pub const QueuedMessage = struct {
    sub_id: u32 = 0,
    kind: PayloadKind = .structured,
    topic_len: u8 = 0,
    topic_buf: [MAX_TOPIC_BYTES]u8 = undefined,
    payload: []u8 = &.{},

    pub fn topic(self: *const QueuedMessage) []const u8 {
        return self.topic_buf[0..self.topic_len];
    }
};

const Subscription = struct {
    active: bool = false,
    once: bool = false,
    is_pattern: bool = false,
    endpoint: u8 = 0,
    topic_len: u8 = 0,
    topic_buf: [MAX_TOPIC_BYTES]u8 = undefined,
    sub_id: u32 = 0,
    sender_tag: u32 = 0,

    fn topicSlice(self: *const Subscription) []const u8 {
        return self.topic_buf[0..self.topic_len];
    }
};

const EndpointQueue = struct {
    active: bool,
    head: u16,
    count: u16,
    items: [MAX_PENDING_PER_ENDPOINT]QueuedMessage,
};

/// Iterative O(N+M) glob matcher supporting `*` (0+ chars) and `?` (1 char).
/// Zero recursion and zero heap allocation.
pub fn topicMatch(pattern: []const u8, topic: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < topic.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == topic[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }
    return pi == pattern.len;
}

pub fn hasWildcard(topic: []const u8) bool {
    for (topic) |ch| {
        if (ch == '*' or ch == '?') return true;
    }
    return false;
}

pub const PubSubBroker = struct {
    allocator: std.mem.Allocator,
    mutex: Mutex,
    endpoint_mask: u16,
    endpoints: [MAX_ENDPOINTS]EndpointQueue,
    subs: [MAX_SUBSCRIPTIONS]Subscription,
    sub_count: u16,
    next_sub_id: u32,
    total_published: u64,
    total_delivered: u64,
    total_dropped: u64,

    comptime {
        assert(MAX_ENDPOINTS <= 16);
        assert(MAX_SUBSCRIPTIONS <= 1024);
        assert(MAX_PENDING_PER_ENDPOINT <= 1024);
        assert(MAX_TOPIC_BYTES <= 255);
    }

    pub fn initInto(self: *PubSubBroker, allocator: std.mem.Allocator) void {
        self.allocator = allocator;
        self.mutex = .{};
        self.endpoint_mask = 0;
        self.sub_count = 0;
        self.next_sub_id = 1;
        self.total_published = 0;
        self.total_delivered = 0;
        self.total_dropped = 0;
        for (&self.endpoints) |*ep| {
            ep.active = false;
            ep.head = 0;
            ep.count = 0;
        }
        for (&self.subs) |*s| s.active = false;
    }

    pub fn deinit(self: *PubSubBroker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.endpoints) |*ep| {
            self.clearEndpointLocked(ep);
            ep.active = false;
        }
        for (&self.subs) |*s| s.* = .{};
        self.endpoint_mask = 0;
        self.sub_count = 0;
    }

    fn clearEndpointLocked(self: *PubSubBroker, ep: *EndpointQueue) void {
        while (ep.count > 0) {
            const msg = ep.items[ep.head];
            if (msg.payload.len > 0) self.allocator.free(msg.payload);
            ep.items[ep.head] = .{};
            ep.head = @intCast((@as(usize, ep.head) + 1) % MAX_PENDING_PER_ENDPOINT);
            ep.count -= 1;
        }
        ep.head = 0;
    }

    pub fn registerEndpoint(self: *PubSubBroker) BrokerError!u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const free_mask = ~self.endpoint_mask;
        if (free_mask == 0) return BrokerError.TooManyEndpoints;
        const idx: u8 = @intCast(@ctz(free_mask));
        self.endpoint_mask |= (@as(u16, 1) << @intCast(idx));
        self.endpoints[idx].active = true;
        self.endpoints[idx].head = 0;
        self.endpoints[idx].count = 0;
        return idx;
    }

    pub fn unregisterEndpoint(self: *PubSubBroker, ep: u8) void {
        if (ep >= MAX_ENDPOINTS) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.endpoints[ep].active) return;

        self.clearEndpointLocked(&self.endpoints[ep]);
        self.endpoints[ep].active = false;
        self.endpoint_mask &= ~(@as(u16, 1) << @intCast(ep));

        for (&self.subs) |*s| {
            if (s.active and s.endpoint == ep) {
                s.* = .{};
                self.sub_count -= 1;
            }
        }
    }

    pub fn subscribe(
        self: *PubSubBroker,
        ep: u8,
        topic: []const u8,
        sender_tag: u32,
        once: bool,
    ) BrokerError!u32 {
        if (topic.len == 0 or topic.len > MAX_TOPIC_BYTES) return BrokerError.InvalidTopic;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (ep >= MAX_ENDPOINTS or !self.endpoints[ep].active) return BrokerError.InvalidEndpoint;

        for (&self.subs) |*s| {
            if (!s.active) {
                const id = self.next_sub_id;
                self.next_sub_id +%= 1;
                if (self.next_sub_id == 0) self.next_sub_id = 1;

                s.* = .{
                    .active = true,
                    .once = once,
                    .is_pattern = hasWildcard(topic),
                    .endpoint = ep,
                    .topic_len = @intCast(topic.len),
                    .sub_id = id,
                    .sender_tag = sender_tag,
                };
                @memcpy(s.topic_buf[0..topic.len], topic);
                self.sub_count += 1;
                return id;
            }
        }
        return BrokerError.TooManySubscriptions;
    }

    pub fn unsubscribe(self: *PubSubBroker, ep: u8, sub_id: u32) bool {
        if (ep >= MAX_ENDPOINTS or sub_id == 0) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.subs) |*s| {
            if (s.active and s.endpoint == ep and s.sub_id == sub_id) {
                s.* = .{};
                self.sub_count -= 1;
                return true;
            }
        }
        return false;
    }

    pub fn unsubscribeTopic(self: *PubSubBroker, ep: u8, topic: []const u8) u32 {
        if (ep >= MAX_ENDPOINTS or topic.len == 0 or topic.len > MAX_TOPIC_BYTES) return 0;
        self.mutex.lock();
        defer self.mutex.unlock();
        var removed: u32 = 0;
        for (&self.subs) |*s| {
            if (s.active and s.endpoint == ep and std.mem.eql(u8, s.topicSlice(), topic)) {
                s.* = .{};
                self.sub_count -= 1;
                removed += 1;
            }
        }
        return removed;
    }

    pub fn publish(
        self: *PubSubBroker,
        topic: []const u8,
        kind: PayloadKind,
        payload: []const u8,
        exclude_sender_tag: u32,
    ) BrokerError!PublishResult {
        if (topic.len == 0 or topic.len > MAX_TOPIC_BYTES) return BrokerError.InvalidTopic;
        if (payload.len > MAX_PAYLOAD_BYTES) return BrokerError.PayloadTooLarge;

        self.mutex.lock();
        defer self.mutex.unlock();
        self.total_published += 1;

        var res = PublishResult{};
        for (&self.subs) |*s| {
            if (!s.active) continue;
            if (exclude_sender_tag != 0 and s.sender_tag == exclude_sender_tag) continue;

            const matched = if (s.is_pattern)
                topicMatch(s.topicSlice(), topic)
            else
                std.mem.eql(u8, s.topicSlice(), topic);
            if (!matched) continue;

            const ep_idx = s.endpoint;
            assert(ep_idx < MAX_ENDPOINTS);
            assert(self.endpoints[ep_idx].active);
            const ep = &self.endpoints[ep_idx];

            if (ep.count >= MAX_PENDING_PER_ENDPOINT) {
                res.dropped += 1;
                self.total_dropped += 1;
                if (s.once) {
                    s.* = .{};
                    self.sub_count -= 1;
                }
                continue;
            }

            const copy: []u8 = if (payload.len > 0)
                self.allocator.dupe(u8, payload) catch return BrokerError.OutOfMemory
            else
                @constCast(@as([]const u8, &.{}));

            const tail = (@as(usize, ep.head) + @as(usize, ep.count)) % MAX_PENDING_PER_ENDPOINT;
            var msg = QueuedMessage{
                .sub_id = s.sub_id,
                .kind = kind,
                .topic_len = @intCast(topic.len),
                .payload = copy,
            };
            @memcpy(msg.topic_buf[0..topic.len], topic);
            ep.items[tail] = msg;
            ep.count += 1;

            res.delivered += 1;
            res.endpoints_mask |= (@as(u16, 1) << @intCast(ep_idx));
            self.total_delivered += 1;

            if (s.once) {
                s.* = .{};
                self.sub_count -= 1;
            }
        }
        return res;
    }

    pub fn drainEndpoint(self: *PubSubBroker, ep: u8, out: []QueuedMessage) usize {
        if (ep >= MAX_ENDPOINTS or out.len == 0) return 0;
        self.mutex.lock();
        defer self.mutex.unlock();
        const q = &self.endpoints[ep];
        if (!q.active or q.count == 0) return 0;

        const n = @min(@as(usize, q.count), out.len);
        for (0..n) |i| {
            out[i] = q.items[q.head];
            q.items[q.head] = .{};
            q.head = @intCast((@as(usize, q.head) + 1) % MAX_PENDING_PER_ENDPOINT);
            q.count -= 1;
        }
        if (q.count == 0) q.head = 0;
        return n;
    }

    pub fn freeMessage(self: *PubSubBroker, msg: QueuedMessage) void {
        if (msg.payload.len > 0) self.allocator.free(msg.payload);
    }

    pub fn hasPending(self: *PubSubBroker, ep: u8) bool {
        if (ep >= MAX_ENDPOINTS) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.endpoints[ep].active and self.endpoints[ep].count > 0;
    }

    pub fn stats(self: *PubSubBroker) Stats {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .endpoints = @intCast(@popCount(self.endpoint_mask)),
            .subscriptions = self.sub_count,
            .published = self.total_published,
            .delivered = self.total_delivered,
            .dropped = self.total_dropped,
        };
    }

    pub fn verifyInvariants(self: *PubSubBroker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var active_eps: u16 = 0;
        for (self.endpoints, 0..) |ep, i| {
            const bit = (@as(u16, 1) << @intCast(i));
            if (ep.active) {
                assert((self.endpoint_mask & bit) != 0);
                assert(ep.head < MAX_PENDING_PER_ENDPOINT);
                assert(ep.count <= MAX_PENDING_PER_ENDPOINT);
                active_eps += 1;
            } else {
                assert((self.endpoint_mask & bit) == 0);
                assert(ep.count == 0);
            }
        }
        assert(active_eps == @popCount(self.endpoint_mask));

        var count_subs: u16 = 0;
        for (self.subs) |s| {
            if (!s.active) continue;
            count_subs += 1;
            assert(s.sub_id != 0);
            assert(s.topic_len > 0);
            assert(s.topic_len <= MAX_TOPIC_BYTES);
            assert(s.endpoint < MAX_ENDPOINTS);
            assert(self.endpoints[s.endpoint].active);
            assert(s.is_pattern == hasWildcard(s.topicSlice()));
        }
        assert(count_subs == self.sub_count);
    }
};

test "topicMatch handles exact, wildcard, and edge patterns" {
    try std.testing.expect(topicMatch("room:42", "room:42"));
    try std.testing.expect(!topicMatch("room:42", "room:43"));
    try std.testing.expect(topicMatch("room:*", "room:42"));
    try std.testing.expect(topicMatch("room:*", "room:"));
    try std.testing.expect(!topicMatch("room:*", "chat:42"));
    try std.testing.expect(topicMatch("a.*.c", "a.b.c"));
    try std.testing.expect(topicMatch("a.*.c", "a.x.y.c"));
    try std.testing.expect(!topicMatch("a.*.c", "a.b.d"));
    try std.testing.expect(topicMatch("user:?", "user:1"));
    try std.testing.expect(!topicMatch("user:?", "user:12"));
    try std.testing.expect(topicMatch("***", "anything"));
    try std.testing.expect(!topicMatch("", "a"));
    try std.testing.expect(topicMatch("", ""));
}

test "PubSubBroker fan-out, once, self-exclude, backpressure, and cleanup" {
    const broker = try std.testing.allocator.create(PubSubBroker);
    defer std.testing.allocator.destroy(broker);
    broker.initInto(std.testing.allocator);
    defer broker.deinit();

    const ep0 = try broker.registerEndpoint();
    const ep1 = try broker.registerEndpoint();
    broker.verifyInvariants();
    try std.testing.expect(!broker.hasPending(ep0));

    const s_room = try broker.subscribe(ep0, "room:*", 0, false);
    const s_once = try broker.subscribe(ep1, "room:42", 0, true);
    const s_bc_self = try broker.subscribe(ep0, "chan", 99, false);
    const s_bc_peer = try broker.subscribe(ep1, "chan", 100, false);
    _ = s_bc_self;
    _ = s_bc_peer;

    // Publish with exclude_sender_tag = 99 should skip ep0's sender_tag=99.
    const r_bc = try broker.publish("chan", .string_val, "hello", 99);
    try std.testing.expectEqual(@as(u32, 1), r_bc.delivered);

    // Publish room:42 hits both ep0 wildcard and ep1 once-sub.
    const r_room = try broker.publish("room:42", .string_val, "payload-1", 0);
    try std.testing.expectEqual(@as(u32, 2), r_room.delivered);

    // Second publish only hits ep0 (ep1 once-sub auto-removed).
    const r_room2 = try broker.publish("room:42", .bytes_val, "payload-2", 0);
    try std.testing.expectEqual(@as(u32, 1), r_room2.delivered);

    var out: [16]QueuedMessage = undefined;
    const n0 = broker.drainEndpoint(ep0, &out);
    try std.testing.expectEqual(@as(usize, 2), n0);
    try std.testing.expectEqual(PayloadKind.string_val, out[0].kind);
    try std.testing.expectEqualStrings("payload-1", out[0].payload);
    try std.testing.expectEqual(PayloadKind.bytes_val, out[1].kind);
    try std.testing.expectEqualStrings("payload-2", out[1].payload);
    for (out[0..n0]) |m| broker.freeMessage(m);

    const n1 = broker.drainEndpoint(ep1, &out);
    try std.testing.expectEqual(@as(usize, 2), n1);
    try std.testing.expectEqual(s_once, out[1].sub_id);
    for (out[0..n1]) |m| broker.freeMessage(m);

    try std.testing.expect(broker.unsubscribe(ep0, s_room));
    try std.testing.expect(!broker.unsubscribe(ep0, s_room));

    // Ring-buffer backpressure test on ep1.
    _ = try broker.subscribe(ep1, "flood", 0, false);
    for (0..MAX_PENDING_PER_ENDPOINT) |_| {
        const rf = try broker.publish("flood", .undefined_val, "", 0);
        try std.testing.expectEqual(@as(u32, 1), rf.delivered);
    }
    const over = try broker.publish("flood", .undefined_val, "", 0);
    try std.testing.expectEqual(@as(u32, 0), over.delivered);
    try std.testing.expectEqual(@as(u32, 1), over.dropped);

    broker.unregisterEndpoint(ep0);
    broker.unregisterEndpoint(ep1);
    broker.verifyInvariants();
}

test "PubSubBroker error paths, limits, unsubscribeTopic, and empty payloads" {
    const broker = try std.testing.allocator.create(PubSubBroker);
    defer std.testing.allocator.destroy(broker);
    broker.initInto(std.testing.allocator);
    defer broker.deinit();

    var eps: [MAX_ENDPOINTS]u8 = undefined;
    for (0..MAX_ENDPOINTS) |i| eps[i] = try broker.registerEndpoint();
    try std.testing.expectError(BrokerError.TooManyEndpoints, broker.registerEndpoint());

    try std.testing.expectError(BrokerError.InvalidTopic, broker.subscribe(eps[0], "", 0, false));
    try std.testing.expectError(BrokerError.InvalidEndpoint, broker.subscribe(99, "t", 0, false));
    try std.testing.expectError(BrokerError.InvalidTopic, broker.publish("", .undefined_val, "", 0));

    const huge = try std.testing.allocator.alloc(u8, MAX_PAYLOAD_BYTES + 1);
    defer std.testing.allocator.free(huge);
    try std.testing.expectError(BrokerError.PayloadTooLarge, broker.publish("t", .bytes_val, huge, 0));

    try std.testing.expect(!broker.unsubscribe(99, 1));
    try std.testing.expect(!broker.unsubscribe(eps[0], 0));
    try std.testing.expectEqual(@as(u32, 0), broker.unsubscribeTopic(99, "t"));
    try std.testing.expectEqual(@as(u32, 0), broker.unsubscribeTopic(eps[0], ""));
    try std.testing.expect(!broker.hasPending(99));
    broker.unregisterEndpoint(99);

    var empty_out: [0]QueuedMessage = undefined;
    try std.testing.expectEqual(@as(usize, 0), broker.drainEndpoint(99, &empty_out));
    try std.testing.expectEqual(@as(usize, 0), broker.drainEndpoint(eps[0], &empty_out));

    var sub_ids: [MAX_SUBSCRIPTIONS]u32 = undefined;
    for (0..MAX_SUBSCRIPTIONS) |i| {
        sub_ids[i] = try broker.subscribe(eps[0], "bulk", 0, false);
    }
    try std.testing.expectError(BrokerError.TooManySubscriptions, broker.subscribe(eps[0], "bulk", 0, false));
    try std.testing.expectEqual(@as(u32, MAX_SUBSCRIPTIONS), broker.unsubscribeTopic(eps[0], "bulk"));

    _ = try broker.subscribe(eps[1], "empty", 0, false);
    const sid_unsub = try broker.subscribe(eps[1], "temp.*", 0, true);
    try std.testing.expect(broker.unsubscribe(eps[1], sid_unsub));
    try std.testing.expect(!broker.unsubscribe(eps[1], sid_unsub));
    const empty_res = try broker.publish("empty", .null_val, "", 0);
    try std.testing.expectEqual(@as(u32, 1), empty_res.delivered);
    try std.testing.expect(broker.hasPending(eps[1]));
    var out: [4]QueuedMessage = undefined;
    const drained = broker.drainEndpoint(eps[1], &out);
    try std.testing.expectEqual(@as(usize, 1), drained);
    try std.testing.expectEqual(@as(usize, 0), out[0].payload.len);
    broker.freeMessage(out[0]);

    const st = broker.stats();
    try std.testing.expectEqual(@as(u16, MAX_ENDPOINTS), st.endpoints);
    try std.testing.expectEqual(@as(u64, 1), st.published);
    try std.testing.expectEqual(@as(u64, 1), st.delivered);

    for (eps) |ep| broker.unregisterEndpoint(ep);
    broker.verifyInvariants();

    const ep_sub = try broker.registerEndpoint();
    _ = try broker.subscribe(ep_sub, "cleanup", 0, false);
    broker.unregisterEndpoint(ep_sub);
    broker.verifyInvariants();
}

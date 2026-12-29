const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const broker_mod = @import("pubsub_broker.zig");

const PubSubBroker = broker_mod.PubSubBroker;
const QueuedMessage = broker_mod.QueuedMessage;

pub const events_smoke: usize = 10_000;
pub const events_default: ?usize = null;

const TOPICS = [_][]const u8{
    "room:1",
    "room:42",
    "room:*",
    "chat:general",
    "chat:*",
    "a.b.c",
    "a.*.c",
    "user:?",
    "user:7",
    "*",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    const broker = try gpa.create(PubSubBroker);
    defer gpa.destroy(broker);
    broker.initInto(gpa);
    defer broker.deinit();

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rng = prng.random();

    var eps: [broker_mod.MAX_ENDPOINTS]?u8 = @splat(null);
    var sub_ids: [64]u32 = @splat(0);
    var sub_eps: [64]u8 = @splat(0);
    var sub_count: usize = 0;

    var payload_buf: [256]u8 = undefined;
    var drain_buf: [32]QueuedMessage = undefined;

    const max_events = args.events_max orelse 200_000;
    var step: usize = 0;
    while (step < max_events) : (step += 1) {
        const op = rng.intRangeAtMost(u8, 0, 99);
        if (op < 10) {
            // Register or unregister endpoint.
            const slot = rng.intRangeLessThan(usize, 0, broker_mod.MAX_ENDPOINTS);
            if (eps[slot]) |ep| {
                broker.unregisterEndpoint(ep);
                eps[slot] = null;
                var i: usize = 0;
                while (i < sub_count) {
                    if (sub_eps[i] == ep) {
                        sub_count -= 1;
                        sub_ids[i] = sub_ids[sub_count];
                        sub_eps[i] = sub_eps[sub_count];
                    } else {
                        i += 1;
                    }
                }
            } else {
                if (broker.registerEndpoint()) |ep| {
                    eps[slot] = ep;
                } else |err| {
                    assert(err == error.TooManyEndpoints);
                }
            }
        } else if (op < 35) {
            // Subscribe.
            const slot = rng.intRangeLessThan(usize, 0, broker_mod.MAX_ENDPOINTS);
            if (eps[slot]) |ep| {
                const topic = TOPICS[rng.intRangeLessThan(usize, 0, TOPICS.len)];
                const tag = rng.intRangeAtMost(u32, 0, 4);
                const once = rng.boolean();
                if (broker.subscribe(ep, topic, tag, once)) |sid| {
                    if (sub_count < sub_ids.len) {
                        sub_ids[sub_count] = sid;
                        sub_eps[sub_count] = ep;
                        sub_count += 1;
                    }
                } else |err| {
                    assert(err == error.TooManySubscriptions);
                }
            }
        } else if (op < 50) {
            // Unsubscribe by ID or topic.
            if (sub_count > 0) {
                const pick = rng.intRangeLessThan(usize, 0, sub_count);
                if (rng.boolean()) {
                    _ = broker.unsubscribe(sub_eps[pick], sub_ids[pick]);
                    sub_count -= 1;
                    sub_ids[pick] = sub_ids[sub_count];
                    sub_eps[pick] = sub_eps[sub_count];
                } else {
                    const topic = TOPICS[rng.intRangeLessThan(usize, 0, TOPICS.len)];
                    _ = broker.unsubscribeTopic(sub_eps[pick], topic);
                }
            }
        } else if (op < 80) {
            // Publish concrete topic (non-wildcard) with random payload.
            const concrete = [_][]const u8{ "room:1", "room:42", "chat:general", "a.b.c", "user:7", "user:12" };
            const topic = concrete[rng.intRangeLessThan(usize, 0, concrete.len)];
            const plen = rng.intRangeAtMost(usize, 0, payload_buf.len);
            rng.bytes(payload_buf[0..plen]);
            const kind: broker_mod.PayloadKind = @fromBackingInt(@intCast(rng.intRangeAtMost(u8, 0, 7)));
            const excl = rng.intRangeAtMost(u32, 0, 4);
            _ = try broker.publish(topic, kind, payload_buf[0..plen], excl);
        } else {
            // Drain endpoint and free messages.
            const slot = rng.intRangeLessThan(usize, 0, broker_mod.MAX_ENDPOINTS);
            if (eps[slot]) |ep| {
                const n = broker.drainEndpoint(ep, &drain_buf);
                for (drain_buf[0..n]) |m| {
                    assert(m.sub_id != 0);
                    assert(m.topic_len > 0);
                    assert(@backingInt(m.kind) <= 7);
                    broker.freeMessage(m);
                }
            }
        }

        if ((step & 63) == 0) broker.verifyInvariants();
    }

    // Also fuzz topicMatch on arbitrary short patterns & strings.
    var pbuf: [16]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    for (0..512) |_| {
        const pl = rng.intRangeAtMost(usize, 0, pbuf.len);
        const tl = rng.intRangeAtMost(usize, 0, tbuf.len);
        for (0..pl) |i| {
            const r = rng.intRangeAtMost(u8, 0, 5);
            pbuf[i] = switch (r) {
                0 => '*',
                1 => '?',
                else => 'a' + (r - 2),
            };
        }
        for (0..tl) |i| {
            tbuf[i] = 'a' + rng.intRangeAtMost(u8, 0, 3);
        }
        _ = broker_mod.topicMatch(pbuf[0..pl], tbuf[0..tl]);
    }

    for (eps) |maybe_ep| {
        if (maybe_ep) |ep| broker.unregisterEndpoint(ep);
    }
    broker.verifyInvariants();
    const st = broker.stats();
    assert(st.endpoints == 0);
    assert(st.subscriptions == 0);
}

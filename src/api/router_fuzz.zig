const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const c = @import("../c.zig").c;
const router_mod = @import("router.zig");

// Deterministic fuzzer for radix-tree Router.

pub const events_smoke: usize = 5_000;
pub const events_default: ?usize = null;

const Op = enum { add_static, add_param, add_wildcard, match_arbitrary };

const seg_dict = [_][]const u8{
    "api", "v1", "users", "posts", "files", "health", "items", "a", "b", "c",
};

const path_dict = [_][]const u8{
    "/",
    "/api/v1/users",
    "/users/42/posts?x=1",
    "/files/a/b/c.txt",
    "/unknown/route",
    "///",
    "",
};

fn buildRandomPath(rand: std.Random, buf: []u8, mode: Op) []const u8 {
    var len: usize = 0;
    const n_segs = rand.intRangeAtMost(usize, 1, 5);
    var i: usize = 0;
    while (i < n_segs) : (i += 1) {
        len = fuzz.appendTrunc(buf, len, "/");
        if (mode == .add_param and i == n_segs - 1) {
            len = fuzz.appendTrunc(buf, len, ":id");
        } else if (mode == .add_wildcard and i == n_segs - 1) {
            len = fuzz.appendTrunc(buf, len, "*rest");
        } else {
            len = fuzz.appendTrunc(buf, len, fuzz.pick(rand, []const u8, &seg_dict));
        }
    }
    return buf[0..len];
}

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    var rr = try router_mod.RadixRouter.init();
    defer rr.deinit(rt);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 4);
    comptime assert(4 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [256]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        const methods = [_]router_mod.Method{ .get, .post, .put, .delete, .any };
        const m = methods[rand.uintLessThan(usize, methods.len)];

        switch (op) {
            .add_static, .add_param, .add_wildcard => {
                const pat = buildRandomPath(rand, &buf, op);
                rr.addRoute(ctx, m, pat, c.newInt32(ctx, @intCast(events & 0x7fff))) catch |err| switch (err) {
                    error.RouterFull => {
                        rr.deinit(rt);
                        rr = try router_mod.RadixRouter.init();
                        continue;
                    },
                    else => return err,
                };
                if (op == .add_static) {
                    assert(rr.matchRoute(m, pat) != null);
                }
            },
            .match_arbitrary => {
                const p = if (rand.boolean())
                    fuzz.pick(rand, []const u8, &path_dict)
                else
                    fuzz.randomSlice(rand, &buf);
                _ = rr.matchRoute(m, p);
            },
        }
    }
}

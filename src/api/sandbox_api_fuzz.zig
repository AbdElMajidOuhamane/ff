const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const perm = @import("../security/permissions.zig");
const sandbox_api = @import("sandbox_api.zig");

// Deterministic fuzzer for ff.Sandbox policy attenuation, scope validation,
// dangerous environment filtering, and child argv generation.

pub const events_smoke: usize = 5_000;
pub const events_default: ?usize = null;

fn fillToken(rand: std.Random, buf: []u8) []const u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:/,\\*[]\x00\n=";
    const mode = rand.intRangeLessThan(u8, 0, 8);
    return switch (mode) {
        0 => "--allow-all",
        1 => "LD_PRELOAD",
        2 => "FF_MAX_HEAP",
        3 => "*.",
        4 => "api.example.com:443",
        5 => "/tmp/ff-sbx-fuzz/a.js",
        6 => "/tmp/ff-sbx-fuzz/../etc/passwd",
        else => blk: {
            const len = rand.intRangeAtMost(usize, 0, @min(buf.len, 96));
            for (buf[0..len]) |*b| {
                b.* = alphabet[rand.intRangeLessThan(usize, 0, alphabet.len)];
            }
            break :blk buf[0..len];
        },
    };
}

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var root_buf: [perm.max_path]u8 = undefined;
    const root_canon = perm.canonicalizeInput("/tmp/ff-sbx-fuzz", &root_buf) catch "/tmp/ff-sbx-fuzz";
    var secret_buf: [perm.max_path]u8 = undefined;
    const secret_canon = perm.canonicalizeInput("/tmp/ff-sbx-fuzz/secret", &secret_buf) catch "/tmp/ff-sbx-fuzz/secret";
    const read_scopes = [_]perm.PathScope{.{ .path = root_canon }};
    const deny_read = [_]perm.PathScope{.{ .path = secret_canon }};
    const comma_deny = [_]perm.PathScope{.{ .path = "/tmp/ff-sbx-fuzz/secret,key" }};
    const net_scopes = [_]perm.NetScope{
        .{ .host = "api.example.com", .port = 443, .wildcard = false },
        .{ .host = "test.org", .port = null, .wildcard = true },
    };
    const deny_net = [_]perm.NetScope{.{ .host = "blocked.test.org", .port = 80, .wildcard = false }};

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        var tok_buf: [128]u8 = undefined;
        const tok = fillToken(rand, &tok_buf);
        _ = sandbox_api.isDangerousSandboxEnvKey(tok);
        _ = sandbox_api.validateScopeToken(tok) catch {};

        var tok2_buf: [128]u8 = undefined;
        const tok2 = fillToken(rand, &tok2_buf);

        const parent = perm.Config{
            .read = switch (rand.intRangeLessThan(u8, 0, 3)) {
                0 => .denied,
                1 => .all,
                else => .{ .scoped = &read_scopes },
            },
            .write = switch (rand.intRangeLessThan(u8, 0, 3)) {
                0 => .denied,
                1 => .all,
                else => .{ .scoped = &read_scopes },
            },
            .net = switch (rand.intRangeLessThan(u8, 0, 3)) {
                0 => .denied,
                1 => .all,
                else => .{ .scoped = &net_scopes },
            },
            .env = if (rand.boolean()) .all else .denied,
            .run = if (rand.boolean()) .all else .denied,
            .ffi = rand.boolean(),
            .deny_private_net = rand.boolean(),
            .deny_read_paths = switch (rand.intRangeLessThan(u8, 0, 3)) {
                0 => null,
                1 => &deny_read,
                else => &comma_deny,
            },
            .deny_net = if (rand.boolean()) &deny_net else null,
        };

        const is_linux = rand.boolean();
        const kmode: sandbox_api.KernelSandboxMode = switch (rand.intRangeLessThan(u8, 0, 3)) {
            0 => .auto,
            1 => .required,
            else => .off,
        };
        const raw = sandbox_api.RawOptions{
            .timeout_ms = rand.intRangeAtMost(u32, 0, sandbox_api.MAX_TIMEOUT_MS + 10),
            .max_heap_mb = rand.intRangeAtMost(u32, 0, sandbox_api.MAX_MAX_HEAP_MB + 10),
            .max_output_bytes = rand.intRangeAtMost(usize, 0, sandbox_api.MAX_OUTPUT_BYTES_CAP + 1024),
            .deny_private_net = rand.boolean(),
            .kernel_sandbox = kmode,
            .allow_read = &.{tok},
            .allow_write = &.{tok2},
            .allow_net = &.{tok},
            .allow_env = &.{tok2},
        };

        const parent_heap_mb = rand.intRangeAtMost(usize, 8, 256);
        var policy = sandbox_api.validatePolicyAgainstParent(
            gpa,
            raw,
            &parent,
            parent_heap_mb * 1024 * 1024,
            is_linux,
        ) catch continue;
        defer policy.deinit(gpa);

        // Security invariants for every accepted policy.
        assert(policy.timeout_ms >= sandbox_api.MIN_TIMEOUT_MS);
        assert(policy.timeout_ms <= sandbox_api.MAX_TIMEOUT_MS);
        assert(policy.max_heap_mb >= sandbox_api.MIN_MAX_HEAP_MB);
        assert(policy.max_heap_mb <= sandbox_api.MAX_MAX_HEAP_MB);
        if (!is_linux) assert(!policy.use_kernel_sandbox);
        if (parent.deny_private_net) assert(policy.deny_private_net);
        for (policy.allow_env) |k| assert(!sandbox_api.isDangerousSandboxEnvKey(k));

        const target: sandbox_api.RunTarget = if (rand.boolean())
            .{ .code = tok }
        else
            .{ .file_canon = tok };
        const argv = sandbox_api.buildChildArgv(gpa, "/usr/bin/ff", &policy, &parent, target) catch continue;
        defer sandbox_api.freeChildArgv(gpa, argv);

        var saw_child_flag = false;
        var saw_deny_priv = false;
        for (argv) |arg| {
            assert(!std.mem.startsWith(u8, arg, "--allow-run"));
            assert(!std.mem.startsWith(u8, arg, "--allow-ffi"));
            assert(!std.mem.startsWith(u8, arg, "--allow-all"));
            if (std.mem.eql(u8, arg, "--sandbox-child")) saw_child_flag = true;
            if (std.mem.eql(u8, arg, "--deny-private-net")) saw_deny_priv = true;
        }
        assert(saw_child_flag);
        if (parent.deny_private_net) assert(saw_deny_priv);
        if (parent.deny_read_paths) |dp| {
            for (dp) |s| {
                assert(std.mem.indexOfScalar(u8, s.path, ',') == null);
            }
        }
    }
}

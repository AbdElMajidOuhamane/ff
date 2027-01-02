const std = @import("std");
const builtin = @import("builtin");
const cli = @import("../util/cli.zig");
const permissions = @import("../security/permissions.zig");

// ff --watch <file|start> — supervisor process.
//
// The parent never runs a runtime: it polls the project tree (mtime + size,
// 200ms) and (re)spawns a plain `ff <file>` / `ff start` child with inherited
// stdio. Fresh runtime per restart — ports, pools, and workers all die with
// the child. Reaping is raw waitpid so nothing races std.process.Child.wait.

pub const Mode = enum { file, start };

const POLL_NS: i96 = 200_000_000;
const DEBOUNCE_NS: i96 = 100_000_000;
const TERM_GRACE_NS: i96 = 10_000_000;
const TERM_GRACE_TICKS: usize = 50; // 50 x 10ms, then SIGKILL
const WNOHANG: c_int = 1; // POSIX value on darwin + linux

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

// Signal forwarding: INT/TERM on the supervisor terminate the child and exit
// the watcher. Stored before spawn, cleared on every reap so the handler
// never signals a recycled pid — the child's FF_WATCH_PARENT watchdog
// covers the residual reap race.
var g_child_pid: std.atomic.Value(std.posix.pid_t) = .{ .raw = 0 };

const Snap = struct {
    path: []const u8,
    mtime_ns: i96,
    size: u64,
};

const skip_dirs = [_][]const u8{ ".git", "node_modules", "zig-out", ".zig-cache", "zig-cache" };

fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    const pid = g_child_pid.load(.acquire);
    if (pid > 0) std.posix.kill(pid, .TERM) catch {};
    std.c._exit(@intCast(128 + @backingInt(sig)));
}

fn installForwarders() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = forwardSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

fn exportParentPid() void {
    var buf: [20]u8 = undefined;
    const s = std.mem.printSentinel(&buf, "{d}", .{std.c.getpid()}, 0) catch return;
    _ = setenv("FF_WATCH_PARENT", s, 1);
}

pub fn run(io: std.Io, exe: []const u8, mode: Mode, target: []const u8, forward: []const []const u8) !void {
    if (builtin.os.tag == .windows) {
        cli.fail("--watch requires a POSIX platform (darwin/linux)", .{});
    } else {
        try supervise(io, exe, mode, target, forward);
    }
}

/// Split `forward` into runtime flags (placed before `disp`) and script args
/// (placed after `disp`), keeping flag+value pairs together and everything
/// after `--` as script args.
pub fn buildChildArgv(
    allocator: std.mem.Allocator,
    exe: []const u8,
    disp: []const u8,
    forward: []const []const u8,
) !std.ArrayList([]const u8) {
    var rt_flags: std.ArrayList([]const u8) = .empty;
    defer rt_flags.deinit(allocator);
    var script_args: std.ArrayList([]const u8) = .empty;
    defer script_args.deinit(allocator);

    var i: usize = 0;
    while (i < forward.len) : (i += 1) {
        const a = forward[i];
        if (std.mem.eql(u8, a, "--")) {
            try script_args.appendSlice(allocator, forward[i..]);
            break;
        }
        if (permissions.isWatchStandaloneFlag(a)) {
            try rt_flags.append(allocator, a);
        } else if (permissions.isWatchFlagWithValue(a)) {
            try rt_flags.append(allocator, a);
            if (i + 1 < forward.len) {
                i += 1;
                try rt_flags.append(allocator, forward[i]);
            }
        } else {
            try script_args.append(allocator, a);
        }
    }

    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    try argv.append(allocator, exe);
    try argv.appendSlice(allocator, rt_flags.items);
    try argv.append(allocator, disp);
    try argv.appendSlice(allocator, script_args.items);
    return argv;
}

fn supervise(io: std.Io, exe: []const u8, mode: Mode, target: []const u8, forward: []const []const u8) !void {
    const allocator = std.heap.page_allocator;

    // Watch root: the project tree around the entry.
    const root_path: []const u8 = if (mode == .file) (std.fs.path.dirname(target) orelse ".") else ".";
    const dir = std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| {
        cli.failWithHint("cannot watch '{s}': {s}", .{ root_path, cli.fileErrText(err) }, "check the path", .{});
    };
    defer dir.close(io);

    // start mode: entry comes from ff.json (same contract as `ff start`).
    const entry: []const u8 = switch (mode) {
        .file => target,
        .start => try resolveMain(io, allocator),
    };
    const disp: []const u8 = if (mode == .start) "start" else entry;

    // Child argv, built once: [exe, ...rt_flags, disp, ...script_args].
    var argv = try buildChildArgv(allocator, exe, disp, forward);
    defer argv.deinit(allocator);

    var prev = try snapshot(io, dir, allocator);
    defer freeList(allocator, &prev);
    std.debug.print("[watch] watching {d} files under {s} (poll 200ms)\n", .{ prev.items.len, root_path });

    var pid: std.posix.pid_t = 0;
    var running = false;
    var status: c_int = 0;

    installForwarders();
    exportParentPid();
    spawnChild(io, argv.items, disp, &pid);
    running = true;

    while (true) {
        sleepFor(io, POLL_NS);

        // Notice a child that died on its own (crash or clean exit).
        if (running) {
            const r = std.c.waitpid(@intCast(pid), &status, WNOHANG);
            if (r == pid) {
                g_child_pid.store(0, .release);
                running = false;
                printExit(status);
            } else if (r == -1) {
                g_child_pid.store(0, .release);
                running = false;
            }
        }

        var next = try snapshot(io, dir, allocator);
        const changed = diff(prev.items, next.items);
        if (changed) |ch| {
            std.debug.print("[watch] change: {s} — restarting\n", .{ch});
            sleepFor(io, DEBOUNCE_NS); // let the writer finish; next poll catches follow-up churn
            freeList(allocator, &prev);
            prev = next;
            stopChild(io, &pid, &running, &status);
            spawnChild(io, argv.items, disp, &pid);
            running = true;
        } else {
            freeList(allocator, &next);
        }
    }
}

fn spawnChild(io: std.Io, argv: []const []const u8, disp: []const u8, pid: *std.posix.pid_t) void {
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        cli.fail("cannot start ff: {s}", .{@errorName(err)});
    };
    pid.* = child.id.?;
    g_child_pid.store(pid.*, .release);
    std.debug.print("[watch] running: ff {s}\n", .{disp});
}

fn stopChild(io: std.Io, pid: *std.posix.pid_t, running: *bool, status: *c_int) void {
    if (!running.*) return;
    std.posix.kill(pid.*, .TERM) catch {};
    var i: usize = 0;
    while (i < TERM_GRACE_TICKS) : (i += 1) {
        const r = std.c.waitpid(@intCast(pid.*), status, WNOHANG);
        if (r == pid.* or r == -1) {
            g_child_pid.store(0, .release);
            running.* = false;
            return;
        }
        sleepFor(io, TERM_GRACE_NS);
    }
    std.posix.kill(pid.*, .KILL) catch {};
    _ = std.c.waitpid(@intCast(pid.*), status, 0);
    g_child_pid.store(0, .release);
    running.* = false;
}

fn printExit(status: c_int) void {
    if ((status & 0x7f) == 0) {
        std.debug.print("[watch] ff exited (code {d}) — waiting for changes\n", .{(status >> 8) & 0xff});
    } else {
        std.debug.print("[watch] ff killed (signal {d}) — waiting for changes\n", .{status & 0x7f});
    }
}

fn sleepFor(io: std.Io, ns: i96) void {
    std.Io.sleep(io, .{ .nanoseconds = ns }, .awake) catch {};
}

fn snapshot(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator) !std.ArrayList(Snap) {
    var list: std.ArrayList(Snap) = .empty;
    errdefer freeList(allocator, &list);
    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (isSkipped(entry.basename)) continue;
            walker.enter(io, entry) catch continue;
        } else if (entry.kind == .file) {
            const st = dir.statFile(io, entry.path, .{}) catch continue;
            const p = try allocator.dupe(u8, entry.path);
            try list.append(allocator, .{
                .path = p,
                .mtime_ns = st.mtime.nanoseconds,
                .size = st.size,
            });
        }
    }
    return list;
}

fn diff(old: []const Snap, new: []const Snap) ?[]const u8 {
    for (new) |n| {
        var found = false;
        for (old) |o| {
            if (std.mem.eql(u8, o.path, n.path)) {
                found = true;
                if (o.mtime_ns != n.mtime_ns or o.size != n.size) return n.path;
                break;
            }
        }
        if (!found) return n.path; // added
    }
    for (old) |o| {
        var gone = true;
        for (new) |n| {
            if (std.mem.eql(u8, o.path, n.path)) {
                gone = false;
                break;
            }
        }
        if (gone) return o.path; // deleted
    }
    return null;
}

fn isSkipped(name: []const u8) bool {
    for (skip_dirs) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn resolveMain(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const src = std.Io.Dir.cwd().readFileAlloc(io, "ff.json", allocator, .limited(1024 * 1024)) catch {
        cli.failWithHint("no ff.json in this directory", .{}, "run 'ff init' to create one", .{});
    };
    defer allocator.free(src);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, src, .{}) catch {
        cli.fail("ff.json is not valid JSON", .{});
    };
    defer parsed.deinit();
    if (parsed.value != .object) cli.fail("ff.json must be a JSON object", .{});
    const main_val = parsed.value.object.get("main") orelse {
        cli.failWithHint("ff.json is missing the 'main' field", .{}, "add a \"main\" field pointing at your entry file", .{});
    };
    if (main_val != .string) cli.fail("ff.json 'main' must be a string", .{});
    return try allocator.dupe(u8, main_val.string);
}

fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList(Snap)) void {
    for (list.items) |s| allocator.free(s.path);
    list.deinit(allocator);
}

test "buildChildArgv separates runtime flags from script args" {
    const a = std.testing.allocator;
    {
        var argv = try buildChildArgv(a, "ff", "main.js", &.{"foo"});
        defer argv.deinit(a);
        try std.testing.expectEqual(@as(usize, 3), argv.items.len);
        try std.testing.expectEqualStrings("main.js", argv.items[1]);
        try std.testing.expectEqualStrings("foo", argv.items[2]);
    }
    {
        var argv = try buildChildArgv(a, "ff", "main.js", &.{ "--ca", "ca.pem", "--allow-net", "foo" });
        defer argv.deinit(a);
        try std.testing.expectEqual(@as(usize, 6), argv.items.len);
        try std.testing.expectEqualStrings("--ca", argv.items[1]);
        try std.testing.expectEqualStrings("ca.pem", argv.items[2]);
        try std.testing.expectEqualStrings("--allow-net", argv.items[3]);
        try std.testing.expectEqualStrings("main.js", argv.items[4]);
        try std.testing.expectEqualStrings("foo", argv.items[5]);
    }
    {
        var argv = try buildChildArgv(a, "ff", "main.js", &.{ "--", "--allow-all" });
        defer argv.deinit(a);
        try std.testing.expectEqual(@as(usize, 4), argv.items.len);
        try std.testing.expectEqualStrings("main.js", argv.items[1]);
        try std.testing.expectEqualStrings("--", argv.items[2]);
        try std.testing.expectEqualStrings("--allow-all", argv.items[3]);
    }
    {
        var argv = try buildChildArgv(a, "ff", "main.js", &.{ "-e", "console.log(1)" });
        defer argv.deinit(a);
        try std.testing.expectEqual(@as(usize, 4), argv.items.len);
        try std.testing.expectEqualStrings("main.js", argv.items[1]);
        try std.testing.expectEqualStrings("-e", argv.items[2]);
        try std.testing.expectEqualStrings("console.log(1)", argv.items[3]);
    }
    {
        var argv = try buildChildArgv(a, "ff", "app.js", &.{ "--max-heap=16MB", "--simple-sandbox", "--wall-timeout", "5000", "foo" });
        defer argv.deinit(a);
        try std.testing.expectEqual(@as(usize, 7), argv.items.len);
        try std.testing.expectEqualStrings("--max-heap=16MB", argv.items[1]);
        try std.testing.expectEqualStrings("--simple-sandbox", argv.items[2]);
        try std.testing.expectEqualStrings("--wall-timeout", argv.items[3]);
        try std.testing.expectEqualStrings("5000", argv.items[4]);
        try std.testing.expectEqualStrings("app.js", argv.items[5]);
        try std.testing.expectEqualStrings("foo", argv.items[6]);
    }
}

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("util/cli.zig");
const engine = @import("engine/engine.zig");
const qjs = @import("engine/quickjs_shim.zig");
const tls = @import("net/tls.zig");
const ffcfg = @import("ffcfg");
const permissions = @import("security/permissions.zig");
const sandbox = @import("security/sandbox.zig");
const child_process_api = @import("api/child_process.zig");
const process_api = @import("api/process.zig");
const sandbox_api = @import("api/sandbox_api.zig");
const console_api = @import("api/console.zig");
const stdio = @import("api/stdio.zig");
const limits = @import("util/limits.zig");
const interrupt = @import("engine/interrupt.zig");
const loop_mod = @import("event/loop.zig");
const microtasks = @import("event/microtasks.zig");
const init_cmd = @import("commands/init.zig");
const imprint_cmd = @import("commands/imprint.zig");
const sever_cmd = @import("commands/sever.zig");
const start_cmd = @import("commands/start.zig");

const test_cmd = @import("commands/test.zig");
const repl_cmd = @import("commands/repl.zig");
const upgrade_cmd = @import("commands/upgrade.zig");
const compile_cmd = @import("commands/compile.zig");
const fmt_cmd = @import("commands/fmt.zig");
const watch_cmd = @import("commands/watch.zig");
const embed_bundle = @import("api/embed_bundle.zig");
const embed_api = @import("api/embed.zig");
const Command = enum {
    init,
    imprint,
    sever,
    start,
    test_cmd,
    repl,
    upgrade,
    compile,
    fmt,
    watch,
    help,
    e_flag,
    file,
    version,
    none,
};
fn parseCommand(arg: []const u8) Command {
    if (std.mem.eql(u8, arg, "init")) return .init;
    if (std.mem.eql(u8, arg, "imprint")) return .imprint;
    if (std.mem.eql(u8, arg, "sever")) return .sever;
    if (std.mem.eql(u8, arg, "start")) return .start;
    if (std.mem.eql(u8, arg, "test")) return .test_cmd;
    if (std.mem.eql(u8, arg, "repl")) return .repl;
    if (std.mem.eql(u8, arg, "upgrade")) return .upgrade;
    if (std.mem.eql(u8, arg, "compile")) return .compile;
    if (std.mem.eql(u8, arg, "fmt")) return .fmt;
    if (std.mem.eql(u8, arg, "-e")) return .e_flag;
    if (std.mem.eql(u8, arg, "--version")) return .version;
    if (std.mem.eql(u8, arg, "--watch")) return .watch;
    if (std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
    return .file;
}
fn shutdownRuntime(runtime: *engine.Runtime) void {
    sandbox_api.killAllActive();
    console_api.deinitThread();
    engine.deinitNetwork();
    runtime.deinitEventLoop();
    runtime.deinit();
}
fn parseCaFlag(init: std.process.Init) void {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(std.heap.page_allocator);
    var it = init.minimal.args.iterate();
    while (it.next()) |a| list.append(std.heap.page_allocator, a) catch return;
    const end = permissions.runtimeArgsEnd(list.items);
    var i: usize = 1;
    while (i < end) : (i += 1) {
        const a = list.items[i];
        if (std.mem.eql(u8, a, "--ca")) {
            if (i + 1 >= end) {
                cli.failWithHint("--ca requires a path", .{}, "usage: ff <file> --ca <path>", .{});
            }
            tls.ca_file = list.items[i + 1];
            return;
        }
        if (std.mem.startsWith(u8, a, "--ca=")) {
            const val = a["--ca=".len..];
            if (val.len == 0) {
                cli.failWithHint("--ca requires a path", .{}, "usage: ff <file> --ca <path>", .{});
            }
            tls.ca_file = val;
            return;
        }
        if (permissions.isRuntimeFlagWithValue(a) and i + 1 < end) {
            i += 1;
        }
    }
}
fn parsePermissions(init: std.process.Init) void {
    permissions.initFromArgs(init.minimal.args) catch |err| {
        cli.failWithHint(
            "invalid permission flag: {s}",
            .{@errorName(err)},
            "usage: --allow-<read|write|net|env|run|ffi>[=scope,...]",
            .{},
        );
    };
}
fn parseLimits(init: std.process.Init) void {
    limits.initFromArgs(init.minimal.args) catch |err| {
        switch (err) {
            error.InvalidHeapSize => cli.failWithHint("invalid --max-heap value", .{}, "heap limit must be between 8MB and 4GB (e.g. --max-heap=64MB)", .{}),
            error.InvalidStackSize => cli.failWithHint("invalid --max-stack value", .{}, "stack limit must be at least 128KB (e.g. --max-stack=1MB)", .{}),
            error.InvalidWorkerHeapSize => cli.failWithHint("invalid --worker-heap value", .{}, "worker heap limit must be between 1MB and main heap size", .{}),
            error.InvalidCpuBudget => cli.failWithHint("invalid --cpu-budget value", .{}, "cpu budget must be between 0 and 3600000 ms", .{}),
            error.InvalidWallTimeout => cli.failWithHint("invalid --wall-timeout value", .{}, "wall timeout must be between 0 and 3600000 ms", .{}),
            error.InvalidMaxLogBytes => cli.failWithHint("invalid --max-log-bytes value", .{}, "log cap must be 0..100MB (e.g. --max-log-bytes=64KB)", .{}),
            error.InvalidMaxConnections => cli.failWithHint("invalid --max-connections value", .{}, "max connections must be between 1 and 65534 (e.g. --max-connections=4096)", .{}),
            error.MissingEnvFilePath => cli.failWithHint("--env-file requires a path", .{}, "usage: ff --env-file <path>", .{}),
            error.MissingStackSizeValue => cli.failWithHint("--max-stack requires a value", .{}, "usage: ff --max-stack <size> (e.g. --max-stack=1MB)", .{}),
            error.InvalidByteSize => cli.failWithHint("invalid byte size format", .{}, "use suffixes KB, MB, or GB (e.g. 64MB)", .{}),
            error.NativeStackTooSmall => {
                const lim = limits.get();
                cli.failWithHint(
                    "native stack is too small",
                    .{},
                    "detected native stack is {d} KB; fairyfly requires at least 256 KB",
                    .{lim.native_stack_bytes / 1024},
                );
            },
            error.StackSizeExceedsNative => {
                const lim = limits.get();
                cli.failWithHint(
                    "--max-stack exceeds safe limit for native stack",
                    .{},
                    "detected native stack is {d} MB; safe limit is at most {d} MB (native/2)",
                    .{
                        lim.native_stack_bytes / (1024 * 1024),
                        lim.stack_max_bytes / (1024 * 1024),
                    },
                );
            },
        }
    };
}

fn isRuntimeFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--env-file") or
        std.mem.startsWith(u8, arg, "--env-file=") or
        std.mem.eql(u8, arg, "--max-heap") or
        std.mem.startsWith(u8, arg, "--max-heap=") or
        std.mem.eql(u8, arg, "--max-stack") or
        std.mem.startsWith(u8, arg, "--max-stack=") or
        std.mem.eql(u8, arg, "--worker-heap") or
        std.mem.startsWith(u8, arg, "--worker-heap=") or
        std.mem.eql(u8, arg, "--cpu-budget") or
        std.mem.startsWith(u8, arg, "--cpu-budget=") or
        std.mem.eql(u8, arg, "--wall-timeout") or
        std.mem.startsWith(u8, arg, "--wall-timeout=") or
        std.mem.eql(u8, arg, "--max-log-bytes") or
        std.mem.startsWith(u8, arg, "--max-log-bytes=") or
        std.mem.eql(u8, arg, "--max-connections") or
        std.mem.startsWith(u8, arg, "--max-connections=") or
        std.mem.eql(u8, arg, "--simple-sandbox") or
        std.mem.eql(u8, arg, "--sandbox-child");
}

fn skipRuntimeFlag(arg: []const u8, it: *std.process.Args.Iterator) void {
    if (std.mem.eql(u8, arg, "--env-file") or
        std.mem.eql(u8, arg, "--max-heap") or
        std.mem.eql(u8, arg, "--max-stack") or
        std.mem.eql(u8, arg, "--worker-heap") or
        std.mem.eql(u8, arg, "--cpu-budget") or
        std.mem.eql(u8, arg, "--wall-timeout") or
        std.mem.eql(u8, arg, "--max-log-bytes") or
        std.mem.eql(u8, arg, "--max-connections"))
    {
        _ = it.next();
    }
}

// POSIX forces SIGINT/SIGQUIT to ignore for background jobs, so `kill -INT`
// on a backgrounded ff was a no-op. Restore the default action when a
// signal was ignored; caught handlers are left alone (exec already reset
// them to default for us).
fn resetIgnoredInterrupt() void {
    for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &old);
        if (old.handler.handler == std.posix.SIG.IGN) {
            const act: std.posix.Sigaction = .{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(sig, &act, null);
        }
    }
}

// Under `ff --watch` the supervisor exports FF_WATCH_PARENT before spawn;
// if the supervisor dies (even SIGKILL), exit within 500ms instead of
// living on as an orphan.
fn maybeStartParentWatchdog() void {
    const env = std.c.getenv("FF_WATCH_PARENT") orelse return;
    const parent = std.fmt.parseInt(std.posix.pid_t, std.mem.span(env), 10) catch return;
    const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, parentWatchdog, .{parent}) catch return;
    t.detach();
}

fn parentWatchdog(parent: std.posix.pid_t) void {
    const ts = std.c.timespec{ .sec = 0, .nsec = 500_000_000 };
    while (true) {
        _ = std.c.nanosleep(&ts, null);
        if (std.posix.getppid() != parent) std.c._exit(0);
    }
}

fn applySandboxIfRequested(runtime: *engine.Runtime) !void {
    if (!limits.get().sandbox) return;
    // Eagerly initialize libxev (io_uring_setup) before seccomp-bpf blocks
    // io_uring_setup, so io_uring_enter stays allowed while new rings are blocked.
    _ = try runtime.ensureEventLoop();
    sandbox.applyIfRequested();
}

// Runs the event loop to quiescence, then exits 1 if anything threw —
// a top-level throw, a rejected module promise, a failed job, or a
// timer/microtask error. Previously every one of these exited 0.
fn runAndExit(runtime: *engine.Runtime) void {
    runtime.runEventLoop();
    if (microtasks.had_error) std.process.exit(1);
}

fn run(init: std.process.Init) !void {
    child_process_api.setIo(init.io);
    process_api.setIo(init.io);

    if (builtin.os.tag != .windows) {
        resetIgnoredInterrupt();
        maybeStartParentWatchdog();
    }
    parsePermissions(init);
    parseLimits(init);
    var args_iter = init.minimal.args.iterate();
    const exe = args_iter.next() orelse {
        cli.printUsage();
        return;
    };

    // Check if running as a standalone binary with embedded bytecode (+ optional asset bundle)
    var self_exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.process.executablePath(init.io, &self_exe_buf)) |n| {
        const self_path = self_exe_buf[0..n];
        if (std.Io.Dir.cwd().openFile(init.io, self_path, .{ .mode = .read_only })) |file| {
            defer file.close(init.io);
            if (file.stat(init.io)) |st| {
                // V2 trailer (32 bytes): [FFSTNDA2][bc_size:u64][bundle_size:u64][build_hash:u64]
                if (st.size >= embed_bundle.TRAILER_V2_SIZE) {
                    var t2: [embed_bundle.TRAILER_V2_SIZE]u8 = undefined;
                    const r2 = file.readPositionalAll(init.io, &t2, st.size - embed_bundle.TRAILER_V2_SIZE) catch 0;
                    if (r2 == embed_bundle.TRAILER_V2_SIZE and std.mem.eql(u8, t2[0..8], &embed_bundle.TRAILER_V2_MAGIC)) {
                        const bc_size = std.mem.readInt(u64, t2[8..16], .little);
                        const bundle_size = std.mem.readInt(u64, t2[16..24], .little);
                        const expected_hash = std.mem.readInt(u64, t2[24..32], .little);
                        if (bc_size > 0 and bundle_size <= embed_bundle.MAX_EMBED_TOTAL_BYTES and
                            bc_size + bundle_size <= st.size - embed_bundle.TRAILER_V2_SIZE)
                        {
                            const self_bin_len = st.size - embed_bundle.TRAILER_V2_SIZE - bc_size - bundle_size;
                            if (std.heap.page_allocator.alloc(u8, self_bin_len)) |hb| {
                                defer std.heap.page_allocator.free(hb);
                                const h_read = file.readPositionalAll(init.io, hb, 0) catch 0;
                                if (h_read == self_bin_len and std.hash.Wyhash.hash(0, hb) != expected_hash) {
                                    cli.fail("standalone bytecode was compiled with a different build of fairyfly", .{});
                                }
                            } else |_| {}

                            if (bundle_size > 0) {
                                const bundle_raw = try std.heap.smp_allocator.alloc(u8, bundle_size);
                                const b_read = file.readPositionalAll(init.io, bundle_raw, self_bin_len + bc_size) catch 0;
                                if (b_read != bundle_size) {
                                    std.heap.smp_allocator.free(bundle_raw);
                                    cli.fail("standalone embedded asset bundle is truncated", .{});
                                }
                                const bundle = embed_bundle.EmbedBundle.parseOwned(std.heap.smp_allocator, bundle_raw) catch {
                                    std.heap.smp_allocator.free(bundle_raw);
                                    cli.fail("standalone embedded asset bundle is corrupt", .{});
                                };
                                embed_api.setGlobalBundle(bundle);
                            }
                            defer embed_api.clearGlobalBundle();

                            if (std.heap.page_allocator.alloc(u8, bc_size)) |bc| {
                                defer std.heap.page_allocator.free(bc);
                                const bc_read = file.readPositionalAll(init.io, bc, self_bin_len) catch 0;
                                if (bc_read == bc_size) {
                                    const runtime = try engine.Runtime.init(init.minimal.args);
                                    defer shutdownRuntime(runtime);
                                    try applySandboxIfRequested(runtime);
                                    if (!runtime.evalBytecode(bc)) microtasks.had_error = true;
                                    runAndExit(runtime);
                                    return;
                                }
                            } else |_| {}
                        }
                    }
                }

                // V1 trailer (24 bytes): [FFSTANDA][bc_size:u64][build_hash:u64]
                const trailer_magic = "FFSTANDA";
                const trailer_len = trailer_magic.len + 8 + 8; // 24 bytes
                if (st.size >= trailer_len) {
                    var trailer_buf: [24]u8 = undefined;
                    const read_bytes = file.readPositionalAll(init.io, &trailer_buf, st.size - trailer_len) catch 0;
                    if (read_bytes == trailer_len and std.mem.eql(u8, trailer_buf[0..trailer_magic.len], trailer_magic)) {
                        const bc_size = std.mem.readInt(u64, trailer_buf[trailer_magic.len..][0..8], .little);
                        const expected_hash = std.mem.readInt(u64, trailer_buf[trailer_magic.len + 8 ..][0..8], .little);
                        if (bc_size > 0 and bc_size <= st.size - trailer_len) {
                            const self_bin_len = st.size - trailer_len - bc_size;
                            const host_bin = std.heap.page_allocator.alloc(u8, self_bin_len) catch null;
                            if (host_bin) |hb| {
                                defer std.heap.page_allocator.free(hb);
                                const h_read = file.readPositionalAll(init.io, hb, 0) catch 0;
                                if (h_read == self_bin_len) {
                                    const actual_hash = std.hash.Wyhash.hash(0, hb);
                                    if (actual_hash != expected_hash) {
                                        cli.fail("standalone bytecode was compiled with a different build of fairyfly", .{});
                                    }
                                }
                            }
                            const bc_slice = std.heap.page_allocator.alloc(u8, bc_size) catch null;
                            if (bc_slice) |bc| {
                                defer std.heap.page_allocator.free(bc);
                                const bc_read = file.readPositionalAll(init.io, bc, st.size - trailer_len - bc_size) catch 0;
                                if (bc_read == bc_size) {
                                    const runtime = try engine.Runtime.init(init.minimal.args);
                                    defer shutdownRuntime(runtime);
                                    try applySandboxIfRequested(runtime);
                                    if (!runtime.evalBytecode(bc)) microtasks.had_error = true;
                                    runAndExit(runtime);
                                    return;
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    var first_arg: [:0]const u8 = undefined;
    for (0..1024) |_| {
        first_arg = args_iter.next() orelse {
            cli.printUsage();
            return;
        };
        if (isRuntimeFlag(first_arg)) {
            skipRuntimeFlag(first_arg, &args_iter);
        } else if (permissions.isPermissionFlag(first_arg)) {
            // already processed in parsePermissions
        } else if (std.mem.eql(u8, first_arg, "--ca")) {
            _ = args_iter.next();
        } else {
            break;
        }
    } else {
        cli.printUsage();
        return;
    }
    const cmd = parseCommand(first_arg);
    switch (cmd) {
        .init => {
            var gpa_state = std.heap.DebugAllocator(.{}).init;
            defer _ = gpa_state.deinit();
            const gpa = gpa_state.allocator();
            var rest = std.ArrayList([]const u8).empty;
            defer rest.deinit(gpa);
            while (args_iter.next()) |a| try rest.append(gpa, a);
            try init_cmd.run(init.io, rest.items);
        },
        .imprint => {
            var gpa_state = std.heap.DebugAllocator(.{}).init;
            defer _ = gpa_state.deinit();
            const gpa = gpa_state.allocator();
            var rest = std.ArrayList([]const u8).empty;
            defer rest.deinit(gpa);
            while (args_iter.next()) |a| try rest.append(gpa, a);
            try imprint_cmd.run(init.io, rest.items);
        },
        .sever => {
            var gpa_state = std.heap.DebugAllocator(.{}).init;
            defer _ = gpa_state.deinit();
            const gpa = gpa_state.allocator();
            var rest = std.ArrayList([]const u8).empty;
            defer rest.deinit(gpa);
            while (args_iter.next()) |a| try rest.append(gpa, a);
            try sever_cmd.run(init.io, rest.items);
        },
        .start => try start_cmd.run(init.io, init),
        .test_cmd => try test_cmd.run(init.io, init),
        .repl => try repl_cmd.run(init.io, init),
        .upgrade => try upgrade_cmd.run(init.io, init),
        .compile => try compile_cmd.run(init.io, init),
        .fmt => try fmt_cmd.run(init.io, init),
        .watch => {
            var target: ?[]const u8 = null;
            var after_dd = false;
            var forward = std.ArrayList([]const u8).empty;
            defer forward.deinit(std.heap.page_allocator);
            while (args_iter.next()) |a| {
                if (after_dd) {
                    try forward.append(std.heap.page_allocator, a);
                    continue;
                }
                if (std.mem.eql(u8, a, "--")) {
                    after_dd = true;
                    try forward.append(std.heap.page_allocator, a);
                } else if (permissions.isWatchFlagWithValue(a)) {
                    const v = args_iter.next() orelse {
                        cli.failWithHint("{s} requires a value", .{a}, "usage: ff --watch <file|start> {s} <value>", .{a});
                    };
                    try forward.append(std.heap.page_allocator, a);
                    try forward.append(std.heap.page_allocator, v);
                } else if (permissions.isWatchStandaloneFlag(a)) {
                    try forward.append(std.heap.page_allocator, a);
                } else if (target == null) {
                    target = a;
                } else {
                    try forward.append(std.heap.page_allocator, a);
                }
            }
            const t = target orelse {
                cli.failWithHint("--watch requires a file or 'start'", .{}, "usage: ff --watch <file|start>", .{});
            };
            if (std.mem.eql(u8, t, "start")) {
                try watch_cmd.run(init.io, exe, .start, t, forward.items);
            } else {
                try watch_cmd.run(init.io, exe, .file, t, forward.items);
            }
        },
        .version => {
            std.debug.print("ff {s} ({s}-{s})\n", .{
                ffcfg.version,
                @tagName(builtin.os.tag),
                @tagName(builtin.cpu.arch),
            });
        },
        .help => cli.printUsage(),
        .e_flag => {
            const code = args_iter.next() orelse {
                cli.failWithHint("-e requires an argument", .{}, "usage: ff -e '<code>'", .{});
            };
            parseCaFlag(init);
            const runtime = try engine.Runtime.init(init.minimal.args);
            defer shutdownRuntime(runtime);
            try applySandboxIfRequested(runtime);
            interrupt.enterJs(0, interrupt.monotonicNowMs());
            if (!runtime.eval(code, "<eval>")) microtasks.had_error = true;
            interrupt.leaveJs(0);
            runAndExit(runtime);
        },
        .file => {
            if (first_arg.len > 0 and first_arg[0] == '-') {
                if (std.mem.eql(u8, first_arg, "--ca")) {
                    cli.failWithHint("--ca must follow a script", .{}, "usage: ff <file> --ca <path>", .{});
                }
                cli.failWithHint("unknown option '{s}'", .{first_arg}, "run 'ff --help'", .{});
            }
            parseCaFlag(init);
            const runtime = try engine.Runtime.init(init.minimal.args);
            defer shutdownRuntime(runtime);
            try applySandboxIfRequested(runtime);
            const allocator = std.heap.page_allocator;
            const buf = std.Io.Dir.cwd().readFileAllocOptions(
                init.io,
                first_arg,
                allocator,
                .unlimited,
                .of(u8),
                0,
            ) catch |err| {
                cli.failWithHint("cannot open '{s}': {s}", .{ first_arg, cli.fileErrText(err) }, "check the path and try again", .{});
            };
            defer allocator.free(buf);
            const size = buf.len;

            if (std.mem.endsWith(u8, first_arg, ".ffbc")) {
                if (!limits.get().sandbox_child) {
                    permissions.setEntryDir(std.fs.path.dirname(first_arg) orelse ".");
                }
                if (!runtime.evalBytecode(buf[0..size])) microtasks.had_error = true;
                runAndExit(runtime);
            } else {
                const source: [:0]const u8 = buf;
                interrupt.enterJs(0, interrupt.monotonicNowMs());
                if (!runtime.evalModule(source, first_arg)) microtasks.had_error = true;
                interrupt.leaveJs(0);
                runAndExit(runtime);
            }
        },
        .none => cli.printUsage(),
    }
}

// Entry point: any error that escapes a command (a bug, not a handled user
// error) is reported once here instead of leaking as a raw `error: Name`.
pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        cli.errorMsg("unexpected error: {s}", .{@errorName(err)});
        cli.hint("this is a bug — please report it with the command you ran", .{});
        std.process.exit(1);
    };
}

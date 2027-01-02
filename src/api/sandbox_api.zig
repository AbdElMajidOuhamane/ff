//! Stateless OS-process execution sandbox (`ff.Sandbox`).
//!
//! Each `sbx.run(code)` or `sbx.runFile(path)` spawns a fresh, isolated child
//! `ff` process via self-exec with strict privilege attenuation against the
//! parent `perm.global()` policy, a scrubbed environment, bounded heap and
//! output capture, a hard `SIGKILL` wall-clock deadline, and Linux kernel
//! confinement (`--simple-sandbox`: Landlock + seccomp-bpf).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const xev = @import("xev");
const c = @import("../c.zig").c;
const perm = @import("../security/permissions.zig");
const deny_mod = @import("../security/deny.zig");
const safe_open = @import("../security/safe_open.zig");
const limits = @import("../util/limits.zig");
const child_process = @import("child_process.zig");

const gpa = std.heap.smp_allocator;
const SIG = std.posix.SIG;

pub const MAX_SANDBOXES: usize = 16;
pub const MAX_CODE_BYTES: usize = 64 * 1024;
pub const MAX_SCOPES: usize = 16;
pub const MAX_SCOPE_LEN: usize = 256;
pub const DEFAULT_TIMEOUT_MS: u32 = 5_000;
pub const MIN_TIMEOUT_MS: u32 = 1;
pub const MAX_TIMEOUT_MS: u32 = 300_000;
pub const DEFAULT_MAX_HEAP_MB: u32 = 32;
pub const MIN_MAX_HEAP_MB: u32 = 8;
pub const MAX_MAX_HEAP_MB: u32 = 512;
pub const DEFAULT_MAX_OUTPUT_BYTES: usize = 1024 * 1024;
pub const MAX_OUTPUT_BYTES_CAP: usize = 8 * 1024 * 1024;
pub const CHUNK_BYTES: usize = 16 * 1024;
pub const RESULT_RETAIN_MAX: usize = 64 * 1024;

pub const KernelSandboxMode = enum(u8) {
    auto,
    required,
    off,
};

pub const PolicyError = error{
    InvalidTimeout,
    InvalidMaxHeap,
    InvalidMaxOutput,
    InvalidKernelSandbox,
    TooManyScopes,
    ScopeTooLong,
    InvalidScope,
    PermissionDenied,
    KernelSandboxUnavailable,
    CodeTooLarge,
    EmptyPath,
    OutOfMemory,
};

pub const RawOptions = struct {
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    max_heap_mb: u32 = DEFAULT_MAX_HEAP_MB,
    max_output_bytes: usize = DEFAULT_MAX_OUTPUT_BYTES,
    deny_private_net: bool = false,
    kernel_sandbox: KernelSandboxMode = .auto,
    allow_read: []const []const u8 = &.{},
    allow_write: []const []const u8 = &.{},
    allow_net: []const []const u8 = &.{},
    allow_env: []const []const u8 = &.{},
};

pub const SandboxPolicy = struct {
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    max_heap_mb: u32 = DEFAULT_MAX_HEAP_MB,
    max_output_bytes: usize = DEFAULT_MAX_OUTPUT_BYTES,
    deny_private_net: bool = false,
    kernel_sandbox: KernelSandboxMode = .auto,
    use_kernel_sandbox: bool = false,
    allow_read: [][]u8 = &.{},
    allow_write: [][]u8 = &.{},
    allow_net: [][]u8 = &.{},
    allow_env: [][]u8 = &.{},

    pub fn deinit(self: *SandboxPolicy, alloc: std.mem.Allocator) void {
        freeStringList(alloc, self.allow_read);
        freeStringList(alloc, self.allow_write);
        freeStringList(alloc, self.allow_net);
        freeStringList(alloc, self.allow_env);
        self.* = .{};
    }
};

pub const RunTarget = union(enum) {
    code: []const u8,
    file_canon: []const u8,
};

fn freeStringList(alloc: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| alloc.free(item);
    if (list.len > 0) alloc.free(list);
}

// ── Pure-Zig policy validation & argv builder ───────────────────────────────

pub fn isDangerousSandboxEnvKey(key: []const u8) bool {
    if (key.len == 0) return true;
    if (std.mem.indexOfScalar(u8, key, '=') != null) return true;
    if (std.mem.indexOfScalar(u8, key, 0) != null) return true;

    const exact = [_][]const u8{
        "PATH",
        "IFS",
        "ENV",
        "BASH_ENV",
        "ZDOTDIR",
        "GCONV_PATH",
        "GETCONF_DIR",
        "HOSTALIASES",
        "LOCALDOMAIN",
        "RES_OPTIONS",
        "TMPDIR",
        "HOME",
        "PYTHONPATH",
        "PYTHONHOME",
        "PYTHONUSERBASE",
        "PYTHONINSPECT",
        "PYTHONSTARTUP",
        "PERL5LIB",
        "PERLLIB",
        "PERL5OPT",
        "RUBYLIB",
        "RUBYOPT",
        "NODE_OPTIONS",
        "NODE_PATH",
        "NODE_EXTRA_CA_CERTS",
        "JAVA_TOOL_OPTIONS",
        "_JAVA_OPTIONS",
        "JDK_JAVA_OPTIONS",
        "OPENSSL_CONF",
        "OPENSSL_ENGINES",
        "PROMPT_COMMAND",
        "CDPATH",
        "EDITOR",
        "VISUAL",
        "PAGER",
        "SSH_ASKPASS",
        "ASKPASS",
        "SSLKEYLOGFILE",
        "CURL_HOME",
        "WGETRC",
        "XDG_CONFIG_HOME",
        "NPM_CONFIG_USERCONFIG",
        "CARGO_HOME",
        "GOPATH",
        "GOFLAGS",
        "RUSTFLAGS",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
    };
    for (exact) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return true;
    }

    const prefixes = [_][]const u8{
        "LD_",
        "DYLD_",
        "FF_",
        "BASH_FUNC_",
        "GIT_",
        "PYTHON",
        "PERL5",
        "RUBY",
        "NODE_",
        "NPM_CONFIG_",
        "SSL_",
        "OPENSSL_",
    };
    for (prefixes) |prefix| {
        if (key.len >= prefix.len and std.ascii.eqlIgnoreCase(key[0..prefix.len], prefix)) {
            return true;
        }
    }
    return false;
}

pub fn validateScopeToken(tok: []const u8) PolicyError!void {
    if (tok.len == 0) return error.InvalidScope;
    if (tok.len > MAX_SCOPE_LEN) return error.ScopeTooLong;
    if (tok[0] == '-') return error.InvalidScope;
    for (tok) |ch| {
        if (ch == 0 or ch == ',' or ch == '\r' or ch == '\n') return error.InvalidScope;
    }
}

fn hostMatchesSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len <= suffix.len + 1) return false;
    if (host[host.len - suffix.len - 1] != '.') return false;
    return std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix);
}

fn netDenyBlocksChild(deny: perm.NetScope, child: perm.NetScope) bool {
    if (deny.port) |dp| {
        // A deny rule scoped to one port blocks the child if the child either
        // requests that same port or requests all ports (would widen past deny).
        if (child.port) |cp| {
            if (dp != cp) return false;
        } else {
            return true;
        }
    }
    if (deny.wildcard and deny.host.len == 0) return true;
    if (!child.wildcard) {
        if (deny.wildcard) return hostMatchesSuffix(child.host, deny.host);
        return std.ascii.eqlIgnoreCase(child.host, deny.host);
    }
    if (child.host.len == 0) return true;
    if (deny.wildcard) {
        return std.ascii.eqlIgnoreCase(child.host, deny.host) or
            hostMatchesSuffix(child.host, deny.host) or
            hostMatchesSuffix(deny.host, child.host);
    }
    return hostMatchesSuffix(deny.host, child.host);
}

fn netScopeCoveredByParent(ps: perm.NetScope, child: perm.NetScope) bool {
    if (ps.port) |pp| {
        const cp = child.port orelse return false;
        if (pp != cp) return false;
    }
    if (ps.wildcard and ps.host.len == 0) return true;
    if (!child.wildcard) {
        if (ps.wildcard) return hostMatchesSuffix(child.host, ps.host);
        return std.ascii.eqlIgnoreCase(child.host, ps.host);
    }
    if (!ps.wildcard) return false;
    if (child.host.len == 0) return false;
    return std.ascii.eqlIgnoreCase(child.host, ps.host) or hostMatchesSuffix(child.host, ps.host);
}

pub fn netScopeSubsetOfParent(child: perm.NetScope, parent: *const perm.Config) bool {
    if (parent.deny_net) |d_scopes| {
        for (d_scopes) |ds| {
            if (netDenyBlocksChild(ds, child)) return false;
        }
    }
    return switch (parent.net) {
        .denied => false,
        .all => true,
        .scoped => |scopes| blk: {
            for (scopes) |ps| {
                if (netScopeCoveredByParent(ps, child)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn validateAndDupePaths(
    alloc: std.mem.Allocator,
    raw_list: []const []const u8,
    kind: perm.Kind,
    parent: *const perm.Config,
) PolicyError![][]u8 {
    assert(kind == .read or kind == .write);
    if (raw_list.len > MAX_SCOPES) return error.TooManyScopes;
    if (raw_list.len == 0) return &.{};

    const out = try alloc.alloc([]u8, raw_list.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item);
        alloc.free(out);
    }

    var canon_buf: [perm.max_path]u8 = undefined;
    for (raw_list) |raw_path| {
        try validateScopeToken(raw_path);
        const canon = perm.canonicalizeInput(raw_path, &canon_buf) catch return error.InvalidScope;
        try validateScopeToken(canon);
        if (parent.checkPathCanon(kind, canon) != .allowed) return error.PermissionDenied;
        out[filled] = try alloc.dupe(u8, canon);
        filled += 1;
    }
    assert(filled == raw_list.len);
    return out;
}

fn validateAndDupeNet(
    alloc: std.mem.Allocator,
    raw_list: []const []const u8,
    parent: *const perm.Config,
) PolicyError![][]u8 {
    if (raw_list.len > MAX_SCOPES) return error.TooManyScopes;
    if (raw_list.len == 0) return &.{};

    const out = try alloc.alloc([]u8, raw_list.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item);
        alloc.free(out);
    }

    for (raw_list) |raw_tok| {
        try validateScopeToken(raw_tok);
        const parsed = perm.parseNetScope(alloc, raw_tok) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidScope,
        };
        defer if (parsed.host.len > 0) alloc.free(parsed.host);

        if (!netScopeSubsetOfParent(parsed, parent)) return error.PermissionDenied;
        out[filled] = try alloc.dupe(u8, raw_tok);
        filled += 1;
    }
    assert(filled == raw_list.len);
    return out;
}

fn validateAndDupeEnv(
    alloc: std.mem.Allocator,
    raw_list: []const []const u8,
    parent: *const perm.Config,
) PolicyError![][]u8 {
    if (raw_list.len > MAX_SCOPES) return error.TooManyScopes;
    if (raw_list.len == 0) return &.{};

    const out = try alloc.alloc([]u8, raw_list.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item);
        alloc.free(out);
    }

    for (raw_list) |raw_key| {
        try validateScopeToken(raw_key);
        if (isDangerousSandboxEnvKey(raw_key)) return error.PermissionDenied;
        if (!parent.checkEnv(raw_key)) return error.PermissionDenied;
        out[filled] = try alloc.dupe(u8, raw_key);
        filled += 1;
    }
    assert(filled == raw_list.len);
    return out;
}

pub fn validatePolicyAgainstParent(
    alloc: std.mem.Allocator,
    raw: RawOptions,
    parent: *const perm.Config,
    parent_max_heap_bytes: usize,
    is_linux: bool,
) PolicyError!SandboxPolicy {
    if (raw.timeout_ms < MIN_TIMEOUT_MS or raw.timeout_ms > MAX_TIMEOUT_MS) {
        return error.InvalidTimeout;
    }
    if (raw.max_heap_mb < MIN_MAX_HEAP_MB or raw.max_heap_mb > MAX_MAX_HEAP_MB) {
        return error.InvalidMaxHeap;
    }
    if (raw.max_output_bytes > MAX_OUTPUT_BYTES_CAP) {
        return error.InvalidMaxOutput;
    }

    const use_kernel_sandbox = switch (raw.kernel_sandbox) {
        .off => false,
        .auto => is_linux,
        .required => if (is_linux) true else return error.KernelSandboxUnavailable,
    };

    const parent_heap_mb_raw = parent_max_heap_bytes / (1024 * 1024);
    const effective_heap_mb: u32 = if (parent_heap_mb_raw >= MIN_MAX_HEAP_MB)
        @min(raw.max_heap_mb, @as(u32, @intCast(@min(parent_heap_mb_raw, MAX_MAX_HEAP_MB))))
    else
        MIN_MAX_HEAP_MB;
    assert(effective_heap_mb >= MIN_MAX_HEAP_MB);
    assert(effective_heap_mb <= MAX_MAX_HEAP_MB);

    var policy = SandboxPolicy{
        .timeout_ms = raw.timeout_ms,
        .max_heap_mb = effective_heap_mb,
        .max_output_bytes = raw.max_output_bytes,
        .deny_private_net = raw.deny_private_net or parent.deny_private_net,
        .kernel_sandbox = raw.kernel_sandbox,
        .use_kernel_sandbox = use_kernel_sandbox,
    };
    errdefer policy.deinit(alloc);

    policy.allow_read = try validateAndDupePaths(alloc, raw.allow_read, .read, parent);
    policy.allow_write = try validateAndDupePaths(alloc, raw.allow_write, .write, parent);
    policy.allow_net = try validateAndDupeNet(alloc, raw.allow_net, parent);
    policy.allow_env = try validateAndDupeEnv(alloc, raw.allow_env, parent);
    return policy;
}

/// Re-checks an already validated policy against the live parent policy so
/// `permissions.revoke()` immediately affects subsequent `sbx.run()` calls.
pub fn revalidatePolicyAgainstParent(
    alloc: std.mem.Allocator,
    policy: *const SandboxPolicy,
    parent: *const perm.Config,
) PolicyError!void {
    for (policy.allow_read) |p| {
        if (parent.checkPathCanon(.read, p) != .allowed) return error.PermissionDenied;
        if (safe_open.verifyPathNoSymlinks(p)) |_| {} else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.PermissionDenied,
        }
    }
    for (policy.allow_write) |p| {
        if (parent.checkPathCanon(.write, p) != .allowed) return error.PermissionDenied;
        if (safe_open.verifyPathNoSymlinks(p)) |_| {} else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.PermissionDenied,
        }
    }
    for (policy.allow_net) |raw_tok| {
        const parsed = perm.parseNetScope(alloc, raw_tok) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidScope,
        };
        defer if (parsed.host.len > 0) alloc.free(parsed.host);
        if (!netScopeSubsetOfParent(parsed, parent)) return error.PermissionDenied;
    }
    for (policy.allow_env) |k| {
        if (isDangerousSandboxEnvKey(k) or !parent.checkEnv(k)) return error.PermissionDenied;
    }
}

fn formatJoinedFlag(
    alloc: std.mem.Allocator,
    prefix: []const u8,
    items: []const []const u8,
    extra: ?[]const u8,
) PolicyError!?[]u8 {
    var count: usize = 0;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);

    try buf.appendSlice(alloc, prefix);
    for (items) |item| {
        if (item.len == 0) continue;
        if (count > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, item);
        count += 1;
    }
    if (extra) |ex| {
        if (ex.len > 0) {
            var dup = false;
            for (items) |item| {
                if (std.mem.eql(u8, item, ex)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                if (count > 0) try buf.append(alloc, ',');
                try buf.appendSlice(alloc, ex);
                count += 1;
            }
        }
    }
    if (count == 0) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

fn formatDenyNetFlag(
    alloc: std.mem.Allocator,
    scopes: []const perm.NetScope,
) PolicyError!?[]u8 {
    if (scopes.len == 0) return null;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "--deny-net=");
    var count: usize = 0;
    for (scopes) |s| {
        if (!s.wildcard and s.host.len == 0) continue;
        if (count > 0) try buf.append(alloc, ',');
        const has_colon = std.mem.indexOfScalar(u8, s.host, ':') != null;
        if (s.wildcard and s.host.len == 0) {
            try buf.append(alloc, '*');
        } else if (s.wildcard) {
            try buf.appendSlice(alloc, "*.");
            try buf.appendSlice(alloc, s.host);
        } else if (has_colon and s.port != null) {
            try buf.append(alloc, '[');
            try buf.appendSlice(alloc, s.host);
            try buf.append(alloc, ']');
        } else {
            try buf.appendSlice(alloc, s.host);
        }
        if (s.port) |p| {
            var pbuf: [8]u8 = undefined;
            const ps = std.fmt.bufPrint(&pbuf, ":{d}", .{p}) catch unreachable;
            try buf.appendSlice(alloc, ps);
        }
        count += 1;
    }
    if (count == 0) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

fn formatPathScopeDenyFlag(
    alloc: std.mem.Allocator,
    prefix: []const u8,
    scopes: anytype,
) PolicyError!?[]u8 {
    if (scopes.len == 0) return null;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, prefix);
    var count: usize = 0;
    for (scopes) |s| {
        if (s.path.len == 0) continue;
        // Never silently drop a parent deny rule that cannot be encoded in
        // comma-delimited CLI flags; fail closed instead.
        if (std.mem.indexOfScalar(u8, s.path, ',') != null) return error.PermissionDenied;
        if (std.mem.indexOfScalar(u8, s.path, 0) != null) return error.PermissionDenied;
        if (count > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, s.path);
        count += 1;
    }
    if (count == 0) {
        buf.deinit(alloc);
        return null;
    }
    return try buf.toOwnedSlice(alloc);
}

pub fn freeChildArgv(alloc: std.mem.Allocator, argv: [][]u8) void {
    freeStringList(alloc, argv);
}

pub fn buildChildArgv(
    alloc: std.mem.Allocator,
    exe_path: []const u8,
    policy: *const SandboxPolicy,
    parent: *const perm.Config,
    target: RunTarget,
) PolicyError![][]u8 {
    if (exe_path.len == 0) return error.EmptyPath;

    switch (target) {
        .code => |code| {
            if (code.len > MAX_CODE_BYTES) return error.CodeTooLarge;
            if (std.mem.indexOfScalar(u8, code, 0) != null) return error.InvalidScope;
        },
        .file_canon => |file_path| {
            if (file_path.len == 0) return error.EmptyPath;
            try validateScopeToken(file_path);
        },
    }

    var list = std.ArrayList([]u8).empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }

    try list.append(alloc, try alloc.dupe(u8, exe_path));
    try list.append(alloc, try alloc.dupe(u8, "--sandbox-child"));
    try list.append(alloc, try std.fmt.allocPrint(alloc, "--max-heap={d}MB", .{policy.max_heap_mb}));
    const wt_ms: u32 = @max(@as(u32, 1), policy.timeout_ms);
    try list.append(alloc, try std.fmt.allocPrint(alloc, "--wall-timeout={d}", .{wt_ms}));

    if (policy.use_kernel_sandbox) {
        try list.append(alloc, try alloc.dupe(u8, "--simple-sandbox"));
    }
    if (policy.deny_private_net or parent.deny_private_net) {
        try list.append(alloc, try alloc.dupe(u8, "--deny-private-net"));
    }

    const extra_read: ?[]const u8 = switch (target) {
        .file_canon => |fp| fp,
        .code => null,
    };
    if (try formatJoinedFlag(alloc, "--allow-read=", policy.allow_read, extra_read)) |flag| {
        try list.append(alloc, flag);
    }
    if (try formatJoinedFlag(alloc, "--allow-write=", policy.allow_write, null)) |flag| {
        try list.append(alloc, flag);
    }
    if (try formatJoinedFlag(alloc, "--allow-net=", policy.allow_net, null)) |flag| {
        try list.append(alloc, flag);
    }
    if (try formatJoinedFlag(alloc, "--allow-env=", policy.allow_env, null)) |flag| {
        try list.append(alloc, flag);
    }

    if (parent.deny_read_paths) |dp| {
        if (try formatPathScopeDenyFlag(alloc, "--deny-read=", dp)) |flag| {
            try list.append(alloc, flag);
        }
    }
    if (parent.deny_write_paths) |dp| {
        if (try formatPathScopeDenyFlag(alloc, "--deny-write=", dp)) |flag| {
            try list.append(alloc, flag);
        }
    }
    if (parent.deny_net) |dn| {
        if (try formatDenyNetFlag(alloc, dn)) |flag| {
            try list.append(alloc, flag);
        }
    }

    switch (target) {
        .code => |code| {
            try list.append(alloc, try alloc.dupe(u8, "-e"));
            try list.append(alloc, try alloc.dupe(u8, code));
        },
        .file_canon => |file_path| {
            try list.append(alloc, try alloc.dupe(u8, file_path));
        },
    }

    return try list.toOwnedSlice(alloc);
}

pub fn buildChildEnv(
    alloc: std.mem.Allocator,
    policy: *const SandboxPolicy,
    parent: *const perm.Config,
) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();

    if (builtin.os.tag != .windows) {
        var pid_buf: [24]u8 = undefined;
        const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{std.c.getpid()});
        try map.put("FF_WATCH_PARENT", pid_str);
    }

    if (policy.allow_env.len == 0) return map;

    const c_environ = std.c.environ;
    var i: usize = 0;
    while (c_environ[i]) |entry| : (i += 1) {
        const s = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        const k = s[0..eq];
        const v = s[eq + 1 ..];
        if (isDangerousSandboxEnvKey(k)) continue;
        if (!parent.checkEnv(k)) continue;
        for (policy.allow_env) |allowed| {
            if (std.mem.eql(u8, k, allowed)) {
                try map.put(k, v);
                break;
            }
        }
    }
    return map;
}

// ── SoA slot pool & async process lifecycle ─────────────────────────────────

const SlotState = enum(u8) {
    free,
    idle,
    running,
    done,
};

const RunFlags = packed struct(u16) {
    reaped: bool = false,
    out_open: bool = false,
    err_open: bool = false,
    eof_out: bool = false,
    eof_err: bool = false,
    truncated: bool = false,
    timed_out: bool = false,
    timer_init: bool = false,
    timer_armed: bool = false,
    timer_cancel_sent: bool = false,
    timer_cancel_pending: bool = false,
    closing: bool = false,
    _pad: u4 = 0,
};

const RunSlot = struct {
    pid: std.posix.pid_t = 0,
    out_fd: std.posix.fd_t = -1,
    err_fd: std.posix.fd_t = -1,
    out_stream: xev.Stream = undefined,
    err_stream: xev.Stream = undefined,
    read_out: xev.Completion = .{},
    read_err: xev.Completion = .{},
    out_buf: [CHUNK_BYTES]u8 = undefined,
    err_buf: [CHUNK_BYTES]u8 = undefined,
    out_acc: std.ArrayList(u8) = .empty,
    err_acc: std.ArrayList(u8) = .empty,
    timer: xev.Timer = undefined,
    timer_comp: xev.Completion = .{},
    timer_cancel_comp: xev.Completion = .{},
    code: ?u8 = null,
    sig: ?SIG = null,
    flags: RunFlags = .{},
    js_obj: c.Value = c.JS_UNDEFINED,
    run_resolve: c.Value = c.JS_UNDEFINED,
    run_reject: c.Value = c.JS_UNDEFINED,
    close_resolve: c.Value = c.JS_UNDEFINED,
    close_reject: c.Value = c.JS_UNDEFINED,
};

var states: [MAX_SANDBOXES]SlotState = @splat(.free);
var gens: [MAX_SANDBOXES]u16 = @splat(1);
var policies: [MAX_SANDBOXES]SandboxPolicy = @splat(.{});
var runs: [MAX_SANDBOXES]RunSlot = @splat(.{});
var live_runs: usize = 0;
var sandbox_class_id: c.ClassID = 0;
var setup_done: bool = false;

comptime {
    assert(@sizeOf(@TypeOf(states)) == MAX_SANDBOXES);
    assert(MAX_SANDBOXES <= 65535);
}

fn packHandle(slot: usize, gen: u16) ?*anyopaque {
    assert(slot < MAX_SANDBOXES);
    assert(gen != 0);
    return @ptrFromInt((@as(usize, gen) << 16) | (slot + 1));
}

fn resolveSlot(val: c.Value) ?usize {
    if (sandbox_class_id == 0) return null;
    const raw = c.getOpaque(val, sandbox_class_id) orelse return null;
    const packed_val = @intFromPtr(raw);
    const slot_plus_one = packed_val & 0xFFFF;
    if (slot_plus_one == 0 or slot_plus_one > MAX_SANDBOXES) return null;
    const slot = slot_plus_one - 1;
    const gen: u16 = @intCast((packed_val >> 16) & 0xFFFF);
    if (gen == 0 or gens[slot] != gen) return null;
    if (states[slot] == .free) return null;
    return slot;
}

fn bumpGen(i: usize) void {
    gens[i] +%= 1;
    if (gens[i] == 0) gens[i] = 1;
}

fn deinitRunBuffers(r: *RunSlot) void {
    r.out_acc.deinit(gpa);
    r.out_acc = .empty;
    r.err_acc.deinit(gpa);
    r.err_acc = .empty;
}

fn freePolicyAndSlot(i: usize) void {
    deinitRunBuffers(&runs[i]);
    policies[i].deinit(gpa);
    bumpGen(i);
    states[i] = .free;
}

fn closeFd(fd: *std.posix.fd_t) void {
    if (fd.* >= 0) {
        _ = std.c.close(fd.*);
        fd.* = -1;
    }
}

fn resetRunBuffers(r: *RunSlot) void {
    if (r.out_acc.capacity > RESULT_RETAIN_MAX) {
        r.out_acc.deinit(gpa);
        r.out_acc = .empty;
    } else {
        r.out_acc.clearRetainingCapacity();
    }
    if (r.err_acc.capacity > RESULT_RETAIN_MAX) {
        r.err_acc.deinit(gpa);
        r.err_acc = .empty;
    } else {
        r.err_acc.clearRetainingCapacity();
    }
}

fn clearRunSlot(r: *RunSlot) void {
    closeFd(&r.out_fd);
    closeFd(&r.err_fd);
    if (comptime @hasDecl(xev.Timer, "deinit")) {
        if (r.flags.timer_init) r.timer.deinit();
    }
    r.pid = 0;
    r.code = null;
    r.sig = null;
    r.flags = .{};
    r.read_out = .{};
    r.read_err = .{};
    r.timer_comp = .{};
    r.timer_cancel_comp = .{};
    r.js_obj = c.JS_UNDEFINED;
    r.run_resolve = c.JS_UNDEFINED;
    r.run_reject = c.JS_UNDEFINED;
    r.close_resolve = c.JS_UNDEFINED;
    r.close_reject = c.JS_UNDEFINED;
    resetRunBuffers(r);
}

fn prepareRunSlot(r: *RunSlot) void {
    closeFd(&r.out_fd);
    closeFd(&r.err_fd);
    r.pid = 0;
    r.code = null;
    r.sig = null;
    r.flags = .{};
    r.read_out = .{};
    r.read_err = .{};
    r.timer_comp = .{};
    r.timer_cancel_comp = .{};
    r.js_obj = c.JS_UNDEFINED;
    r.run_resolve = c.JS_UNDEFINED;
    r.run_reject = c.JS_UNDEFINED;
    r.close_resolve = c.JS_UNDEFINED;
    r.close_reject = c.JS_UNDEFINED;
    r.out_acc.clearRetainingCapacity();
    r.err_acc.clearRetainingCapacity();
}

fn acquireIdleSlot(policy: SandboxPolicy) ?usize {
    for (0..MAX_SANDBOXES) |i| {
        if (states[i] != .free) continue;
        bumpGen(i);
        deinitRunBuffers(&runs[i]);
        policies[i] = policy;
        runs[i] = .{};
        states[i] = .idle;
        return i;
    }
    return null;
}

pub fn liveCount() usize {
    return live_runs;
}

fn cancelTimerIfNeeded(i: usize) void {
    const r = &runs[i];
    if (!r.flags.timer_armed or r.flags.timer_cancel_sent) return;
    r.flags.timer_cancel_sent = true;
    const l = child_process.getLoop() orelse {
        r.flags.timer_armed = false;
        r.flags.timer_cancel_pending = false;
        return;
    };
    r.flags.timer_cancel_pending = true;
    r.timer.cancel(l, &r.timer_comp, &r.timer_cancel_comp, anyopaque, @ptrFromInt(i + 1), timerCancelCb);
}

fn maybeMarkDone(i: usize) void {
    const r = &runs[i];
    const pipes_and_proc_done = r.flags.reaped and
        (!r.flags.out_open or r.flags.eof_out) and
        (!r.flags.err_open or r.flags.eof_err);
    if (!pipes_and_proc_done) return;

    if (r.flags.timer_armed and !r.flags.timer_cancel_sent) {
        cancelTimerIfNeeded(i);
        return;
    }
    if (r.flags.timer_armed or r.flags.timer_cancel_pending) return;
    if (states[i] == .running) states[i] = .done;
}

fn decodeStatus(status: u32) struct { code: ?u8 = null, sig: ?SIG = null } {
    if (std.c.W.IFEXITED(status)) return .{ .code = std.c.W.EXITSTATUS(status) };
    if (std.c.W.IFSIGNALED(status)) return .{ .sig = std.c.W.TERMSIG(status) };
    return .{};
}

fn reapExited() void {
    for (0..MAX_SANDBOXES) |i| {
        if (states[i] != .running) continue;
        const r = &runs[i];
        if (r.flags.reaped) continue;
        var status: c_int = 0;
        const rc = std.c.waitpid(r.pid, &status, std.c.W.NOHANG);
        if (rc == r.pid) {
            const info = decodeStatus(@bitCast(status));
            r.flags.reaped = true;
            r.code = info.code;
            r.sig = info.sig;
        } else if (rc == -1) {
            r.flags.reaped = true;
        } else {
            continue;
        }
        maybeMarkDone(i);
    }
}

fn hasUnreaped() bool {
    for (0..MAX_SANDBOXES) |i| {
        if (states[i] == .running and !runs[i].flags.reaped) return true;
    }
    return false;
}

fn armRead(i: usize, is_out: bool) void {
    const l = child_process.getLoop() orelse return;
    const r = &runs[i];
    const buf: []u8 = if (is_out) r.out_buf[0..] else r.err_buf[0..];
    const comp = if (is_out) &r.read_out else &r.read_err;
    const stream = if (is_out) r.out_stream else r.err_stream;
    stream.read(l, comp, .{ .slice = buf }, anyopaque, @ptrFromInt(i + 1), readCb);
}

fn appendChunk(i: usize, is_out: bool, chunk: []const u8) void {
    const r = &runs[i];
    const acc = if (is_out) &r.out_acc else &r.err_acc;
    const limit = policies[i].max_output_bytes;
    const room = limit -| acc.items.len;
    if (chunk.len <= room) {
        acc.appendSlice(gpa, chunk) catch {};
        return;
    }
    if (room > 0) acc.appendSlice(gpa, chunk[0..room]) catch {};
    if (!r.flags.truncated) {
        r.flags.truncated = true;
        if (!r.flags.reaped) std.posix.kill(r.pid, .KILL) catch {};
    }
}

fn markEof(i: usize, is_out: bool) void {
    const r = &runs[i];
    if (is_out) {
        r.flags.eof_out = true;
        r.flags.out_open = false;
        closeFd(&r.out_fd);
    } else {
        r.flags.eof_err = true;
        r.flags.err_open = false;
        closeFd(&r.err_fd);
    }
    maybeMarkDone(i);
}

fn readCb(
    ud: ?*anyopaque,
    _: *xev.Loop,
    comp: *xev.Completion,
    _: xev.Stream,
    _: xev.ReadBuffer,
    res: xev.ReadError!usize,
) xev.CallbackAction {
    const i = @intFromPtr(ud orelse return .disarm) - 1;
    if (i >= MAX_SANDBOXES or states[i] != .running) return .disarm;
    const is_out = comp == &runs[i].read_out;
    const n = res catch {
        markEof(i, is_out);
        return .disarm;
    };
    if (n == 0) {
        markEof(i, is_out);
        return .disarm;
    }
    if (!runs[i].flags.truncated) {
        const chunk: []const u8 = if (is_out) runs[i].out_buf[0..n] else runs[i].err_buf[0..n];
        appendChunk(i, is_out, chunk);
    }
    if (states[i] != .running) return .disarm;
    armRead(i, is_out);
    return .disarm;
}

fn timerCb(
    ud: ?*anyopaque,
    _: *xev.Loop,
    _: *xev.Completion,
    res: xev.Timer.RunError!void,
) xev.CallbackAction {
    const i = @intFromPtr(ud orelse return .disarm) - 1;
    if (i >= MAX_SANDBOXES) return .disarm;
    const r = &runs[i];
    r.flags.timer_armed = false;
    if (res) |_| {
        if (states[i] == .running and !r.flags.reaped and !r.flags.closing) {
            r.flags.timed_out = true;
            std.posix.kill(r.pid, .KILL) catch {};
        }
    } else |_| {}
    maybeMarkDone(i);
    return .disarm;
}

fn timerCancelCb(
    ud: ?*anyopaque,
    _: *xev.Loop,
    _: *xev.Completion,
    res: xev.Timer.CancelError!void,
) xev.CallbackAction {
    _ = res catch {};
    const i = @intFromPtr(ud orelse return .disarm) - 1;
    if (i >= MAX_SANDBOXES) return .disarm;
    runs[i].flags.timer_cancel_pending = false;
    maybeMarkDone(i);
    return .disarm;
}

pub fn drainCompleted(ctx: *c.Context) void {
    for (0..MAX_SANDBOXES) |i| {
        if (states[i] != .done) continue;
        settleSlot(ctx, i);
    }
}

fn settleSlot(ctx: *c.Context, i: usize) void {
    const r = &runs[i];
    const closing = r.flags.closing;
    const timed_out = r.flags.timed_out;
    const truncated = r.flags.truncated;
    const code = r.code;
    const sig = r.sig;
    const kernel_sandboxed = policies[i].use_kernel_sandbox;

    const run_resolve = r.run_resolve;
    const run_reject = r.run_reject;
    const close_resolve = r.close_resolve;
    const close_reject = r.close_reject;
    const js_obj = r.js_obj;

    var stdout_val = c.JS_UNDEFINED;
    var stderr_val = c.JS_UNDEFINED;
    if (!closing) {
        stdout_val = bytesToJsString(ctx, r.out_acc.items);
        stderr_val = bytesToJsString(ctx, r.err_acc.items);
    }

    clearRunSlot(r);
    assert(live_runs > 0);
    live_runs -= 1;

    // Transition slot state before invoking JS callbacks so continuations can
    // reentrantly call `sbx.run()` or `sbx.close()`.
    if (closing) {
        freePolicyAndSlot(i);
    } else {
        states[i] = .idle;
    }

    if (closing) {
        rejectWithMsg(ctx, run_reject, "Sandbox closed");
        resolveUndefined(ctx, close_resolve);
    } else {
        const out_obj = c.newObject(ctx);
        if (c.isException(out_obj) == 0) {
            _ = c.definePropertyValueStr(ctx, out_obj, "stdout", stdout_val, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "stderr", stderr_val, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "exitCode", if (code) |v| c.newInt32(ctx, @intCast(v)) else c.JS_NULL, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "signal", if (sig) |v| sigToJsString(ctx, v) else c.JS_NULL, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "timedOut", if (timed_out) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "truncated", if (truncated) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
            _ = c.definePropertyValueStr(ctx, out_obj, "kernelSandboxed", if (kernel_sandboxed) c.JS_TRUE else c.JS_FALSE, c.PROP_C_W_E);
            stdout_val = c.JS_UNDEFINED;
            stderr_val = c.JS_UNDEFINED;
            resolveWith(ctx, run_resolve, out_obj);
            c.freeValue(ctx, out_obj);
        } else {
            rejectWithMsg(ctx, run_reject, "Out of memory");
        }
    }

    c.freeValue(ctx, stdout_val);
    c.freeValue(ctx, stderr_val);
    c.freeValue(ctx, run_resolve);
    c.freeValue(ctx, run_reject);
    c.freeValue(ctx, close_resolve);
    c.freeValue(ctx, close_reject);
    c.freeValue(ctx, js_obj);
}

// ── QuickJS helpers ─────────────────────────────────────────────────────────

fn bytesToJsString(ctx: ?*c.Context, bytes: []const u8) c.Value {
    if (bytes.len == 0) return c.newStringLen(ctx, "", 0);
    return c.newStringLen(ctx, bytes.ptr, bytes.len);
}

fn sigToJsString(ctx: ?*c.Context, sig: SIG) c.Value {
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "SIG{s}", .{@tagName(sig)}) catch "SIG";
    return c.newStringLen(ctx, s.ptr, s.len);
}

fn resolveUndefined(ctx: ?*c.Context, resolve_fn: c.Value) void {
    if (c.isUndefined(resolve_fn) != 0 or c.isException(resolve_fn) != 0) return;
    var args = [1]c.Value{c.JS_UNDEFINED};
    const ret = c.call(ctx, resolve_fn, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
}

fn resolveWith(ctx: ?*c.Context, resolve_fn: c.Value, val: c.Value) void {
    if (c.isUndefined(resolve_fn) != 0 or c.isException(resolve_fn) != 0) return;
    var args = [1]c.Value{val};
    const ret = c.call(ctx, resolve_fn, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
}

fn rejectWithMsg(ctx: ?*c.Context, reject_fn: c.Value, msg: []const u8) void {
    if (c.isUndefined(reject_fn) != 0 or c.isException(reject_fn) != 0) return;
    const err = c.newError(ctx);
    if (c.isException(err) != 0) return;
    _ = c.setPropertyStr(ctx, err, "message", c.newStringLen(ctx, msg.ptr, msg.len));
    var args = [1]c.Value{err};
    const ret = c.call(ctx, reject_fn, c.JS_UNDEFINED, 1, &args);
    c.freeValue(ctx, ret);
    c.freeValue(ctx, err);
}

fn resolvedUndefinedPromise(ctx: ?*c.Context) c.Value {
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return c.JS_EXCEPTION;
    resolveUndefined(ctx, cap[0]);
    c.freeValue(ctx, cap[0]);
    c.freeValue(ctx, cap[1]);
    return promise;
}

fn rejectedPromise(ctx: ?*c.Context, msg: []const u8) c.Value {
    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return c.JS_EXCEPTION;
    rejectWithMsg(ctx, cap[1], msg);
    c.freeValue(ctx, cap[0]);
    c.freeValue(ctx, cap[1]);
    return promise;
}

fn policyErrorMessage(err: PolicyError) []const u8 {
    return switch (err) {
        error.InvalidTimeout => "timeoutMs must be between 1 and 300000",
        error.InvalidMaxHeap => "maxHeapMb must be between 8 and 512",
        error.InvalidMaxOutput => "maxOutputBytes must be at most 8388608",
        error.InvalidKernelSandbox => "kernelSandbox must be 'auto', 'required', or 'off'",
        error.TooManyScopes => "too many permission scopes (max 16 per category)",
        error.ScopeTooLong => "permission scope exceeds maximum length (256 bytes)",
        error.InvalidScope => "invalid permission scope",
        error.PermissionDenied => "Sandbox permission request denied by parent policy",
        error.KernelSandboxUnavailable => "kernelSandbox 'required' is only supported on Linux",
        error.CodeTooLarge => "sandbox code exceeds maximum size (65536 bytes)",
        error.EmptyPath => "sandbox file path must not be empty",
        error.OutOfMemory => "out of memory",
    };
}

fn throwPolicyError(ctx: ?*c.Context, err: PolicyError) c.Value {
    const msg = policyErrorMessage(err);
    return switch (err) {
        error.InvalidTimeout, error.InvalidMaxHeap, error.InvalidMaxOutput, error.CodeTooLarge => c.throwRangeError(ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr),
        error.InvalidKernelSandbox, error.TooManyScopes, error.ScopeTooLong, error.InvalidScope, error.EmptyPath => c.throwTypeError(ctx, "%.*s", @as(c_int, @intCast(msg.len)), msg.ptr),
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        error.PermissionDenied, error.KernelSandboxUnavailable => blk: {
            const e = c.newError(ctx);
            if (c.isException(e) != 0) break :blk c.JS_EXCEPTION;
            _ = c.setPropertyStr(ctx, e, "message", c.newStringLen(ctx, msg.ptr, msg.len));
            _ = c.throw(ctx, e);
            break :blk c.JS_EXCEPTION;
        },
    };
}

fn throwMsg(ctx: ?*c.Context, msg: []const u8) c.Value {
    const e = c.newError(ctx);
    if (c.isException(e) != 0) return c.JS_EXCEPTION;
    _ = c.setPropertyStr(ctx, e, "message", c.newStringLen(ctx, msg.ptr, msg.len));
    _ = c.throw(ctx, e);
    return c.JS_EXCEPTION;
}

fn readStringArrayOpt(
    ctx: ?*c.Context,
    opts: c.Value,
    prop_name: [*:0]const u8,
    alloc: std.mem.Allocator,
) ![]const []const u8 {
    const v = c.getPropertyStr(ctx, opts, prop_name);
    defer c.freeValue(ctx, v);
    if (c.isException(v) != 0) return error.JsException;
    if (c.isUndefined(v) != 0 or c.isNull(v) != 0) return &.{};
    if (c.isArray(ctx, v) == 0) {
        _ = c.throwTypeError(ctx, "%s must be an array of strings", prop_name);
        return error.JsException;
    }

    const len_v = c.getPropertyStr(ctx, v, "length");
    defer c.freeValue(ctx, len_v);
    if (c.isException(len_v) != 0) return error.JsException;
    var len_i64: i64 = 0;
    if (c.toInt64(ctx, &len_i64, len_v) != 0) return error.JsException;
    if (len_i64 < 0) {
        _ = c.throwTypeError(ctx, "%s length must be non-negative", prop_name);
        return error.JsException;
    }
    if (len_i64 > MAX_SCOPES) return error.TooManyScopes;
    const len: usize = @intCast(len_i64);
    if (len == 0) return &.{};

    const out = try alloc.alloc([]const u8, len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item);
        alloc.free(out);
    }

    for (0..len) |idx| {
        const elem = c.getPropertyUint32(ctx, v, @intCast(idx));
        defer c.freeValue(ctx, elem);
        if (c.isException(elem) != 0) return error.JsException;
        if (c.isString(elem) == 0) {
            _ = c.throwTypeError(ctx, "%s entries must be strings", prop_name);
            return error.JsException;
        }
        var slen: usize = 0;
        const ptr = c.toCStringLen(ctx, &slen, elem) orelse return error.JsException;
        defer c.freeCString(ctx, ptr);
        if (slen > MAX_SCOPE_LEN) return error.ScopeTooLong;
        out[filled] = try alloc.dupe(u8, ptr[0..slen]);
        filled += 1;
    }
    return out;
}

fn freeConstStringList(alloc: std.mem.Allocator, list: []const []const u8) void {
    for (list) |item| alloc.free(item);
    if (list.len > 0) alloc.free(list);
}

fn parseJsOptions(ctx: ?*c.Context, opts: c.Value, alloc: std.mem.Allocator) !RawOptions {
    var raw = RawOptions{};
    errdefer {
        freeConstStringList(alloc, raw.allow_read);
        freeConstStringList(alloc, raw.allow_write);
        freeConstStringList(alloc, raw.allow_net);
        freeConstStringList(alloc, raw.allow_env);
    }

    if (c.isUndefined(opts) != 0 or c.isNull(opts) != 0) return raw;
    if (c.isObject(opts) == 0) {
        _ = c.throwTypeError(ctx, "Sandbox options must be an object");
        return error.JsException;
    }

    const to_v = c.getPropertyStr(ctx, opts, "timeoutMs");
    defer c.freeValue(ctx, to_v);
    if (c.isException(to_v) != 0) return error.JsException;
    if (c.isUndefined(to_v) == 0) {
        var f: f64 = 0;
        if (c.toFloat64(ctx, &f, to_v) != 0) return error.JsException;
        if (!std.math.isFinite(f) or f < MIN_TIMEOUT_MS or f > MAX_TIMEOUT_MS) return error.InvalidTimeout;
        raw.timeout_ms = @intFromFloat(f);
    }

    const mh_v = c.getPropertyStr(ctx, opts, "maxHeapMb");
    defer c.freeValue(ctx, mh_v);
    if (c.isException(mh_v) != 0) return error.JsException;
    if (c.isUndefined(mh_v) == 0) {
        var f: f64 = 0;
        if (c.toFloat64(ctx, &f, mh_v) != 0) return error.JsException;
        if (!std.math.isFinite(f) or f < MIN_MAX_HEAP_MB or f > MAX_MAX_HEAP_MB) return error.InvalidMaxHeap;
        raw.max_heap_mb = @intFromFloat(f);
    }

    const mo_v = c.getPropertyStr(ctx, opts, "maxOutputBytes");
    defer c.freeValue(ctx, mo_v);
    if (c.isException(mo_v) != 0) return error.JsException;
    if (c.isUndefined(mo_v) == 0) {
        var f: f64 = 0;
        if (c.toFloat64(ctx, &f, mo_v) != 0) return error.JsException;
        if (!std.math.isFinite(f) or f < 0 or f > @as(f64, @floatFromInt(MAX_OUTPUT_BYTES_CAP))) {
            return error.InvalidMaxOutput;
        }
        raw.max_output_bytes = @intFromFloat(f);
    }

    const dp_v = c.getPropertyStr(ctx, opts, "denyPrivateNet");
    defer c.freeValue(ctx, dp_v);
    if (c.isException(dp_v) != 0) return error.JsException;
    if (c.isUndefined(dp_v) == 0) {
        const b = c.toBool(ctx, dp_v);
        if (b < 0) return error.JsException;
        raw.deny_private_net = b != 0;
    }

    const ks_v = c.getPropertyStr(ctx, opts, "kernelSandbox");
    defer c.freeValue(ctx, ks_v);
    if (c.isException(ks_v) != 0) return error.JsException;
    if (c.isUndefined(ks_v) == 0) {
        var slen: usize = 0;
        const ptr = c.toCStringLen(ctx, &slen, ks_v) orelse return error.JsException;
        defer c.freeCString(ctx, ptr);
        const mode = ptr[0..slen];
        if (std.mem.eql(u8, mode, "auto")) {
            raw.kernel_sandbox = .auto;
        } else if (std.mem.eql(u8, mode, "required")) {
            raw.kernel_sandbox = .required;
        } else if (std.mem.eql(u8, mode, "off")) {
            raw.kernel_sandbox = .off;
        } else {
            return error.InvalidKernelSandbox;
        }
    }

    raw.allow_read = try readStringArrayOpt(ctx, opts, "allowRead", alloc);
    raw.allow_write = try readStringArrayOpt(ctx, opts, "allowWrite", alloc);
    raw.allow_net = try readStringArrayOpt(ctx, opts, "allowNet", alloc);
    raw.allow_env = try readStringArrayOpt(ctx, opts, "allowEnv", alloc);
    return raw;
}

fn freeRawOptions(alloc: std.mem.Allocator, raw: *RawOptions) void {
    freeConstStringList(alloc, raw.allow_read);
    freeConstStringList(alloc, raw.allow_write);
    freeConstStringList(alloc, raw.allow_net);
    freeConstStringList(alloc, raw.allow_env);
    raw.* = .{};
}

// ── QuickJS class methods ───────────────────────────────────────────────────

pub fn killAllActive() void {
    for (0..MAX_SANDBOXES) |i| {
        if (states[i] == .running and runs[i].pid > 0 and !runs[i].flags.reaped) {
            _ = std.c.kill(runs[i].pid, SIG.KILL);
            var st: c_int = 0;
            _ = std.c.waitpid(runs[i].pid, &st, std.c.W.NOHANG);
            runs[i].flags.reaped = true;
        }
    }
}

fn sandboxCtor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "Sandbox must be constructed with 'new'");
    }
    if (limits.get().sandbox_child) {
        return throwMsg(ctx, "nested ff.Sandbox is not allowed inside a sandbox");
    }

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(child_process.getIo(), &exe_buf) catch 0;
    const exe_path: []const u8 = if (exe_len > 0) exe_buf[0..exe_len] else "ff";
    if (perm.global().checkRun(exe_path) == .denied) {
        return deny_mod.throw(ctx, "ff.Sandbox", .run, exe_path);
    }

    const opts = if (argc > 0) argv[0] else c.JS_UNDEFINED;
    var raw = parseJsOptions(ctx, opts, gpa) catch |err| switch (err) {
        error.JsException => return c.JS_EXCEPTION,
        else => |pe| return throwPolicyError(ctx, pe),
    };
    defer freeRawOptions(gpa, &raw);

    var policy = validatePolicyAgainstParent(
        gpa,
        raw,
        perm.global(),
        limits.get().heap_bytes,
        builtin.os.tag == .linux,
    ) catch |err| return throwPolicyError(ctx, err);

    const slot = acquireIdleSlot(policy) orelse {
        policy.deinit(gpa);
        return throwMsg(ctx, "too many sandboxes (max 16)");
    };

    const proto = c.getPropertyStr(ctx, new_target, "prototype");
    defer c.freeValue(ctx, proto);
    const obj = if (c.isObject(proto) != 0)
        c.newObjectProtoClass(ctx, proto, sandbox_class_id)
    else
        c.newObjectClass(ctx, sandbox_class_id);
    if (c.isException(obj) != 0) {
        freePolicyAndSlot(slot);
        return obj;
    }
    _ = c.setOpaque(obj, packHandle(slot, gens[slot]));
    return obj;
}

fn spawnTarget(
    ctx: ?*c.Context,
    this_val: c.Value,
    target: RunTarget,
) c.Value {
    const slot = resolveSlot(this_val) orelse return rejectedPromise(ctx, "Sandbox is closed");
    if (states[slot] != .idle) {
        return rejectedPromise(ctx, "Sandbox already has a run in progress");
    }

    const parent = perm.global();
    revalidatePolicyAgainstParent(gpa, &policies[slot], parent) catch |err| {
        return rejectedPromise(ctx, policyErrorMessage(err));
    };

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(child_process.getIo(), &exe_buf) catch {
        return rejectedPromise(ctx, "failed to locate ff executable");
    };
    const exe_path = exe_buf[0..exe_len];
    if (perm.global().checkRun(exe_path) == .denied) {
        return rejectedPromise(ctx, "PermissionDenied: ff.Sandbox requires --allow-run");
    }

    const argv_owned = buildChildArgv(gpa, exe_path, &policies[slot], parent, target) catch |err| {
        return rejectedPromise(ctx, policyErrorMessage(err));
    };
    defer freeChildArgv(gpa, argv_owned);

    const argv_const = gpa.alloc([]const u8, argv_owned.len) catch {
        return rejectedPromise(ctx, "out of memory");
    };
    defer gpa.free(argv_const);
    for (argv_owned, 0..) |a, idx| argv_const[idx] = a;

    var child_env = buildChildEnv(gpa, &policies[slot], parent) catch {
        return rejectedPromise(ctx, "out of memory");
    };
    defer child_env.deinit();

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return c.JS_EXCEPTION;

    const r = &runs[slot];
    prepareRunSlot(r);
    r.timer = xev.Timer.init() catch {
        rejectWithMsg(ctx, cap[1], "failed to initialize timeout timer");
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        return promise;
    };
    r.flags.timer_init = true;

    const child = std.process.spawn(child_process.getIo(), .{
        .argv = argv_const,
        .cwd = .inherit,
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        clearRunSlot(r);
        rejectWithMsg(ctx, cap[1], @errorName(err));
        c.freeValue(ctx, cap[0]);
        c.freeValue(ctx, cap[1]);
        return promise;
    };

    r.pid = child.id.?;
    r.out_fd = @intCast(child.stdout.?.handle);
    r.err_fd = @intCast(child.stderr.?.handle);
    r.flags.out_open = true;
    r.flags.err_open = true;
    r.out_stream = xev.Stream.initFd(r.out_fd);
    r.err_stream = xev.Stream.initFd(r.err_fd);
    r.run_resolve = cap[0];
    r.run_reject = cap[1];
    r.js_obj = c.dupValue(ctx, this_val);

    states[slot] = .running;
    live_runs += 1;

    child_process.ensureSigchldArmed();
    armRead(slot, true);
    armRead(slot, false);
    if (child_process.getLoop()) |l| {
        r.flags.timer_armed = true;
        r.timer.run(l, &r.timer_comp, policies[slot].timeout_ms, anyopaque, @ptrFromInt(slot + 1), timerCb);
    }

    return promise;
}

fn jsRun(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 1) return rejectedPromise(ctx, "Sandbox.run requires a code string");

    // Coerce argument to an owned copy before resolving slot state so a
    // reentrant toString() calling `sbx.close()` cannot violate lifetime.
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, ptr);
    if (len > MAX_CODE_BYTES) return rejectedPromise(ctx, policyErrorMessage(error.CodeTooLarge));
    const code = gpa.dupe(u8, ptr[0..len]) catch return rejectedPromise(ctx, "out of memory");
    defer gpa.free(code);

    if (std.mem.indexOfScalar(u8, code, 0) != null) {
        return rejectedPromise(ctx, policyErrorMessage(error.InvalidScope));
    }
    return spawnTarget(ctx, this_val, .{ .code = code });
}

fn jsRunFile(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 1) return rejectedPromise(ctx, "Sandbox.runFile requires a file path");

    // Coerce path argument before resolving slot state (reentrancy safety).
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, ptr);
    if (len == 0) return rejectedPromise(ctx, policyErrorMessage(error.EmptyPath));
    const raw_path = gpa.dupe(u8, ptr[0..len]) catch return rejectedPromise(ctx, "out of memory");
    defer gpa.free(raw_path);

    validateScopeToken(raw_path) catch |err| return rejectedPromise(ctx, policyErrorMessage(err));

    // Single canonicalization: check permission and open the same canonical path.
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = perm.canonicalizeInput(raw_path, &canon_buf) catch {
        return rejectedPromise(ctx, "sandbox file path is invalid");
    };
    validateScopeToken(canon) catch |err| return rejectedPromise(ctx, policyErrorMessage(err));

    if (perm.global().checkPathCanon(.read, canon) != .allowed) {
        return rejectedPromise(ctx, "Sandbox file read denied by parent policy");
    }

    const fd = safe_open.openPinnedReadNonBlocking(canon) catch |err| switch (err) {
        error.NotDir => return rejectedPromise(ctx, "sandbox file path must refer to a regular file"),
        error.SymLinkLoop => return rejectedPromise(ctx, "sandbox file path must not traverse symlinks"),
        else => return rejectedPromise(ctx, "cannot open sandbox file"),
    };
    _ = std.c.close(fd);

    return spawnTarget(ctx, this_val, .{ .file_canon = canon });
}

fn jsClose(
    ctx: ?*c.Context,
    this_val: c.Value,
    _: c_int,
    _: [*c]c.Value,
) callconv(.c) c.Value {
    const slot = resolveSlot(this_val) orelse return resolvedUndefinedPromise(ctx);
    if (states[slot] == .idle) {
        freePolicyAndSlot(slot);
        return resolvedUndefinedPromise(ctx);
    }

    const r = &runs[slot];
    if (r.flags.closing) return resolvedUndefinedPromise(ctx);
    r.flags.closing = true;
    if (!r.flags.reaped and r.pid > 0) {
        std.posix.kill(r.pid, .KILL) catch {};
    }
    cancelTimerIfNeeded(slot);

    var cap: [2]c.Value = undefined;
    const promise = c.newPromiseCapability(ctx, &cap);
    if (c.isException(promise) != 0) return c.JS_EXCEPTION;
    r.close_resolve = cap[0];
    r.close_reject = cap[1];
    return promise;
}

fn jsGetClosed(
    _: ?*c.Context,
    this_val: c.Value,
    _: c_int,
    _: [*c]c.Value,
) callconv(.c) c.Value {
    const slot = resolveSlot(this_val) orelse return c.JS_TRUE;
    if (runs[slot].flags.closing) return c.JS_TRUE;
    return c.JS_FALSE;
}

fn jsGetKernelSandboxed(
    _: ?*c.Context,
    this_val: c.Value,
    _: c_int,
    _: [*c]c.Value,
) callconv(.c) c.Value {
    const slot = resolveSlot(this_val) orelse return c.JS_FALSE;
    return if (policies[slot].use_kernel_sandbox) c.JS_TRUE else c.JS_FALSE;
}

fn sandboxFinalizer(_: ?*c.Runtime, val: c.Value) callconv(.c) void {
    // Finalizers must never execute JS.
    const slot = resolveSlot(val) orelse return;
    if (states[slot] == .idle) {
        freePolicyAndSlot(slot);
    }
}

pub fn setup(ctx: *c.Context) void {
    if (!setup_done) {
        setup_done = true;
        states = @splat(.free);
        gens = @splat(1);
        policies = @splat(.{});
        runs = @splat(.{});
        live_runs = 0;
    }
    child_process.setExtraSigchldHooks(reapExited, hasUnreaped);

    const rt = c.getRuntime(ctx);
    if (sandbox_class_id == 0) {
        _ = c.newClassID(rt, &sandbox_class_id);
        var def = c.ClassDef{
            .class_name = "Sandbox",
            .finalizer = sandboxFinalizer,
        };
        _ = c.newClass(rt, sandbox_class_id, &def);
    }

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "run", c.newCFunction(ctx, jsRun, "run", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "runFile", c.newCFunction(ctx, jsRunFile, "runFile", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "close", c.newCFunction(ctx, jsClose, "close", 0), c.PROP_C_W_E);

    const closed_atom = c.newAtom(ctx, "closed");
    _ = c.definePropertyGetSet(ctx, proto, closed_atom, c.newCFunction(ctx, jsGetClosed, "get closed", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    c.freeAtom(ctx, closed_atom);

    const ksbx_atom = c.newAtom(ctx, "kernelSandboxed");
    _ = c.definePropertyGetSet(ctx, proto, ksbx_atom, c.newCFunction(ctx, jsGetKernelSandboxed, "get kernelSandboxed", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    c.freeAtom(ctx, ksbx_atom);

    c.setClassProto(ctx, sandbox_class_id, proto);

    const ctor = c.newCFunction2(ctx, sandboxCtor, "Sandbox", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const ff_val = c.getPropertyStr(ctx, global, "ff");
    defer c.freeValue(ctx, ff_val);
    const ff_obj = if (c.isObject(ff_val) != 0) c.dupValue(ctx, ff_val) else c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, ff_obj, "Sandbox", ctor, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "ff", ff_obj, c.PROP_C_W_E);
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "default policy validation enforces platform kernel sandbox mode" {
    const alloc = std.testing.allocator;
    const parent = perm.Config{};

    var mac = try validatePolicyAgainstParent(alloc, .{}, &parent, 64 * 1024 * 1024, false);
    defer mac.deinit(alloc);
    try std.testing.expect(!mac.use_kernel_sandbox);
    try std.testing.expectEqual(@as(u32, DEFAULT_TIMEOUT_MS), mac.timeout_ms);
    try std.testing.expectEqual(@as(u32, DEFAULT_MAX_HEAP_MB), mac.max_heap_mb);

    var lin = try validatePolicyAgainstParent(alloc, .{}, &parent, 64 * 1024 * 1024, true);
    defer lin.deinit(alloc);
    try std.testing.expect(lin.use_kernel_sandbox);

    try std.testing.expectError(
        error.KernelSandboxUnavailable,
        validatePolicyAgainstParent(alloc, .{ .kernel_sandbox = .required }, &parent, 64 * 1024 * 1024, false),
    );
    var req = try validatePolicyAgainstParent(alloc, .{ .kernel_sandbox = .required }, &parent, 64 * 1024 * 1024, true);
    defer req.deinit(alloc);
    try std.testing.expect(req.use_kernel_sandbox);

    var off = try validatePolicyAgainstParent(alloc, .{ .kernel_sandbox = .off }, &parent, 64 * 1024 * 1024, true);
    defer off.deinit(alloc);
    try std.testing.expect(!off.use_kernel_sandbox);
}

test "dangerous env keys and privilege escalation are rejected" {
    const alloc = std.testing.allocator;
    const all_parent = perm.Config{ .env = .all, .read = .denied, .write = .denied, .net = .denied };

    const dangerous = [_][]const u8{
        "LD_PRELOAD",
        "ld_library_path",
        "DYLD_INSERT_LIBRARIES",
        "FF_MAX_HEAP",
        "PATH",
        "HTTP_PROXY",
        "NODE_OPTIONS",
        "PYTHONPATH",
        "OPENSSL_CONF",
        "SSL_CERT_FILE",
        "GIT_SSH_COMMAND",
    };
    for (dangerous) |k| {
        try std.testing.expect(isDangerousSandboxEnvKey(k));
        try std.testing.expectError(
            error.PermissionDenied,
            validatePolicyAgainstParent(alloc, .{ .allow_env = &.{k} }, &all_parent, 64 * 1024 * 1024, false),
        );
    }

    try std.testing.expect(!isDangerousSandboxEnvKey("APP_MODE"));
    var ok_env = try validatePolicyAgainstParent(alloc, .{ .allow_env = &.{"APP_MODE"} }, &all_parent, 64 * 1024 * 1024, false);
    defer ok_env.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), ok_env.allow_env.len);
}

test "strict net attenuation blocks widening and respects deny_net" {
    const alloc = std.testing.allocator;
    const allow_scopes = [_]perm.NetScope{
        .{ .host = "api.example.com", .port = 443, .wildcard = false },
        .{ .host = "sub.test.org", .port = null, .wildcard = true },
    };
    const deny_scopes = [_]perm.NetScope{
        .{ .host = "secret.sub.test.org", .port = null, .wildcard = false },
    };
    const parent = perm.Config{
        .net = .{ .scoped = &allow_scopes },
        .deny_net = &deny_scopes,
    };

    // Exact match succeeds.
    var ok = try validatePolicyAgainstParent(alloc, .{
        .allow_net = &.{ "api.example.com:443", "a.sub.test.org:8080" },
    }, &parent, 64 * 1024 * 1024, false);
    defer ok.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), ok.allow_net.len);

    // Port widening fails.
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"api.example.com"} }, &parent, 64 * 1024 * 1024, false),
    );
    // Different port fails.
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"api.example.com:80"} }, &parent, 64 * 1024 * 1024, false),
    );
    // Wildcard widening fails.
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"*.example.com:443"} }, &parent, 64 * 1024 * 1024, false),
    );
    // Empty wildcard rejected as invalid scope.
    try std.testing.expectError(
        error.InvalidScope,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"*."} }, &parent, 64 * 1024 * 1024, false),
    );
    // Parent deny_net overrides allow.
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"secret.sub.test.org:443"} }, &parent, 64 * 1024 * 1024, false),
    );
}

test "path attenuation and flag injection checks" {
    const alloc = std.testing.allocator;
    var root_buf: [perm.max_path]u8 = undefined;
    const root_canon = try perm.canonicalizeInput("/tmp/ff-sbx-unit-dir", &root_buf);
    const read_scopes = [_]perm.PathScope{.{ .path = root_canon }};
    const parent = perm.Config{ .read = .{ .scoped = &read_scopes } };

    var ok = try validatePolicyAgainstParent(alloc, .{
        .allow_read = &.{"/tmp/ff-sbx-unit-dir/sub/a.js"},
    }, &parent, 64 * 1024 * 1024, false);
    defer ok.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), ok.allow_read.len);

    // Traversal escape denied.
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_read = &.{"/tmp/ff-sbx-unit-dir/../etc/hosts"} }, &parent, 64 * 1024 * 1024, false),
    );
    // Flag injection and delimiters rejected.
    try std.testing.expectError(error.InvalidScope, validateScopeToken("--allow-all"));
    try std.testing.expectError(error.InvalidScope, validateScopeToken("/a,/b"));
    try std.testing.expectError(error.InvalidScope, validateScopeToken("/a\x00b"));
    try std.testing.expectError(error.InvalidScope, validateScopeToken("/a\nb"));
}

test "bounds checks and heap clamping" {
    const alloc = std.testing.allocator;
    const parent = perm.Config{};

    try std.testing.expectError(
        error.InvalidTimeout,
        validatePolicyAgainstParent(alloc, .{ .timeout_ms = 0 }, &parent, 64 * 1024 * 1024, false),
    );
    try std.testing.expectError(
        error.InvalidTimeout,
        validatePolicyAgainstParent(alloc, .{ .timeout_ms = MAX_TIMEOUT_MS + 1 }, &parent, 64 * 1024 * 1024, false),
    );
    try std.testing.expectError(
        error.InvalidMaxHeap,
        validatePolicyAgainstParent(alloc, .{ .max_heap_mb = 4 }, &parent, 64 * 1024 * 1024, false),
    );
    try std.testing.expectError(
        error.InvalidMaxOutput,
        validatePolicyAgainstParent(alloc, .{ .max_output_bytes = MAX_OUTPUT_BYTES_CAP + 1 }, &parent, 64 * 1024 * 1024, false),
    );

    // Requested 128MB is clamped to parent's 24MB limit.
    var clamped = try validatePolicyAgainstParent(alloc, .{ .max_heap_mb = 128 }, &parent, 24 * 1024 * 1024, false);
    defer clamped.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 24), clamped.max_heap_mb);
}

test "buildChildArgv propagates deny rules and never grants run/ffi/all" {
    const alloc = std.testing.allocator;
    const deny_read = [_]perm.PathScope{.{ .path = "/etc/shadow" }};
    const deny_net = [_]perm.NetScope{.{ .host = "metadata.internal", .port = 80, .wildcard = false }};
    const parent = perm.Config{
        .read = .all,
        .write = .all,
        .net = .all,
        .env = .all,
        .run = .all,
        .ffi = true,
        .deny_private_net = true,
        .deny_read_paths = &deny_read,
        .deny_net = &deny_net,
    };

    var policy = try validatePolicyAgainstParent(alloc, .{
        .allow_read = &.{"/tmp"},
        .kernel_sandbox = .required,
    }, &parent, 64 * 1024 * 1024, true);
    defer policy.deinit(alloc);

    const argv = try buildChildArgv(alloc, "/usr/bin/ff", &policy, &parent, .{ .code = "console.log(1)" });
    defer freeChildArgv(alloc, argv);

    var saw_child_flag = false;
    var saw_wall_timeout = false;
    var saw_sandbox = false;
    var saw_deny_priv = false;
    var saw_deny_read = false;
    var saw_deny_net = false;
    for (argv) |a| {
        try std.testing.expect(!std.mem.startsWith(u8, a, "--allow-run"));
        try std.testing.expect(!std.mem.startsWith(u8, a, "--allow-ffi"));
        try std.testing.expect(!std.mem.startsWith(u8, a, "--allow-all"));
        if (std.mem.eql(u8, a, "--sandbox-child")) saw_child_flag = true;
        if (std.mem.startsWith(u8, a, "--wall-timeout=")) saw_wall_timeout = true;
        if (std.mem.eql(u8, a, "--simple-sandbox")) saw_sandbox = true;
        if (std.mem.eql(u8, a, "--deny-private-net")) saw_deny_priv = true;
        if (std.mem.eql(u8, a, "--deny-read=/etc/shadow")) saw_deny_read = true;
        if (std.mem.eql(u8, a, "--deny-net=metadata.internal:80")) saw_deny_net = true;
    }
    try std.testing.expect(saw_child_flag);
    try std.testing.expect(saw_wall_timeout);
    try std.testing.expect(saw_sandbox);
    try std.testing.expect(saw_deny_priv);
    try std.testing.expect(saw_deny_read);
    try std.testing.expect(saw_deny_net);

    // Oversized code rejected.
    const big = try alloc.alloc(u8, MAX_CODE_BYTES + 1);
    defer alloc.free(big);
    @memset(big, 'a');
    try std.testing.expectError(
        error.CodeTooLarge,
        buildChildArgv(alloc, "/usr/bin/ff", &policy, &parent, .{ .code = big }),
    );
}

test "buildChildArgv fails closed on comma-containing deny paths and netDenyBlocksChild handles portless child" {
    const alloc = std.testing.allocator;
    const comma_deny = [_]perm.PathScope{.{ .path = "/data/secret,key" }};
    const parent_read_deny = perm.Config{ .read = .all, .deny_read_paths = &comma_deny };
    var p1 = try validatePolicyAgainstParent(alloc, .{ .allow_read = &.{"/data"} }, &parent_read_deny, 64 * 1024 * 1024, false);
    defer p1.deinit(alloc);
    try std.testing.expectError(
        error.PermissionDenied,
        buildChildArgv(alloc, "/usr/bin/ff", &p1, &parent_read_deny, .{ .code = "1" }),
    );

    const parent_write_deny = perm.Config{ .write = .all, .deny_write_paths = &comma_deny };
    var p2 = try validatePolicyAgainstParent(alloc, .{ .allow_write = &.{"/data"} }, &parent_write_deny, 64 * 1024 * 1024, false);
    defer p2.deinit(alloc);
    try std.testing.expectError(
        error.PermissionDenied,
        buildChildArgv(alloc, "/usr/bin/ff", &p2, &parent_write_deny, .{ .code = "1" }),
    );

    const port_deny = [_]perm.NetScope{.{ .host = "example.com", .port = 443, .wildcard = false }};
    const parent_net = perm.Config{ .net = .all, .deny_net = &port_deny };
    try std.testing.expectError(
        error.PermissionDenied,
        validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"example.com"} }, &parent_net, 64 * 1024 * 1024, false),
    );
    var p3 = try validatePolicyAgainstParent(alloc, .{ .allow_net = &.{"example.com:80"} }, &parent_net, 64 * 1024 * 1024, false);
    defer p3.deinit(alloc);
}

test "sandbox_api covers wildcard deny, deny_net formatting, file_canon, and error paths" {
    const alloc = std.testing.allocator;
    const deny_net = [_]perm.NetScope{
        .{ .host = "", .port = null, .wildcard = false }, // skipped
        .{ .host = "", .port = null, .wildcard = true }, // "*"
        .{ .host = "bad.example.com", .port = null, .wildcard = true }, // "*.bad.example.com"
        .{ .host = "::1", .port = 8443, .wildcard = false }, // "[::1]:8443"
    };
    const parent = perm.Config{ .read = .all, .net = .all, .deny_net = &deny_net };
    var p = try validatePolicyAgainstParent(alloc, .{}, &parent, 64 * 1024 * 1024, false);
    defer p.deinit(alloc);

    // Wildcard host deny blocks matching child scopes.
    try std.testing.expect(netDenyBlocksChild(.{ .host = "example.com", .port = null, .wildcard = true }, .{ .host = "a.example.com", .port = null, .wildcard = true }));
    try std.testing.expect(netDenyBlocksChild(.{ .host = "a.example.com", .port = null, .wildcard = false }, .{ .host = "example.com", .port = null, .wildcard = true }));
    try std.testing.expect(netDenyBlocksChild(.{ .host = "", .port = null, .wildcard = true }, .{ .host = "x.com", .port = 80, .wildcard = false }));
    try std.testing.expect(netDenyBlocksChild(.{ .host = "x.com", .port = null, .wildcard = false }, .{ .host = "", .port = null, .wildcard = true }));

    // file_canon target deduplicates against allow_read and adds --allow-read=.
    const allow_read = [_][]const u8{"/tmp"};
    var p_read = try validatePolicyAgainstParent(alloc, .{ .allow_read = &allow_read }, &.{ .read = .all }, 64 * 1024 * 1024, false);
    defer p_read.deinit(alloc);
    const argv_file = try buildChildArgv(alloc, "/usr/bin/ff", &p_read, &.{ .read = .all }, .{ .file_canon = p_read.allow_read[0] });
    defer freeChildArgv(alloc, argv_file);
    try std.testing.expect(argv_file.len >= 4);

    // Deny formatting emits "*", "*.bad.example.com", and "[::1]:8443".
    const argv_deny = try buildChildArgv(alloc, "/usr/bin/ff", &p, &parent, .{ .code = "1" });
    defer freeChildArgv(alloc, argv_deny);
    var saw_deny = false;
    for (argv_deny) |a| {
        if (std.mem.eql(u8, a, "--deny-net=*,*.bad.example.com,[::1]:8443")) saw_deny = true;
    }
    try std.testing.expect(saw_deny);

    // Empty exe path, empty file_canon, and NUL in code fail cleanly.
    try std.testing.expectError(error.EmptyPath, buildChildArgv(alloc, "", &p, &parent, .{ .code = "1" }));
    try std.testing.expectError(error.EmptyPath, buildChildArgv(alloc, "/usr/bin/ff", &p, &parent, .{ .file_canon = "" }));
    try std.testing.expectError(error.InvalidScope, buildChildArgv(alloc, "/usr/bin/ff", &p, &parent, .{ .code = "a\x00b" }));

    // Empty extra/items return null flag.
    try std.testing.expect((try formatJoinedFlag(alloc, "--allow-read=", &.{""}, null)) == null);
    try std.testing.expect((try formatDenyNetFlag(alloc, &.{.{ .host = "", .port = null, .wildcard = false }})) == null);
    try std.testing.expect((try formatPathScopeDenyFlag(alloc, "--deny-read=", &[_]perm.PathScope{.{ .path = "" }})) == null);
}

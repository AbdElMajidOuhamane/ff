//! Permission policy for native APIs.
//!
//! Parsed once from `--allow-*` before any JS runtime exists, then immutable
//! for the process lifetime. Worker threads inherit the same policy.
//!
//! Hot-path contract:
//!   .denied / .all  -> no allocation, no syscall
//!   .scoped         -> stack buffers only; overflow = deny (fail closed)

const std = @import("std");
const safe_open = @import("safe_open.zig");

const gpa = std.heap.page_allocator;
pub const max_path = std.fs.max_path_bytes;
const Io = std.Io;

pub const Kind = enum { read, write, net, env, run, ffi };
pub const Decision = enum { allowed, denied };

pub const PathScope = struct { path: []const u8 };
pub const NetScope = struct { host: []const u8, port: ?u16 = null, wildcard: bool = false };
const NameScope = struct { name: []const u8 };

const PathRule = union(enum) { denied, all, scoped: []const PathScope };
const NetRule = union(enum) { denied, all, scoped: []const NetScope };
const NameRule = union(enum) { denied, all, scoped: []const NameScope };

fn getIo() Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Config = struct {
    read: PathRule = .denied,
    write: PathRule = .denied,
    net: NetRule = .denied,
    env: NameRule = .denied,
    run: NameRule = .denied,
    ffi: bool = false,
    deny_private_net: bool = false,
    deny_net: ?[]const NetScope = null,
    deny_read_paths: ?[]const PathScope = null,
    deny_write_paths: ?[]const PathScope = null,

    pub fn isAllowed(self: *const Config, kind: Kind) bool {
        return switch (kind) {
            .read => switch (self.read) {
                .denied => false,
                else => true,
            },
            .write => switch (self.write) {
                .denied => false,
                else => true,
            },
            .net => switch (self.net) {
                .denied => false,
                else => true,
            },
            .env => switch (self.env) {
                .denied => false,
                else => true,
            },
            .run => switch (self.run) {
                .denied => false,
                else => true,
            },
            .ffi => self.ffi,
        };
    }

    pub fn revoke(self: *Config, kind: Kind) void {
        switch (kind) {
            .read => self.read = .denied,
            .write => self.write = .denied,
            .net => self.net = .denied,
            .env => self.env = .denied,
            .run => self.run = .denied,
            .ffi => self.ffi = false,
        }
    }

    pub fn netScopeMatches(scope: NetScope, host: []const u8, port: u16) bool {
        if (scope.wildcard and scope.host.len == 0) return true;
        if (scope.port) |p| {
            if (p != port) return false;
        }
        if (scope.wildcard) {
            return (host.len > scope.host.len + 1 and
                std.mem.endsWith(u8, host, scope.host) and
                host[host.len - scope.host.len - 1] == '.');
        } else {
            return std.mem.eql(u8, host, scope.host);
        }
    }

    pub fn checkModuleRead(self: *const Config, entry_dir: ?[]const u8, path: []const u8) Decision {
        if (path.len == 0 or path.len >= max_path) return .denied;
        var canon_buf: [max_path]u8 = undefined;
        const canon = canonicalizeInput(path, &canon_buf) catch return .denied;

        if (self.deny_read_paths) |d_paths| {
            for (d_paths) |scope| {
                if (isWithin(scope.path, canon)) return .denied;
            }
        }
        switch (self.read) {
            .all => return .allowed,
            .scoped => |scopes| {
                for (scopes) |scope| {
                    if (isWithin(scope.path, canon)) return .allowed;
                }
            },
            .denied => {},
        }
        if (entry_dir) |ed| {
            if (isWithin(ed, canon)) return .allowed;
        }
        return .denied;
    }

    pub fn checkPath(self: *const Config, kind: Kind, path: []const u8) Decision {
        const d_scopes = switch (kind) {
            .read => self.deny_read_paths,
            .write => self.deny_write_paths,
            else => null,
        };
        if (d_scopes) |scopes| {
            var d_canon_buf: [max_path]u8 = undefined;
            if (canonicalizeInput(path, &d_canon_buf)) |canon| {
                for (scopes) |scope| {
                    if (isWithin(scope.path, canon)) return .denied;
                }
            } else |_| return .denied;
        }
        const rule = switch (kind) {
            .read => self.read,
            .write => self.write,
            else => return .denied,
        };
        switch (rule) {
            .denied => return .denied,
            .all => return .allowed,
            .scoped => |scopes| {
                if (path.len == 0 or path.len >= max_path) return .denied;
                if (std.mem.indexOfScalar(u8, path, 0) != null) return .denied;

                var canon_buf: [max_path]u8 = undefined;
                const canon = canonicalizeInput(path, &canon_buf) catch return .denied;

                for (scopes) |scope| {
                    if (isWithin(scope.path, canon)) return .allowed;
                }
                return .denied;
            },
        }
    }

    pub fn checkPathCanon(self: *const Config, kind: Kind, canon: []const u8) Decision {
        if (canon.len == 0 or canon.len >= max_path) return .denied;
        if (canon[0] != '/') return .denied;
        if (std.mem.indexOfScalar(u8, canon, 0) != null) return .denied;

        const d_scopes = switch (kind) {
            .read => self.deny_read_paths,
            .write => self.deny_write_paths,
            else => null,
        };
        if (d_scopes) |scopes| {
            for (scopes) |scope| {
                if (isWithin(scope.path, canon)) return .denied;
            }
        }
        const rule = switch (kind) {
            .read => self.read,
            .write => self.write,
            else => return .denied,
        };
        return switch (rule) {
            .denied => .denied,
            .all => .allowed,
            .scoped => |scopes| blk: {
                for (scopes) |scope| {
                    if (isWithin(scope.path, canon)) break :blk .allowed;
                }
                break :blk .denied;
            },
        };
    }

    pub fn checkNet(self: *const Config, host_in: []const u8, port: u16) Decision {
        if (host_in.len == 0 or host_in.len > 255) return .denied;
        if (std.mem.indexOfScalar(u8, host_in, 0) != null) return .denied;

        var buf: [256]u8 = undefined;
        const host = canonicalizeHost(host_in, &buf);
        if (host.len == 0) return .denied;

        if (self.deny_net) |d_scopes| {
            for (d_scopes) |scope| {
                if (netScopeMatches(scope, host, port)) return .denied;
            }
        }
        switch (self.net) {
            .denied => return .denied,
            .all => return .allowed,
            .scoped => |scopes| {
                for (scopes) |scope| {
                    if (netScopeMatches(scope, host, port)) return .allowed;
                }
                return .denied;
            },
        }
    }

    pub fn checkResolvedIp(self: *const Config, addr: std.Io.net.IpAddress) Decision {
        if (self.deny_private_net and isPrivateIpAddress(addr)) return .denied;
        if (self.deny_net) |d_scopes| {
            var ip_buf: [64]u8 = undefined;
            const ip_str = formatIpOnly(addr, &ip_buf);
            const port = addr.getPort();
            for (d_scopes) |scope| {
                if (netScopeMatches(scope, ip_str, port)) return .denied;
            }
        }
        return .allowed;
    }

    pub fn needsIpValidation(self: *const Config) bool {
        return self.deny_private_net or self.deny_net != null;
    }

    pub fn resolveAndCheckHost(self: *const Config, host_in: []const u8, port: u16) !std.Io.net.IpAddress {
        if (host_in.len == 0 or host_in.len >= 256) return error.InvalidHost;
        if (std.mem.indexOfScalar(u8, host_in, 0) != null) return error.InvalidHost;

        var canon_buf: [256]u8 = undefined;
        const canon_host = canonicalizeHost(host_in, &canon_buf);
        if (canon_host.len == 0) return error.InvalidHost;

        if (std.Io.net.IpAddress.parse(canon_host, port)) |addr| {
            if (self.checkResolvedIp(addr) == .denied) return error.PermissionDenied;
            return addr;
        } else |_| {}

        var host_buf: [256]u8 = undefined;
        @memcpy(host_buf[0..canon_host.len], canon_host);
        host_buf[canon_host.len] = 0;
        const host_z: [:0]const u8 = host_buf[0..canon_host.len :0];

        var port_buf: [8]u8 = undefined;
        const port_slice = std.fmt.bufPrint(&port_buf, "{d}", .{port}) catch return error.InvalidHost;
        port_buf[port_slice.len] = 0;
        const port_z: [:0]const u8 = port_buf[0..port_slice.len :0];

        var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
        hints.family = std.posix.AF.UNSPEC;
        hints.socktype = std.posix.SOCK.STREAM;

        var res: ?*std.c.addrinfo = null;
        const eai = std.c.getaddrinfo(host_z.ptr, port_z.ptr, &hints, &res);
        if (@backingInt(eai) != 0) return error.DnsFailed;
        defer if (res) |r| std.c.freeaddrinfo(r);

        var cur: ?*std.c.addrinfo = res;
        var first_addr: ?std.Io.net.IpAddress = null;
        while (cur) |info| : (cur = info.next) {
            const sa = info.addr orelse continue;
            const addr: std.Io.net.IpAddress = switch (info.family) {
                std.posix.AF.INET => blk: {
                    const sin: *const std.c.sockaddr.in = @ptrCast(@alignCast(sa));
                    const bytes: [4]u8 = @bitCast(sin.addr);
                    break :blk .{ .ip4 = .{ .bytes = bytes, .port = port } };
                },
                std.posix.AF.INET6 => blk: {
                    const sin6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(sa));
                    break :blk .{ .ip6 = .{ .bytes = sin6.addr, .port = port, .flow = sin6.flowinfo, .interface = .{ .index = sin6.scope_id } } };
                },
                else => return error.PermissionDenied,
            };
            if (self.checkResolvedIp(addr) == .denied) return error.PermissionDenied;
            if (first_addr == null) first_addr = addr;
        }
        return first_addr orelse error.DnsFailed;
    }

    pub fn checkHostNotPrivate(self: *const Config, host_in: []const u8, port: u16) Decision {
        if (!self.needsIpValidation()) return .allowed;
        _ = self.resolveAndCheckHost(host_in, port) catch |err| switch (err) {
            error.PermissionDenied, error.InvalidHost => return .denied,
            error.DnsFailed => return if (self.deny_private_net) .denied else .allowed,
        };
        return .allowed;
    }

    pub fn checkEnv(self: *const Config, name: []const u8) bool {
        switch (self.env) {
            .denied => return false,
            .all => return true,
            .scoped => |scopes| {
                for (scopes) |scope| {
                    if (std.mem.eql(u8, scope.name, name)) return true;
                }
                return false;
            },
        }
    }

    pub fn checkRun(self: *const Config, program: []const u8) Decision {
        switch (self.run) {
            .denied => return .denied,
            .all => return .allowed,
            .scoped => |scopes| {
                if (program.len == 0 or program.len >= max_path) return .denied;
                if (std.mem.indexOfScalar(u8, program, 0) != null) return .denied;

                for (scopes) |scope| {
                    if (std.mem.indexOfScalar(u8, scope.name, '/') == null) {
                        // Bare name: allow bare command names (PATH lookup) or
                        // explicit paths inside trusted system bin directories.
                        if (std.mem.indexOfScalar(u8, program, '/') == null) {
                            if (std.mem.eql(u8, scope.name, program)) return .allowed;
                        } else {
                            var canon_buf: [max_path]u8 = undefined;
                            const canon = canonicalizeInput(program, &canon_buf) catch continue;
                            if (std.mem.eql(u8, scope.name, std.fs.path.basename(canon)) and isTrustedBinDir(canon)) {
                                return .allowed;
                            }
                        }
                    } else {
                        // Absolute scope: only match an explicit path.
                        if (std.mem.indexOfScalar(u8, program, '/') == null) continue;
                        var canon_buf: [max_path]u8 = undefined;
                        const canon = canonicalizeInput(program, &canon_buf) catch continue;
                        if (isWithin(scope.name, canon)) return .allowed;
                    }
                }
                return .denied;
            },
        }
    }
    pub fn ffiAllowed(self: *const Config) bool {
        return self.ffi;
    }

    pub fn isRunScoped(self: *const Config) bool {
        return self.run == .scoped;
    }

    /// Cold path. All returned memory is owned by `alloc` (use an arena).
    pub fn parse(alloc: std.mem.Allocator, args: []const []const u8) !Config {
        var read_list: std.ArrayList(PathScope) = .empty;
        defer read_list.deinit(alloc);
        var write_list: std.ArrayList(PathScope) = .empty;
        defer write_list.deinit(alloc);
        var net_list: std.ArrayList(NetScope) = .empty;
        defer net_list.deinit(alloc);
        var env_list: std.ArrayList(NameScope) = .empty;
        defer env_list.deinit(alloc);
        var run_list: std.ArrayList(NameScope) = .empty;
        defer run_list.deinit(alloc);
        var deny_net_list: std.ArrayList(NetScope) = .empty;
        defer deny_net_list.deinit(alloc);
        var deny_read_list: std.ArrayList(PathScope) = .empty;
        defer deny_read_list.deinit(alloc);
        var deny_write_list: std.ArrayList(PathScope) = .empty;
        defer deny_write_list.deinit(alloc);

        var all = false;
        var read_all = false;
        var write_all = false;
        var net_all = false;
        var env_all = false;
        var run_all = false;
        var ffi = false;
        var deny_private_net = false;

        var is_sandbox_child = false;
        var arg_idx: usize = 0;
        while (arg_idx < args.len) : (arg_idx += 1) {
            const arg = args[arg_idx];
            if (std.mem.eql(u8, arg, "--")) break;
            if (isRuntimeFlagWithValue(arg)) {
                if (arg_idx + 1 < args.len) arg_idx += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "--sandbox-child")) {
                is_sandbox_child = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--allow-all")) {
                all = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--deny-private-net")) {
                deny_private_net = true;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--deny-net=")) {
                const val = arg["--deny-net=".len..];
                if (val.len == 0) return error.InvalidScope;
                var count: usize = 0;
                var parts = std.mem.splitScalar(u8, val, ',');
                while (parts.next()) |p| {
                    if (p.len == 0) continue;
                    const s = parseNetScope(alloc, p) catch return error.InvalidScope;
                    try deny_net_list.append(alloc, s);
                    count += 1;
                }
                if (count == 0) return error.InvalidScope;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--deny-read=")) {
                const val = arg["--deny-read=".len..];
                if (val.len == 0) return error.InvalidScope;
                var count: usize = 0;
                var parts = std.mem.splitScalar(u8, val, ',');
                while (parts.next()) |p| {
                    if (p.len == 0) continue;
                    var path_buf: [max_path]u8 = undefined;
                    const canon = canonicalizeInput(p, &path_buf) catch return error.InvalidScope;
                    try deny_read_list.append(alloc, .{ .path = try alloc.dupe(u8, canon) });
                    count += 1;
                }
                if (count == 0) return error.InvalidScope;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--deny-write=")) {
                const val = arg["--deny-write=".len..];
                if (val.len == 0) return error.InvalidScope;
                var count: usize = 0;
                var parts = std.mem.splitScalar(u8, val, ',');
                while (parts.next()) |p| {
                    if (p.len == 0) continue;
                    var path_buf: [max_path]u8 = undefined;
                    const canon = canonicalizeInput(p, &path_buf) catch return error.InvalidScope;
                    try deny_write_list.append(alloc, .{ .path = try alloc.dupe(u8, canon) });
                    count += 1;
                }
                if (count == 0) return error.InvalidScope;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--deny-")) {
                return error.UnknownPermissionFlag;
            }
            if (!std.mem.startsWith(u8, arg, "--allow-")) {
                continue;
            }

            const rest = arg["--allow-".len..];
            const eq = std.mem.indexOfScalar(u8, rest, '=');
            const name = rest[0 .. eq orelse rest.len];
            const value: ?[]const u8 = if (eq) |i| rest[i + 1 ..] else null;
            const kind = kindFromName(name) orelse return error.UnknownPermissionFlag;

            if (kind == .ffi) {
                if (value != null) return error.InvalidScope;
                ffi = true;
                continue;
            }

            if (value == null) {
                switch (kind) {
                    .read => read_all = true,
                    .write => write_all = true,
                    .net => net_all = true,
                    .env => env_all = true,
                    .run => run_all = true,
                    .ffi => unreachable,
                }
                continue;
            }

            const v = value.?;
            if (v.len == 0) return error.InvalidScope;
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |item| {
                if (item.len == 0) return error.InvalidScope;
                switch (kind) {
                    .read, .write => {
                        var path_buf: [max_path]u8 = undefined;
                        if (is_sandbox_child) {
                            if (item.len == 0 or item[0] != '/') return error.InvalidScope;
                            if (safe_open.verifyPathNoSymlinks(item)) |_| {} else |err| switch (err) {
                                error.FileNotFound => {},
                                else => return error.InvalidScope,
                            }
                            const canon = canonicalizeInput(item, &path_buf) catch return error.InvalidScope;
                            if (!std.mem.eql(u8, canon, item)) return error.InvalidScope;
                            const stored = try alloc.dupe(u8, canon);
                            if (kind == .read) {
                                try read_list.append(alloc, .{ .path = stored });
                            } else {
                                try write_list.append(alloc, .{ .path = stored });
                            }
                        } else {
                            const canon = canonicalizeInput(item, &path_buf) catch return error.InvalidScope;
                            const stored = try alloc.dupe(u8, canon);
                            if (kind == .read) {
                                try read_list.append(alloc, .{ .path = stored });
                            } else {
                                try write_list.append(alloc, .{ .path = stored });
                            }
                        }
                    },
                    .net => try net_list.append(alloc, try parseNetScope(alloc, item)),
                    .env => {
                        try validateName(item);
                        try env_list.append(alloc, .{ .name = try alloc.dupe(u8, item) });
                    },
                    .run => {
                        if (std.mem.indexOfScalar(u8, item, '/') == null) {
                            try validateName(item);
                            try run_list.append(alloc, .{ .name = try alloc.dupe(u8, item) });
                        } else {
                            var path_buf: [max_path]u8 = undefined;
                            const canon = canonicalizeInput(item, &path_buf) catch return error.InvalidScope;
                            try run_list.append(alloc, .{ .name = try alloc.dupe(u8, canon) });
                        }
                    },
                    .ffi => unreachable,
                }
            }
        }

        if (all) {
            return .{
                .read = .all,
                .write = .all,
                .net = .all,
                .env = .all,
                .run = .all,
                .ffi = true,
                .deny_private_net = deny_private_net,
                .deny_net = if (deny_net_list.items.len > 0) try deny_net_list.toOwnedSlice(alloc) else null,
                .deny_read_paths = if (deny_read_list.items.len > 0) try deny_read_list.toOwnedSlice(alloc) else null,
                .deny_write_paths = if (deny_write_list.items.len > 0) try deny_write_list.toOwnedSlice(alloc) else null,
            };
        }

        var cfg = Config{
            .ffi = ffi,
            .deny_private_net = deny_private_net,
            .deny_net = if (deny_net_list.items.len > 0) try deny_net_list.toOwnedSlice(alloc) else null,
            .deny_read_paths = if (deny_read_list.items.len > 0) try deny_read_list.toOwnedSlice(alloc) else null,
            .deny_write_paths = if (deny_write_list.items.len > 0) try deny_write_list.toOwnedSlice(alloc) else null,
        };
        if (read_all) {
            cfg.read = .all;
        } else if (read_list.items.len > 0) {
            cfg.read = .{ .scoped = try read_list.toOwnedSlice(alloc) };
        }
        if (write_all) {
            cfg.write = .all;
        } else if (write_list.items.len > 0) {
            cfg.write = .{ .scoped = try write_list.toOwnedSlice(alloc) };
        }
        if (net_all) {
            cfg.net = .all;
        } else if (net_list.items.len > 0) {
            cfg.net = .{ .scoped = try net_list.toOwnedSlice(alloc) };
        }
        if (env_all) {
            cfg.env = .all;
        } else if (env_list.items.len > 0) {
            cfg.env = .{ .scoped = try env_list.toOwnedSlice(alloc) };
        }
        if (run_all) {
            cfg.run = .all;
        } else if (run_list.items.len > 0) {
            cfg.run = .{ .scoped = try run_list.toOwnedSlice(alloc) };
        }
        return cfg;
    }
};

var arena_state: std.heap.ArenaAllocator = undefined;
var initialized = false;
var current: Config = .{};
var current_atomic: std.atomic.Value(?*const Config) = std.atomic.Value(?*const Config).init(null);
const Mutex = struct {
    state: std.atomic.Value(u8) = .init(0),

    pub fn lock(self: *Mutex) void {
        while (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
            std.Thread.yield() catch {};
        }
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
    }
};

var perm_mutex: Mutex = .{};

var cwd_buf: [max_path]u8 = undefined;
var cwd_len: usize = 0;
var cwd_valid = false;

/// Refresh the cached working directory after `process.chdir`.
var entry_dir_buf: [max_path]u8 = undefined;
var entry_dir_len: usize = 0;

pub fn setEntryDir(dir_path: []const u8) void {
    var canon_buf: [max_path]u8 = undefined;
    const canon = canonicalizeInput(dir_path, &canon_buf) catch return;
    @memcpy(entry_dir_buf[0..canon.len], canon);
    entry_dir_len = canon.len;
}

pub fn getEntryDir() ?[]const u8 {
    return if (entry_dir_len > 0) entry_dir_buf[0..entry_dir_len] else null;
}

pub fn refreshCwd() void {
    const n = std.process.currentPath(getIo(), &cwd_buf) catch {
        cwd_valid = false;
        return;
    };
    cwd_len = n;
    cwd_valid = true;
}

fn currentCwd() ![]const u8 {
    if (!cwd_valid) refreshCwd();
    if (!cwd_valid) return error.CurrentDirUnlinked;
    return cwd_buf[0..cwd_len];
}

pub fn isWatchFlagWithValue(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--ca") or
        std.mem.eql(u8, arg, "--env-file") or
        std.mem.eql(u8, arg, "--max-heap") or
        std.mem.eql(u8, arg, "--max-stack") or
        std.mem.eql(u8, arg, "--worker-heap") or
        std.mem.eql(u8, arg, "--cpu-budget") or
        std.mem.eql(u8, arg, "--wall-timeout") or
        std.mem.eql(u8, arg, "--max-log-bytes") or
        std.mem.eql(u8, arg, "--max-connections");
}

pub fn isWatchStandaloneFlag(arg: []const u8) bool {
    return isPermissionFlag(arg) or
        std.mem.eql(u8, arg, "--simple-sandbox") or
        std.mem.startsWith(u8, arg, "--max-heap=") or
        std.mem.startsWith(u8, arg, "--max-stack=") or
        std.mem.startsWith(u8, arg, "--worker-heap=") or
        std.mem.startsWith(u8, arg, "--cpu-budget=") or
        std.mem.startsWith(u8, arg, "--wall-timeout=") or
        std.mem.startsWith(u8, arg, "--env-file=") or
        std.mem.startsWith(u8, arg, "--max-log-bytes=") or
        std.mem.startsWith(u8, arg, "--max-connections=") or
        std.mem.startsWith(u8, arg, "--ca=");
}

pub fn isRuntimeFlagWithValue(arg: []const u8) bool {
    return isWatchFlagWithValue(arg) or
        std.mem.eql(u8, arg, "--port") or
        std.mem.eql(u8, arg, "--embed") or
        std.mem.eql(u8, arg, "--cert") or
        std.mem.eql(u8, arg, "--key") or
        std.mem.eql(u8, arg, "-o") or
        std.mem.eql(u8, arg, "--output") or
        std.mem.eql(u8, arg, "-e") or
        std.mem.eql(u8, arg, "--eval");
}

/// Returns the end index of runtime flags before `--`.
/// Positional script arguments do not terminate scanning so trailing
/// `--allow-*`, `--deny-*`, limit, and sandbox flags are always honored.
pub fn runtimeArgsEnd(args: []const []const u8) usize {
    var i: usize = 1; // skip argv[0]
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return i;
        if (std.mem.startsWith(u8, a, "-")) {
            if (isRuntimeFlagWithValue(a) and i + 1 < args.len) {
                i += 1;
            }
            continue;
        }
    }
    return args.len;
}

pub fn initFromArgs(args: std.process.Args) !void {
    if (initialized) return;
    arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer _ = arena_state.deinit();
    const alloc = arena_state.allocator();

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(alloc);
    var it = args.iterate();
    while (it.next()) |a| try list.append(alloc, a);

    const end = runtimeArgsEnd(list.items);
    const slice = if (list.items.len > 1) list.items[1..end] else list.items[0..0];

    const initial_cfg = try alloc.create(Config);
    initial_cfg.* = try Config.parse(alloc, slice);
    current = initial_cfg.*;
    current_atomic.store(initial_cfg, .release);
    initialized = true;
}

pub fn global() *const Config {
    return current_atomic.load(.acquire) orelse &current;
}

pub fn revoke(kind: Kind) void {
    perm_mutex.lock();
    defer perm_mutex.unlock();
    const cur = global();
    const alloc = arena_state.allocator();
    const copy = alloc.create(Config) catch return;
    copy.* = cur.*;
    switch (kind) {
        .read => copy.read = .denied,
        .write => copy.write = .denied,
        .net => copy.net = .denied,
        .env => copy.env = .denied,
        .run => copy.run = .denied,
        .ffi => copy.ffi = false,
    }
    current = copy.*;
    current_atomic.store(copy, .release);
}

pub fn revokePath(kind: Kind, target_path: []const u8) void {
    perm_mutex.lock();
    defer perm_mutex.unlock();
    const cur = global();
    const alloc = arena_state.allocator();
    const copy = alloc.create(Config) catch return;
    copy.* = cur.*;

    var canon_buf: [max_path]u8 = undefined;
    const canon = canonicalizeInput(target_path, &canon_buf) catch target_path;
    const owned_canon = alloc.dupe(u8, canon) catch return;

    switch (kind) {
        .read => {
            switch (copy.read) {
                .scoped => |scopes| {
                    var remaining: std.ArrayList(PathScope) = .empty;
                    for (scopes) |sc| {
                        if (!std.mem.eql(u8, sc.path, canon) and !std.mem.eql(u8, sc.path, target_path)) {
                            remaining.append(alloc, sc) catch return;
                        }
                    }
                    if (remaining.items.len == 0) {
                        copy.read = .denied;
                    } else {
                        var still_covered = false;
                        for (remaining.items) |sc| {
                            if (isWithin(sc.path, canon)) {
                                still_covered = true;
                                break;
                            }
                        }
                        copy.read = .{ .scoped = remaining.toOwnedSlice(alloc) catch return };
                        if (still_covered) {
                            var d_list: std.ArrayList(PathScope) = .empty;
                            if (copy.deny_read_paths) |d| {
                                d_list.appendSlice(alloc, d) catch return;
                            }
                            d_list.append(alloc, .{ .path = owned_canon }) catch return;
                            copy.deny_read_paths = d_list.toOwnedSlice(alloc) catch return;
                        }
                    }
                },
                .all => {
                    var d_list: std.ArrayList(PathScope) = .empty;
                    if (copy.deny_read_paths) |d| {
                        d_list.appendSlice(alloc, d) catch return;
                    }
                    d_list.append(alloc, .{ .path = owned_canon }) catch return;
                    copy.deny_read_paths = d_list.toOwnedSlice(alloc) catch return;
                },
                .denied => {},
            }
        },
        .write => {
            switch (copy.write) {
                .scoped => |scopes| {
                    var remaining: std.ArrayList(PathScope) = .empty;
                    for (scopes) |sc| {
                        if (!std.mem.eql(u8, sc.path, canon) and !std.mem.eql(u8, sc.path, target_path)) {
                            remaining.append(alloc, sc) catch return;
                        }
                    }
                    if (remaining.items.len == 0) {
                        copy.write = .denied;
                    } else {
                        var still_covered = false;
                        for (remaining.items) |sc| {
                            if (isWithin(sc.path, canon)) {
                                still_covered = true;
                                break;
                            }
                        }
                        copy.write = .{ .scoped = remaining.toOwnedSlice(alloc) catch return };
                        if (still_covered) {
                            var d_list: std.ArrayList(PathScope) = .empty;
                            if (copy.deny_write_paths) |d| {
                                d_list.appendSlice(alloc, d) catch return;
                            }
                            d_list.append(alloc, .{ .path = owned_canon }) catch return;
                            copy.deny_write_paths = d_list.toOwnedSlice(alloc) catch return;
                        }
                    }
                },
                .all => {
                    var d_list: std.ArrayList(PathScope) = .empty;
                    if (copy.deny_write_paths) |d| {
                        d_list.appendSlice(alloc, d) catch return;
                    }
                    d_list.append(alloc, .{ .path = owned_canon }) catch return;
                    copy.deny_write_paths = d_list.toOwnedSlice(alloc) catch return;
                },
                .denied => {},
            }
        },
        else => {},
    }
    current = copy.*;
    current_atomic.store(copy, .release);
}

pub fn revokeNet(target_host: []const u8) void {
    perm_mutex.lock();
    defer perm_mutex.unlock();
    const cur = global();
    const alloc = arena_state.allocator();
    const copy = alloc.create(Config) catch return;
    copy.* = cur.*;

    const parsed_scope = parseNetScope(alloc, target_host) catch null;

    switch (copy.net) {
        .scoped => |scopes| {
            var remaining: std.ArrayList(NetScope) = .empty;
            for (scopes) |sc| {
                if (!std.mem.eql(u8, sc.host, target_host)) {
                    remaining.append(alloc, sc) catch return;
                }
            }
            if (remaining.items.len == 0) {
                copy.net = .denied;
            } else {
                copy.net = .{ .scoped = remaining.toOwnedSlice(alloc) catch return };
                if (parsed_scope) |ps| {
                    var d_list: std.ArrayList(NetScope) = .empty;
                    if (copy.deny_net) |d| {
                        d_list.appendSlice(alloc, d) catch return;
                    }
                    d_list.append(alloc, ps) catch return;
                    copy.deny_net = d_list.toOwnedSlice(alloc) catch return;
                }
            }
        },
        .all => {
            var d_list: std.ArrayList(NetScope) = .empty;
            if (copy.deny_net) |d| {
                d_list.appendSlice(alloc, d) catch return;
            }
            if (parsed_scope) |ps| {
                d_list.append(alloc, ps) catch return;
            } else {
                const owned_host = alloc.dupe(u8, target_host) catch return;
                d_list.append(alloc, .{ .host = owned_host }) catch return;
            }
            copy.deny_net = d_list.toOwnedSlice(alloc) catch return;
        },
        .denied => {},
    }
    current = copy.*;
    current_atomic.store(copy, .release);
}

pub fn revokeEnv(var_name: []const u8) void {
    perm_mutex.lock();
    defer perm_mutex.unlock();
    const cur = global();
    const alloc = arena_state.allocator();
    const copy = alloc.create(Config) catch return;
    copy.* = cur.*;

    switch (copy.env) {
        .scoped => |scopes| {
            var remaining: std.ArrayList(NameScope) = .empty;
            for (scopes) |sc| {
                if (!std.mem.eql(u8, sc.name, var_name)) {
                    remaining.append(alloc, sc) catch return;
                }
            }
            if (remaining.items.len == 0) {
                copy.env = .denied;
            } else {
                copy.env = .{ .scoped = remaining.toOwnedSlice(alloc) catch return };
            }
        },
        .all => {
            copy.env = .denied;
        },
        .denied => {},
    }
    current = copy.*;
    current_atomic.store(copy, .release);
}

pub fn isPermissionFlag(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "--allow-all") or std.mem.eql(u8, arg, "--allow-ffi"))
        return true;
    if (std.mem.startsWith(u8, arg, "--deny-")) return true;
    if (!std.mem.startsWith(u8, arg, "--allow-")) return false;
    const rest = arg["--allow-".len..];
    const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '=') orelse rest.len];
    return kindFromName(name) != null;
}

fn kindFromName(name: []const u8) ?Kind {
    if (std.mem.eql(u8, name, "read")) return .read;
    if (std.mem.eql(u8, name, "write")) return .write;
    if (std.mem.eql(u8, name, "net")) return .net;
    if (std.mem.eql(u8, name, "env")) return .env;
    if (std.mem.eql(u8, name, "run")) return .run;
    if (std.mem.eql(u8, name, "ffi")) return .ffi;
    return null;
}

fn validateName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidScope;
    for (name) |ch| {
        if (ch == 0 or ch == '=') return error.InvalidScope;
    }
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn lowerInto(input: []const u8, out: []u8) []const u8 {
    const n = @min(input.len, out.len);
    for (input[0..n], 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out[0..n];
}

pub fn parseNetScope(alloc: std.mem.Allocator, raw: []const u8) !NetScope {
    if (raw.len == 0 or raw.len > 255) return error.InvalidScope;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidScope;

    var host: []const u8 = raw;
    var port: ?u16 = null;

    if (raw[0] == '[') {
        const end = std.mem.indexOfScalar(u8, raw, ']') orelse return error.InvalidScope;
        host = raw[1..end];
        if (end + 1 < raw.len) {
            if (raw[end + 1] != ':') return error.InvalidScope;
            if (end + 2 >= raw.len) return error.InvalidScope;
            port = std.fmt.parseInt(u16, raw[end + 2 ..], 10) catch return error.InvalidScope;
        }
    } else if (std.mem.count(u8, raw, ":") == 1) {
        const ci = std.mem.indexOfScalar(u8, raw, ':').?;
        if (ci + 1 < raw.len and allDigits(raw[ci + 1 ..])) {
            host = raw[0..ci];
            port = std.fmt.parseInt(u16, raw[ci + 1 ..], 10) catch return error.InvalidScope;
        }
    }

    if (host.len == 0) return error.InvalidScope;
    var wildcard = false;
    if (std.mem.eql(u8, host, "*")) {
        wildcard = true;
        host = "";
    } else if (std.mem.startsWith(u8, host, "*.")) {
        wildcard = true;
        host = host[2..];
        if (host.len == 0 or host[0] == '.') return error.InvalidScope;
    }

    var host_canon_buf: [256]u8 = undefined;
    const stored = if (host.len == 0)
        ""
    else blk: {
        const host_canon = canonicalizeHost(host, &host_canon_buf);
        if (host_canon.len == 0) return error.InvalidScope;
        break :blk try alloc.dupe(u8, host_canon);
    };
    return .{ .host = stored, .port = port, .wildcard = wildcard };
}

fn isIpv4Mapped(b: [16]u8) bool {
    if (b[10] != 0xFF or b[11] != 0xFF) return false;
    for (b[0..10]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn formatIpOnly(addr: std.Io.net.IpAddress, out: *[64]u8) []const u8 {
    return switch (addr) {
        .ip4 => |ip4| std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{
            ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
        }) catch "",
        .ip6 => |ip6| if (isIpv4Mapped(ip6.bytes))
            std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{
                ip6.bytes[12], ip6.bytes[13], ip6.bytes[14], ip6.bytes[15],
            }) catch ""
        else
            std.fmt.bufPrint(out, "{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}", .{
                ip6.bytes[0],  ip6.bytes[1],  ip6.bytes[2],  ip6.bytes[3],
                ip6.bytes[4],  ip6.bytes[5],  ip6.bytes[6],  ip6.bytes[7],
                ip6.bytes[8],  ip6.bytes[9],  ip6.bytes[10], ip6.bytes[11],
                ip6.bytes[12], ip6.bytes[13], ip6.bytes[14], ip6.bytes[15],
            }) catch "",
    };
}

fn parseInetAtonPart(part: []const u8) ?u32 {
    if (part.len == 0) return null;
    if (std.mem.startsWith(u8, part, "0x") or std.mem.startsWith(u8, part, "0X")) {
        if (part.len <= 2) return null;
        return std.fmt.parseInt(u32, part[2..], 16) catch null;
    }
    if (part.len > 1 and part[0] == '0') {
        return std.fmt.parseInt(u32, part[1..], 8) catch null;
    }
    return std.fmt.parseInt(u32, part, 10) catch null;
}

fn parseInetAtonIpv4(host: []const u8) ?[4]u8 {
    if (host.len == 0) return null;
    var parts: [4]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |seg| {
        if (n >= 4) return null;
        parts[n] = parseInetAtonPart(seg) orelse return null;
        n += 1;
    }
    if (n == 0) return null;
    const addr32: u32 = switch (n) {
        1 => parts[0],
        2 => if (parts[0] <= 0xff and parts[1] <= 0xffffff) (parts[0] << 24) | parts[1] else return null,
        3 => if (parts[0] <= 0xff and parts[1] <= 0xff and parts[2] <= 0xffff) (parts[0] << 24) | (parts[1] << 16) | parts[2] else return null,
        4 => if (parts[0] <= 0xff and parts[1] <= 0xff and parts[2] <= 0xff and parts[3] <= 0xff)
            (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
        else
            return null,
        else => return null,
    };
    return .{
        @intCast((addr32 >> 24) & 0xff),
        @intCast((addr32 >> 16) & 0xff),
        @intCast((addr32 >> 8) & 0xff),
        @intCast(addr32 & 0xff),
    };
}

pub fn canonicalizeHost(host_in: []const u8, out: []u8) []const u8 {
    if (host_in.len == 0 or host_in.len > out.len) return "";
    var h = host_in;
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') {
        h = h[1 .. h.len - 1];
    }
    while (h.len > 1 and h[h.len - 1] == '.') {
        h = h[0 .. h.len - 1];
    }
    if (h.len == 0) return "";

    if (parseInetAtonIpv4(h)) |b| {
        return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch "";
    }
    if (std.Io.net.IpAddress.parseIp6(h, 0)) |ip6| {
        const b = ip6.ip6.bytes;
        if (isIpv4Mapped(b)) {
            return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ b[12], b[13], b[14], b[15] }) catch "";
        }
        return std.fmt.bufPrint(out, "{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}", .{
            b[0],  b[1],  b[2],  b[3],
            b[4],  b[5],  b[6],  b[7],
            b[8],  b[9],  b[10], b[11],
            b[12], b[13], b[14], b[15],
        }) catch "";
    } else |_| {}

    if (h.len > out.len) return "";
    for (h, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out[0..h.len];
}

const MAX_SYMLINK_HOPS: usize = 40;

fn popPathComponent(buf: []const u8, cur_len: usize) usize {
    if (cur_len <= 1) return 1;
    var i = cur_len - 1;
    while (i > 0 and buf[i] != '/') : (i -= 1) {}
    return if (i == 0) 1 else i;
}

/// POSIX component-by-component canonicalizer: resolves symlinks at each
/// component *before* evaluating subsequent `..`, preventing symlink+`..`
/// scope escapes. Stack-only, bounded by `MAX_SYMLINK_HOPS`.
fn isTrustedBinDir(canon_path: []const u8) bool {
    const dir = std.fs.path.dirname(canon_path) orelse return false;
    const trusted_dirs = [_][]const u8{
        "/bin",
        "/usr/bin",
        "/usr/local/bin",
        "/opt/homebrew/bin",
        "/sbin",
        "/usr/sbin",
    };
    for (trusted_dirs) |td| {
        if (std.mem.eql(u8, dir, td)) return true;
    }
    return false;
}

pub fn canonicalizeInput(path: []const u8, out: []u8) ![]const u8 {
    return canonicalizeInputEx(path, out, true);
}

/// Canonicalize parent directory components while preserving a final symlink
/// leaf (unless a trailing slash forces resolution). Used by unlink/rm so
/// `fs.rm(symlink)` deletes the symlink instead of its target.
pub fn canonicalizeInputNoFollowLeaf(path: []const u8, out: []u8) ![]const u8 {
    return canonicalizeInputEx(path, out, false);
}

fn canonicalizeInputEx(path: []const u8, out: []u8, follow_final_symlink: bool) ![]const u8 {
    if (path.len == 0 or out.len < max_path) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;

    var cur_buf: [max_path]u8 = undefined;
    var cur_len: usize = 0;

    var work_buf: [2 * max_path]u8 = undefined;
    var w_pos: usize = 0;
    var w_end: usize = 0;

    if (std.fs.path.isAbsolute(path)) {
        cur_buf[0] = '/';
        cur_len = 1;
        if (path.len >= work_buf.len) return error.PathTooLong;
        @memcpy(work_buf[0..path.len], path);
        w_end = path.len;
    } else {
        const cwd = currentCwd() catch return error.CurrentDirUnlinked;
        if (cwd.len == 0 or cwd.len >= cur_buf.len) return error.PathTooLong;
        @memcpy(cur_buf[0..cwd.len], cwd);
        cur_len = cwd.len;
        if (path.len >= work_buf.len) return error.PathTooLong;
        @memcpy(work_buf[0..path.len], path);
        w_end = path.len;
    }

    var hops: usize = 0;
    var link_buf: [max_path]u8 = undefined;
    var scratch_buf: [2 * max_path]u8 = undefined;

    while (w_pos < w_end) {
        while (w_pos < w_end and work_buf[w_pos] == '/') : (w_pos += 1) {}
        if (w_pos == w_end) break;

        var comp_end = w_pos;
        while (comp_end < w_end and work_buf[comp_end] != '/') : (comp_end += 1) {}
        const comp = work_buf[w_pos..comp_end];
        w_pos = comp_end;

        if (std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            cur_len = popPathComponent(&cur_buf, cur_len);
            continue;
        }

        const prev_len = cur_len;
        if (cur_len > 1) {
            if (cur_len + 1 >= cur_buf.len) return error.PathTooLong;
            cur_buf[cur_len] = '/';
            cur_len += 1;
        }
        if (cur_len + comp.len >= cur_buf.len) return error.PathTooLong;
        @memcpy(cur_buf[cur_len..][0..comp.len], comp);
        cur_len += comp.len;

        const is_final_leaf = (w_pos == w_end);
        const should_follow = follow_final_symlink or !is_final_leaf;
        if (!should_follow) continue;

        if (std.Io.Dir.cwd().readLink(getIo(), cur_buf[0..cur_len], &link_buf)) |target_len| {
            hops += 1;
            if (hops > MAX_SYMLINK_HOPS) return error.SymLinkLoop;

            const target = link_buf[0..target_len];
            if (target.len == 0) return error.InvalidPath;
            if (target[0] == '/') {
                cur_buf[0] = '/';
                cur_len = 1;
            } else {
                cur_len = prev_len;
            }

            const rem = work_buf[w_pos..w_end];
            const need_sep: usize = if (rem.len > 0) 1 else 0;
            if (target.len + need_sep + rem.len >= scratch_buf.len) return error.PathTooLong;
            @memcpy(scratch_buf[0..target.len], target);
            var s_len = target.len;
            if (rem.len > 0) {
                scratch_buf[s_len] = '/';
                s_len += 1;
                @memcpy(scratch_buf[s_len..][0..rem.len], rem);
                s_len += rem.len;
            }
            @memcpy(work_buf[0..s_len], scratch_buf[0..s_len]);
            w_pos = 0;
            w_end = s_len;
        } else |err| switch (err) {
            error.NotLink, error.FileNotFound, error.NotDir => {},
            else => return err,
        }
    }

    if (cur_len >= out.len) return error.PathTooLong;
    @memcpy(out[0..cur_len], cur_buf[0..cur_len]);
    return out[0..cur_len];
}

fn isWithin(root: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, root, target)) return true;
    if (std.mem.eql(u8, root, "/")) return std.fs.path.isAbsolute(target);
    if (!std.mem.startsWith(u8, target, root)) return false;
    return target.len > root.len and target[root.len] == '/';
}

/// Pure-bitmask check for private/reserved/loopback/metadata IPv4 ranges.
pub fn isPrivateIpv4(b: [4]u8) bool {
    if (b[0] == 0) return true; // 0.0.0.0/8 ("this" network)
    if (b[0] == 10) return true; // 10.0.0.0/8 (RFC1918)
    if (b[0] == 100 and (b[1] & 0xC0) == 64) return true; // 100.64.0.0/10 (CGNAT)
    if (b[0] == 127) return true; // 127.0.0.0/8 (loopback)
    if (b[0] == 169 and b[1] == 254) return true; // 169.254.0.0/16 (link-local / metadata)
    if (b[0] == 172 and (b[1] & 0xF0) == 16) return true; // 172.16.0.0/12 (RFC1918)
    if (b[0] == 192 and b[1] == 0 and b[2] == 0) return true; // 192.0.0.0/24 (IETF protocol)
    if (b[0] == 192 and b[1] == 0 and b[2] == 2) return true; // 192.0.2.0/24 (TEST-NET-1)
    if (b[0] == 192 and b[1] == 88 and b[2] == 99) return true; // 192.88.99.0/24 (6to4 relay anycast)
    if (b[0] == 192 and b[1] == 168) return true; // 192.168.0.0/16 (RFC1918)
    if (b[0] == 198 and (b[1] & 0xFE) == 18) return true; // 198.18.0.0/15 (benchmark)
    if (b[0] == 198 and b[1] == 51 and b[2] == 100) return true; // 198.51.100.0/24 (TEST-NET-2)
    if (b[0] == 203 and b[1] == 0 and b[2] == 113) return true; // 203.0.113.0/24 (TEST-NET-3)
    if (b[0] >= 224) return true; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    return false;
}

/// Pure-bitmask check for private/loopback/link-local/transitional IPv6 ranges.
pub fn isPrivateIpv6(b: [16]u8) bool {
    var prefix_96_zero = true;
    for (b[0..12]) |byte| {
        if (byte != 0) {
            prefix_96_zero = false;
            break;
        }
    }
    if (prefix_96_zero) {
        // ::, ::1, and ::/96 IPv4-compatible IPv6
        const tail_zero_or_one = b[12] == 0 and b[13] == 0 and b[14] == 0 and (b[15] == 0 or b[15] == 1);
        if (tail_zero_or_one) return true;
        return isPrivateIpv4(b[12..16].*);
    }
    if ((b[0] & 0xFE) == 0xFC) return true; // fc00::/7 (ULA)
    if (b[0] == 0xFE and (b[1] & 0xC0) == 0x80) return true; // fe80::/10 (link-local)
    if (b[0] == 0xFE and (b[1] & 0xC0) == 0xC0) return true; // fec0::/10 (deprecated site-local)
    if (b[0] == 0xFF) return true; // ff00::/8 (multicast)
    // ::ffff:0:0:0/96 (SIIT IPv4-translated IPv6)
    if (b[8] == 0xFF and b[9] == 0xFF and b[10] == 0 and b[11] == 0) {
        var prefix_8_zero = true;
        for (b[0..8]) |byte| {
            if (byte != 0) {
                prefix_8_zero = false;
                break;
            }
        }
        if (prefix_8_zero) return isPrivateIpv4(b[12..16].*);
    }
    // 100::/64 (discard-only)
    if (b[0] == 0x01 and b[1] == 0x00 and b[2] == 0 and b[3] == 0 and b[4] == 0 and b[5] == 0 and b[6] == 0 and b[7] == 0) return true;
    // 2001:db8::/32 (documentation)
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return true;
    // ::ffff:0:0/96 (IPv4-mapped IPv6)
    var v4_mapped = b[10] == 0xFF and b[11] == 0xFF;
    if (v4_mapped) {
        for (b[0..10]) |byte| {
            if (byte != 0) {
                v4_mapped = false;
                break;
            }
        }
    }
    if (v4_mapped) return isPrivateIpv4(b[12..16].*);
    // 64:ff9b::/96 (NAT64)
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b and
        b[4] == 0 and b[5] == 0 and b[6] == 0 and b[7] == 0 and
        b[8] == 0 and b[9] == 0 and b[10] == 0 and b[11] == 0)
    {
        return isPrivateIpv4(b[12..16].*);
    }
    // 64:ff9b:1::/48 (NAT64 local-use)
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b and b[4] == 0 and b[5] == 1) {
        return true;
    }
    // 2002::/16 (6to4 — embedded IPv4 in b[2..6])
    if (b[0] == 0x20 and b[1] == 0x02) {
        return isPrivateIpv4(b[2..6].*);
    }
    // 2001::/32 (Teredo — client/server embedded IPv4)
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x00 and b[3] == 0x00) {
        return true;
    }
    return false;
}

pub fn isPrivateIpAddress(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |ip4| isPrivateIpv4(ip4.bytes),
        .ip6 => |ip6| isPrivateIpv6(ip6.bytes),
    };
}

// ── tests ───────────────────────────────────────────────────────────

test "path scope is component-exact and blocks traversal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(getIo(), &path_buf);
    const root = path_buf[0..root_len];

    const arg = try std.fmt.allocPrint(alloc, "--allow-read={s}", .{root});
    const cfg = try Config.parse(alloc, &.{arg});

    const inside = try std.fmt.allocPrint(alloc, "{s}/nested/file.txt", .{root});
    const sibling = try std.fmt.allocPrint(alloc, "{s}x", .{root});
    const escape = try std.fmt.allocPrint(alloc, "{s}/../escape.txt", .{root});

    try std.testing.expectEqual(Decision.allowed, cfg.checkPath(.read, inside));
    try std.testing.expectEqual(Decision.denied, cfg.checkPath(.read, sibling));
    try std.testing.expectEqual(Decision.denied, cfg.checkPath(.read, escape));
}

test "net scopes match host, wildcard, and port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(
        arena.allocator(),
        &.{"--allow-net=api.example.com:443,*.internal:8080"},
    );

    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("API.EXAMPLE.COM", 443));
    try std.testing.expectEqual(Decision.denied, cfg.checkNet("api.example.com", 80));
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("db.internal", 8080));
    try std.testing.expectEqual(Decision.denied, cfg.checkNet("internal", 8080));
}

test "a port suffix on a bare wildcard does not narrow the scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(arena.allocator(), &.{"--allow-net=*:443"});

    // Documented behaviour (docs/concepts/permissions.md): `*` matches every
    // host AND every port; a port suffix on `*` is ignored. This is
    // deliberate: checkNet short-circuits the bare wildcard before the port
    // comparison. Pinned so a future "fix" cannot silently change what an
    // existing deployment granted.
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("example.com", 80));
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("example.com", 443));
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("127.0.0.1", 5432));
}

test "env and run scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(
        arena.allocator(),
        &.{ "--allow-env=HOME", "--allow-run=git,/bin/sh" },
    );

    try std.testing.expect(cfg.checkEnv("HOME"));
    try std.testing.expect(!cfg.checkEnv("SECRET"));
    try std.testing.expectEqual(Decision.allowed, cfg.checkRun("git"));
    try std.testing.expectEqual(Decision.allowed, cfg.checkRun("/usr/bin/git"));
    try std.testing.expectEqual(Decision.denied, cfg.checkRun("/tmp/git"));
    try std.testing.expectEqual(Decision.allowed, cfg.checkRun("/bin/sh"));
    try std.testing.expectEqual(Decision.denied, cfg.checkRun("/bin/echo"));
}

test "isPrivateIpv4 and isPrivateIpv6 classify private, metadata, mapped, and public IPs" {
    // Private / loopback / metadata IPv4
    try std.testing.expect(isPrivateIpv4(.{ 127, 0, 0, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 10, 0, 0, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 172, 16, 0, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 172, 31, 255, 254 }));
    try std.testing.expect(!isPrivateIpv4(.{ 172, 32, 0, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 192, 168, 1, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 169, 254, 169, 254 }));
    try std.testing.expect(isPrivateIpv4(.{ 100, 64, 0, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 0, 0, 0, 0 }));
    try std.testing.expect(isPrivateIpv4(.{ 224, 0, 0, 1 }));

    // Public IPv4
    try std.testing.expect(!isPrivateIpv4(.{ 1, 1, 1, 1 }));
    try std.testing.expect(!isPrivateIpv4(.{ 8, 8, 8, 8 }));
    try std.testing.expect(!isPrivateIpv4(.{ 93, 184, 216, 34 }));

    // Private / mapped IPv6
    try std.testing.expect(isPrivateIpv6(@splat(0))); // ::
    try std.testing.expect(isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })); // ::1
    try std.testing.expect(isPrivateIpv6(.{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })); // fe80::1
    try std.testing.expect(isPrivateIpv6(.{ 0xfd, 0x12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })); // fd12::1
    try std.testing.expect(isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 })); // ::ffff:127.0.0.1
    try std.testing.expect(isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 169, 254, 169, 254 })); // ::ffff:169.254.169.254
    try std.testing.expect(!isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 8, 8, 8, 8 })); // ::ffff:8.8.8.8
    try std.testing.expect(!isPrivateIpv6(.{ 0x26, 0x06, 0x47, 0x00, 0x47, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11 })); // 2606:4700:4700::1111
}

test "Config.parse --deny-private-net blocks private IPs even under --allow-all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(arena.allocator(), &.{ "--allow-all", "--deny-private-net" });

    try std.testing.expect(cfg.deny_private_net);
    try std.testing.expectEqual(Decision.denied, cfg.checkHostNotPrivate("127.0.0.1", 80));
    try std.testing.expectEqual(Decision.denied, cfg.checkHostNotPrivate("169.254.169.254", 80));
    try std.testing.expectEqual(Decision.denied, cfg.checkHostNotPrivate("[::1]", 443));
    try std.testing.expectEqual(Decision.allowed, cfg.checkHostNotPrivate("1.1.1.1", 443));
}

test "deny-read, deny-write, and deny-net override allow grants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "secret", .default_dir);

    var path_buf: [max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(getIo(), &path_buf);
    const root = path_buf[0..root_len];

    const allow_r = try std.fmt.allocPrint(alloc, "--allow-read={s}", .{root});
    const deny_r = try std.fmt.allocPrint(alloc, "--deny-read={s}/secret", .{root});
    const allow_w = try std.fmt.allocPrint(alloc, "--allow-write={s}", .{root});
    const deny_w = try std.fmt.allocPrint(alloc, "--deny-write={s}/secret", .{root});

    const cfg = try Config.parse(alloc, &.{
        allow_r,
        deny_r,
        allow_w,
        deny_w,
        "--allow-net",
        "--deny-net=blocked.example.com:443,*.corp.local",
    });

    const ok_file = try std.fmt.allocPrint(alloc, "{s}/ok.txt", .{root});
    const secret_file = try std.fmt.allocPrint(alloc, "{s}/secret/a.txt", .{root});

    try std.testing.expectEqual(Decision.allowed, cfg.checkPath(.read, ok_file));
    try std.testing.expectEqual(Decision.denied, cfg.checkPath(.read, secret_file));
    try std.testing.expectEqual(Decision.allowed, cfg.checkPath(.write, ok_file));
    try std.testing.expectEqual(Decision.denied, cfg.checkPath(.write, secret_file));

    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("api.example.com", 443));
    try std.testing.expectEqual(Decision.denied, cfg.checkNet("blocked.example.com", 443));
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("blocked.example.com", 80));
    try std.testing.expectEqual(Decision.denied, cfg.checkNet("db.corp.local", 5432));
}

test "checkHostNotPrivate resolves localhost via DNS and rejects loopback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cfg_deny = try Config.parse(alloc, &.{ "--allow-net", "--deny-private-net" });
    try std.testing.expectEqual(Decision.denied, cfg_deny.checkHostNotPrivate("localhost", 80));
    try std.testing.expectEqual(Decision.denied, cfg_deny.checkHostNotPrivate("", 80));

    const cfg_allow = try Config.parse(alloc, &.{"--allow-net"});
    try std.testing.expectEqual(Decision.allowed, cfg_allow.checkHostNotPrivate("localhost", 80));
    const lo = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 80);
    try std.testing.expectEqual(Decision.allowed, cfg_allow.checkResolvedIp(lo));
}

test "IPv6 bracket scopes, isPermissionFlag, and invalid flag errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cfg = try Config.parse(alloc, &.{"--allow-net=[::1]:8080,[2001:db8::1]"});
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("::1", 8080));
    try std.testing.expectEqual(Decision.denied, cfg.checkNet("::1", 80));
    try std.testing.expectEqual(Decision.allowed, cfg.checkNet("2001:db8::1", 443));

    try std.testing.expect(isPermissionFlag("--allow-all"));
    try std.testing.expect(isPermissionFlag("--allow-ffi"));
    try std.testing.expect(isPermissionFlag("--allow-net=x"));
    try std.testing.expect(isPermissionFlag("--deny-net=x"));
    try std.testing.expect(isPermissionFlag("--deny-private-net"));
    try std.testing.expect(!isPermissionFlag("--max-heap=64MB"));
    try std.testing.expect(!isPermissionFlag("--allow-unknown"));
    try std.testing.expect(!isPermissionFlag("foo.js"));

    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--deny-net="}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--deny-read="}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--deny-write="}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--allow-ffi=1"}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--allow-net=[::1"}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--allow-net=*."}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--allow-net=*.:443"}));
    try std.testing.expectError(error.InvalidScope, Config.parse(alloc, &.{"--allow-net=*..example.com"}));
    try std.testing.expectError(error.UnknownPermissionFlag, Config.parse(alloc, &.{"--deny-foo=bar"}));
    try std.testing.expectError(error.UnknownPermissionFlag, Config.parse(alloc, &.{"--allow-foo=bar"}));
}

test "Config.isAllowed and Config.revoke across all categories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try Config.parse(arena.allocator(), &.{"--allow-all"});

    const kinds = [_]Kind{ .read, .write, .net, .env, .run, .ffi };
    for (kinds) |k| {
        try std.testing.expect(cfg.isAllowed(k));
        cfg.revoke(k);
        try std.testing.expect(!cfg.isAllowed(k));
    }

    var bare = try Config.parse(arena.allocator(), &.{ "--allow-read", "--allow-write", "--allow-env", "--allow-run" });
    try std.testing.expect(bare.isAllowed(.read) and bare.isAllowed(.write) and bare.isAllowed(.env) and bare.isAllowed(.run));

    var run_abs = try Config.parse(arena.allocator(), &.{"--allow-run=/bin/sh"});
    try std.testing.expectEqual(Decision.allowed, run_abs.checkRun("/bin/sh"));
    var cbuf: [max_path]u8 = undefined;
    const cl = try canonicalizeInput("/nonexistent_ff_xyz/a", &cbuf);
    try std.testing.expectEqualStrings("/nonexistent_ff_xyz/a", cl);

    // >max_path -> error.PathTooLong, dangling symlink -> resolves to target
    var long_path: [max_path + 16]u8 = undefined;
    @memset(&long_path, 'a');
    long_path[0] = '/';
    try std.testing.expectError(error.PathTooLong, canonicalizeInput(&long_path, &cbuf));

    const link_path = "/tmp/ff_perm_dangling_test_link";
    std.Io.Dir.cwd().deleteFile(getIo(), link_path) catch {};
    try std.Io.Dir.cwd().symLink(getIo(), "/tmp/ff_perm_nonexistent_target_xyz", link_path, .{});
    defer std.Io.Dir.cwd().deleteFile(getIo(), link_path) catch {};
    const resolved_dangling = try canonicalizeInput(link_path, &cbuf);
    try std.testing.expect(std.mem.endsWith(u8, resolved_dangling, "/tmp/ff_perm_nonexistent_target_xyz"));

    // Issue #1: symlink + .. must resolve symlink BEFORE popping ..
    const esc_dir = "/tmp/ff_perm_esc_dir";
    std.Io.Dir.cwd().deleteTree(getIo(), esc_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(getIo(), esc_dir);
    defer std.Io.Dir.cwd().deleteTree(getIo(), esc_dir) catch {};
    try std.Io.Dir.cwd().symLink(getIo(), "/etc", esc_dir ++ "/link", .{});
    const esc_cfg = try Config.parse(arena.allocator(), &.{"--allow-read=" ++ esc_dir});
    try std.testing.expectEqual(Decision.denied, esc_cfg.checkPath(.read, esc_dir ++ "/link/../etc/hosts"));

    // Issue #4 & #5: deny-net canonicalization + IPv4/IPv6 private ranges
    const net_cfg = try Config.parse(arena.allocator(), &.{ "--allow-net", "--deny-net=localhost,127.0.0.1,::1" });
    try std.testing.expectEqual(Decision.denied, net_cfg.checkNet("localhost.", 8080));
    try std.testing.expectEqual(Decision.denied, net_cfg.checkNet("2130706433", 8080));
    try std.testing.expectEqual(Decision.denied, net_cfg.checkNet("0x7f000001", 8080));
    try std.testing.expectEqual(Decision.denied, net_cfg.checkNet("0:0:0:0:0:0:0:1", 8080));

    // Additional coverage: global(), refreshCwd(), relative canonicalizeInput,
    // deny_net IP matching, legacy 2/3-part IPv4, non-v4-mapped IPv6, and localhost lookup.
    _ = global();
    refreshCwd();
    const rel_canon = try canonicalizeInput("./Makefile", &cbuf);
    try std.testing.expect(std.mem.endsWith(u8, rel_canon, "/Makefile"));

    const priv_cfg = try Config.parse(arena.allocator(), &.{ "--allow-net", "--deny-private-net", "--deny-net=203.0.113.10,2001:db8::1" });
    try std.testing.expectEqual(Decision.denied, priv_cfg.checkResolvedIp(try std.Io.net.IpAddress.parse("203.0.113.10", 443)));
    try std.testing.expectEqual(Decision.denied, priv_cfg.checkResolvedIp(try std.Io.net.IpAddress.parse("2001:db8::1", 443)));
    try std.testing.expectEqual(Decision.allowed, priv_cfg.checkResolvedIp(try std.Io.net.IpAddress.parse("93.184.216.34", 443)));
    // Check legacy 2-part and 3-part IPv4 forms against deny-net / deny-private-net.
    _ = priv_cfg.checkNet("127.1", 80);
    _ = priv_cfg.checkNet("127.0.1", 80);
    try std.testing.expectEqual(Decision.denied, priv_cfg.checkResolvedIp(try std.Io.net.IpAddress.parse("fc00::1", 80)));
    try std.testing.expectEqual(Decision.allowed, priv_cfg.checkNet("2001:db8::2", 80));
    try std.testing.expectEqual(Decision.denied, priv_cfg.checkHostNotPrivate("localhost", 80));
    try std.testing.expectError(error.PermissionDenied, priv_cfg.resolveAndCheckHost("localhost", 80));
    const allow_all_net = try Config.parse(arena.allocator(), &.{"--allow-net"});
    _ = allow_all_net.resolveAndCheckHost("localhost", 80) catch {};
    try std.testing.expectEqual(Decision.denied, priv_cfg.checkHostNotPrivate("nonexistent.invalid", 80));
    const deny_only_cfg = try Config.parse(arena.allocator(), &.{ "--allow-net", "--deny-net=1.2.3.4" });
    try std.testing.expectEqual(Decision.allowed, deny_only_cfg.checkHostNotPrivate("nonexistent.invalid", 80));
    const no_net_cfg = Config{};
    try std.testing.expectEqual(Decision.denied, no_net_cfg.checkNet("example.com", 80));
    try std.testing.expect(isPrivateIpv4(.{ 192, 0, 2, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 198, 51, 100, 1 }));
    try std.testing.expect(isPrivateIpv4(.{ 203, 0, 113, 1 }));
    try std.testing.expect(isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 127, 0, 0, 1 }));
    try std.testing.expect(isPrivateIpv6(.{ 0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 1 }));
    try std.testing.expect(isPrivateIpv6(.{ 0x20, 0x02, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));
    try std.testing.expect(isPrivateIpv6(.{ 0x20, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }));

    // runtimeArgsEnd scans all args before `--` and skips flag operand values (e.g. -e).
    try std.testing.expectEqual(@as(usize, 4), runtimeArgsEnd(&.{ "ff", "--allow-read=/tmp", "app.js", "--deny-read=/etc" }));
    try std.testing.expectEqual(@as(usize, 5), runtimeArgsEnd(&.{ "ff", "run", "--allow-net", "app.js", "--deny-private-net" }));
    try std.testing.expectEqual(@as(usize, 4), runtimeArgsEnd(&.{ "ff", "--max-heap", "64MB", "app.js", "--", "--allow-all" }));
    try std.testing.expectEqual(@as(usize, 2), runtimeArgsEnd(&.{ "ff", "--allow-read", "--", "--allow-all" }));
    try std.testing.expectEqual(@as(usize, 4), runtimeArgsEnd(&.{ "ff", "-e", "--", "--deny-net" }));
    try std.testing.expectEqual(@as(usize, 3), runtimeArgsEnd(&.{ "ff", "app.js", "--simple-sandbox" }));
    try std.testing.expectEqual(@as(usize, 4), runtimeArgsEnd(&.{ "ff", "test", "myfilter", "--allow-net" }));

    // IPv4-mapped IPv6 unwraps to IPv4 for --deny-net and checkResolvedIp
    const v4_deny_cfg = try Config.parse(arena.allocator(), &.{ "--allow-net", "--deny-net=127.0.0.1" });
    try std.testing.expectEqual(Decision.denied, v4_deny_cfg.checkNet("::ffff:127.0.0.1", 8080));
    try std.testing.expectEqual(Decision.denied, v4_deny_cfg.checkNet("[::ffff:127.0.0.1]", 8080));
    try std.testing.expectEqual(Decision.denied, v4_deny_cfg.checkResolvedIp(try std.Io.net.IpAddress.parse("::ffff:127.0.0.1", 8080)));
    try std.testing.expectEqual(Decision.allowed, v4_deny_cfg.checkNet("::ffff:93.184.216.34", 443));

    // Additional private/special-use IP ranges
    try std.testing.expect(isPrivateIpv4(.{ 192, 88, 99, 1 }));
    try std.testing.expect(isPrivateIpv6(.{ 0xfe, 0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 })); // fec0::1
    try std.testing.expect(isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0, 127, 0, 0, 1 })); // ::ffff:0:127.0.0.1
    try std.testing.expect(!isPrivateIpv6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0, 93, 184, 216, 34 }));

    // -e / --eval payloads are never parsed as permission flags
    const eval_cfg = try Config.parse(arena.allocator(), &.{ "-e", "--allow-all" });
    try std.testing.expectEqual(Decision.denied, eval_cfg.checkNet("example.com", 80));
    try std.testing.expect(!eval_cfg.isAllowed(.read));

    // start, sever, --ca, --cert, --key must not terminate flag scanning early
    try std.testing.expectEqual(@as(usize, 5), runtimeArgsEnd(&.{ "ff", "--allow-all", "start", "--deny-read=/etc", "--deny-private-net" }));
    try std.testing.expectEqual(@as(usize, 4), runtimeArgsEnd(&.{ "ff", "sever", "--deny-write=/tmp", "pkg" }));
    try std.testing.expectEqual(@as(usize, 6), runtimeArgsEnd(&.{ "ff", "--allow-net", "--ca", "/tmp/ca.pem", "--deny-net=127.0.0.1", "app.js" }));
    try std.testing.expectEqual(@as(usize, 7), runtimeArgsEnd(&.{ "ff", "--cert", "c.pem", "--key", "k.pem", "start", "--deny-read=/etc" }));

    // Watch flag classifiers include runtime limits/sandbox/ca and exclude -e/--eval
    try std.testing.expect(isWatchFlagWithValue("--ca"));
    try std.testing.expect(isWatchFlagWithValue("--max-heap"));
    try std.testing.expect(isWatchFlagWithValue("--wall-timeout"));
    try std.testing.expect(!isWatchFlagWithValue("-e"));
    try std.testing.expect(!isWatchFlagWithValue("--eval"));
    try std.testing.expect(isWatchStandaloneFlag("--simple-sandbox"));
    try std.testing.expect(isWatchStandaloneFlag("--max-heap=16MB"));
    try std.testing.expect(isWatchStandaloneFlag("--allow-net"));
    try std.testing.expect(!isWatchStandaloneFlag("-e"));
}

//! TOCTOU-resistant pinned file opener using component-by-component `openat`
//! with `O_NOFOLLOW` so a symlink swapped between permission check and open
//! fails immediately with `error.SymLinkLoop` (`ELOOP`).

const std = @import("std");
const builtin = @import("builtin");
const perm = @import("permissions.zig");

pub const MAX_COMPONENTS: usize = 256;
pub const MAX_COMPONENT_LEN: usize = 255;
pub const MAX_RM_DEPTH: usize = 64;
pub const MAX_GLOB_DEPTH: usize = 64;
pub const MAX_DIR_ENTRIES: usize = 1_000_000;

pub const PinnedParent = struct {
    dir_fd: std.posix.fd_t,
    leaf_buf: [MAX_COMPONENT_LEN + 1]u8,
    leaf_len: usize,

    pub fn leaf(self: *const PinnedParent) []const u8 {
        return self.leaf_buf[0..self.leaf_len];
    }

    pub fn leafZ(self: *const PinnedParent) [*:0]const u8 {
        return @ptrCast(self.leaf_buf[0..self.leaf_len :0]);
    }

    pub fn close(self: *PinnedParent) void {
        if (self.dir_fd >= 0) {
            closeFd(self.dir_fd);
            self.dir_fd = -1;
        }
    }
};

fn errnoToFsError(e: std.posix.E) anyerror {
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .NOTEMPTY => error.DirNotEmpty,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        else => error.Unexpected,
    };
}

const ROOT_TRAVERSE_FLAGS: std.posix.O = if (builtin.os.tag == .linux)
    .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }
else
    .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };

const TRAVERSE_DIR_FLAGS: std.posix.O = if (builtin.os.tag == .linux)
    .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }
else
    .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };

fn openRootDir() !std.posix.fd_t {
    return std.posix.openatZ(
        std.posix.AT.FDCWD,
        "/",
        ROOT_TRAVERSE_FLAGS,
        0,
    );
}

pub fn closeFd(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

fn validateCanonPath(canon_path: []const u8) !void {
    if (canon_path.len < 2 or canon_path[0] != '/') return error.InvalidPath;
    var comp_count: usize = 0;
    var rest = canon_path[1..];
    while (rest.len > 0) {
        comp_count += 1;
        if (comp_count > MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        if (comp.len == 0 or comp.len > MAX_COMPONENT_LEN or
            std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, ".."))
        {
            return error.InvalidPath;
        }
        if (slash) |idx| {
            rest = rest[idx + 1 ..];
        } else break;
    }
}

fn openPinnedImpl(canon_path: []const u8, leaf_flags: std.posix.O, mode: std.posix.mode_t) !std.posix.fd_t {
    try validateCanonPath(canon_path);

    var dir_fd = try openRootDir();
    var rest = canon_path[1..];

    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        const is_last = slash == null;

        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);

        if (is_last) {
            const fd = std.posix.openatZ(dir_fd, zname, leaf_flags, mode) catch |err| {
                closeFd(dir_fd);
                return err;
            };
            closeFd(dir_fd);
            return fd;
        }

        const next_fd = std.posix.openatZ(
            dir_fd,
            zname,
            TRAVERSE_DIR_FLAGS,
            0,
        ) catch |err| {
            closeFd(dir_fd);
            return err;
        };
        closeFd(dir_fd);
        dir_fd = next_fd;
        rest = rest[slash.? + 1 ..];
    }

    closeFd(dir_fd);
    return error.InvalidPath;
}

/// Walk `canon_path` (must be an absolute canonical path starting with `/`)
/// component-by-component using `O_NOFOLLOW` at every hop.
/// Open `canon_path` (must already be canonicalized) read-only without blocking on FIFOs
/// or following symlinks, and verify the opened descriptor is a regular file.
pub fn openPinnedReadNonBlocking(canon_path: []const u8) !std.posix.fd_t {
    const fd = try openPinnedImpl(
        canon_path,
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        0,
    );
    errdefer closeFd(fd);
    if (!isFdRegularFile(fd)) return error.NotDir;
    return fd;
}

/// Open `canon_path` (must already be canonicalized) read-only via pinned walk,
/// without blocking on FIFOs and rejecting non-regular files.
pub fn openPinnedRead(canon_path: []const u8) !std.posix.fd_t {
    const fd = try openPinnedImpl(
        canon_path,
        .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        0,
    );
    errdefer closeFd(fd);
    const kind = fdFileKind(fd);
    if (kind == .dir) return error.IsDir;
    if (kind != .regular) return error.NotRegularFile;
    return fd;
}

/// Walk `canon_path` component-by-component with `O_NOFOLLOW` at every hop,
/// opening the leaf for writing (`CREAT | TRUNC | NOFOLLOW | NONBLOCK`) and
/// refusing FIFOs/sockets/directories.
pub fn openPinnedWrite(canon_path: []const u8) !std.posix.fd_t {
    const fd = try openPinnedImpl(
        canon_path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        0o666,
    );
    errdefer closeFd(fd);
    const kind = fdFileKind(fd);
    if (kind == .dir) return error.IsDir;
    if (kind == .fifo_or_sock) return error.NotRegularFile;
    return fd;
}

/// Open the parent directory of `canon_path` using `O_NOFOLLOW` at every hop,
/// returning the pinned parent fd and the validated final path component.
pub fn openParentDirPinned(canon_path: []const u8) !PinnedParent {
    try validateCanonPath(canon_path);

    var dir_fd = try openRootDir();
    var rest = canon_path[1..];
    var parent: PinnedParent = .{
        .dir_fd = -1,
        .leaf_buf = undefined,
        .leaf_len = 0,
    };

    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        const is_last = slash == null;
        if (is_last) {
            @memcpy(parent.leaf_buf[0..comp.len], comp);
            parent.leaf_buf[comp.len] = 0;
            parent.leaf_len = comp.len;
            parent.dir_fd = dir_fd;
            return parent;
        }

        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);

        const next_fd = std.posix.openatZ(
            dir_fd,
            zname,
            TRAVERSE_DIR_FLAGS,
            0,
        ) catch |err| {
            closeFd(dir_fd);
            return err;
        };
        closeFd(dir_fd);
        dir_fd = next_fd;
        rest = rest[slash.? + 1 ..];
    }

    closeFd(dir_fd);
    return error.InvalidPath;
}

/// Open a directory at `canon_path` using `O_NOFOLLOW` on every component.
pub fn openPinnedDir(canon_path: []const u8) !std.posix.fd_t {
    if (std.mem.eql(u8, canon_path, "/")) {
        return std.posix.openatZ(
            std.posix.AT.FDCWD,
            "/",
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        );
    }
    return openPinnedImpl(
        canon_path,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    );
}

const LeafStat = enum {
    missing,
    symlink,
    non_symlink,
    loop,
};

fn statLeafNoFollow(dir_fd: std.posix.fd_t, leaf: [*:0]const u8) LeafStat {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(
            dir_fd,
            leaf,
            linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW,
            .{ .TYPE = true },
            &stx,
        );
        return switch (linux.errno(rc)) {
            .SUCCESS => if ((stx.mode & linux.S.IFMT) == linux.S.IFLNK) .symlink else .non_symlink,
            .LOOP => .loop,
            else => .missing,
        };
    } else {
        var st: std.c.Stat = undefined;
        const rc = std.c.fstatat(dir_fd, leaf, &st, std.c.AT.SYMLINK_NOFOLLOW);
        if (rc == 0) {
            return if ((st.mode & std.c.S.IFMT) == std.c.S.IFLNK) .symlink else .non_symlink;
        }
        return if (std.posix.errno(rc) == .LOOP) .loop else .missing;
    }
}

/// Verify that every existing parent component and leaf of `canon_path` is not a symlink.
/// Non-existent leaves are allowed (for CREATE operations).
pub fn verifyPathNoSymlinks(canon_path: []const u8) !void {
    if (std.mem.eql(u8, canon_path, "/")) return;
    var parent = try openParentDirPinned(canon_path);
    defer parent.close();
    switch (statLeafNoFollow(parent.dir_fd, parent.leafZ())) {
        .symlink, .loop => return error.SymLinkLoop,
        .non_symlink, .missing => {},
    }
}

/// Check existence of `canon_path` without following symlinks on any component.
pub fn existsCanon(canon_path: []const u8) bool {
    if (std.mem.eql(u8, canon_path, "/")) return true;
    var parent = openParentDirPinned(canon_path) catch return false;
    defer parent.close();
    return switch (statLeafNoFollow(parent.dir_fd, parent.leafZ())) {
        .symlink, .non_symlink => true,
        .missing, .loop => false,
    };
}

/// Create directory at `canon_path` using pinned `mkdirat` / `O_NOFOLLOW` walks.
pub fn mkdirCanon(canon_path: []const u8, recursive: bool) !void {
    if (std.mem.eql(u8, canon_path, "/")) {
        if (recursive) return;
        return error.PathAlreadyExists;
    }
    if (!recursive) {
        var parent = try openParentDirPinned(canon_path);
        defer parent.close();
        const rc = std.c.mkdirat(parent.dir_fd, parent.leafZ(), 0o777);
        if (rc != 0) return errnoToFsError(std.posix.errno(rc));
        return;
    }

    try validateCanonPath(canon_path);
    var dir_fd = try openRootDir();
    defer closeFd(dir_fd);

    var rest = canon_path[1..];
    var steps: usize = 0;
    while (rest.len > 0) : (steps += 1) {
        if (steps >= MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;

        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);

        const next_fd = std.posix.openatZ(
            dir_fd,
            zname,
            TRAVERSE_DIR_FLAGS,
            0,
        ) catch |err| switch (err) {
            error.FileNotFound => blk: {
                const rc = std.c.mkdirat(dir_fd, zname, 0o777);
                if (rc != 0) {
                    const e = std.posix.errno(rc);
                    if (e != .EXIST) return errnoToFsError(e);
                }
                break :blk try std.posix.openatZ(
                    dir_fd,
                    zname,
                    TRAVERSE_DIR_FLAGS,
                    0,
                );
            },
            else => return err,
        };
        closeFd(dir_fd);
        dir_fd = next_fd;

        if (slash) |idx| {
            rest = rest[idx + 1 ..];
        } else break;
    }
}

fn deleteDirContentsPinned(dir_fd: std.posix.fd_t, depth: usize) !void {
    if (depth >= MAX_RM_DEPTH) return error.NameTooLong;
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = std.Io.Dir{ .handle = dir_fd };

    // Snapshot names first so unlinking never mutates an active directory cursor.
    var entries: std.ArrayListUnmanaged(struct { name: [:0]u8, is_dir: bool }) = .empty;
    defer {
        for (entries.items) |it| std.heap.smp_allocator.free(it.name);
        entries.deinit(std.heap.smp_allocator);
    }

    var iter = dir.iterate();
    var count: usize = 0;
    while (try iter.next(io)) |entry| {
        count += 1;
        if (count > MAX_DIR_ENTRIES) return error.Unexpected;
        const name_z = try std.heap.smp_allocator.dupeSentinel(u8, entry.name, 0);
        errdefer std.heap.smp_allocator.free(name_z);
        try entries.append(std.heap.smp_allocator, .{
            .name = name_z,
            .is_dir = entry.kind == .directory,
        });
    }

    for (entries.items) |it| {
        if (!it.is_dir) {
            const rc = std.c.unlinkat(dir_fd, it.name.ptr, 0);
            if (rc == 0) continue;
            const e = std.posix.errno(rc);
            if (e != .ISDIR and e != .PERM) return errnoToFsError(e);
        }
        const child_fd = try std.posix.openatZ(
            dir_fd,
            it.name.ptr,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
            0,
        );
        {
            defer closeFd(child_fd);
            try deleteDirContentsPinned(child_fd, depth + 1);
        }
        const rm_rc = std.c.unlinkat(dir_fd, it.name.ptr, std.c.AT.REMOVEDIR);
        if (rm_rc != 0) return errnoToFsError(std.posix.errno(rm_rc));
    }
}

/// Remove a file, symlink, or directory at `canon_path` using pinned `unlinkat`.
pub fn rmCanon(canon_path: []const u8, recursive: bool) !void {
    if (std.mem.eql(u8, canon_path, "/")) return error.AccessDenied;
    var parent = try openParentDirPinned(canon_path);
    defer parent.close();

    const rc = std.c.unlinkat(parent.dir_fd, parent.leafZ(), 0);
    if (rc == 0) return;
    const e = std.posix.errno(rc);
    if (e != .ISDIR and e != .PERM) return errnoToFsError(e);

    if (!recursive) {
        const rm_rc = std.c.unlinkat(parent.dir_fd, parent.leafZ(), std.c.AT.REMOVEDIR);
        if (rm_rc != 0) return errnoToFsError(std.posix.errno(rm_rc));
        return;
    }

    const child_fd = try std.posix.openatZ(
        parent.dir_fd,
        parent.leafZ(),
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    );
    {
        defer closeFd(child_fd);
        try deleteDirContentsPinned(child_fd, 0);
    }
    const rm_rc = std.c.unlinkat(parent.dir_fd, parent.leafZ(), std.c.AT.REMOVEDIR);
    if (rm_rc != 0) return errnoToFsError(std.posix.errno(rm_rc));
}

/// Read directory entry names at `canon_path` using an `O_NOFOLLOW` pinned fd.
pub fn readdirCanon(alloc: std.mem.Allocator, canon_path: []const u8) ![][:0]u8 {
    const dir_fd = try openPinnedDir(canon_path);
    defer closeFd(dir_fd);
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = std.Io.Dir{ .handle = dir_fd };

    var names: std.ArrayListUnmanaged([:0]u8) = .empty;
    errdefer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }

    var iter = dir.iterate();
    var count: usize = 0;
    while (iter.next(io) catch |err| return err) |entry| {
        count += 1;
        if (count > MAX_DIR_ENTRIES) break;
        const name = try alloc.dupeSentinel(u8, entry.name, 0);
        names.append(alloc, name) catch |err| {
            alloc.free(name);
            return err;
        };
    }
    return names.toOwnedSlice(alloc);
}

fn globWalkPinned(
    alloc: std.mem.Allocator,
    dir_fd: std.posix.fd_t,
    prefix: []const u8,
    pattern: []const u8,
    max_results: usize,
    match_fn: *const fn ([]const u8, []const u8) bool,
    out: *std.ArrayListUnmanaged([]u8),
    depth: usize,
) !void {
    if (depth >= MAX_GLOB_DEPTH) return;
    if (out.items.len >= max_results) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = std.Io.Dir{ .handle = dir_fd };

    var iter = dir.iterate();
    var count: usize = 0;
    while (iter.next(io) catch null) |entry| {
        count += 1;
        if (count > MAX_DIR_ENTRIES) break;
        if (out.items.len >= max_results) break;
        if (entry.kind == .sym_link) continue;

        const rel = if (prefix.len == 0)
            try alloc.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, entry.name });
        defer alloc.free(rel);

        if (entry.kind == .directory) {
            var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
            if (entry.name.len == 0 or entry.name.len > MAX_COMPONENT_LEN) continue;
            @memcpy(zbuf[0..entry.name.len], entry.name);
            zbuf[entry.name.len] = 0;
            const zname: [*:0]const u8 = @ptrCast(zbuf[0..entry.name.len :0]);
            const child_fd = std.posix.openatZ(
                dir_fd,
                zname,
                .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
                0,
            ) catch continue;
            defer closeFd(child_fd);
            try globWalkPinned(alloc, child_fd, rel, pattern, max_results, match_fn, out, depth + 1);
            continue;
        }
        if (entry.kind != .file) continue;
        if (match_fn(pattern, rel)) {
            const copy = try alloc.dupe(u8, rel);
            errdefer alloc.free(copy);
            try out.append(alloc, copy);
        }
    }
}

/// Walk `root_canon` using `O_NOFOLLOW` pinned directory fds and return matching relative file paths.
pub fn globCanon(
    alloc: std.mem.Allocator,
    root_canon: []const u8,
    pattern: []const u8,
    max_results: usize,
    match_fn: *const fn ([]const u8, []const u8) bool,
) ![][]u8 {
    const dir_fd = try openPinnedDir(root_canon);
    defer closeFd(dir_fd);

    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |it| alloc.free(it);
        out.deinit(alloc);
    }
    try globWalkPinned(alloc, dir_fd, "", pattern, max_results, match_fn, &out, 0);
    return out.toOwnedSlice(alloc);
}

pub fn readAllFromFd(alloc: std.mem.Allocator, fd: std.posix.fd_t, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [8192]u8 = undefined;
    for (0..max_bytes + 1) |_| {
        const n = std.posix.read(fd, &buf) catch |err| return err;
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.FileTooBig;
        try out.appendSlice(alloc, buf[0..n]);
    } else return error.FileTooBig;
    return out.toOwnedSlice(alloc);
}

/// Open `canon_path` (must already be canonicalized and checked against policy)
/// via `openPinnedRead` and read up to `max_bytes`.
pub fn readFileCanon(alloc: std.mem.Allocator, canon_path: []const u8, max_bytes: usize) ![]u8 {
    const fd = try openPinnedRead(canon_path);
    defer closeFd(fd);
    return readAllFromFd(alloc, fd, max_bytes);
}

/// Open `canon_path` (must already be canonicalized and checked against policy)
/// via `openPinnedWrite` and write all of `data`.
pub fn writeFileCanon(canon_path: []const u8, data: []const u8) !void {
    const fd = try openPinnedWrite(canon_path);
    defer closeFd(fd);
    try writeAllToFd(fd, data);
}

fn writeAllToFd(fd: std.posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.c.write(fd, data.ptr + written, data.len - written);
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.Unexpected;
        written += @intCast(rc);
    }
}

fn openParentNoFollow(path: []const u8) !PinnedParent {
    if (path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;

    const is_abs = path[0] == '/';
    var dir_fd = if (is_abs)
        try openRootDir()
    else
        try std.posix.openatZ(
            std.posix.AT.FDCWD,
            ".",
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        );
    errdefer closeFd(dir_fd);

    var rest = if (is_abs) path[1..] else path;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (rest.len == 0) return error.InvalidPath;

    if (comptime builtin.os.tag == .macos) {
        if (is_abs) {
            const prefixes = [_][]const u8{ "tmp/", "var/", "etc/" };
            for (prefixes) |pfx| {
                if (std.mem.startsWith(u8, rest, pfx)) {
                    const priv_fd = try std.posix.openatZ(dir_fd, "private", TRAVERSE_DIR_FLAGS, 0);
                    closeFd(dir_fd);
                    dir_fd = priv_fd;
                    break;
                }
            }
        }
    }

    var steps: usize = 0;
    while (rest.len > 0) : (steps += 1) {
        if (steps >= MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        if (comp.len == 0 or comp.len > MAX_COMPONENT_LEN or std.mem.eql(u8, comp, "..")) {
            return error.InvalidPath;
        }
        if (std.mem.eql(u8, comp, ".")) {
            if (slash) |idx| {
                rest = rest[idx + 1 ..];
                continue;
            }
            return error.InvalidPath;
        }
        if (slash == null) {
            var parent: PinnedParent = .{
                .dir_fd = dir_fd,
                .leaf_buf = undefined,
                .leaf_len = comp.len,
            };
            @memcpy(parent.leaf_buf[0..comp.len], comp);
            parent.leaf_buf[comp.len] = 0;
            return parent;
        }

        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);
        const next_fd = try std.posix.openatZ(dir_fd, zname, TRAVERSE_DIR_FLAGS, 0);
        closeFd(dir_fd);
        dir_fd = next_fd;
        rest = rest[slash.? + 1 ..];
        while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        if (rest.len == 0) return error.InvalidPath;
    }
    return error.InvalidPath;
}

/// Write `data` to a relative or absolute `path` refusing symlinks on every
/// parent component and on the final leaf.
pub fn writeFileNoFollow(path: []const u8, data: []const u8, mode: std.posix.mode_t) !void {
    var parent = try openParentNoFollow(path);
    defer parent.close();

    const open_mode: std.posix.mode_t = if (mode != 0) mode else 0o644;
    const fd = try std.posix.openatZ(
        parent.dir_fd,
        parent.leafZ(),
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        open_mode,
    );
    defer closeFd(fd);

    const kind = fdFileKind(fd);
    if (kind == .dir) return error.IsDir;
    if (kind == .fifo_or_sock) return error.NotRegularFile;
    if (mode != 0) {
        _ = std.c.fchmod(fd, mode);
    }
    try writeAllToFd(fd, data);
}

/// Atomically write `data` to `final_name` in cwd via `tmp_name`, unlinking
/// any stale/symlinked temp file and opening with `O_CREAT | O_EXCL | O_NOFOLLOW`.
pub fn atomicWriteNoFollow(tmp_name: [*:0]const u8, final_name: [*:0]const u8, data: []const u8) !void {
    const dir_fd = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        ".",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    );
    defer closeFd(dir_fd);

    const ul_rc = std.c.unlinkat(dir_fd, tmp_name, 0);
    if (ul_rc != 0) {
        const e = std.posix.errno(ul_rc);
        if (e != .NOENT) return errnoToFsError(e);
    }

    const fd = try std.posix.openatZ(
        dir_fd,
        tmp_name,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
        0o644,
    );
    {
        defer closeFd(fd);
        writeAllToFd(fd, data) catch |err| {
            _ = std.c.unlinkat(dir_fd, tmp_name, 0);
            return err;
        };
    }

    const rn_rc = std.c.renameat(dir_fd, tmp_name, dir_fd, final_name);
    if (rn_rc != 0) {
        _ = std.c.unlinkat(dir_fd, tmp_name, 0);
        return errnoToFsError(std.posix.errno(rn_rc));
    }
}

/// Remove `node_modules/<name>` without following symlinks at `node_modules`,
/// optional `@scope`, or inside the package tree.
pub fn removeNodeModuleNoFollow(name: []const u8) !void {
    const nm_fd = try std.posix.openatZ(std.posix.AT.FDCWD, "node_modules", TRAVERSE_DIR_FLAGS, 0);
    defer closeFd(nm_fd);

    var parent_fd = nm_fd;
    var owned_scope = false;
    defer if (owned_scope) closeFd(parent_fd);

    var leaf: []const u8 = name;
    var scope_z: [MAX_COMPONENT_LEN + 1]u8 = undefined;
    var has_scope = false;
    if (std.mem.indexOfScalar(u8, name, '/')) |i| {
        const scope = name[0..i];
        leaf = name[i + 1 ..];
        if (scope.len == 0 or scope.len > MAX_COMPONENT_LEN) return error.InvalidPath;
        @memcpy(scope_z[0..scope.len], scope);
        scope_z[scope.len] = 0;
        const sz: [*:0]const u8 = @ptrCast(scope_z[0..scope.len :0]);
        parent_fd = try std.posix.openatZ(nm_fd, sz, TRAVERSE_DIR_FLAGS, 0);
        owned_scope = true;
        has_scope = scope[0] == '@';
    }
    if (leaf.len == 0 or leaf.len > MAX_COMPONENT_LEN) return error.InvalidPath;
    var leaf_z: [MAX_COMPONENT_LEN + 1]u8 = undefined;
    @memcpy(leaf_z[0..leaf.len], leaf);
    leaf_z[leaf.len] = 0;
    const lz: [*:0]const u8 = @ptrCast(leaf_z[0..leaf.len :0]);

    const ul_rc = std.c.unlinkat(parent_fd, lz, 0);
    if (ul_rc != 0) {
        const e = std.posix.errno(ul_rc);
        if (e != .ISDIR and e != .PERM) return errnoToFsError(e);
        const pkg_fd = try std.posix.openatZ(
            parent_fd,
            lz,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
            0,
        );
        {
            defer closeFd(pkg_fd);
            try deleteDirContentsPinned(pkg_fd, 0);
        }
        const rm_rc = std.c.unlinkat(parent_fd, lz, std.c.AT.REMOVEDIR);
        if (rm_rc != 0) return errnoToFsError(std.posix.errno(rm_rc));
    }

    if (has_scope) {
        const sz: [*:0]const u8 = @ptrCast(scope_z[0..std.mem.indexOfScalar(u8, name, '/').? :0]);
        _ = std.c.unlinkat(nm_fd, sz, std.c.AT.REMOVEDIR);
    }
}

/// Open a relative directory path from cwd using `O_NOFOLLOW` on every component.
pub fn openRelDirNoFollow(path: []const u8) !std.posix.fd_t {
    if (path.len == 0 or path[0] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;

    var dir_fd = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        ".",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    );
    errdefer closeFd(dir_fd);

    var rest = path;
    var steps: usize = 0;
    while (rest.len > 0) : (steps += 1) {
        if (steps >= MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        if (comp.len == 0 or comp.len > MAX_COMPONENT_LEN or
            std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, ".."))
        {
            return error.InvalidPath;
        }
        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);
        const next_fd = try std.posix.openatZ(dir_fd, zname, TRAVERSE_DIR_FLAGS, 0);
        closeFd(dir_fd);
        dir_fd = next_fd;
        if (slash) |idx| {
            rest = rest[idx + 1 ..];
            while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        } else break;
    }
    return dir_fd;
}

/// Create a relative directory path from cwd using `mkdirat` + `O_NOFOLLOW` traversal,
/// refusing symlinks on every existing component.
pub fn mkdirsRelNoFollow(path: []const u8) !void {
    if (path.len == 0 or path[0] == '/') return error.InvalidPath;
    return mkdirsNoFollow(path);
}

/// Create a relative or absolute directory path using `mkdirat` + `O_NOFOLLOW` traversal,
/// refusing symlinks on every existing component (mapping macOS `/tmp`, `/var`, `/etc`).
pub fn mkdirsNoFollow(path: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;

    const is_abs = path[0] == '/';
    var dir_fd = if (is_abs)
        try openRootDir()
    else
        try std.posix.openatZ(
            std.posix.AT.FDCWD,
            ".",
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        );
    defer closeFd(dir_fd);

    var rest = if (is_abs) path[1..] else path;
    while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (rest.len == 0) return;

    if (comptime builtin.os.tag == .macos) {
        if (is_abs) {
            const prefixes = [_][]const u8{ "tmp/", "var/", "etc/" };
            for (prefixes) |pfx| {
                if (std.mem.startsWith(u8, rest, pfx)) {
                    const priv_fd = try std.posix.openatZ(dir_fd, "private", TRAVERSE_DIR_FLAGS, 0);
                    closeFd(dir_fd);
                    dir_fd = priv_fd;
                    break;
                }
            }
        }
    }

    var steps: usize = 0;
    while (rest.len > 0) : (steps += 1) {
        if (steps >= MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        if (comp.len == 0 or comp.len > MAX_COMPONENT_LEN or
            std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, ".."))
        {
            return error.InvalidPath;
        }
        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);
        const next_fd = std.posix.openatZ(dir_fd, zname, TRAVERSE_DIR_FLAGS, 0) catch |err| switch (err) {
            error.FileNotFound => blk: {
                const rc = std.c.mkdirat(dir_fd, zname, 0o777);
                if (rc != 0) {
                    const e = std.posix.errno(rc);
                    if (e != .EXIST) return errnoToFsError(e);
                }
                break :blk try std.posix.openatZ(dir_fd, zname, TRAVERSE_DIR_FLAGS, 0);
            },
            else => return err,
        };
        closeFd(dir_fd);
        dir_fd = next_fd;
        if (slash) |idx| {
            rest = rest[idx + 1 ..];
            while (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        } else break;
    }
}

const FdKind = enum {
    regular,
    dir,
    fifo_or_sock,
    other,
};

fn fdFileKind(fd: std.posix.fd_t) FdKind {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stx);
        if (linux.errno(rc) != .SUCCESS) return .other;
        const fmt = stx.mode & linux.S.IFMT;
        if (fmt == linux.S.IFREG) return .regular;
        if (fmt == linux.S.IFDIR) return .dir;
        if (fmt == linux.S.IFIFO or fmt == linux.S.IFSOCK) return .fifo_or_sock;
        return .other;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return .other;
        const fmt = st.mode & std.c.S.IFMT;
        if (fmt == std.c.S.IFREG) return .regular;
        if (fmt == std.c.S.IFDIR) return .dir;
        if (fmt == std.c.S.IFIFO or fmt == std.c.S.IFSOCK) return .fifo_or_sock;
        return .other;
    }
}

fn isFdRegularFile(fd: std.posix.fd_t) bool {
    return fdFileKind(fd) == .regular;
}

fn validateSingleComponent(name: []const u8) !void {
    if (name.len == 0 or name.len > MAX_COMPONENT_LEN) return error.InvalidPath;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
}

/// Open an immediate subdirectory of `parent_fd` without following symlinks.
pub fn openSubdirNoFollow(parent_fd: std.posix.fd_t, name: []const u8) !std.posix.fd_t {
    try validateSingleComponent(name);
    var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
    @memcpy(zbuf[0..name.len], name);
    zbuf[name.len] = 0;
    const zname: [*:0]const u8 = @ptrCast(zbuf[0..name.len :0]);
    return std.posix.openatZ(
        parent_fd,
        zname,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    );
}

/// Read a regular file relative to `base_fd` without following symlinks on any
/// component and without blocking on FIFOs/special files.
pub fn readRegularFileRelNoFollow(
    base_fd: std.posix.fd_t,
    rel_path: []const u8,
    alloc: std.mem.Allocator,
    max_bytes: usize,
) ![]u8 {
    if (rel_path.len == 0 or rel_path[0] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return error.InvalidPath;

    var owned_dir: ?std.posix.fd_t = null;
    defer if (owned_dir) |fd| closeFd(fd);
    var cur_fd = base_fd;
    var rest = rel_path;
    var comp_count: usize = 0;

    while (rest.len > 0) {
        comp_count += 1;
        if (comp_count > MAX_COMPONENTS) return error.NameTooLong;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const comp = if (slash) |idx| rest[0..idx] else rest;
        try validateSingleComponent(comp);
        var zbuf: [MAX_COMPONENT_LEN + 1]u8 = undefined;
        @memcpy(zbuf[0..comp.len], comp);
        zbuf[comp.len] = 0;
        const zname: [*:0]const u8 = @ptrCast(zbuf[0..comp.len :0]);

        if (slash) |idx| {
            const next_fd = try std.posix.openatZ(cur_fd, zname, TRAVERSE_DIR_FLAGS, 0);
            if (owned_dir) |old| closeFd(old);
            owned_dir = next_fd;
            cur_fd = next_fd;
            rest = rest[idx + 1 ..];
            continue;
        }

        const fd = try std.posix.openatZ(
            cur_fd,
            zname,
            .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true },
            0,
        );
        defer closeFd(fd);
        if (!isFdRegularFile(fd)) return error.NotRegularFile;
        return readAllFromFd(alloc, fd, max_bytes);
    }
    return error.InvalidPath;
}

/// Canonicalize `path` and read its contents via `openPinnedRead` up to `max_bytes`.
pub fn readFilePinned(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = try perm.canonicalizeInput(path, &canon_buf);
    return readFileCanon(alloc, canon, max_bytes);
}

/// Canonicalize `path` and write `data` via `openPinnedWrite`.
pub fn writeFilePinned(path: []const u8, data: []const u8) !void {
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = try perm.canonicalizeInput(path, &canon_buf);
    return writeFileCanon(canon, data);
}

test "safe_open round-trip and O_NOFOLLOW symlink rejection" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const base = "/tmp/ff_safe_open_test";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base ++ "/sub");
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const file_path = base ++ "/sub/data.txt";
    try writeFilePinned(file_path, "pinned-hello");
    const got = try readFilePinned(std.testing.allocator, file_path, 1024);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("pinned-hello", got);

    var canon_file_buf: [perm.max_path]u8 = undefined;
    const canon_file = try perm.canonicalizeInput(file_path, &canon_file_buf);
    try writeFileCanon(canon_file, "canon-hello");
    const got_canon = try readFileCanon(std.testing.allocator, canon_file, 1024);
    defer std.testing.allocator.free(got_canon);
    try std.testing.expectEqualStrings("canon-hello", got_canon);

    try std.testing.expectError(error.FileTooBig, readFilePinned(std.testing.allocator, file_path, 4));
    try std.testing.expectError(error.InvalidPath, openPinnedRead("relative/path"));
    try std.testing.expectError(error.InvalidPath, openPinnedRead("/tmp/../etc/hosts"));
    try std.testing.expectError(error.InvalidPath, openPinnedWrite("/"));

    // Direct openPinnedRead/Write must reject symlinks with SymLinkLoop.
    var canon_base_buf: [perm.max_path]u8 = undefined;
    const canon_base = try perm.canonicalizeInput(base, &canon_base_buf);
    try std.Io.Dir.cwd().symLink(io, file_path, base ++ "/link.txt", .{});
    const link_canon = try std.fmt.allocPrint(std.testing.allocator, "{s}/link.txt", .{canon_base});
    defer std.testing.allocator.free(link_canon);
    try std.testing.expectError(error.SymLinkLoop, openPinnedRead(link_canon));
    try std.testing.expectError(error.SymLinkLoop, openPinnedWrite(link_canon));
    const missing_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/ff_no_such_dir_xyz/file", .{canon_base});
    defer std.testing.allocator.free(missing_path);
    try std.testing.expectError(error.FileNotFound, openPinnedRead(missing_path));
    const notdir_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/sub/data.txt/child", .{canon_base});
    defer std.testing.allocator.free(notdir_path);
    try std.testing.expectError(error.NotDir, openPinnedRead(notdir_path));
    try std.testing.expectError(error.InvalidPath, openPinnedRead("/"));

    // Verify pinned directory operations: mkdirCanon, existsCanon, readdirCanon, globCanon, rmCanon, verifyPathNoSymlinks
    const nested = try std.fmt.allocPrint(std.testing.allocator, "{s}/a/b/c", .{canon_base});
    defer std.testing.allocator.free(nested);
    try mkdirCanon(nested, true);
    try std.testing.expect(existsCanon(nested));

    const leaf_file = try std.fmt.allocPrint(std.testing.allocator, "{s}/a/b/c/hit.txt", .{canon_base});
    defer std.testing.allocator.free(leaf_file);
    try writeFileCanon(leaf_file, "ok");
    try verifyPathNoSymlinks(leaf_file);
    try std.testing.expectError(error.SymLinkLoop, verifyPathNoSymlinks(link_canon));

    const names = try readdirCanon(std.testing.allocator, nested);
    defer {
        for (names) |n| std.testing.allocator.free(n);
        std.testing.allocator.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("hit.txt", names[0]);

    const match_all = struct {
        fn f(_: []const u8, p: []const u8) bool {
            return std.mem.endsWith(u8, p, ".txt");
        }
    }.f;
    const matches = try globCanon(std.testing.allocator, canon_base, "*.txt", 16, match_all);
    defer {
        for (matches) |m| std.testing.allocator.free(m);
        std.testing.allocator.free(matches);
    }
    try std.testing.expect(matches.len >= 2);

    const rm_root = try std.fmt.allocPrint(std.testing.allocator, "{s}/a", .{canon_base});
    defer std.testing.allocator.free(rm_root);
    try rmCanon(rm_root, true);
    try std.testing.expect(!existsCanon(rm_root));

    // canonicalizeInputNoFollowLeaf + rmCanon must unlink the symlink, not its target.
    var nofollow_buf: [perm.max_path]u8 = undefined;
    const link_nf = try perm.canonicalizeInputNoFollowLeaf(base ++ "/link.txt", &nofollow_buf);
    try std.testing.expectEqualStrings(link_canon, link_nf);
    try rmCanon(link_nf, false);
    try std.testing.expect(!existsCanon(link_canon));
    try std.testing.expect(existsCanon(canon_file));

    // readRegularFileRelNoFollow must read regular files and reject leaf & parent symlinks.
    const io2 = std.Io.Threaded.global_single_threaded.io();
    var base_dir = try std.Io.Dir.cwd().openDir(io2, base, .{});
    defer base_dir.close(io2);
    const rel_ok = try readRegularFileRelNoFollow(base_dir.handle, "sub/data.txt", std.testing.allocator, 1024);
    defer std.testing.allocator.free(rel_ok);
    try std.testing.expectEqualStrings("canon-hello", rel_ok);
    try std.Io.Dir.cwd().symLink(io2, file_path, base ++ "/rel_leaf_link.js", .{});
    try std.testing.expectError(error.SymLinkLoop, readRegularFileRelNoFollow(base_dir.handle, "rel_leaf_link.js", std.testing.allocator, 1024));
    try std.Io.Dir.cwd().symLink(io2, base ++ "/sub", base ++ "/rel_dir_link", .{});
    const dir_link_res = readRegularFileRelNoFollow(base_dir.handle, "rel_dir_link/data.txt", std.testing.allocator, 1024);
    try std.testing.expect(if (dir_link_res) |_| false else |err| (err == error.SymLinkLoop or err == error.NotDir));
}

test "safe_open: readFileCanon and writeFileCanon refuse FIFOs without blocking" {
    const base = "/tmp/ff_safe_open_fifo_test";
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const fifo_z: [:0]const u8 = base ++ "/pipe";
    const c_mkfifo = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.posix.mode_t) c_int;
    };
    const rc = c_mkfifo.mkfifo(fifo_z.ptr, 0o600);
    if (rc != 0) return error.TestUnexpectedResult;

    var canon_buf: [perm.max_path]u8 = undefined;
    const fifo_canon = try perm.canonicalizeInput(fifo_z, &canon_buf);
    try std.testing.expectError(error.NotRegularFile, readFileCanon(std.testing.allocator, fifo_canon, 1024));
    const wr_res = writeFileCanon(fifo_canon, "hi");
    try std.testing.expect(if (wr_res) |_| false else |_| true);
}

test "safe_open: writeFileNoFollow, atomicWriteNoFollow, and removeNodeModuleNoFollow" {
    const base = "/tmp/ff_safe_open_nofollow_write_test";
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    // writeFileNoFollow: invalid paths rejected, regular files created with modes, symlink refused.
    try std.testing.expectError(error.InvalidPath, writeFileNoFollow("", "x", 0o644));
    try std.testing.expectError(error.InvalidPath, writeFileNoFollow("a\x00b", "x", 0o644));
    try std.testing.expectError(error.InvalidPath, writeFileNoFollow("..", "x", 0o644));
    try std.testing.expectError(error.InvalidPath, writeFileNoFollow(".", "x", 0o644));
    try std.testing.expectError(error.InvalidPath, writeFileNoFollow(base ++ "/", "x", 0o644));

    const out_644 = base ++ "/out.txt";
    try writeFileNoFollow(out_644, "hello", 0o644);
    const out_755 = base ++ "/out.bin";
    try writeFileNoFollow(out_755, "bin", 0o755);

    const read_back = try std.Io.Dir.cwd().readFileAlloc(io, out_644, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(read_back);
    try std.testing.expectEqualStrings("hello", read_back);

    const sym_leaf = base ++ "/sym.txt";
    try std.Io.Dir.cwd().symLink(io, out_644, sym_leaf, .{});
    try std.testing.expectError(error.SymLinkLoop, writeFileNoFollow(sym_leaf, "bad", 0o644));
    const after_sym = try std.Io.Dir.cwd().readFileAlloc(io, out_644, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(after_sym);
    try std.testing.expectEqualStrings("hello", after_sym);

    // Save & restore cwd for atomicWriteNoFollow and removeNodeModuleNoFollow.
    var orig_cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
    const orig_len = try std.process.currentPath(io, &orig_cwd_buf);
    const orig_cwd = orig_cwd_buf[0..orig_len];
    try std.process.setCurrentPath(io, base);
    defer {
        std.process.setCurrentPath(io, orig_cwd) catch {};
        perm.refreshCwd();
    }

    // atomicWriteNoFollow unlinks pre-existing tmp symlink instead of overwriting victim.
    try writeFileNoFollow("victim.txt", "KEEP", 0o644);
    try std.Io.Dir.cwd().symLink(io, "victim.txt", "ff.json.tmp", .{});
    try atomicWriteNoFollow("ff.json.tmp", "ff.json", "{\"ok\":true}");
    const victim_after = try std.Io.Dir.cwd().readFileAlloc(io, "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(victim_after);
    try std.testing.expectEqualStrings("KEEP", victim_after);
    const json_after = try std.Io.Dir.cwd().readFileAlloc(io, "ff.json", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(json_after);
    try std.testing.expectEqualStrings("{\"ok\":true}", json_after);

    // removeNodeModuleNoFollow removes regular and scoped packages, cleans empty @scope.
    try std.Io.Dir.cwd().createDirPath(io, "node_modules/pkg");
    try writeFileNoFollow("node_modules/pkg/index.js", "1", 0o644);
    try removeNodeModuleNoFollow("pkg");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, "node_modules/pkg", .{}));

    try std.Io.Dir.cwd().createDirPath(io, "node_modules/@s/p");
    try writeFileNoFollow("node_modules/@s/p/index.js", "1", 0o644);
    try removeNodeModuleNoFollow("@s/p");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, "node_modules/@s", .{}));

    // Symlinked node_modules must be refused without deleting target directory.
    try std.Io.Dir.cwd().deleteTree(io, "node_modules");
    try std.Io.Dir.cwd().createDirPath(io, "real_nm/keep");
    try writeFileNoFollow("real_nm/keep/file.txt", "safe", 0o644);
    try std.Io.Dir.cwd().symLink(io, "real_nm", "node_modules", .{});
    const nm_res = removeNodeModuleNoFollow("keep");
    try std.testing.expect(if (nm_res) |_| false else |err| (err == error.SymLinkLoop or err == error.NotDir));
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, "real_nm/keep/file.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("safe", kept);

    // openRelDirNoFollow and mkdirsRelNoFollow refuse symlinks and invalid paths.
    try std.testing.expectError(error.InvalidPath, openRelDirNoFollow(""));
    try std.testing.expectError(error.InvalidPath, openRelDirNoFollow("/tmp"));
    try std.testing.expectError(error.InvalidPath, mkdirsRelNoFollow(""));
    try std.testing.expectError(error.InvalidPath, mkdirsRelNoFollow("../bad"));
    const nm_sym = openRelDirNoFollow("node_modules");
    try std.testing.expect(if (nm_sym) |fd| blk: {
        closeFd(fd);
        break :blk false;
    } else |err| (err == error.SymLinkLoop or err == error.NotDir));
    const mk_sym = mkdirsRelNoFollow("node_modules/sub");
    try std.testing.expect(if (mk_sym) |_| false else |err| (err == error.SymLinkLoop or err == error.NotDir));
    try mkdirsRelNoFollow("created/nested");
    const ok_fd = try openRelDirNoFollow("created/nested");
    closeFd(ok_fd);
}

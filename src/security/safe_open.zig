//! TOCTOU-resistant pinned file opener using component-by-component `openat`
//! with `O_NOFOLLOW` so a symlink swapped between permission check and open
//! fails immediately with `error.SymLinkLoop` (`ELOOP`).

const std = @import("std");
const perm = @import("permissions.zig");

pub const MAX_COMPONENTS: usize = 256;
pub const MAX_COMPONENT_LEN: usize = 255;

fn openRootDir() !std.posix.fd_t {
    return std.posix.openatZ(
        std.posix.AT.FDCWD,
        "/",
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    );
}

fn closeFd(fd: std.posix.fd_t) void {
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
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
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
pub fn openPinnedRead(canon_path: []const u8) !std.posix.fd_t {
    return openPinnedImpl(canon_path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
}

/// Walk `canon_path` component-by-component with `O_NOFOLLOW` at every hop,
/// opening the leaf for writing (`CREAT | TRUNC | NOFOLLOW`).
pub fn openPinnedWrite(canon_path: []const u8) !std.posix.fd_t {
    return openPinnedImpl(canon_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o666);
}

/// Canonicalize `path` and read its contents via `openPinnedRead` up to `max_bytes`.
pub fn readFilePinned(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = try perm.canonicalizeInput(path, &canon_buf);
    const fd = try openPinnedRead(canon);
    defer closeFd(fd);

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

/// Canonicalize `path` and write `data` via `openPinnedWrite`.
pub fn writeFilePinned(path: []const u8, data: []const u8) !void {
    var canon_buf: [perm.max_path]u8 = undefined;
    const canon = try perm.canonicalizeInput(path, &canon_buf);
    const fd = try openPinnedWrite(canon);
    defer closeFd(fd);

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
    try std.testing.expectError(error.NotDir, openPinnedRead("/tmp/ff_no_such_dir_xyz/file"));
    try std.testing.expectError(error.InvalidPath, openPinnedRead("/"));
}

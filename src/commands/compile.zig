const std = @import("std");
const cli = @import("../util/cli.zig");
const engine = @import("../engine/engine.zig");
const qjs = @import("../engine/quickjs_shim.zig");
const ts_strip = @import("../util/ts_strip.zig");
const permissions = @import("../security/permissions.zig");
const embed_bundle = @import("../api/embed_bundle.zig");

const CollectedAssets = struct {
    items: std.ArrayListUnmanaged(embed_bundle.InputAsset) = .empty,
    total_bytes: u64 = 0,

    fn deinit(self: *CollectedAssets, allocator: std.mem.Allocator) void {
        for (self.items.items) |it| {
            allocator.free(it.path);
            allocator.free(it.data);
        }
        self.items.deinit(allocator);
    }

    fn addAsset(self: *CollectedAssets, allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
        if (self.items.items.len >= embed_bundle.MAX_EMBED_FILES) {
            cli.fail("too many embedded assets (max {d})", .{embed_bundle.MAX_EMBED_FILES});
        }
        self.total_bytes += path.len + data.len;
        if (self.total_bytes > embed_bundle.MAX_EMBED_TOTAL_BYTES) {
            cli.fail("embedded assets exceed {d} MiB limit", .{embed_bundle.MAX_EMBED_TOTAL_BYTES / (1024 * 1024)});
        }
        const path_owned = try allocator.dupe(u8, path);
        errdefer allocator.free(path_owned);
        const data_owned = try allocator.dupe(u8, data);
        errdefer allocator.free(data_owned);
        try self.items.append(allocator, .{ .path = path_owned, .data = data_owned });
    }
};

fn collectEmbedRoot(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    root: []const u8,
    collected: *CollectedAssets,
) !void {
    var norm_buf: [embed_bundle.MAX_EMBED_PATH_BYTES]u8 = undefined;
    const prefix = if (std.fs.path.isAbsolute(root)) blk: {
        const base = std.fs.path.basename(root);
        if (base.len == 0) cli.fail("invalid --embed path '{s}'", .{root});
        break :blk embed_bundle.normalizeAssetPath(base, &norm_buf) catch {
            cli.fail("invalid --embed path '{s}'", .{root});
        };
    } else embed_bundle.normalizeAssetPath(root, &norm_buf) catch {
        cli.fail("invalid --embed path '{s}'", .{root});
    };

    if (dir.openDir(io, root, .{ .iterate = true })) |sub_dir_val| {
        var sub_dir = sub_dir_val;
        defer sub_dir.close(io);
        var walker = try sub_dir.walk(allocator);
        defer walker.deinit();
        while (walker.next(io) catch |err| {
            cli.fail("cannot walk --embed '{s}': {s}", .{ root, cli.fileErrText(err) });
        }) |entry| {
            if (entry.kind != .file) continue;
            const data = sub_dir.readFileAlloc(io, entry.path, allocator, .limited(embed_bundle.MAX_EMBED_FILE_BYTES)) catch |err| {
                cli.fail("cannot read embedded file '{s}/{s}': {s}", .{ root, entry.path, cli.fileErrText(err) });
            };
            defer allocator.free(data);
            const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.path });
            defer allocator.free(full_path);
            try collected.addAsset(allocator, full_path, data);
        }
        return;
    } else |_| {}

    const data = dir.readFileAlloc(io, root, allocator, .limited(embed_bundle.MAX_EMBED_FILE_BYTES)) catch |err| {
        cli.failWithHint("cannot open --embed '{s}': {s}", .{ root, cli.fileErrText(err) }, "pass a valid file or directory path", .{});
    };
    defer allocator.free(data);
    try collected.addAsset(allocator, prefix, data);
}

// ff compile <file.js> [-o out.ffbc] [--standalone] [--embed path]...
// Run back with: ff <file.ffbc> (loader detects .ffbc magic).
pub fn run(io: std.Io, init: std.process.Init) !void {
    const dir = std.Io.Dir.cwd();
    const allocator = std.heap.page_allocator;

    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var standalone: bool = false;
    var embed_roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer embed_roots.deinit(allocator);

    var it = init.minimal.args.iterate();
    _ = it.next(); // ff
    _ = it.next(); // compile
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) {
            output = it.next() orelse {
                cli.failWithHint("-o requires a path", .{}, "usage: ff compile <file.js> [-o out.ffbc] [--standalone] [--embed path]", .{});
            };
        } else if (std.mem.eql(u8, a, "--standalone")) {
            standalone = true;
        } else if (std.mem.eql(u8, a, "--embed")) {
            const p = it.next() orelse {
                cli.failWithHint("--embed requires a path", .{}, "usage: ff compile <file.js> --standalone --embed ./public", .{});
            };
            if (embed_roots.items.len >= embed_bundle.MAX_EMBED_ROOTS) {
                cli.fail("too many --embed flags (max {d})", .{embed_bundle.MAX_EMBED_ROOTS});
            }
            try embed_roots.append(allocator, p);
        } else if (std.mem.startsWith(u8, a, "--embed=")) {
            const p = a["--embed=".len..];
            if (p.len == 0) cli.fail("--embed= requires a non-empty path", .{});
            if (embed_roots.items.len >= embed_bundle.MAX_EMBED_ROOTS) {
                cli.fail("too many --embed flags (max {d})", .{embed_bundle.MAX_EMBED_ROOTS});
            }
            try embed_roots.append(allocator, p);
        } else if (permissions.isPermissionFlag(a)) {
            // Permission flags apply at runtime; ignore during compile arg parsing.
        } else if (input == null) {
            input = a;
        }
    }
    if (embed_roots.items.len > 0 and !standalone) {
        cli.failWithHint("--embed requires --standalone", .{}, "usage: ff compile <file.js> --standalone --embed ./public", .{});
    }
    const in_path = input orelse {
        cli.usageFail("ff compile <file.js> [-o out.ffbc]", "missing input file", .{});
    };
    const out_path = output orelse blk: {
        if (standalone) {
            const dot = std.mem.lastIndexOfScalar(u8, in_path, '.') orelse in_path.len;
            break :blk try std.fmt.allocPrint(allocator, "{s}", .{in_path[0..dot]});
        }
        const dot = std.mem.lastIndexOfScalar(u8, in_path, '.') orelse in_path.len;
        break :blk try std.fmt.allocPrint(allocator, "{s}.ffbc", .{in_path[0..dot]});
    };
    defer if (output == null) allocator.free(out_path);

    const js = dir.readFileAlloc(io, in_path, allocator, .limited(20 * 1024 * 1024)) catch |err| {
        cli.failWithHint("cannot open '{s}': {s}", .{ in_path, cli.fileErrText(err) }, "check the path and try again", .{});
    };
    defer allocator.free(js);
    const src: [:0]u8 = try allocator.dupeSentinel(u8, js, 0);
    defer allocator.free(src);
    if (ts_strip.isTypeScriptPath(in_path)) {
        ts_strip.stripTypesInPlace(src[0..js.len]);
    }

    const runtime = try engine.Runtime.init(init.minimal.args);
    defer {
        engine.deinitNetwork();
        runtime.deinitEventLoop();
        runtime.deinit();
    }

    permissions.setEntryDir(std.fs.path.dirname(in_path) orelse ".");
    const in_z = try allocator.dupeSentinel(u8, in_path, 0);
    defer allocator.free(in_z);
    const fn_obj = qjs.eval(runtime.ctx, src.ptr, src.len, in_z.ptr, qjs.EVAL_TYPE_MODULE | qjs.EVAL_FLAG_COMPILE_ONLY);
    defer qjs.freeValue(runtime.ctx, fn_obj);
    if (qjs.isException(fn_obj) != 0) {
        const exc = qjs.getException(runtime.ctx);
        defer qjs.freeValue(runtime.ctx, exc);
        if (qjs.toCString(runtime.ctx, exc)) |m| {
            defer qjs.freeCString(runtime.ctx, m);
            cli.fail("compile failed in '{s}': {s}", .{ in_path, m });
        }
        cli.fail("compile failed in '{s}'", .{in_path});
    }
    var size: usize = 0;
    const buf = qjs.writeObject(runtime.ctx, &size, fn_obj, qjs.WRITE_OBJ_BYTECODE | qjs.WRITE_OBJ_STRIP_SOURCE | qjs.WRITE_OBJ_STRIP_DEBUG);
    if (buf == null) {
        cli.fail("could not write bytecode for '{s}'", .{in_path});
    }
    defer qjs.js_free(runtime.ctx, buf);

    if (standalone) {
        if (std.mem.indexOf(u8, src, "import ") != null or std.mem.indexOf(u8, src, "import(") != null) {
            cli.failWithHint("standalone compilation does not support imports yet", .{}, "bundle your application into a single self-contained file first", .{});
        }

        var collected = CollectedAssets{};
        defer collected.deinit(allocator);
        for (embed_roots.items) |root| {
            try collectEmbedRoot(io, dir, allocator, root, &collected);
        }

        var bundle_bytes: ?[]u8 = null;
        defer if (bundle_bytes) |bb| allocator.free(bb);
        if (collected.items.items.len > 0) {
            bundle_bytes = embed_bundle.encode(allocator, collected.items.items) catch |err| {
                cli.fail("failed to encode embedded assets: {s}", .{@errorName(err)});
            };
        }

        var self_exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.executablePath(io, &self_exe_buf) catch {
            cli.fail("could not determine self executable path", .{});
        };
        const self_exe = self_exe_buf[0..n];
        const self_bin = dir.readFileAlloc(io, self_exe, allocator, .unlimited) catch |err| {
            cli.fail("could not read self executable: {s}", .{cli.fileErrText(err)});
        };
        defer allocator.free(self_bin);

        const build_hash = std.hash.Wyhash.hash(0, self_bin);

        if (bundle_bytes) |bb| {
            const total_len = self_bin.len + size + bb.len + embed_bundle.TRAILER_V2_SIZE;
            const out_bin = try allocator.alloc(u8, total_len);
            defer allocator.free(out_bin);

            @memcpy(out_bin[0..self_bin.len], self_bin);
            @memcpy(out_bin[self_bin.len..][0..size], buf[0..size]);
            @memcpy(out_bin[self_bin.len + size ..][0..bb.len], bb);
            const trailer_start = self_bin.len + size + bb.len;
            @memcpy(out_bin[trailer_start..][0..8], &embed_bundle.TRAILER_V2_MAGIC);
            std.mem.writeInt(u64, out_bin[trailer_start + 8 ..][0..8], @intCast(size), .little);
            std.mem.writeInt(u64, out_bin[trailer_start + 16 ..][0..8], @intCast(bb.len), .little);
            std.mem.writeInt(u64, out_bin[trailer_start + 24 ..][0..8], build_hash, .little);

            dir.writeFile(io, .{ .sub_path = out_path, .data = out_bin }) catch |err| {
                cli.failWithHint("cannot write '{s}': {s}", .{ out_path, cli.fileErrText(err) }, "check the output path", .{});
            };
            const out_z = try allocator.dupeSentinel(u8, out_path, 0);
            defer allocator.free(out_z);
            _ = std.c.chmod(out_z.ptr, 0o755);
            cli.ok("Compiled standalone binary {s} → {s} ({d} bytes, {d} embedded assets)", .{ in_path, out_path, total_len, collected.items.items.len });
            return;
        }

        const trailer_magic = embed_bundle.TRAILER_V1_MAGIC;
        const total_len = self_bin.len + size + trailer_magic.len + 8 + 8;
        const out_bin = try allocator.alloc(u8, total_len);
        defer allocator.free(out_bin);

        @memcpy(out_bin[0..self_bin.len], self_bin);
        @memcpy(out_bin[self_bin.len..][0..size], buf[0..size]);
        const trailer_start = self_bin.len + size;
        @memcpy(out_bin[trailer_start..][0..trailer_magic.len], &trailer_magic);
        std.mem.writeInt(u64, out_bin[trailer_start + trailer_magic.len ..][0..8], @intCast(size), .little);
        std.mem.writeInt(u64, out_bin[trailer_start + trailer_magic.len + 8 ..][0..8], build_hash, .little);

        dir.writeFile(io, .{ .sub_path = out_path, .data = out_bin }) catch |err| {
            cli.failWithHint("cannot write '{s}': {s}", .{ out_path, cli.fileErrText(err) }, "check the output path", .{});
        };
        const out_z = try allocator.dupeSentinel(u8, out_path, 0);
        defer allocator.free(out_z);
        _ = std.c.chmod(out_z.ptr, 0o755);
        cli.ok("Compiled standalone binary {s} → {s} ({d} bytes)", .{ in_path, out_path, total_len });
        return;
    }

    dir.writeFile(io, .{ .sub_path = out_path, .data = buf[0..size] }) catch |err| {
        cli.failWithHint("cannot write '{s}': {s}", .{ out_path, cli.fileErrText(err) }, "check the output path", .{});
    };
    cli.ok("Compiled {s} → {s} ({d} bytes)", .{ in_path, out_path, size });
}

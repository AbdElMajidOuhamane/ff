const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const cli = @import("../util/cli.zig");
const semver = @import("semver.zig");
const safe_open = @import("../security/safe_open.zig");
const compression = @import("../api/compression.zig");

const MAX_TAR_DECOMPRESSED_BYTES: usize = 256 * 1024 * 1024;

pub fn isSafeCurlUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "https://")) return false;
    if (url.len <= "https://".len) return false;
    for (url) |ch| {
        if (ch == 0 or ch <= 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn isSafeTarPath(raw: []const u8) bool {
    if (raw.len == 0) return false;
    if (raw[0] == '/' or raw[0] == '\\') return false;
    for (raw) |ch| {
        if (ch == 0 or ch == '\\') return false;
    }
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn parseTarOctal(field: []const u8) ?u64 {
    const s = std.mem.trim(u8, field, " \x00");
    if (s.len == 0) return 0;
    var val: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '7') return null;
        val = std.math.mul(u64, val, 8) catch return null;
        val = std.math.add(u64, val, ch - '0') catch return null;
    }
    return val;
}

fn tarFieldStr(field: []const u8) []const u8 {
    const nul = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return field[0..nul];
}

fn validatePaxPayload(payload: []const u8, override_size: *?u64) bool {
    var off: usize = 0;
    while (off < payload.len) {
        const sp = std.mem.indexOfScalarPos(u8, payload, off, ' ') orelse return false;
        const len_str = payload[off..sp];
        if (len_str.len == 0) return false;
        var rec_len: usize = 0;
        for (len_str) |ch| {
            if (ch < '0' or ch > '9') return false;
            rec_len = std.math.mul(usize, rec_len, 10) catch return false;
            rec_len = std.math.add(usize, rec_len, ch - '0') catch return false;
        }
        if (rec_len < 5) return false;
        const end = std.math.add(usize, off, rec_len) catch return false;
        if (end > payload.len) return false;
        const rec = payload[off..end];
        if (rec[rec.len - 1] != '\n') return false;
        const body = payload[sp + 1 .. end - 1];
        const eq = std.mem.indexOfScalar(u8, body, '=') orelse return false;
        const key = body[0..eq];
        const val = body[eq + 1 ..];
        if (std.mem.eql(u8, key, "path") or std.mem.eql(u8, key, "GNU.sparse.name")) {
            if (!isSafeTarPath(val)) return false;
        } else if (std.mem.eql(u8, key, "linkpath")) {
            return false;
        } else if (std.mem.eql(u8, key, "size")) {
            if (val.len == 0) return false;
            var sz: u64 = 0;
            for (val) |ch| {
                if (ch < '0' or ch > '9') return false;
                sz = std.math.mul(u64, sz, 10) catch return false;
                sz = std.math.add(u64, sz, ch - '0') catch return false;
            }
            override_size.* = sz;
        }
        off = end;
    }
    return true;
}

/// Validate every POSIX ustar header in an uncompressed tar stream: reject
/// symlinks, hardlinks, device nodes, FIFOs, absolute paths, backslashes, `..`,
/// and unsafe PAX/GNU extended header overrides.
pub fn validateTarBytes(tar_bytes: []const u8) bool {
    var off: usize = 0;
    var entries: usize = 0;
    var pax_size_override: ?u64 = null;
    const MAX_ENTRIES: usize = 100_000;
    while (off + 512 <= tar_bytes.len) {
        const hdr = tar_bytes[off .. off + 512];
        var all_zero = true;
        for (hdr) |b| {
            if (b != 0) {
                all_zero = false;
                break;
            }
        }
        if (all_zero) return true;
        entries += 1;
        if (entries > MAX_ENTRIES) return false;

        const name = tarFieldStr(hdr[0..100]);
        const prefix = tarFieldStr(hdr[345..500]);
        const typeflag = hdr[156];
        const size = parseTarOctal(hdr[124..136]) orelse return false;

        // Reject symlinks ('2'), hardlinks ('1'), char/block devs ('3','4'), FIFOs ('6').
        if (typeflag == '1' or typeflag == '2' or typeflag == '3' or typeflag == '4' or typeflag == '6') {
            return false;
        }
        if (typeflag != 0 and typeflag != '0' and typeflag != '5' and typeflag != 'g' and typeflag != 'x' and typeflag != 'L' and typeflag != 'K') {
            return false;
        }
        if (prefix.len > 0 and !isSafeTarPath(prefix)) return false;
        if (name.len > 0 and !isSafeTarPath(name)) return false;

        const effective_size: u64 = if (typeflag == 'x' or typeflag == 'g' or typeflag == 'L' or typeflag == 'K')
            size
        else blk: {
            const es = pax_size_override orelse size;
            pax_size_override = null;
            break :blk es;
        };

        if (typeflag == 'x' or typeflag == 'g') {
            if (off + 512 + effective_size > tar_bytes.len) return false;
            var rec_size: ?u64 = null;
            const payload = tar_bytes[off + 512 .. off + 512 + @as(usize, @intCast(effective_size))];
            if (!validatePaxPayload(payload, &rec_size)) return false;
            if (typeflag == 'g' and rec_size != null) return false;
            if (typeflag == 'x' and rec_size != null) pax_size_override = rec_size;
        } else if (typeflag == 'L' or typeflag == 'K') {
            if (typeflag == 'K') return false;
            if (effective_size == 0 or effective_size > 4096) return false;
            if (off + 512 + effective_size > tar_bytes.len) return false;
            const long_name = tarFieldStr(tar_bytes[off + 512 .. off + 512 + @as(usize, @intCast(effective_size))]);
            if (!isSafeTarPath(long_name)) return false;
        }

        const rem: u64 = @intCast(tar_bytes.len - (off + 512));
        if (effective_size > rem) return false;
        const padded = std.math.add(u64, effective_size, 511) catch return false;
        const blocks = padded / 512;
        const advance = std.math.mul(u64, blocks, 512) catch return false;
        const next = std.math.add(u64, @as(u64, off) + 512, advance) catch return false;
        if (next > tar_bytes.len) return false;
        off = @intCast(next);
    }
    return true;
}

pub fn validateTarGzBytes(alloc: Alloc, gz_bytes: []const u8) !void {
    const tar_bytes = compression.decompressBytesLimited(alloc, .gzip, gz_bytes, MAX_TAR_DECOMPRESSED_BYTES) catch {
        return error.InvalidArchive;
    };
    defer alloc.free(tar_bytes);
    if (!validateTarBytes(tar_bytes)) return error.UnsafeArchive;
}

// ff imprint [pkg[@ver] ...] — direct pins in ff.json, full transitive tree
// in node_modules/, exact snapshot in ff.lock v2.
// ff imprint (no args) — v2 lock present: exact rebuild (ci-like, no range
// queries). Otherwise: resolve from ff.json and write v2 lock.
// Pure-JS ESM only: the gate runs on EVERY copied file, and copying follows
// the ESM closure (route 1) so multi-format siblings (CJS/UMD twins) never
// enter node_modules to false-positive the gate. Packages with no `import`
// conditions anywhere fall back to the legacy whole-tree copy (route 2).
// Gating granularity: the package ROOT must be pure (abort on failure);
// each SUBPATH entry is gated independently — failure warns and skips that
// subpath (with partial-file cleanup) instead of aborting the install.
// Direct sources: github:owner/repo[#ref], codeberg:owner/repo[#ref], or an
// https .tar.gz URL. The archive's root package.json supplies the package
// name/version and its npm dependencies; the exact archive URL + SHA-512 are
// pinned in ff.lock.

const Pin = struct { name: []const u8, spec: []const u8 }; // borrowed; owner frees
const Dep = struct { name: []u8, spec: []u8, optional: bool }; // owned
const Chosen = struct {
    version: []u8,
    tarball: []u8,
    integrity: []u8,
    parent: []u8,
    optional: bool,
    deps: std.ArrayList(Dep), // owned entries; complete before walk starts
    stage: ?[]u8 = null, // direct sources: extracted tree
    source: ?[]u8 = null, // direct sources: normalized ff.json spec
};

pub fn run(io: Io, args: []const []const u8) !void {
    if (args.len == 0) return installAll(io);
    var gpa_state = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    var directs = std.ArrayList(Pin).empty;
    defer {
        for (directs.items) |d| {
            gpa.free(d.name);
            gpa.free(d.spec);
        }
        directs.deinit(gpa);
    }
    for (args) |arg| {
        if (isDirectSpec(arg)) {
            // Probe once to learn the repository's package name for ff.json.
            // resolveTree downloads again for the staged install.
            var prep = try prepareDirect(io, gpa, arg);
            defer prep.deinit(io, gpa);
            try upsertFfJson(gpa, io, prep.name, prep.spec);
            try directs.append(gpa, .{
                .name = try gpa.dupe(u8, prep.name),
                .spec = try gpa.dupe(u8, prep.spec),
            });
            continue;
        }

        const parsed = try splitPkgArg(gpa, arg);
        defer gpa.free(parsed.name);
        defer if (parsed.ver) |v| gpa.free(v);
        var ver_owned: ?[]u8 = null;
        defer if (ver_owned) |v| gpa.free(v);
        const ver: []const u8 = parsed.ver orelse blk: {
            ver_owned = try resolveLatest(io, gpa, parsed.name);
            break :blk ver_owned.?;
        };
        try upsertFfJson(gpa, io, parsed.name, ver);
        try directs.append(gpa, .{
            .name = try gpa.dupe(u8, parsed.name),
            .spec = try gpa.dupe(u8, ver),
        });
    }
    try resolveTree(gpa, io, directs.items);
}

const PkgArg = struct { name: []u8, ver: ?[]u8 };

fn splitPkgArg(gpa: Alloc, arg: []const u8) !PkgArg {
    var at: ?usize = null;
    var i: usize = 1;
    while (i < arg.len) : (i += 1) {
        if (arg[i] == '@') at = i;
    }
    if (at) |idx| {
        return .{ .name = try gpa.dupe(u8, arg[0..idx]), .ver = try gpa.dupe(u8, arg[idx + 1 ..]) };
    }
    return .{ .name = try gpa.dupe(u8, arg), .ver = null };
}

fn resolveLatest(io: Io, gpa: Alloc, name: []const u8) ![]u8 {
    const url = try std.fmt.allocPrint(gpa, "https://registry.npmjs.org/{s}/latest", .{name});
    defer gpa.free(url);
    const body = try curlToAlloc(gpa, io, url);
    defer gpa.free(body);
    const j = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch
        cli.failWithHint("unexpected response from the npm registry for '{s}'", .{name}, "check the package name, or pin an exact version", .{});
    defer j.deinit();
    if (j.value != .object) cli.failWithHint("malformed registry data for '{s}'", .{name}, "pin an exact version in ff.json", .{});
    const v = (j.value.object.get("version") orelse
        cli.failWithHint("no 'version' in registry data for '{s}'", .{name}, "pin an exact version in ff.json", .{}));
    if (v != .string) cli.failWithHint("malformed registry data for '{s}'", .{name}, "pin an exact version in ff.json", .{});
    return try gpa.dupe(u8, v.string);
}

// Shared resolve+install+lock path. Pins borrowed; the tree owns everything.
fn resolveTree(gpa: Alloc, io: Io, directs: []const Pin) !void {
    var tree = Tree.init(gpa, io);
    defer tree.deinit();
    for (directs) |d| {
        if (isDirectSpec(d.spec)) {
            const r = try tree.requireDirect(d.name, d.spec, "ff.json");
            gpa.free(r.name);
            gpa.free(r.spec);
        } else {
            try tree.requireExact(io, d.name, d.spec, "ff.json");
        }
    }
    try tree.walk(io);
    var it = tree.chosen.iterator();
    while (it.next()) |kv| {
        const c = kv.value_ptr;
        try installDist(io, gpa, kv.key_ptr.*, c.version, c.tarball, c.integrity, c.stage);
    }
    try tree.writeLock(io);
    cli.ok("ff.lock written", .{});
}

fn upsertFfJson(gpa: Alloc, io: Io, name: []const u8, ver: []const u8) !void {
    const dir = Io.Dir.cwd();
    var root: std.json.Value = .{ .object = .{} };
    defer root.object.deinit(gpa);
    if (dir.readFileAlloc(io, "ff.json", gpa, .limited(1024 * 1024))) |old| {
        defer gpa.free(old);
        const p = std.json.parseFromSlice(std.json.Value, gpa, old, .{}) catch {
            cli.failWithHint("ff.json is not valid JSON", .{}, "fix or delete it before running 'ff imprint'", .{});
        };
        defer p.deinit();
        if (p.value != .object) cli.fail("ff.json must be a JSON object", .{});
        root = try dupeValue(gpa, p.value);
        std.debug.assert(root.object.count() == p.value.object.count());
    } else |_| {
        try root.object.put(gpa, try gpa.dupe(u8, "name"), .{ .string = try gpa.dupe(u8, "my-app") });
        try root.object.put(gpa, try gpa.dupe(u8, "version"), .{ .string = try gpa.dupe(u8, "0.0.1") });
        try root.object.put(gpa, try gpa.dupe(u8, "main"), .{ .string = try gpa.dupe(u8, "main.js") });
    }
    var deps: *std.json.ObjectMap = undefined;
    if (root.object.getPtr("dependencies")) |d| {
        deps = &d.object;
    } else {
        try root.object.put(gpa, try gpa.dupe(u8, "dependencies"), .{ .object = .{} });
        deps = &root.object.getPtr("dependencies").?.object;
    }
    if (deps.getPtr(name)) |slot| {
        gpa.free(slot.string);
        slot.* = .{ .string = try gpa.dupe(u8, ver) };
    } else {
        try deps.put(gpa, try gpa.dupe(u8, name), .{ .string = try gpa.dupe(u8, ver) });
    }
    const out = try std.json.Stringify.valueAlloc(gpa, root, .{ .whitespace = .indent_2 });
    defer gpa.free(out);
    safe_open.atomicWriteNoFollow("ff.json.tmp", "ff.json", out) catch |err| {
        cli.failWithHint("cannot write ff.json: {s}", .{cli.fileErrText(err)}, "check disk space and permissions", .{});
    };
}

fn installAll(io: Io) !void {
    var gpa_state = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    const dir = Io.Dir.cwd();
    if (dir.readFileAlloc(io, "ff.lock", gpa, .limited(4 * 1024 * 1024))) |lock_src| {
        defer gpa.free(lock_src);
        if (std.json.parseFromSlice(std.json.Value, gpa, lock_src, .{})) |lock| {
            defer lock.deinit();
            if (lock.value.object.get("lockfileVersion")) |lv| {
                if (lv == .integer and lv.integer == 1) {
                    if (lock.value.object.get("packages")) |pkgs| {
                        if (pkgs == .object) {
                            try installFromLock(io, gpa, &pkgs.object);
                            cli.ok("installed from ff.lock — run 'ff start'", .{});
                            return;
                        }
                    }
                }
            }
            cli.bullet("ff.lock is not v2 — resolving from ff.json", .{});
        } else |_| {
            cli.bullet("ff.lock is not valid JSON — resolving from ff.json", .{});
        }
    } else |_| {}
    const ff = dir.readFileAlloc(io, "ff.json", gpa, .limited(1024 * 1024)) catch {
        cli.failWithHint("no ff.json in this directory", .{}, "run 'ff init' to create one", .{});
    };
    defer gpa.free(ff);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, ff, .{});
    defer p.deinit();
    if (p.value != .object) cli.fail("ff.json must be a JSON object", .{});
    const deps = if (p.value.object.get("dependencies")) |d| d.object else {
        cli.hint("no dependencies in ff.json — nothing to install", .{});
        return;
    };
    // Pins borrow from p (alive through resolveTree). The tree dupes all it keeps.
    var directs = std.ArrayList(Pin).empty;
    defer directs.deinit(gpa);
    var it = deps.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        try directs.append(gpa, .{ .name = kv.key_ptr.*, .spec = kv.value_ptr.string });
    }
    try resolveTree(gpa, io, directs.items);
    cli.ok("done — run 'ff start'", .{});
}

fn installFromLock(io: Io, gpa: Alloc, pkgs: *const std.json.ObjectMap) !void {
    const prefix = "node_modules/";
    var it = pkgs.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (!std.mem.startsWith(u8, key, prefix)) {
            cli.warn("skipping lock entry '{s}': expected node_modules/<name>", .{key});
            continue;
        }
        const name = key[prefix.len..];
        const e = kv.value_ptr.*;
        if (e != .object) {
            cli.failWithHint("ff.lock entry '{s}' is malformed", .{key}, "delete ff.lock and re-run 'ff imprint'", .{});
        }
        const version = lockStr(e.object, "version") orelse
            cli.failWithHint("ff.lock entry '{s}' is missing 'version'", .{key}, "delete ff.lock and re-run 'ff imprint'", .{});
        const tarball = lockStr(e.object, "resolved") orelse
            cli.failWithHint("ff.lock entry '{s}' is missing 'resolved'", .{key}, "delete ff.lock and re-run 'ff imprint'", .{});
        const integrity = lockStr(e.object, "integrity") orelse
            cli.failWithHint("ff.lock entry '{s}' is missing 'integrity'", .{key}, "delete ff.lock and re-run 'ff imprint'", .{});
        try installDist(io, gpa, name, version, tarball, integrity, null);
    }
}

fn lockStr(o: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    const v = o.get(field) orelse return null;
    return if (v == .string) v.string else null;
}

fn installDist(io: Io, gpa: Alloc, name: []const u8, version: []const u8, tarball: []const u8, integrity: []const u8, staged: ?[]const u8) !void {
    validatePkgName(name) catch {
        cli.failWithHint("invalid package name '{s}'", .{name}, "the lock or registry data is corrupt", .{});
    };

    cli.step("imprinting {s}@{s}", .{ name, version });
    const dir = Io.Dir.cwd();

    var own_stage: ?[]u8 = null;
    defer {
        if (own_stage) |s| {
            dir.deleteTree(io, s) catch {};
            gpa.free(s);
        }
    }

    const stage: []const u8 = staged orelse blk: {
        const safe = try safeName(gpa, name, version);
        defer gpa.free(safe);
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        var rand_hex: [16]u8 = undefined;
        const hex_chars = "0123456789abcdef";
        for (rand_bytes, 0..) |b, idx| {
            rand_hex[idx * 2] = hex_chars[b >> 4];
            rand_hex[idx * 2 + 1] = hex_chars[b & 0x0f];
        }
        const work_root = try std.fmt.allocPrint(gpa, "/tmp/ff-imp-{s}-{s}", .{ safe, rand_hex });
        defer gpa.free(work_root);
        dir.createDirPath(io, work_root) catch |err| {
            cli.failWithHint("cannot create '{s}': {s}", .{ work_root, cli.fileErrText(err) }, "check disk space and permissions", .{});
        };
        const tmp = try std.fmt.allocPrint(gpa, "{s}/pkg.tgz", .{work_root});
        defer gpa.free(tmp);
        const stage_path = try std.fmt.allocPrint(gpa, "{s}/stage", .{work_root});
        own_stage = stage_path;

        if (!isSafeCurlUrl(tarball)) {
            cli.failWithHint("refusing unsafe tarball URL '{s}'", .{tarball}, "only https:// URLs without control characters are allowed", .{});
        }
        try runCmd(io, &.{ "curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "-o", tmp, "--", tarball });
        defer dir.deleteFile(io, tmp) catch {};

        const data = dir.readFileAlloc(io, tmp, gpa, .limited(128 * 1024 * 1024)) catch |err| {
            cli.failWithHint("cannot read the downloaded tarball: {s}", .{cli.fileErrText(err)}, "check network/proxy and retry", .{});
        };
        defer gpa.free(data);
        verifyIntegrity(data, integrity);
        validateTarGzBytes(gpa, data) catch |err| {
            cli.failWithHint("refusing unsafe tarball ({s})", .{@errorName(err)}, "archive must contain only safe relative regular files and directories", .{});
        };

        dir.createDirPath(io, stage_path) catch |err| {
            cli.failWithHint("cannot create '{s}': {s}", .{ stage_path, cli.fileErrText(err) }, "check disk space and permissions", .{});
        };
        try runCmd(io, &.{ "tar", "-xzf", tmp, "-C", stage_path, "--strip-components=1" });
        break :blk stage_path;
    };

    const dest = try std.fmt.allocPrint(gpa, "node_modules/{s}", .{name});
    defer gpa.free(dest);
    safe_open.mkdirsRelNoFollow("node_modules") catch |err| {
        cli.failWithHint("refusing to use node_modules: {s}", .{cli.fileErrText(err)}, "ensure node_modules is a real directory, not a symlink", .{});
    };
    safe_open.removeNodeModuleNoFollow(name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => cli.failWithHint("refusing to replace '{s}': {s}", .{ dest, cli.fileErrText(err) }, "ensure node_modules contains no symlinks", .{}),
    };
    safe_open.mkdirsRelNoFollow(dest) catch |err| {
        cli.failWithHint("cannot create '{s}': {s}", .{ dest, cli.fileErrText(err) }, "check disk space and permissions", .{});
    };

    const pj_src = try std.fmt.allocPrint(gpa, "{s}/package.json", .{stage});
    defer gpa.free(pj_src);
    const pj_bytes = dir.readFileAlloc(io, pj_src, gpa, .limited(1024 * 1024)) catch {
        cli.failWithHint("package '{s}' has no package.json", .{name}, "the archive is not a valid package", .{});
    };
    defer gpa.free(pj_bytes);

    const pj_dst = try std.fmt.allocPrint(gpa, "{s}/package.json", .{dest});
    defer gpa.free(pj_dst);
    safe_open.writeFileNoFollow(pj_dst, pj_bytes, 0o644) catch |err| {
        cli.failWithHint("cannot write '{s}': {s}", .{ pj_dst, cli.fileErrText(err) }, "check disk space and permissions", .{});
    };

    // Route 1: root ESM closure (fail loud), then each subpath entry
    // isolated (warn + skip + partial cleanup). Empty root set: legacy
    // whole-tree copy (route 2, unchanged) — nanoid/valibot install
    // bit-identically through it.
    var entries = try collectImportEntries(io, gpa, stage);
    defer {
        for (entries.items) |e| {
            gpa.free(e.path);
            if (e.sub) |s| gpa.free(s);
        }
        entries.deinit(gpa);
    }
    var root_paths = std.ArrayList([]const u8).empty;
    defer root_paths.deinit(gpa);
    var sub_keys = std.ArrayList([]const u8).empty;
    defer sub_keys.deinit(gpa);
    for (entries.items) |e| {
        if (e.sub) |k| {
            if (!containsStr(sub_keys.items, k)) try sub_keys.append(gpa, k);
        } else {
            try root_paths.append(gpa, e.path);
        }
    }
    var n: usize = 0;
    if (root_paths.items.len > 0) {
        if (sub_keys.items.len > 0) {
            cli.bullet("esm entries: {d} root + {d} subpath", .{ root_paths.items.len, sub_keys.items.len });
        } else {
            cli.bullet("esm entries: {d} root", .{root_paths.items.len});
        }
        n += try copyClosure(io, gpa, stage, dest, name, root_paths.items, null);
    } else {
        n = gateAndCopyTree(io, gpa, stage, dest) catch |err| {
            if (err == error.NeedsNodeBuiltins) {
                cli.failWithHint("package '{s}' needs Node built-ins", .{name}, "only pure-JS ESM packages are supported", .{});
            }
            return err;
        };
    }
    for (sub_keys.items) |key| {
        var paths = std.ArrayList([]const u8).empty;
        defer paths.deinit(gpa);
        for (entries.items) |e| {
            if (e.sub) |k| {
                if (std.mem.eql(u8, k, key)) try paths.append(gpa, e.path);
            }
        }
        var written = std.ArrayList([]u8).empty;
        defer {
            for (written.items) |w| gpa.free(w);
            written.deinit(gpa);
        }
        const m = copyClosure(io, gpa, stage, dest, name, paths.items, &written) catch |err| {
            if (err == error.NeedsNodeBuiltins or err == error.MissingImport) {
                for (written.items) |w| dir.deleteFile(io, w) catch {};
                cli.warn("skipping subpath '{s}' ({s})", .{ key, @errorName(err) });
                continue;
            }
            return err;
        };
        n += m;
    }
    if (n == 0) {
        cli.failWithHint("package '{s}' has no copyable JS after the pure-ESM gate", .{name}, "only pure-JS ESM packages are supported", .{});
    }
    cli.ok("installed {s} ({d} files)", .{ dest, n });
}

fn safeName(gpa: Alloc, name: []const u8, version: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(gpa, "{s}-{s}", .{ name, version });
    defer gpa.free(raw);
    const out = try gpa.alloc(u8, raw.len);
    for (raw, 0..) |ch, i| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        out[i] = if (ok) ch else '_';
    }
    return out;
}

fn verifyIntegrity(data: []const u8, integrity: []const u8) void {
    const prefix = "sha512-";
    if (!std.mem.startsWith(u8, integrity, prefix)) {
        cli.failWithHint("unsupported integrity hash '{s}'", .{integrity}, "only sha512- SRI is supported", .{});
    }
    const enc = integrity[prefix.len..];
    const b64 = std.base64.standard.Decoder;
    const size = b64.calcSizeForSlice(enc) catch
        cli.failWithHint("malformed integrity hash '{s}'", .{integrity}, "the registry metadata looks corrupt", .{});
    if (size != 64) {
        cli.failWithHint("malformed integrity hash '{s}'", .{integrity}, "the registry metadata looks corrupt", .{});
    }
    var expected: [64]u8 = undefined;
    b64.decode(&expected, enc) catch
        cli.failWithHint("malformed integrity hash '{s}'", .{integrity}, "the registry metadata looks corrupt", .{});
    var h = std.crypto.hash.sha2.Sha512.init(.{});
    h.update(data);
    var digest: [64]u8 = undefined;
    h.final(&digest);
    // mem.eql, not constant-time: the digest is public registry data.
    if (!std.mem.eql(u8, &expected, &digest)) {
        cli.failWithHint("integrity check failed for the downloaded tarball", .{}, "clear node_modules and retry; check your network/proxy", .{});
    }
}

// ── Direct GitHub/Codeberg/tarball sources ────────────────────────────────

const ForgeKind = enum { github, codeberg };

const DirectSource = struct {
    kind: ?ForgeKind = null,
    owner: []const u8 = "",
    repo: []const u8 = "",
    ref: []const u8 = "HEAD",
    tarball: ?[]const u8 = null,
};

const DirectResult = struct {
    name: []u8,
    spec: []u8,
    added: bool,
};

const DirectPkg = struct {
    name: []u8,
    version: []u8,
    spec: []u8,
    tarball: []u8,
    integrity: []u8,
    stage: []u8,
    deps: std.ArrayList(Dep),
    stage_owned: bool = true,

    fn deinit(self: *DirectPkg, io: Io, gpa: Alloc) void {
        if (self.stage_owned) Io.Dir.cwd().deleteTree(io, self.stage) catch {};
        gpa.free(self.name);
        gpa.free(self.version);
        gpa.free(self.spec);
        gpa.free(self.tarball);
        gpa.free(self.integrity);
        gpa.free(self.stage);
        for (self.deps.items) |d| {
            gpa.free(d.name);
            gpa.free(d.spec);
        }
        self.deps.deinit(gpa);
    }
};

fn isDirectSpec(spec: []const u8) bool {
    return std.mem.startsWith(u8, spec, "github:") or
        std.mem.startsWith(u8, spec, "codeberg:") or
        std.mem.startsWith(u8, spec, "https://") or
        std.mem.startsWith(u8, spec, "git+https://");
}

pub fn parseDirectSpec(spec: []const u8) error{InvalidSource}!DirectSource {
    if (std.mem.startsWith(u8, spec, "github:")) return parseOwnerRepo(spec[7..], .github);
    if (std.mem.startsWith(u8, spec, "codeberg:")) return parseOwnerRepo(spec[9..], .codeberg);

    var s = spec;
    if (std.mem.startsWith(u8, s, "git+")) s = s[4..];
    if (!std.mem.startsWith(u8, s, "https://")) return error.InvalidSource;

    if (std.mem.endsWith(u8, s, ".tar.gz") or std.mem.endsWith(u8, s, ".tgz")) {
        if (std.mem.indexOfAny(u8, s, " \t\r\n") != null) return error.InvalidSource;
        return .{ .tarball = s };
    }
    if (std.mem.startsWith(u8, s, "https://github.com/")) return parseOwnerRepo(s[19..], .github);
    if (std.mem.startsWith(u8, s, "https://codeberg.org/")) return parseOwnerRepo(s[21..], .codeberg);
    return error.InvalidSource;
}

fn parseOwnerRepo(body: []const u8, kind: ForgeKind) error{InvalidSource}!DirectSource {
    var ref: []const u8 = "HEAD";
    var path = body;
    if (std.mem.indexOfScalar(u8, path, '#')) |i| {
        ref = path[i + 1 ..];
        path = path[0..i];
    }
    if (path.len == 0 or !validRef(ref)) return error.InvalidSource;

    var p = path;
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    const slash = std.mem.indexOfScalar(u8, p, '/') orelse return error.InvalidSource;
    const owner = p[0..slash];
    var repo = p[slash + 1 ..];
    if (std.mem.indexOfScalar(u8, repo, '/') != null) return error.InvalidSource;
    if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - 4];
    if (!validNamePart(owner) or !validNamePart(repo)) return error.InvalidSource;

    return .{ .kind = kind, .owner = owner, .repo = repo, .ref = ref };
}

fn validNamePart(s: []const u8) bool {
    if (s.len == 0 or s.len > 100) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    return true;
}

fn validRef(s: []const u8) bool {
    if (s.len == 0 or s.len > 200) return false;
    if (s[0] == '/' or s[s.len - 1] == '/') return false;
    var prev_slash = false;
    for (s) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-' or
            ch == '/' or ch == '+' or ch == '~';
        if (!ok) return false;
        if (ch == '/') {
            if (prev_slash) return false;
            prev_slash = true;
        } else {
            prev_slash = false;
        }
    }
    if (std.mem.indexOf(u8, s, "..") != null) return false;
    return true;
}

fn archiveUrl(gpa: Alloc, src: DirectSource) ![]u8 {
    if (src.tarball) |t| return gpa.dupe(u8, t);
    return switch (src.kind.?) {
        .github => std.fmt.allocPrint(gpa, "https://codeload.github.com/{s}/{s}/tar.gz/{s}", .{ src.owner, src.repo, src.ref }),
        .codeberg => std.fmt.allocPrint(gpa, "https://codeberg.org/{s}/{s}/archive/{s}.tar.gz", .{ src.owner, src.repo, src.ref }),
    };
}

fn formatDirectSpec(gpa: Alloc, src: DirectSource) ![]u8 {
    if (src.tarball) |t| return gpa.dupe(u8, t);
    const kind = switch (src.kind.?) {
        .github => "github",
        .codeberg => "codeberg",
    };
    if (std.mem.eql(u8, src.ref, "HEAD")) {
        return std.fmt.allocPrint(gpa, "{s}:{s}/{s}", .{ kind, src.owner, src.repo });
    }
    return std.fmt.allocPrint(gpa, "{s}:{s}/{s}#{s}", .{ kind, src.owner, src.repo, src.ref });
}

pub fn validatePkgName(name: []const u8) error{InvalidPackageName}!void {
    if (name.len == 0 or name.len > 214) return error.InvalidPackageName;
    var rest = name;
    if (name[0] == '@') {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return error.InvalidPackageName;
        if (slash <= 1 or slash == name.len - 1) return error.InvalidPackageName;
        if (!validNamePart(name[1..slash])) return error.InvalidPackageName;
        rest = name[slash + 1 ..];
        if (std.mem.indexOfScalar(u8, rest, '/') != null) return error.InvalidPackageName;
    }
    if (!validNamePart(rest)) return error.InvalidPackageName;
}

fn computeIntegrity(gpa: Alloc, data: []const u8) ![]u8 {
    var h = std.crypto.hash.sha2.Sha512.init(.{});
    h.update(data);
    var digest: [64]u8 = undefined;
    h.final(&digest);
    const prefix = "sha512-";
    const b64_len = std.base64.standard.Encoder.calcSize(digest.len);
    const out = try gpa.alloc(u8, prefix.len + b64_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], &digest);
    return out;
}

fn prepareDirect(io: Io, gpa: Alloc, spec: []const u8) !DirectPkg {
    const src = parseDirectSpec(spec) catch {
        cli.failWithHint("unsupported package source '{s}'", .{spec}, "use github:owner/repo[#ref], codeberg:owner/repo[#ref], or an https .tar.gz URL", .{});
    };

    const tarball = try archiveUrl(gpa, src);
    defer gpa.free(tarball);
    const normalized = try formatDirectSpec(gpa, src);
    defer gpa.free(normalized);

    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/ff-src-{x}.tgz", .{nonce});
    defer gpa.free(tmp);
    const stage = try std.fmt.allocPrint(gpa, "/tmp/ff-src-{x}", .{nonce});
    defer gpa.free(stage);
    const dir = Io.Dir.cwd();

    if (!isSafeCurlUrl(tarball)) {
        cli.failWithHint("refusing unsafe archive URL '{s}'", .{tarball}, "only https:// URLs without control characters are allowed", .{});
    }
    try runCmd(io, &.{ "curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "-o", tmp, "--", tarball });
    defer dir.deleteFile(io, tmp) catch {};

    const data = dir.readFileAlloc(io, tmp, gpa, .limited(128 * 1024 * 1024)) catch |err| {
        cli.failWithHint("cannot read the downloaded archive: {s}", .{cli.fileErrText(err)}, "check network/proxy and retry", .{});
    };
    defer gpa.free(data);
    validateTarGzBytes(gpa, data) catch |err| {
        cli.failWithHint("refusing unsafe archive ({s})", .{@errorName(err)}, "archive must contain only safe relative regular files and directories", .{});
    };

    const integrity = try computeIntegrity(gpa, data);
    defer gpa.free(integrity);

    dir.deleteTree(io, stage) catch {};
    dir.deleteFile(io, stage) catch {};
    dir.createDirPath(io, stage) catch |err| {
        cli.failWithHint("cannot create '{s}': {s}", .{ stage, cli.fileErrText(err) }, "check disk space and permissions", .{});
    };
    errdefer dir.deleteTree(io, stage) catch {};
    try runCmd(io, &.{ "tar", "-xzf", tmp, "-C", stage, "--strip-components=1" });

    const pj_path = try std.fmt.allocPrint(gpa, "{s}/package.json", .{stage});
    defer gpa.free(pj_path);
    const pj_src = dir.readFileAlloc(io, pj_path, gpa, .limited(1024 * 1024)) catch {
        cli.failWithHint("no package.json at the archive root for '{s}'", .{spec}, "only single-package repositories are supported (no monorepo subdirs)", .{});
    };
    defer gpa.free(pj_src);

    const pj = std.json.parseFromSlice(std.json.Value, gpa, pj_src, .{}) catch {
        cli.failWithHint("package.json in '{s}' is not valid JSON", .{spec}, "fix the package manifest and retry", .{});
    };
    defer pj.deinit();
    if (pj.value != .object) cli.fail("package.json in '{s}' must be a JSON object", .{spec});

    const nv = pj.value.object.get("name") orelse
        cli.failWithHint("package.json in '{s}' has no 'name'", .{spec}, "add a name field to the repository's package.json", .{});
    if (nv != .string) cli.fail("package.json in '{s}' has a non-string 'name'", .{spec});

    const name = try gpa.dupe(u8, nv.string);
    errdefer gpa.free(name);
    validatePkgName(name) catch {
        cli.failWithHint("package.json name '{s}' is not a valid package name", .{name}, "use letters, digits, '.', '_', '-', and an optional @scope/", .{});
    };

    const version = blk: {
        if (pj.value.object.get("version")) |v| {
            if (v == .string and v.string.len > 0) break :blk try gpa.dupe(u8, v.string);
        }
        break :blk try gpa.dupe(u8, "0.0.0");
    };
    errdefer gpa.free(version);

    var deps = std.ArrayList(Dep).empty;
    errdefer {
        for (deps.items) |d| {
            gpa.free(d.name);
            gpa.free(d.spec);
        }
        deps.deinit(gpa);
    }
    try collectDepMap(gpa, pj.value, "dependencies", false, &deps);
    try collectDepMap(gpa, pj.value, "optionalDependencies", true, &deps);
    warnPeers(name, pj.value);

    const spec_copy = try gpa.dupe(u8, normalized);
    errdefer gpa.free(spec_copy);
    const tarball_copy = try gpa.dupe(u8, tarball);
    errdefer gpa.free(tarball_copy);
    const integrity_copy = try gpa.dupe(u8, integrity);
    errdefer gpa.free(integrity_copy);
    const stage_copy = try gpa.dupe(u8, stage);
    errdefer gpa.free(stage_copy);

    return .{
        .name = name,
        .version = version,
        .spec = spec_copy,
        .tarball = tarball_copy,
        .integrity = integrity_copy,
        .stage = stage_copy,
        .deps = deps,
    };
}

const Tree = struct {
    gpa: Alloc,
    io: Io,
    chosen: std.StringHashMap(Chosen),
    packs: std.StringHashMap(std.json.Parsed(std.json.Value)),
    visiting: std.ArrayList([]u8),

    fn init(gpa: Alloc, io: Io) Tree {
        return .{
            .gpa = gpa,
            .io = io,
            .chosen = std.StringHashMap(Chosen).init(gpa),
            .packs = std.StringHashMap(std.json.Parsed(std.json.Value)).init(gpa),
            .visiting = std.ArrayList([]u8).empty,
        };
    }

    fn deinit(self: *Tree) void {
        var it = self.chosen.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.freeChosen(kv.value_ptr);
        }
        self.chosen.deinit();
        var pi = self.packs.iterator();
        while (pi.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            kv.value_ptr.deinit();
        }
        self.packs.deinit();
        for (self.visiting.items) |v| self.gpa.free(v);
        self.visiting.deinit(self.gpa);
    }

    fn freeChosen(self: *Tree, c: *Chosen) void {
        if (c.stage) |s| {
            Io.Dir.cwd().deleteTree(self.io, s) catch {};
            self.gpa.free(s);
        }
        if (c.source) |s| self.gpa.free(s);
        self.gpa.free(c.version);
        self.gpa.free(c.tarball);
        self.gpa.free(c.integrity);
        self.gpa.free(c.parent);
        for (c.deps.items) |d| {
            self.gpa.free(d.name);
            self.gpa.free(d.spec);
        }
        c.deps.deinit(self.gpa);
    }

    // Seed an exact pin. Directs are seeded first, so they always win.
    fn requireExact(self: *Tree, io: Io, name: []const u8, version: []const u8, parent: []const u8) !void {
        if (self.chosen.get(name) != null) return;
        const doc = try fetchVersionDoc(self.gpa, io, name, version);
        defer doc.deinit();
        try self.chooseOwned(name, version, parent, false, doc.value);
    }

    fn requireDirect(self: *Tree, expected: ?[]const u8, spec: []const u8, parent: []const u8) !DirectResult {
        const gpa = self.gpa;

        if (expected) |n| {
            if (self.chosen.get(n) != null) {
                return .{
                    .name = try gpa.dupe(u8, n),
                    .spec = try gpa.dupe(u8, spec),
                    .added = false,
                };
            }
        }

        var p = try prepareDirect(self.io, gpa, spec);
        defer p.deinit(self.io, gpa);

        if (expected) |n| {
            if (!std.mem.eql(u8, n, p.name)) {
                cli.failWithHint("'{s}' provides package '{s}', not '{s}'", .{ spec, p.name, n }, "fix the dependency key in ff.json or the repository's package.json", .{});
            }
        }

        if (self.chosen.get(p.name) != null) {
            if (expected == null) {
                cli.failWithHint("package '{s}' is already pinned", .{p.name}, "remove the duplicate source argument", .{});
            }
            return .{
                .name = try gpa.dupe(u8, p.name),
                .spec = try gpa.dupe(u8, p.spec),
                .added = false,
            };
        }

        const key = try gpa.dupe(u8, p.name);
        errdefer gpa.free(key);

        var deps = std.ArrayList(Dep).empty;
        errdefer {
            for (deps.items) |d| {
                gpa.free(d.name);
                gpa.free(d.spec);
            }
            deps.deinit(gpa);
        }
        for (p.deps.items) |d| {
            try deps.append(gpa, .{
                .name = try gpa.dupe(u8, d.name),
                .spec = try gpa.dupe(u8, d.spec),
                .optional = d.optional,
            });
        }

        const version = try gpa.dupe(u8, p.version);
        errdefer gpa.free(version);
        const tarball = try gpa.dupe(u8, p.tarball);
        errdefer gpa.free(tarball);
        const integrity = try gpa.dupe(u8, p.integrity);
        errdefer gpa.free(integrity);
        const parent_copy = try gpa.dupe(u8, parent);
        errdefer gpa.free(parent_copy);
        const stage_copy = try gpa.dupe(u8, p.stage);
        errdefer gpa.free(stage_copy);
        const source_copy = try gpa.dupe(u8, p.spec);
        errdefer gpa.free(source_copy);
        const ret_name = try gpa.dupe(u8, p.name);
        errdefer gpa.free(ret_name);
        const ret_spec = try gpa.dupe(u8, p.spec);
        errdefer gpa.free(ret_spec);

        try self.chosen.put(key, .{
            .version = version,
            .tarball = tarball,
            .integrity = integrity,
            .parent = parent_copy,
            .optional = false,
            .deps = deps,
            .stage = stage_copy,
            .source = source_copy,
        });

        p.stage_owned = false;
        return .{ .name = ret_name, .spec = ret_spec, .added = true };
    }

    // Extract + DUPE everything the tree keeps; the doc is freed by the caller.
    fn chooseOwned(self: *Tree, name: []const u8, version: []const u8, parent: []const u8, optional: bool, doc: std.json.Value) !void {
        const gpa = self.gpa;
        if (doc != .object) cli.fail("registry metadata for '{s}' is malformed", .{name});
        const dist = doc.object.get("dist") orelse
            cli.fail("registry metadata for '{s}' has no 'dist'", .{name});
        if (dist != .object) cli.fail("registry metadata for '{s}' has a malformed 'dist'", .{name});
        const tarball = dist.object.get("tarball") orelse
            cli.failWithHint("'{s}' has no tarball url", .{name}, "the package may not be publishable", .{});
        if (tarball != .string) cli.fail("'{s}' has a malformed tarball url", .{name});
        const integrity = dist.object.get("integrity") orelse
            cli.failWithHint("'{s}' has no integrity hash", .{name}, "the registry metadata looks corrupt", .{});
        if (integrity != .string) cli.failWithHint("'{s}' has a malformed integrity hash", .{name}, "the registry metadata looks corrupt", .{});
        var deps = std.ArrayList(Dep).empty;
        errdefer {
            for (deps.items) |d| {
                gpa.free(d.name);
                gpa.free(d.spec);
            }
            deps.deinit(gpa);
        }
        try collectDepMap(gpa, doc, "dependencies", false, &deps);
        try collectDepMap(gpa, doc, "optionalDependencies", true, &deps);
        warnPeers(name, doc);
        try self.chosen.put(try gpa.dupe(u8, name), .{
            .version = try gpa.dupe(u8, version),
            .tarball = try gpa.dupe(u8, tarball.string),
            .integrity = try gpa.dupe(u8, integrity.string),
            .parent = try gpa.dupe(u8, parent),
            .optional = optional,
            .deps = deps,
        });
    }

    // Breadth-first over chosen deps until the tree is closed.
    // Queue + visiting hold OWNED dupes: map keys move on insert, so the
    // walk never borrows map-owned memory across a mutation.
    fn walk(self: *Tree, io: Io) !void {
        const gpa = self.gpa;
        var queue = std.ArrayList([]u8).empty;
        defer {
            for (queue.items) |q| gpa.free(q);
            queue.deinit(gpa);
        }
        var it = self.chosen.iterator();
        while (it.next()) |kv| try queue.append(gpa, try gpa.dupe(u8, kv.key_ptr.*));
        var head: usize = 0;
        while (head < queue.items.len) {
            const name = queue.items[head];
            head += 1;
            if (self.inStack(name)) {
                cli.failWithHint("cyclic dependency involving '{s}'", .{name}, "v1 does not support dependency cycles", .{});
            }
            try self.visiting.append(gpa, try gpa.dupe(u8, name));
            // Re-fetch entry every iteration: inserts may realloc the map.
            var i: usize = 0;
            for (0..4096) |_| {
                const e = self.chosen.getPtr(name) orelse return error.MissingPackage;
                if (i >= e.deps.items.len) break;
                const dd = e.deps.items[i];
                i += 1;
                // Dupe before the call: requireRange may insert (realloc).
                const need_name = try gpa.dupe(u8, dd.name);
                errdefer gpa.free(need_name);
                const need_spec = try gpa.dupe(u8, dd.spec);
                errdefer gpa.free(need_spec);
                try self.requireRange(io, name, need_name, need_spec, dd.optional, &queue);
                gpa.free(need_name);
                gpa.free(need_spec);
            }
            const v = self.visiting.pop();
            gpa.free(v.?);
        }
    }

    fn inStack(self: *Tree, name: []const u8) bool {
        for (self.visiting.items) |v| {
            if (std.mem.eql(u8, v, name)) return true;
        }
        return false;
    }

    fn requireRange(self: *Tree, io: Io, parent: []const u8, name: []const u8, spec: []const u8, optional: bool, queue: *std.ArrayList([]u8)) !void {
        const gpa = self.gpa;

        if (isDirectSpec(spec)) {
            if (self.chosen.getPtr(name)) |have| {
                if (have.source) |src| {
                    if (!std.mem.eql(u8, src, spec)) {
                        cli.warn("'{s}' requested as '{s}' but pinned as '{s}'", .{ name, spec, src });
                    }
                } else {
                    cli.warn("'{s}' requested from '{s}' but already pinned from npm", .{ name, spec });
                }
                return;
            }
            const r = try self.requireDirect(name, spec, parent);
            gpa.free(r.name);
            gpa.free(r.spec);
            if (r.added) try queue.append(gpa, try gpa.dupe(u8, name));
            return;
        }

        if (self.chosen.getPtr(name)) |have| {
            // Read-only use of the pointer: no map mutation before return.
            const have_v = semver.parseVersion(have.version) catch
                cli.fail("pinned version '{s}' is not valid semver", .{have.version});
            const ok = semver.satisfies(have_v, spec) catch |err| {
                if (err == error.UnsupportedRange) {
                    cli.failWithHint("'{s}' needs '{s}@{s}' (unsupported range syntax)", .{ parent, name, spec }, "pin an exact version in ff.json", .{});
                }
                cli.fail("cannot resolve '{s}@{s}' needed by '{s}': {s}", .{ name, spec, parent, @errorName(err) });
            };
            if (ok) {
                if (!optional) have.optional = false;
                return;
            }
            if (optional) {
                cli.bullet("skip optional {s}@{s} (have {s} via {s})", .{ name, spec, have.version, have.parent });
                return;
            }
            cli.failWithHint("'{s}' needs '{s}@{s}' but {s} is pinned via '{s}'", .{ parent, name, spec, have.version, have.parent }, "pin \"{s}\" in ff.json dependencies to override", .{name});
        }
        const pack = try self.getPack(io, name);
        const versions = pack.object.get("versions") orelse
            cli.fail("registry metadata for '{s}' has no versions", .{name});
        if (versions != .object) cli.fail("registry metadata for '{s}' has malformed versions", .{name});
        var list = std.ArrayList([]const u8).empty;
        defer list.deinit(gpa);
        var vit = versions.object.iterator();
        while (vit.next()) |kv| try list.append(gpa, kv.key_ptr.*);
        const pick = try semver.maxSatisfying(list.items, spec) orelse {
            if (optional) {
                cli.bullet("skip optional {s}@{s}: no satisfying version", .{ name, spec });
                return;
            }
            cli.failWithHint("no version of '{s}' satisfies '{s}' (needed by '{s}')", .{ name, spec, parent }, "pin a compatible version in ff.json", .{});
        };
        const entry = versions.object.get(pick).?;
        if (entry != .object) cli.fail("registry metadata for '{s}@{s}' is malformed", .{ name, pick });
        // entry borrows from the run-long pack cache; chooseOwned dupes out.
        try self.chooseOwned(name, pick, parent, optional, entry);
        try queue.append(gpa, try gpa.dupe(u8, name));
    }

    fn getPack(self: *Tree, io: Io, name: []const u8) !std.json.Value {
        if (self.packs.get(name)) |p| return p.value;
        const url = try std.fmt.allocPrint(self.gpa, "https://registry.npmjs.org/{s}", .{name});
        defer self.gpa.free(url);
        cli.step("resolving {s}", .{name});
        const body = try curlToAllocH(self.gpa, io, url, &.{ "-H", "Accept: application/vnd.npm.install-v1+json" });
        defer self.gpa.free(body);
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, body, .{}) catch
            cli.failWithHint("unexpected response from the npm registry for '{s}'", .{name}, "the registry may be down; retry shortly", .{});
        errdefer parsed.deinit();
        if (parsed.value != .object) cli.failWithHint("unexpected registry data for '{s}'", .{name}, "the package may not exist", .{});
        try self.packs.put(try self.gpa.dupe(u8, name), parsed);
        return self.packs.get(name).?.value;
    }

    fn writeLock(self: *Tree, io: Io) !void {
        const gpa = self.gpa;
        const dir = Io.Dir.cwd();
        var migrated = false;
        if (dir.readFileAlloc(io, "ff.lock", gpa, .limited(4 * 1024 * 1024))) |old| {
            defer gpa.free(old);
            const ok_v2 = if (std.json.parseFromSlice(std.json.Value, gpa, old, .{})) |p| blk: {
                defer p.deinit();
                break :blk if (p.value.object.get("lockfileVersion")) |lv| (lv == .integer and lv.integer == 1) else false;
            } else |_| false;
            if (!ok_v2) migrated = true;
        } else |_| {}
        var project_name: []const u8 = "my-app";
        var project_ver: []const u8 = "0.0.1";
        var ff_doc: ?std.json.Parsed(std.json.Value) = null;
        if (dir.readFileAlloc(io, "ff.json", gpa, .limited(1024 * 1024))) |ff| {
            defer gpa.free(ff);
            if (std.json.parseFromSlice(std.json.Value, gpa, ff, .{})) |p| {
                ff_doc = p;
                if (p.value == .object) {
                    if (p.value.object.get("name")) |n| {
                        if (n == .string) project_name = n.string;
                    }
                    if (p.value.object.get("version")) |v| {
                        if (v == .string) project_ver = v.string;
                    }
                }
            } else |_| {}
        } else |_| {}
        defer if (ff_doc) |*p| p.deinit();
        var root: std.json.Value = .{ .object = .{} };
        defer root.object.deinit(gpa);
        try root.object.put(gpa, try gpa.dupe(u8, "name"), .{ .string = try gpa.dupe(u8, project_name) });
        try root.object.put(gpa, try gpa.dupe(u8, "version"), .{ .string = try gpa.dupe(u8, project_ver) });
        try root.object.put(gpa, try gpa.dupe(u8, "lockfileVersion"), .{ .integer = 1 });
        try root.object.put(gpa, try gpa.dupe(u8, "packages"), .{ .object = .{} });
        // All root puts done before borrowing: no root mutation in the loop.
        var pkgs_ptr = &root.object.getPtr("packages").?.object;
        var it = self.chosen.iterator();
        while (it.next()) |kv| {
            const c = kv.value_ptr;
            const key = try std.fmt.allocPrint(gpa, "node_modules/{s}", .{kv.key_ptr.*});
            defer gpa.free(key);
            var entry: std.json.ObjectMap = .{};
            try entry.put(gpa, "version", .{ .string = try gpa.dupe(u8, c.version) });
            try entry.put(gpa, "resolved", .{ .string = try gpa.dupe(u8, c.tarball) });
            try entry.put(gpa, "integrity", .{ .string = try gpa.dupe(u8, c.integrity) });
            if (c.optional) try entry.put(gpa, "optional", .{ .bool = true });
            if (c.source) |s| try entry.put(gpa, "source", .{ .string = try gpa.dupe(u8, s) });
            var req: std.json.ObjectMap = .{};
            for (c.deps.items) |d| {
                // Optional deps skipped at resolve time are simply absent.
                if (self.chosen.get(d.name)) |have| {
                    try req.put(gpa, try gpa.dupe(u8, d.name), .{ .string = try gpa.dupe(u8, have.version) });
                }
            }
            try entry.put(gpa, "requires", .{ .object = req });
            try pkgs_ptr.put(gpa, try gpa.dupe(u8, key), .{ .object = entry });
        }
        const out = try std.json.Stringify.valueAlloc(gpa, root, .{ .whitespace = .indent_2 });
        defer gpa.free(out);
        safe_open.atomicWriteNoFollow("ff.lock.tmp", "ff.lock", out) catch |err| {
            cli.failWithHint("cannot write ff.lock: {s}", .{cli.fileErrText(err)}, "check disk space and permissions", .{});
        };
        if (migrated) cli.bullet("migrated ff.lock to v2 format", .{});
    }
};

fn collectDepMap(gpa: Alloc, doc: std.json.Value, field: []const u8, optional: bool, out: *std.ArrayList(Dep)) !void {
    if (doc != .object) cli.fail("registry metadata is malformed", .{});
    const d = doc.object.get(field) orelse return;
    if (d != .object) return;
    var it = d.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        try out.append(gpa, .{
            .name = try gpa.dupe(u8, kv.key_ptr.*),
            .spec = try gpa.dupe(u8, kv.value_ptr.string),
            .optional = optional,
        });
    }
}

fn warnPeers(pkg: []const u8, doc: std.json.Value) void {
    if (doc != .object) return;
    const d = doc.object.get("peerDependencies") orelse return;
    if (d != .object or d.object.count() == 0) return;
    std.debug.print("  note {s}: peerDependencies skipped in v1 (", .{pkg});
    var it = d.object.iterator();
    var first = true;
    while (it.next()) |kv| {
        if (!first) std.debug.print(", ", .{});
        std.debug.print("{s}", .{kv.key_ptr.*});
        first = false;
    }
    std.debug.print(")\n", .{});
}

fn fetchVersionDoc(gpa: Alloc, io: Io, name: []const u8, version: []const u8) !std.json.Parsed(std.json.Value) {
    const url = try std.fmt.allocPrint(gpa, "https://registry.npmjs.org/{s}/{s}", .{ name, version });
    defer gpa.free(url);
    const body = try curlToAlloc(gpa, io, url);
    defer gpa.free(body);
    return std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch
        cli.failWithHint("unexpected response from the npm registry for '{s}@{s}'", .{ name, version }, "the package or version may not exist", .{});
}

fn isSkippedTreeDir(name: []const u8) bool {
    for ([_][]const u8{ "test", "tests", "__tests__", "spec", "bin", "examples", "example", ".git" }) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
        if (std.mem.startsWith(u8, name, "test")) return true;
    }
    return false;
}

fn isJsFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".js") or std.mem.endsWith(u8, name, ".mjs");
}

fn gateSource(path: []const u8, src: []const u8) !void {
    for ([_][]const u8{
        "from \"node:",    "from 'node:",
        "from\"node:",     "from'node:",
        "from \"buffer\"", "from 'buffer'",
        "from\"buffer\"",  "from'buffer\"",
        "require(",        "module.exports",
        "exports.",
    }) |needle| {
        if (std.mem.indexOf(u8, src, needle) != null) {
            cli.warn("rejected {s}: needs {s} (pure-JS ESM only)", .{ path, needle });
            return error.NeedsNodeBuiltins;
        }
    }
}

const MAX_COPY_DEPTH: usize = 64;

fn gateAndCopyTree(io: Io, gpa: Alloc, stage_rel: []const u8, dest_rel: []const u8) !usize {
    var root = Io.Dir.cwd().openDir(io, stage_rel, .{ .iterate = true }) catch return 0;
    defer root.close(io);
    return gateAndCopyDirFd(io, gpa, Io.Dir.cwd(), root.handle, stage_rel, dest_rel, 0);
}

fn gateAndCopyDirFd(
    io: Io,
    gpa: Alloc,
    base: Io.Dir,
    dir_fd: std.posix.fd_t,
    stage_rel: []const u8,
    dest_rel: []const u8,
    depth: usize,
) !usize {
    if (depth >= MAX_COPY_DEPTH) return error.PathTooDeep;
    var total: usize = 0;
    const d = Io.Dir{ .handle = dir_fd };
    var iter = d.iterate();
    while (iter.next(io) catch null) |e| {
        if (e.kind == .sym_link) continue;
        const s_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ stage_rel, e.name });
        defer gpa.free(s_path);
        const d_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dest_rel, e.name });
        defer gpa.free(d_path);
        if (e.kind == .directory) {
            if (isSkippedTreeDir(e.name)) continue;
            const child_fd = safe_open.openSubdirNoFollow(dir_fd, e.name) catch continue;
            defer _ = std.c.close(child_fd);
            total += try gateAndCopyDirFd(io, gpa, base, child_fd, s_path, d_path, depth + 1);
        } else if ((e.kind == .file or e.kind == .unknown) and isJsFile(e.name)) {
            const src = safe_open.readRegularFileRelNoFollow(dir_fd, e.name, gpa, 4 * 1024 * 1024) catch continue;
            defer gpa.free(src);
            try gateSource(s_path, src);
            if (std.fs.path.dirname(d_path)) |parent| {
                try safe_open.mkdirsNoFollow(parent);
            }
            try safe_open.writeFileNoFollow(d_path, src, 0o644);
            total += 1;
        }
    }
    return total;
}

// An ESM-closure entry: manifest target + the exports key it came from
// (null = root entry: module field, root string/import). Both owned.
const Entry = struct {
    path: []u8,
    sub: ?[]u8,
};

// ESM-closure entries: manifest `exports.*.import` targets plus the
// top-level `module` field (ESM by convention). Only loadable-looking
// targets (.js/.mjs/.cjs/extensionless — see isLoadableTarget) qualify:
// data values like the "./package.json" self-reference must never route a
// package into the closure path with nothing copyable (that produced
// EmptyPackage for nanoid, which has zero import conditions and one
// self-reference). Subpath `default`-only entries are deliberately NOT
// collected.
fn isLoadableTarget(target: []const u8) bool {
    if (std.mem.endsWith(u8, target, ".js")) return true;
    if (std.mem.endsWith(u8, target, ".mjs")) return true;
    if (std.mem.endsWith(u8, target, ".cjs")) return true;
    const base = std.fs.path.basename(target);
    return std.mem.indexOfScalar(u8, base, '.') == null;
}

fn isSafeRelTarget(target: []const u8) bool {
    if (target.len == 0) return false;
    if (target[0] == '/' or target[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, target, 0) != null) return false;
    if (std.mem.indexOfScalar(u8, target, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn collectImportEntries(io: Io, gpa: Alloc, stage: []const u8) !std.ArrayList(Entry) {
    var out = std.ArrayList(Entry).empty;
    errdefer {
        for (out.items) |e| {
            gpa.free(e.path);
            if (e.sub) |s| gpa.free(s);
        }
        out.deinit(gpa);
    }
    const dir = Io.Dir.cwd();
    const pj_path = try std.fmt.allocPrint(gpa, "{s}/package.json", .{stage});
    defer gpa.free(pj_path);
    const pj_src = dir.readFileAlloc(io, pj_path, gpa, .limited(1024 * 1024)) catch return out;
    defer gpa.free(pj_src);
    const pj = std.json.parseFromSlice(std.json.Value, gpa, pj_src, .{}) catch return out;
    defer pj.deinit();
    if (pj.value != .object) return out;
    if (pj.value.object.get("module")) |m| {
        if (m == .string and isSafeRelTarget(m.string) and isLoadableTarget(m.string)) {
            try out.append(gpa, .{ .path = try gpa.dupe(u8, m.string), .sub = null });
        }
    }
    const ex = pj.value.object.get("exports") orelse return out;
    if (ex == .string) {
        if (isSafeRelTarget(ex.string) and isLoadableTarget(ex.string)) try out.append(gpa, .{ .path = try gpa.dupe(u8, ex.string), .sub = null });
        return out;
    }
    if (ex != .object) return out;
    var it = ex.object.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "./package.json")) continue; // manifest self-reference, never code
        if (std.mem.indexOfScalar(u8, kv.key_ptr.*, '*') != null) {
            cli.bullet("skip wildcard export {s} (v1)", .{kv.key_ptr.*});
            continue;
        }
        const v = kv.value_ptr.*;
        const is_root = std.mem.eql(u8, kv.key_ptr.*, ".");
        if (v == .string) {
            if (!isSafeRelTarget(v.string) or !isLoadableTarget(v.string)) continue;
            try out.append(gpa, .{
                .path = try gpa.dupe(u8, v.string),
                .sub = if (is_root) null else try gpa.dupe(u8, kv.key_ptr.*),
            });
        } else if (v == .object) {
            if (v.object.get("import")) |imp| {
                if (imp == .string and isSafeRelTarget(imp.string) and isLoadableTarget(imp.string)) {
                    try out.append(gpa, .{
                        .path = try gpa.dupe(u8, imp.string),
                        .sub = if (is_root) null else try gpa.dupe(u8, kv.key_ptr.*),
                    });
                }
            }
        }
    }
    return out;
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

// Lexically join a relative target onto a base file's directory.
// ("dist/sub/a.mjs" + "../b" -> "dist/b"). Escape above root -> BadImport.
fn joinRelPaths(gpa: Alloc, base_file: []const u8, target: []const u8) ![]u8 {
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(gpa);
    if (std.fs.path.dirname(base_file)) |bd| {
        var bit = std.mem.splitScalar(u8, bd, '/');
        while (bit.next()) |p| {
            if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
            try parts.append(gpa, p);
        }
    }
    var tit = std.mem.splitScalar(u8, target, '/');
    while (tit.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.items.len == 0) return error.BadImport;
            _ = parts.pop();
            continue;
        }
        try parts.append(gpa, p);
    }
    var total: usize = 0;
    for (parts.items, 0..) |p, i| {
        total += p.len;
        if (i + 1 < parts.items.len) total += 1;
    }
    if (total == 0) return error.BadImport;
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    var o: usize = 0;
    for (parts.items, 0..) |p, i| {
        @memcpy(out[o..][0..p.len], p);
        o += p.len;
        if (i + 1 < parts.items.len) {
            out[o] = '/';
            o += 1;
        }
    }
    return out;
}

fn isRelativeSpec(spec: []const u8) bool {
    return std.mem.startsWith(u8, spec, "./") or std.mem.startsWith(u8, spec, "../");
}

fn isIdChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '$';
}

fn matchWord(buf: []const u8, i: usize, w: []const u8) bool {
    if (i + w.len > buf.len) return false;
    if (!std.mem.eql(u8, buf[i..][0..w.len], w)) return false;
    if (i > 0 and (isIdChar(buf[i - 1]) or buf[i - 1] == '.')) return false;
    if (i + w.len < buf.len and isIdChar(buf[i + w.len])) return false;
    return true;
}

fn skipWs(buf: []const u8, i: usize) usize {
    var j = i;
    while (j < buf.len and (buf[j] == ' ' or buf[j] == '\t' or buf[j] == '\n' or buf[j] == '\r')) : (j += 1) {}
    return j;
}

fn readQuoted(src: []const u8, i: usize) ?struct { text: []const u8, end: usize } {
    if (i >= src.len) return null;
    const q = src[i];
    if (q != '"' and q != '\'') return null;
    var j = i + 1;
    while (j < src.len) {
        if (src[j] == '\\') {
            j += 2;
            continue;
        }
        if (src[j] == q) return .{ .text = src[i + 1 .. j], .end = j + 1 };
        j += 1;
    }
    return null;
}

fn skipQuoted(src: []const u8, i: usize) usize {
    if (readQuoted(src, i)) |r| return r.end;
    return src.len;
}

fn skipTemplate(src: []const u8, i: usize) usize {
    // src[i] == '`'. Tracks ${} depth + quotes inside expressions.
    // Limitation: nested template literals confuse depth counting, and regex
    // literals with quote-adjacent `from` text mis-scan. Either failure mode
    // is loud (MissingImport naming the path, or a runtime load error for a
    // missed dep) — never a silent hole. A `from` directly preceded by '.'
    // (method call like obj.from("x")) is rejected by matchWord's guard.
    var j = i + 1;
    var depth: usize = 0;
    var q: u8 = 0;
    while (j < src.len) {
        const ch = src[j];
        if (q != 0) {
            if (ch == '\\') {
                j += 2;
                continue;
            }
            if (ch == q) q = 0;
            j += 1;
            continue;
        }
        if (ch == '\\') {
            j += 2;
            continue;
        }
        if (ch == '`' and depth == 0) return j + 1;
        if ((ch == '"' or ch == '\'') and depth > 0) {
            q = ch;
            j += 1;
            continue;
        }
        if (ch == '$' and j + 1 < src.len and src[j + 1] == '{') {
            depth += 1;
            j += 2;
            continue;
        }
        if (ch == '{' and depth > 0) {
            depth += 1;
            j += 1;
            continue;
        }
        if (ch == '}' and depth > 0) {
            depth -= 1;
            j += 1;
            continue;
        }
        j += 1;
    }
    return src.len;
}

// Single-pass import scanner: code state only (comments, strings and
// template literals skipped). Recognizes `from "…"`, `import "…"`,
// `import("…")` and `export … from "…"` (via the from-keyword).
fn scanImports(gpa: Alloc, src: []const u8, out: *std.ArrayList([]u8)) !void {
    var i: usize = 0;
    const n = src.len;
    while (i < n) {
        const ch = src[i];
        if (ch == '/' and i + 1 < n and src[i + 1] == '/') {
            i += 2;
            while (i < n and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (ch == '/' and i + 1 < n and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < n and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = @min(i + 2, n);
            continue;
        }
        if (ch == '\'' or ch == '"') {
            i = skipQuoted(src, i);
            continue;
        }
        if (ch == '`') {
            i = skipTemplate(src, i);
            continue;
        }
        const kw: ?[]const u8 = if (matchWord(src, i, "from"))
            "from"
        else if (matchWord(src, i, "import"))
            "import"
        else if (matchWord(src, i, "export"))
            "export"
        else
            null;
        if (kw) |k| {
            const j = skipWs(src, i + k.len);
            var advanced = false;
            if (j < n and src[j] == '(') {
                const k2 = skipWs(src, j + 1);
                if (k2 < n and (src[k2] == '"' or src[k2] == '\'')) {
                    if (readQuoted(src, k2)) |r| {
                        try out.append(gpa, try gpa.dupe(u8, r.text));
                        i = r.end;
                        advanced = true;
                    }
                }
            } else if (j < n and (src[j] == '"' or src[j] == '\'')) {
                if (readQuoted(src, j)) |r| {
                    try out.append(gpa, try gpa.dupe(u8, r.text));
                    i = r.end;
                    advanced = true;
                }
            }
            if (!advanced) i += k.len;
        } else {
            i += 1;
        }
    }
}

// Copy exactly the ESM closure: entry files + transitively imported
// relative files. Bare/absolute specifiers belong to other packages (or are
// unsupported) and are ignored here — the runtime resolver owns them.
// Unresolvable relative targets warn-and-skip (likely scanner edge);
// files that resolve but are missing FAIL LOUD (concrete broken package).
// `written`, when non-null, collects every dest path written (owned dupes)
// so a failed subpath walk can clean up after itself.
fn copyClosure(
    io: Io,
    gpa: Alloc,
    stage: []const u8,
    dest: []const u8,
    pkg: []const u8,
    entries: []const []const u8,
    written: ?*std.ArrayList([]u8),
) !usize {
    const dir = Io.Dir.cwd();
    var stage_dir = try dir.openDir(io, stage, .{});
    defer stage_dir.close(io);
    var total: usize = 0;
    var queue = std.ArrayList([]u8).empty;
    defer {
        for (queue.items) |q| gpa.free(q);
        queue.deinit(gpa);
    }
    var seen = std.ArrayList([]u8).empty;
    defer {
        for (seen.items) |s| gpa.free(s);
        seen.deinit(gpa);
    }
    for (entries) |e| try queue.append(gpa, try gpa.dupe(u8, e));
    var head: usize = 0;
    while (head < queue.items.len) {
        const rel = queue.items[head];
        head += 1;
        if (containsStr(seen.items, rel)) continue;
        try seen.append(gpa, try gpa.dupe(u8, rel));
        const clean = if (std.mem.startsWith(u8, rel, "./")) rel[2..] else rel;
        if (!isSafeRelTarget(clean)) return error.InvalidImportTarget;
        const suffixes = [_][]const u8{ "", ".js", ".mjs", "/index.js", "/index.mjs" };
        const found: struct {
            logical: []u8,
            bytes: []u8,
        } = blk: {
            for (suffixes) |sfx| {
                const cand = try std.fmt.allocPrint(gpa, "{s}{s}", .{ clean, sfx });
                if (safe_open.readRegularFileRelNoFollow(stage_dir.handle, cand, gpa, 4 * 1024 * 1024)) |bytes| {
                    break :blk .{ .logical = cand, .bytes = bytes };
                } else |_| {
                    gpa.free(cand);
                }
            }
            if (written == null) {
                cli.failWithHint("'{s}' imports '{s}', which is missing from the package", .{ pkg, clean }, "the published package looks broken", .{});
            }
            cli.warn("missing imported file '{s}'", .{clean});
            return error.MissingImport;
        };
        defer gpa.free(found.logical);
        defer gpa.free(found.bytes);
        if (!isJsFile(found.logical)) {
            // Data entries (e.g. a re-exported package.json): acknowledged,
            // not copied. package.json itself is always copied by installDist.
            cli.bullet("skip non-JS entry {s}", .{found.logical});
            continue;
        }
        const dp = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dest, found.logical });
        defer gpa.free(dp);
        gateSource(dp, found.bytes) catch |err| {
            if (written == null and err == error.NeedsNodeBuiltins) {
                cli.failWithHint("'{s}' depends on Node built-ins", .{pkg}, "only pure-JS ESM packages are supported", .{});
            }
            return err;
        };
        if (std.fs.path.dirname(dp)) |parent| {
            safe_open.mkdirsRelNoFollow(parent) catch |err| {
                cli.failWithHint("cannot create '{s}': {s}", .{ parent, cli.fileErrText(err) }, "ensure node_modules contains no symlinks", .{});
            };
        }
        safe_open.writeFileNoFollow(dp, found.bytes, 0o644) catch |err| {
            cli.failWithHint("cannot write '{s}': {s}", .{ dp, cli.fileErrText(err) }, "check disk space and permissions", .{});
        };
        if (written) |w| try w.append(gpa, try gpa.dupe(u8, dp));
        total += 1;
        var specs = std.ArrayList([]u8).empty;
        defer {
            for (specs.items) |s| gpa.free(s);
            specs.deinit(gpa);
        }
        try scanImports(gpa, found.bytes, &specs);
        for (specs.items) |spec| {
            if (!isRelativeSpec(spec)) continue;
            const joined = joinRelPaths(gpa, found.logical, spec) catch |err| {
                cli.warn("cannot resolve '{s}' from '{s}' ({s})", .{ spec, found.logical, @errorName(err) });
                continue;
            };
            // Ownership to the queue; deduped at pop time via seen.
            errdefer gpa.free(joined);
            try queue.append(gpa, joined);
        }
    }
    return total;
}

fn curlToAlloc(gpa: Alloc, io: Io, url: []const u8) ![]u8 {
    return curlToAllocH(gpa, io, url, &.{});
}

fn curlToAllocH(gpa: Alloc, io: Io, url: []const u8, extra: []const []const u8) ![]u8 {
    if (!isSafeCurlUrl(url)) {
        cli.failWithHint("refusing unsafe URL '{s}'", .{url}, "only https:// URLs without control characters are allowed", .{});
    }
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https" });
    try argv.appendSlice(gpa, extra);
    try argv.append(gpa, "--");
    try argv.append(gpa, url);
    const res = std.process.run(gpa, io, .{ .argv = argv.items }) catch |err| {
        cli.failWithHint("cannot run 'curl': {s}", .{cli.fileErrText(err)}, "install curl or check your PATH", .{});
    };
    defer gpa.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        const detail = std.mem.trim(u8, res.stderr, " \r\n\t");
        if (detail.len > 0) cli.failWithHint("could not fetch {s}", .{url}, "{s}", .{detail});
        cli.failWithHint("could not fetch {s}", .{url}, "check your network/proxy; pin an exact version in ff.json", .{});
    }
    return res.stdout;
}

fn runCmd(io: Io, argv: []const []const u8) !void {
    var gpa_state = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        cli.failWithHint("cannot run '{s}': {s}", .{ argv[0], cli.fileErrText(err) }, "install it or check your PATH", .{});
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        cli.errorMsg("'{s}' failed", .{argv[0]});
        printIndented("stdout", res.stdout);
        printIndented("stderr", res.stderr);
        std.process.exit(1);
    }
}

// Dim, indented dump of a failed subprocess's output.
fn printIndented(label: []const u8, data: []const u8) void {
    const trimmed = std.mem.trimEnd(u8, data, "\r\n");
    if (trimmed.len == 0) return;
    if (cli.useColor()) {
        std.debug.print("  " ++ cli.dim ++ "--- {s} ---" ++ cli.reset ++ "\n", .{label});
    } else {
        std.debug.print("  --- {s} ---\n", .{label});
    }
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        if (cli.useColor()) {
            std.debug.print("  " ++ cli.dim ++ "| " ++ cli.reset ++ "{s}\n", .{line});
        } else {
            std.debug.print("  | {s}\n", .{line});
        }
    }
}

fn dupeValue(gpa: Alloc, v: std.json.Value) !std.json.Value {
    switch (v) {
        .null => return .null,
        .bool => |b| return .{ .bool = b },
        .integer => |i| return .{ .integer = i },
        .float => |f| return .{ .float = f },
        .number_string => |s| return .{ .number_string = try gpa.dupe(u8, s) },
        .string => |s| return .{ .string = try gpa.dupe(u8, s) },
        .array => |arr| {
            var out = std.json.Array.init(gpa);
            for (arr.items) |item| try out.append(try dupeValue(gpa, item));
            return .{ .array = out };
        },
        .object => |obj| {
            var out: std.json.ObjectMap = .{};
            var it = obj.iterator();
            while (it.next()) |kv| {
                try out.put(gpa, try gpa.dupe(u8, kv.key_ptr.*), try dupeValue(gpa, kv.value_ptr.*));
            }
            return .{ .object = out };
        },
    }
}

test "direct spec parsing and archive urls" {
    const gpa = std.testing.allocator;

    {
        const src = try parseDirectSpec("github:owner/repo#v1.2.3");
        try std.testing.expectEqual(ForgeKind.github, src.kind.?);
        try std.testing.expectEqualStrings("owner", src.owner);
        try std.testing.expectEqualStrings("repo", src.repo);
        try std.testing.expectEqualStrings("v1.2.3", src.ref);

        const url = try archiveUrl(gpa, src);
        defer gpa.free(url);
        try std.testing.expectEqualStrings("https://codeload.github.com/owner/repo/tar.gz/v1.2.3", url);

        const norm = try formatDirectSpec(gpa, src);
        defer gpa.free(norm);
        try std.testing.expectEqualStrings("github:owner/repo#v1.2.3", norm);
    }

    {
        const src = try parseDirectSpec("codeberg:owner/repo");
        try std.testing.expectEqual(ForgeKind.codeberg, src.kind.?);
        try std.testing.expectEqualStrings("HEAD", src.ref);

        const url = try archiveUrl(gpa, src);
        defer gpa.free(url);
        try std.testing.expectEqualStrings("https://codeberg.org/owner/repo/archive/HEAD.tar.gz", url);
    }

    {
        const src = try parseDirectSpec("https://github.com/owner/repo.git#main");
        try std.testing.expectEqualStrings("owner", src.owner);
        try std.testing.expectEqualStrings("repo", src.repo);
        try std.testing.expectEqualStrings("main", src.ref);
    }

    {
        const src = try parseDirectSpec("https://example.com/pkg.tar.gz");
        try std.testing.expect(src.tarball != null);

        const url = try archiveUrl(gpa, src);
        defer gpa.free(url);
        try std.testing.expectEqualStrings("https://example.com/pkg.tar.gz", url);
    }
}

test "direct spec rejects unsafe input" {
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("github:owner"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("github:owner/repo/extra"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("github:../repo"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("https://github.com/owner/repo/tree/main"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("http://example.com/pkg.tar.gz"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("github:owner/repo bad"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("ftp://example.com/pkg"));
    const cb = try parseDirectSpec("https://codeberg.org/owner/repo");
    try std.testing.expectEqual(ForgeKind.codeberg, cb.kind.?);
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("https://example.com/a b.tar.gz"));
    try std.testing.expectError(error.InvalidSource, parseDirectSpec("https://example.com/owner/repo"));
    try std.testing.expect(!validRef("a//b"));
    const formatted = try formatDirectSpec(std.testing.allocator, cb);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("codeberg:owner/repo", formatted);
}

test "isSafeRelTarget rejects path traversal and unsafe targets" {
    try std.testing.expect(isSafeRelTarget("dist/index.js"));
    try std.testing.expect(isSafeRelTarget("./lib/foo.mjs"));
    try std.testing.expect(!isSafeRelTarget(""));
    try std.testing.expect(!isSafeRelTarget("/etc/passwd"));
    try std.testing.expect(!isSafeRelTarget("../secret.js"));
    try std.testing.expect(!isSafeRelTarget("a/../../b.js"));
    try std.testing.expect(!isSafeRelTarget("a\\b.js"));
}

test "gateAndCopyTree skips symlinks and symlinked directories" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const base = "/tmp/ff_imprint_symlink_test";
    const cwd = Io.Dir.cwd();
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, base ++ "/stage/sub");
    try cwd.createDirPath(io, base ++ "/outside");
    defer cwd.deleteTree(io, base) catch {};

    try cwd.writeFile(io, .{ .sub_path = base ++ "/outside/secret.js", .data = "export const s = 1;\n" });
    try cwd.writeFile(io, .{ .sub_path = base ++ "/stage/ok.js", .data = "export const ok = 1;\n" });
    try cwd.symLink(io, base ++ "/outside/secret.js", base ++ "/stage/leak.js", .{});
    try cwd.symLink(io, base ++ "/outside", base ++ "/stage/linked_dir", .{});

    const copied = try gateAndCopyTree(io, std.testing.allocator, base ++ "/stage", base ++ "/dest");
    try std.testing.expectEqual(@as(usize, 1), copied);
    const ok_bytes = try cwd.readFileAlloc(io, base ++ "/dest/ok.js", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(ok_bytes);
    try std.testing.expectEqualStrings("export const ok = 1;\n", ok_bytes);
    try std.testing.expectError(error.FileNotFound, cwd.openFile(io, base ++ "/dest/leak.js", .{}));
    try std.testing.expectError(error.FileNotFound, cwd.openFile(io, base ++ "/dest/linked_dir/secret.js", .{}));
}

test "isSafeCurlUrl and validateTarBytes enforce https and safe archive entries" {
    try std.testing.expect(isSafeCurlUrl("https://registry.npmjs.org/pkg/-/pkg-1.0.0.tgz"));
    try std.testing.expect(!isSafeCurlUrl("http://example.com/pkg.tgz"));
    try std.testing.expect(!isSafeCurlUrl("file:///etc/passwd"));
    try std.testing.expect(!isSafeCurlUrl("-o/tmp/pwn"));
    try std.testing.expect(!isSafeCurlUrl("https://example.com/a b.tgz"));

    var buf: [1536]u8 = @splat(0);
    // Valid regular file entry
    @memcpy(buf[0..10], "pkg/ok.js\x00");
    @memcpy(buf[124..136], "00000000000\x00");
    buf[156] = '0';
    try std.testing.expect(validateTarBytes(&buf));

    // Reject path traversal
    @memset(&buf, 0);
    @memcpy(buf[0..13], "pkg/../x.js\x00\x00");
    buf[156] = '0';
    try std.testing.expect(!validateTarBytes(&buf));

    // Reject absolute path
    @memset(&buf, 0);
    @memcpy(buf[0..10], "/etc/evil\x00");
    buf[156] = '0';
    try std.testing.expect(!validateTarBytes(&buf));

    // Reject symlink ('2') and hardlink ('1')
    @memset(&buf, 0);
    @memcpy(buf[0..9], "pkg/link\x00");
    buf[156] = '2';
    try std.testing.expect(!validateTarBytes(&buf));
    buf[156] = '1';
    try std.testing.expect(!validateTarBytes(&buf));

    // PAX global header with comment=<sha> followed by regular file is valid
    var pax_buf: [2560]u8 = @splat(0);
    const pax_comment = "20 comment=abcdef12\n";
    @memcpy(pax_buf[0..14], "pax_global_h\x00\x00");
    const c_len = try std.fmt.bufPrint(pax_buf[124..135], "{o:0>11}", .{pax_comment.len});
    _ = c_len;
    pax_buf[156] = 'g';
    @memcpy(pax_buf[512 .. 512 + pax_comment.len], pax_comment);
    @memcpy(pax_buf[1024..1034], "pkg/ok.js\x00");
    pax_buf[1024 + 156] = '0';
    try std.testing.expect(validateTarBytes(&pax_buf));

    // PAX 'x' header with path=../../evil.js must be rejected
    @memset(&pax_buf, 0);
    const pax_bad_path = "22 path=../../evil.js\n";
    _ = try std.fmt.bufPrint(pax_buf[124..135], "{o:0>11}", .{pax_bad_path.len});
    pax_buf[156] = 'x';
    @memcpy(pax_buf[512 .. 512 + pax_bad_path.len], pax_bad_path);
    try std.testing.expect(!validateTarBytes(&pax_buf));

    // PAX 'x' header with size=u64 max must not overflow
    @memset(&pax_buf, 0);
    const pax_huge = "29 size=18446744073709551615\n";
    _ = try std.fmt.bufPrint(pax_buf[124..135], "{o:0>11}", .{pax_huge.len});
    pax_buf[156] = 'x';
    @memcpy(pax_buf[512 .. 512 + pax_huge.len], pax_huge);
    @memcpy(pax_buf[1024..1034], "pkg/ok.js\x00");
    pax_buf[1024 + 156] = '0';
    try std.testing.expect(!validateTarBytes(&pax_buf));

    // PAX 'x' header with linkpath must be rejected
    @memset(&pax_buf, 0);
    const pax_link = "24 linkpath=/etc/passwd\n";
    _ = try std.fmt.bufPrint(pax_buf[124..135], "{o:0>11}", .{pax_link.len});
    pax_buf[156] = 'x';
    @memcpy(pax_buf[512 .. 512 + pax_link.len], pax_link);
    try std.testing.expect(!validateTarBytes(&pax_buf));

    // Malformed PAX record must be rejected
    @memset(&pax_buf, 0);
    const pax_mal = "not-a-pax-record";
    _ = try std.fmt.bufPrint(pax_buf[124..135], "{o:0>11}", .{pax_mal.len});
    pax_buf[156] = 'x';
    @memcpy(pax_buf[512 .. 512 + pax_mal.len], pax_mal);
    try std.testing.expect(!validateTarBytes(&pax_buf));
}

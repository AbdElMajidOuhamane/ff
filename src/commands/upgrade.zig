const std = @import("std");
const builtin = @import("builtin");
const cli = @import("../util/cli.zig");
const ffcfg = @import("ffcfg");
const semver = @import("semver.zig");

const REPO = "AbdElMajidOuhamane/ff";

// Every failure path in this command previously `return`ed `void`, so
// `ff upgrade` exited 0 whether or not it did anything. Route through the
// shared error formatter, which prints `error: ...` and exits 1.
fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    cli.fail(fmt, args);
}

fn assetName(allocator: std.mem.Allocator) ![]u8 {
    const os = @tagName(builtin.os.tag);
    const arch = @tagName(builtin.cpu.arch);
    return std.fmt.allocPrint(allocator, "ff-{s}-{s}", .{ os, arch });
}

/// Find the digest for `asset` in a sha256sum-format manifest
/// ("<64 hex>  <name>", or "<64 hex> *<name>" for binary mode).
/// Returns null when the manifest has no entry for this asset — the caller
/// treats that as fatal rather than installing unverified.
pub fn expectedDigest(sums: []const u8, asset: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len < 64) continue;
        const hash = line[0..64];
        var ok = true;
        for (hash) |ch| {
            if (!std.ascii.isHex(ch)) {
                ok = false;
                break;
            }
        }
        if (!ok) continue;
        var rest = std.mem.trimStart(u8, line[64..], " \t");
        if (rest.len > 0 and rest[0] == '*') rest = rest[1..];
        if (std.mem.eql(u8, rest, asset)) return hash;
    }
    return null;
}

pub fn parseHexKey(hex: []const u8) error{InvalidPublicKey}![32]u8 {
    const trimmed = std.mem.trim(u8, hex, " \t\r\n");
    if (trimmed.len != 64) return error.InvalidPublicKey;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, trimmed) catch return error.InvalidPublicKey;
    return out;
}

pub fn parseHexSig(hex: []const u8) error{InvalidSignature}![64]u8 {
    const trimmed = std.mem.trim(u8, hex, " \t\r\n");
    if (trimmed.len != 128) return error.InvalidSignature;
    var out: [64]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, trimmed) catch return error.InvalidSignature;
    return out;
}

/// Verify an Ed25519 signature (`sha256sums.txt.sig` as 128 hex chars) over
/// the raw `sha256sums.txt` manifest bytes using a 32-byte hex public key.
pub fn verifyManifestSignature(
    manifest: []const u8,
    sig_text: []const u8,
    pubkey_hex: []const u8,
) error{ InvalidPublicKey, InvalidSignature, SignatureVerificationFailed }!void {
    const pk_bytes = try parseHexKey(pubkey_hex);
    const sig_bytes = try parseHexSig(sig_text);
    const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(pk_bytes) catch
        return error.InvalidPublicKey;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
    sig.verify(manifest, pk) catch return error.SignatureVerificationFailed;
}

pub fn run(io: std.Io, init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    var check_only = false;
    var require_sig = false;
    var pubkey_hex: ?[]const u8 = null;
    if (std.c.getenv("FF_RELEASE_PUBKEY")) |env_pk| {
        const s = std.mem.span(env_pk);
        if (s.len > 0) pubkey_hex = s;
    }
    var it = init.minimal.args.iterate();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, a, "--require-sig")) {
            require_sig = true;
        } else if (std.mem.startsWith(u8, a, "--pubkey=")) {
            pubkey_hex = a["--pubkey=".len..];
        }
    }
    if (require_sig and pubkey_hex == null) {
        fail("--require-sig requires --pubkey=<64-hex> or FF_RELEASE_PUBKEY", .{});
    }

    const url = try std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/releases/latest", .{REPO});
    defer allocator.free(url);
    const out = std.process.run(allocator, io, .{
        .argv = &.{ "curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--", url },
    }) catch fail("curl failed (is curl installed?)", .{});
    defer allocator.free(out.stdout);
    defer allocator.free(out.stderr);

    if (out.term != .exited or out.term.exited != 0) {
        // GitHub 404s releases/latest when the repo has no published
        // releases — say that plainly instead of leaking a curl error.
        if (std.mem.indexOf(u8, out.stderr, "404") != null) {
            fail("no releases published for {s}", .{REPO});
        }
        if (out.stderr.len > 0) {
            fail("{s}", .{std.mem.trim(u8, out.stderr, "\n")});
        }
        fail("curl failed", .{});
    }

    if (out.stdout.len == 0) {
        fail("no releases found for {s}", .{REPO});
    }

    const key = "\"tag_name\"";
    const ki = std.mem.indexOf(u8, out.stdout, key) orelse
        fail("no releases found for {s}", .{REPO});
    // `key` already contains both quotes, so q1/q2 bracket the *value*.
    // The old code sliced [q3+1..q4], which is the *next* key
    // ("target_commitish") — semver parsing then failed every time.
    const q1 = std.mem.indexOfScalarPos(u8, out.stdout, ki + key.len, '"') orelse
        fail("malformed release metadata (no opening quote)", .{});
    const q2 = std.mem.indexOfScalarPos(u8, out.stdout, q1 + 1, '"') orelse
        fail("malformed release metadata (no closing quote)", .{});
    const latest = out.stdout[q1 + 1 .. q2];

    var cur = ffcfg.version;
    if (std.mem.startsWith(u8, cur, "v")) cur = cur[1..];
    var lat = latest;
    if (std.mem.startsWith(u8, lat, "v")) lat = lat[1..];

    const cv = semver.parseVersion(cur) catch
        fail("current version '{s}' is not semver; latest is {s}", .{ ffcfg.version, latest });
    const lv = semver.parseVersion(lat) catch
        fail("latest version '{s}' is not semver", .{latest});
    if (semver.compare(cv, lv) != .lt) {
        cli.ok("ff {s} is up to date", .{ffcfg.version});
        return;
    }
    cli.step("update available: {s} → {s}", .{ ffcfg.version, latest });
    if (check_only) return;

    const asset = try assetName(allocator);
    defer allocator.free(asset);
    const dl_base = try std.fmt.allocPrint(allocator, "https://github.com/{s}/releases/download/{s}", .{ REPO, latest });
    defer allocator.free(dl_base);
    const dl_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dl_base, asset });
    defer allocator.free(dl_url);
    const sums_url = try std.fmt.allocPrint(allocator, "{s}/sha256sums.txt", .{dl_base});
    defer allocator.free(sums_url);

    var arg_it = init.minimal.args.iterate();
    const argv0 = arg_it.next() orelse "~/.local/bin/ff";
    var exe: []const u8 = argv0;
    var exe_owned: ?[]u8 = null;
    defer if (exe_owned) |p| allocator.free(p);
    if (!std.fs.path.isAbsolute(argv0)) {
        if (std.c.getenv("HOME")) |home| {
            const h = std.mem.span(home);
            exe_owned = try std.fmt.allocPrint(allocator, "{s}/.local/bin/ff", .{h});
            exe = exe_owned.?;
        }
    }

    // The install directory may not exist yet — rename() would fail ENOENT
    // and (before this) still exit 0, leaving the old binary in place.
    // createDirPath succeeds when the path already exists as a directory,
    // so an already-installed location is a no-op.
    if (std.fs.path.dirname(exe)) |dir_path| {
        if (dir_path.len > 0) {
            std.Io.Dir.cwd().createDirPath(io, dir_path) catch |e|
                fail("could not create {s}: {s}", .{ dir_path, @errorName(e) });
        }
    }

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.new", .{exe});
    defer allocator.free(tmp_path);
    const sums_path = try std.fmt.allocPrint(allocator, "{s}.sums", .{exe});
    defer allocator.free(sums_path);

    var dl = std.process.spawn(io, .{
        .argv = &.{ "curl", "-fSL", "--proto", "=https", "--proto-redir", "=https", "-o", tmp_path, "--", dl_url },
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| fail("cannot run curl: {s}", .{@errorName(err)});
    defer dl.kill(io);
    const term = try dl.wait(io);
    if (term != .exited or term.exited != 0) {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        fail("download failed ({s})", .{dl_url});
    }

    // ── Integrity check before anything executable is written ──
    // install.sh verifies the release manifest; this command did not, so a
    // tampered release asset (or a hostile redirect) became `ff` verbatim.
    // The manifest comes from the same release, so it proves integrity in
    // transit, not publisher identity — signatures would be the next step.
    {
        var sums_dl = std.process.spawn(io, .{
            .argv = &.{ "curl", "-fSL", "--proto", "=https", "--proto-redir", "=https", "-o", sums_path, "--", sums_url },
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch |err| {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("cannot run curl: {s}", .{@errorName(err)});
        };
        defer sums_dl.kill(io);
        const sums_term = try sums_dl.wait(io);
        if (sums_term != .exited or sums_term.exited != 0) {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            std.Io.Dir.cwd().deleteFile(io, sums_path) catch {};
            fail("checksum manifest download failed ({s}) — refusing to install unverified", .{sums_url});
        }
    }
    defer std.Io.Dir.cwd().deleteFile(io, sums_path) catch {};

    const sums_bytes = std.Io.Dir.cwd().readFileAlloc(io, sums_path, allocator, .limited(64 * 1024)) catch {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        fail("cannot read checksum manifest", .{});
    };
    defer allocator.free(sums_bytes);

    if (pubkey_hex) |pk_hex| {
        const sig_url = try std.fmt.allocPrint(allocator, "{s}.sig", .{sums_url});
        defer allocator.free(sig_url);
        const sig_path = try std.fmt.allocPrint(allocator, "{s}.sig", .{sums_path});
        defer allocator.free(sig_path);

        var sig_dl = std.process.spawn(io, .{
            .argv = &.{ "curl", "-fSL", "--proto", "=https", "--proto-redir", "=https", "-o", sig_path, "--", sig_url },
            .stdin = .ignore,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch |err| {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("cannot run curl for signature: {s}", .{@errorName(err)});
        };
        defer sig_dl.kill(io);
        const sig_term = try sig_dl.wait(io);
        defer std.Io.Dir.cwd().deleteFile(io, sig_path) catch {};
        if (sig_term != .exited or sig_term.exited != 0) {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("signature download failed ({s}) — refusing to install unverified", .{sig_url});
        }
        const sig_bytes = std.Io.Dir.cwd().readFileAlloc(io, sig_path, allocator, .limited(1024)) catch {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("cannot read manifest signature", .{});
        };
        defer allocator.free(sig_bytes);
        verifyManifestSignature(sums_bytes, sig_bytes, pk_hex) catch |err| {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("manifest signature verification failed: {s}", .{@errorName(err)});
        };
        cli.ok("verified Ed25519 manifest signature", .{});
    }

    const want = expectedDigest(sums_bytes, asset) orelse {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        fail("release has no checksum for {s} — refusing to install unverified", .{asset});
    };

    // One-shot CLI: hashing the whole binary in memory is simpler than a
    // streaming reader and bounded by the same limit as the download.
    const bin = std.Io.Dir.cwd().readFileAlloc(io, tmp_path, allocator, .limited(64 * 1024 * 1024)) catch {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        fail("cannot read downloaded binary", .{});
    };
    defer allocator.free(bin);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bin, &digest, .{});
    const got = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &got, want)) {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        fail("checksum mismatch for {s}: expected {s}, got {s}", .{ asset, want, &got });
    }
    cli.ok("verified sha256 {s}", .{&got});

    if (allocator.dupeSentinel(u8, tmp_path, 0)) |tmp_z| {
        defer allocator.free(tmp_z);
        _ = std.c.chmod(tmp_z.ptr, 0o755);
    } else |_| {}
    {
        const tmp_z = try allocator.dupeSentinel(u8, tmp_path, 0);
        defer allocator.free(tmp_z);
        const exe_z = try allocator.dupeSentinel(u8, exe, 0);
        defer allocator.free(exe_z);
        if (std.c.rename(tmp_z.ptr, exe_z.ptr) != 0) {
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
            fail("failed to move {s} -> {s}", .{ tmp_path, exe });
        }
    }
    cli.ok("upgraded to {s} ({s}) at {s}", .{ latest, asset, exe });
}

test "upgrade expectedDigest and Ed25519 manifest signature verification" {
    const sums = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  ff-linux-x86_64\n" ++
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb *ff-macos-aarch64\n";
    try std.testing.expectEqualStrings(
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        expectedDigest(sums, "ff-linux-x86_64").?,
    );
    try std.testing.expectEqualStrings(
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        expectedDigest(sums, "ff-macos-aarch64").?,
    );
    try std.testing.expect(expectedDigest(sums, "ff-windows-x86_64") == null);

    const seed: [32]u8 = @splat(0x42);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    const pk_hex = std.fmt.bytesToHex(kp.public_key.toBytes(), .lower);
    const sig = try kp.sign(sums, null);
    const sig_hex = std.fmt.bytesToHex(sig.toBytes(), .lower);

    try verifyManifestSignature(sums, &sig_hex, &pk_hex);

    const tampered = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc  ff-linux-x86_64\n";
    try std.testing.expectError(error.SignatureVerificationFailed, verifyManifestSignature(tampered, &sig_hex, &pk_hex));
    try std.testing.expectError(error.InvalidPublicKey, verifyManifestSignature(sums, &sig_hex, "abcd"));
    try std.testing.expectError(error.InvalidSignature, verifyManifestSignature(sums, "1234", &pk_hex));
}

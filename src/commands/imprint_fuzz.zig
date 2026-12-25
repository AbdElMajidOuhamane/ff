const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const imprint = @import("imprint.zig");

// Deterministic fuzzer for package spec and package name validators.

pub const events_smoke: usize = 15_000;
pub const events_default: ?usize = null;

const spec_dict = [_][]const u8{
    "github:owner/repo",
    "github:owner/repo#main",
    "codeberg:owner/repo.git#v1.0",
    "https://github.com/owner/repo#a//b",
    "https://codeberg.org/owner/repo",
    "https://example.com/pkg.tar.gz",
    "git+https://example.com/pkg.tgz",
    "https://example.com/a b.tar.gz",
    "https://example.com/owner/repo",
    "github:../repo",
    "github:owner/repo/extra",
    "ftp://example.com/a",
    "",
};

const name_dict = [_][]const u8{
    "lodash",
    "@scope/pkg",
    "@scope/",
    "@/pkg",
    "@scope/a/b",
    "../evil",
    ".",
    "..",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();

    var buf: [256]u8 = undefined;
    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        if (rand.boolean()) {
            const spec = if (rand.boolean())
                fuzz.pick(rand, []const u8, &spec_dict)
            else
                fuzz.randomSlice(rand, &buf);
            if (imprint.parseDirectSpec(spec)) |parsed| {
                if (parsed.tarball) |t| assert(t.len > 0);
            } else |_| {}
        } else {
            const name = if (rand.boolean())
                fuzz.pick(rand, []const u8, &name_dict)
            else
                fuzz.randomSlice(rand, &buf);
            imprint.validatePkgName(name) catch {};
        }
    }
}

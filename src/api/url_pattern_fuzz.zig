const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const url_pattern = @import("url_pattern.zig");

pub const events_smoke: usize = 8_000;
pub const events_default: ?usize = null;

const pattern_dict = [_][]const u8{
    "https://example.com/books/:id(\\d+)/*",
    "/users/:id/posts/:postId?",
    "https://:sub.example.com/api/:ver(v[12])/*",
    "http://localhost:8080/{foo}?/:bar+",
    "https://user:pass@[::1]:8443/api/:v(^\\w{1,4}$)?q=1#h",
    "/dir{/:seg([a-z]{1,3})}+",
    "/rx/:x((?:a|b)[^0-9\\s]{,2})",
    "*://*/:a/:b/:c",
    "https://example.com/:bad((a+)+b)",
    ":invalid",
    "{unclosed",
    "",
};

const path_dict = [_][]const u8{
    "/books/42/ch1",
    "/users/7/posts",
    "/users/7/posts/99",
    "/api/v1/items",
    "/aaaaaaaaaaaaaaaaaaaa!",
    "/",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    var events: usize = 0;

    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const raw = if (rand.float(f64) < 0.5)
            fuzz.pick(rand, []const u8, &pattern_dict)
        else
            fuzz.randomSlice(rand, buf[0..128]);
        const base: ?[]const u8 = if (rand.boolean()) "https://example.com" else null;
        var pat = url_pattern.URLPattern.compileString(gpa, raw, base) catch continue;
        defer pat.deinit(gpa);

        const target_path = if (rand.float(f64) < 0.5)
            fuzz.pick(rand, []const u8, &path_dict)
        else
            fuzz.randomSlice(rand, buf[128..256]);
        if (pat.matchComponents(gpa, .{
            "https", "", "", "example.com", "", target_path, "", "",
        })) |m_opt| {
            if (m_opt) |m_val| {
                var m = m_val;
                assert(m.matched.len == url_pattern.COMPONENT_COUNT);
                m.deinit(gpa);
            }
        } else |_| {}
    }
}

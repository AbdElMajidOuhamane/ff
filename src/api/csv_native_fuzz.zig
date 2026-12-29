const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("../testing/fuzz.zig");
const c = @import("../c.zig").c;
const csv_native = @import("csv_native.zig");

// Deterministic fuzzer for native batch & streaming CSV parser.
// Verifies random chunking produces the exact same row count as batch parse.

pub const events_smoke: usize = 2_000;
pub const events_default: ?usize = null;

const Op = enum { parse_arbitrary, stream_equiv };

const csv_dict = [_][]const u8{
    "a,b,c\n1,2,3\n",
    "\xEF\xBB\xBFname,note\r\n\"alice\",\"hi \"\"there\"\"\nline2\"\r\nbob,ok",
    "a;b;c\n 1 ; 2 ; 3 \n",
    "# comment\nk,v\nx,y\n",
    "\"unterminated",
    "",
};

pub fn main(gpa: std.mem.Allocator, args: fuzz.FuzzArgs) !void {
    _ = gpa;
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    csv_native.setup(ctx);

    var prng = std.Random.DefaultPrng.init(args.seed);
    const rand = prng.random();
    const enabled = fuzz.swarmTake(rand, 2);
    comptime assert(2 == @typeInfo(Op).@"enum".field_names.len);

    var buf: [512]u8 = undefined;

    var events: usize = 0;
    while (args.events_max == null or events < args.events_max.?) : (events += 1) {
        const op = fuzz.randomEnum(rand, Op);
        if (!enabled[@backingInt(op)]) continue;

        const input = if (op == .stream_equiv and rand.boolean())
            fuzz.pick(rand, []const u8, &csv_dict)
        else
            fuzz.randomSlice(rand, &buf);

        const opts = csv_native.Options{
            .headers_mode = if (rand.boolean()) .first_row else .none,
            .trim = rand.boolean(),
            .skip_empty_lines = rand.boolean(),
        };

        const batch = csv_native.parseSlice(ctx, input, opts);
        const batch_err = c.isException(batch) != 0;
        var batch_len: i64 = 0;
        if (batch_err) {
            c.freeValue(ctx, c.getException(ctx));
        } else {
            const lv = c.getPropertyStr(ctx, batch, "length");
            _ = c.toInt64(ctx, &batch_len, lv);
            c.freeValue(ctx, lv);
            c.freeValue(ctx, batch);
        }

        // Stream in random chunk sizes and assert identical error/row-count outcome.
        var sp = csv_native.StreamParser.init(opts);
        defer sp.deinit();
        const streamed = c.newArray(ctx);
        defer c.freeValue(ctx, streamed);
        var out_idx: u32 = 0;
        var stream_err = false;
        var off: usize = 0;
        while (off < input.len) {
            const step = rand.intRangeAtMost(usize, 1, @max(1, input.len - off));
            sp.pushChunk(ctx, input[off .. off + step], streamed, &out_idx) catch {
                stream_err = true;
                break;
            };
            off += step;
        }
        if (!stream_err) {
            sp.finish(ctx, streamed, &out_idx) catch {
                stream_err = true;
            };
        }
        assert(batch_err == stream_err);
        if (!batch_err) assert(@as(i64, out_idx) == batch_len);
    }
}

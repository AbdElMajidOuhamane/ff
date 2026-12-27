const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_ROUTERS: usize = 64;
pub const MAX_PARAMS: usize = 32;
pub const MAX_SEGMENTS: usize = 64;
pub const MAX_NODES_PER_ROUTER: u32 = 4096;

pub const Method = enum(u8) {
    get = 0,
    post = 1,
    put = 2,
    delete = 3,
    patch = 4,
    head = 5,
    options = 6,
    any = 7,

    pub fn fromSlice(s: []const u8) Method {
        if (std.ascii.eqlIgnoreCase(s, "GET")) return .get;
        if (std.ascii.eqlIgnoreCase(s, "POST")) return .post;
        if (std.ascii.eqlIgnoreCase(s, "PUT")) return .put;
        if (std.ascii.eqlIgnoreCase(s, "DELETE")) return .delete;
        if (std.ascii.eqlIgnoreCase(s, "PATCH")) return .patch;
        if (std.ascii.eqlIgnoreCase(s, "HEAD")) return .head;
        if (std.ascii.eqlIgnoreCase(s, "OPTIONS")) return .options;
        return .any;
    }
};

pub const NodeKind = enum(u8) {
    static = 0,
    param = 1,
    wildcard = 2,
};

const NONE_IDX: u32 = std.math.maxInt(u32);
const NUM_METHODS: usize = 8;

/// Dense node stored in a contiguous `ArrayList(Node)` — no scattered heap nodes.
pub const Node = struct {
    seg_off: u32 = 0,
    seg_len: u16 = 0,
    kind: NodeKind = .static,
    _pad: u8 = 0,
    first_child: u32 = NONE_IDX,
    next_sibling: u32 = NONE_IDX,
    handlers: [NUM_METHODS]c.Value = @splat(c.JS_UNDEFINED),
    has_handler: [NUM_METHODS]bool = @splat(false),

    comptime {
        assert(@sizeOf(Node) <= 160);
        assert(@alignOf(Node) >= @alignOf(usize));
    }
};

pub const ParamMatch = struct {
    name: []const u8,
    value: []const u8,
};

pub const MatchResult = struct {
    handler: c.Value,
    params: [MAX_PARAMS]ParamMatch = undefined,
    param_count: usize = 0,
};

pub const RadixRouter = struct {
    nodes: std.ArrayList(Node) = .empty,
    str_pool: std.ArrayList(u8) = .empty,

    pub fn init() !RadixRouter {
        var self = RadixRouter{};
        try self.nodes.append(gpa, Node{}); // root at index 0
        return self;
    }

    pub fn deinit(self: *RadixRouter, rt: ?*c.Runtime) void {
        if (rt) |r| {
            for (self.nodes.items) |*node| {
                for (0..NUM_METHODS) |m| {
                    if (node.has_handler[m]) {
                        c.freeValueRT(r, node.handlers[m]);
                    }
                }
            }
        }
        self.nodes.deinit(gpa);
        self.str_pool.deinit(gpa);
    }

    fn segSlice(self: *const RadixRouter, node: *const Node) []const u8 {
        return self.str_pool.items[node.seg_off .. node.seg_off + node.seg_len];
    }

    fn findOrInsertChild(
        self: *RadixRouter,
        parent_idx: u32,
        seg: []const u8,
        kind: NodeKind,
    ) !u32 {
        var child_idx = self.nodes.items[parent_idx].first_child;
        while (child_idx != NONE_IDX) {
            const node = &self.nodes.items[child_idx];
            if (node.kind == kind and std.mem.eql(u8, self.segSlice(node), seg)) {
                return child_idx;
            }
            child_idx = node.next_sibling;
        }

        if (self.nodes.items.len >= MAX_NODES_PER_ROUTER) return error.RouterFull;
        if (seg.len > std.math.maxInt(u16)) return error.SegmentTooLong;

        const off: u32 = @intCast(self.str_pool.items.len);
        try self.str_pool.appendSlice(gpa, seg);

        const new_idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(gpa, Node{
            .seg_off = off,
            .seg_len = @intCast(seg.len),
            .kind = kind,
            .next_sibling = self.nodes.items[parent_idx].first_child,
        });
        self.nodes.items[parent_idx].first_child = new_idx;
        return new_idx;
    }

    pub fn addRoute(
        self: *RadixRouter,
        ctx: ?*c.Context,
        method: Method,
        pattern: []const u8,
        handler: c.Value,
    ) !void {
        assert(self.nodes.items.len >= 1);
        var cur: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, pattern, '/');
        while (it.next()) |raw_seg| {
            if (raw_seg.len == 0) continue;
            if (raw_seg[0] == ':') {
                const pname = raw_seg[1..];
                cur = try self.findOrInsertChild(cur, pname, .param);
            } else if (raw_seg[0] == '*') {
                const wname = if (raw_seg.len > 1) raw_seg[1..] else "*";
                cur = try self.findOrInsertChild(cur, wname, .wildcard);
                break;
            } else {
                cur = try self.findOrInsertChild(cur, raw_seg, .static);
            }
        }

        const m_idx = @backingInt(method);
        const node = &self.nodes.items[cur];
        if (node.has_handler[m_idx]) {
            c.freeValue(ctx, node.handlers[m_idx]);
        }
        node.handlers[m_idx] = c.dupValue(ctx, handler);
        node.has_handler[m_idx] = true;
    }

    pub fn matchRoute(self: *const RadixRouter, method: Method, pathname: []const u8) ?MatchResult {
        var segs: [MAX_SEGMENTS][]const u8 = undefined;
        var seg_starts: [MAX_SEGMENTS]usize = undefined;
        var n_segs: usize = 0;

        // Strip query string if caller passed a full path+query.
        const q_pos = std.mem.indexOfScalar(u8, pathname, '?') orelse pathname.len;
        const clean = pathname[0..q_pos];

        var i: usize = 0;
        while (i < clean.len) {
            while (i < clean.len and clean[i] == '/') : (i += 1) {}
            if (i >= clean.len) break;
            const s = i;
            while (i < clean.len and clean[i] != '/') : (i += 1) {}
            if (n_segs < MAX_SEGMENTS) {
                segs[n_segs] = clean[s..i];
                seg_starts[n_segs] = s;
                n_segs += 1;
            }
        }

        var res = MatchResult{ .handler = c.JS_UNDEFINED };
        if (self.matchRec(0, segs[0..n_segs], seg_starts[0..n_segs], clean, 0, method, &res)) {
            return res;
        }
        return null;
    }

    fn pickHandler(node: *const Node, method: Method) ?c.Value {
        const m_idx = @backingInt(method);
        if (node.has_handler[m_idx]) return node.handlers[m_idx];
        if (node.has_handler[@backingInt(Method.any)]) return node.handlers[@backingInt(Method.any)];
        return null;
    }

    fn matchRec(
        self: *const RadixRouter,
        node_idx: u32,
        segs: []const []const u8,
        seg_starts: []const usize,
        full_path: []const u8,
        depth: usize,
        method: Method,
        res: *MatchResult,
    ) bool {
        const node = &self.nodes.items[node_idx];
        if (depth == segs.len) {
            if (pickHandler(node, method)) |h| {
                res.handler = h;
                return true;
            }
            // Also check trailing wildcard child matching empty rest.
            var w_idx = node.first_child;
            while (w_idx != NONE_IDX) {
                const wn = &self.nodes.items[w_idx];
                if (wn.kind == .wildcard) {
                    if (pickHandler(wn, method)) |h| {
                        if (res.param_count < MAX_PARAMS) {
                            res.params[res.param_count] = .{ .name = self.segSlice(wn), .value = "" };
                            res.param_count += 1;
                        }
                        res.handler = h;
                        return true;
                    }
                }
                w_idx = wn.next_sibling;
            }
            return false;
        }

        const seg = segs[depth];

        // 1. Static match (highest priority).
        var c_idx = node.first_child;
        while (c_idx != NONE_IDX) {
            const cn = &self.nodes.items[c_idx];
            if (cn.kind == .static and std.mem.eql(u8, self.segSlice(cn), seg)) {
                if (self.matchRec(c_idx, segs, seg_starts, full_path, depth + 1, method, res)) {
                    return true;
                }
            }
            c_idx = cn.next_sibling;
        }

        // 2. Param `:name` match.
        c_idx = node.first_child;
        while (c_idx != NONE_IDX) {
            const cn = &self.nodes.items[c_idx];
            if (cn.kind == .param) {
                const saved_count = res.param_count;
                if (res.param_count < MAX_PARAMS) {
                    res.params[res.param_count] = .{ .name = self.segSlice(cn), .value = seg };
                    res.param_count += 1;
                }
                if (self.matchRec(c_idx, segs, seg_starts, full_path, depth + 1, method, res)) {
                    return true;
                }
                res.param_count = saved_count;
            }
            c_idx = cn.next_sibling;
        }

        // 3. Wildcard `*name` match (lowest priority, consumes remainder).
        c_idx = node.first_child;
        while (c_idx != NONE_IDX) {
            const cn = &self.nodes.items[c_idx];
            if (cn.kind == .wildcard) {
                if (pickHandler(cn, method)) |h| {
                    if (res.param_count < MAX_PARAMS) {
                        res.params[res.param_count] = .{
                            .name = self.segSlice(cn),
                            .value = full_path[seg_starts[depth]..],
                        };
                        res.param_count += 1;
                    }
                    res.handler = h;
                    return true;
                }
            }
            c_idx = cn.next_sibling;
        }

        return false;
    }
};

// ── JS Integration (`Router` & `URLPattern`) ────────────────────────────────

var router_class_id: c.ClassID = 0;
var urlpattern_class_id: c.ClassID = 0;

fn isMyClass(ctx: ?*c.Context, rt: ?*c.Runtime, id: c.ClassID, expected: []const u8) bool {
    if (id == 0 or !c.isRegisteredClass(rt, id)) return false;
    const atom = c.getClassName(rt, id);
    defer c.freeAtom(ctx, atom);
    const name = c.atomToCString(ctx, atom) orelse return false;
    defer c.freeCString(ctx, name);
    return std.mem.eql(u8, std.mem.span(name), expected);
}

fn routerFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, router_class_id) orelse return;
    const r: *RadixRouter = @ptrCast(@alignCast(ptr));
    r.deinit(rt);
    gpa.destroy(r);
}

fn routerConstructor(ctx: ?*c.Context, _: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const r = gpa.create(RadixRouter) catch return c.throwOutOfMemory(ctx);
    r.* = RadixRouter.init() catch {
        gpa.destroy(r);
        return c.throwOutOfMemory(ctx);
    };
    const obj = c.newObjectClass(ctx, @intCast(router_class_id));
    c.setOpaque(obj, r);
    return obj;
}

fn routerAddImpl(
    ctx: ?*c.Context,
    this_val: c.Value,
    method: Method,
    pattern_val: c.Value,
    handler_val: c.Value,
) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, router_class_id) orelse {
        return c.throwTypeError(ctx, "Invalid Router");
    };
    const r: *RadixRouter = @ptrCast(@alignCast(ptr));
    const pcstr = c.toCString(ctx, pattern_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pcstr);

    r.addRoute(ctx, method, std.mem.span(pcstr), handler_val) catch |err| switch (err) {
        error.OutOfMemory => return c.throwOutOfMemory(ctx),
        else => return c.throwRangeError(ctx, "Router capacity exceeded"),
    };
    return c.dupValue(ctx, this_val);
}

fn routerAdd(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 3) return c.throwTypeError(ctx, "Router.add(method, pattern, handler) requires 3 args");
    const mcstr = c.toCString(ctx, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, mcstr);
    return routerAddImpl(ctx, this_val, Method.fromSlice(std.mem.span(mcstr)), argv[1], argv[2]);
}

fn routerMethodMagic(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
    magic: c_int,
) callconv(.c) c.Value {
    if (argc < 2) return c.throwTypeError(ctx, "Router method requires (pattern, handler)");
    const method: Method = @fromBackingInt(@intCast(@as(u8, @intCast(magic))));
    return routerAddImpl(ctx, this_val, method, argv[0], argv[1]);
}

fn routerMatch(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, router_class_id) orelse {
        return c.throwTypeError(ctx, "Invalid Router");
    };
    const r: *const RadixRouter = @ptrCast(@alignCast(ptr));
    if (argc < 2) return c.JS_NULL;

    const mcstr = c.toCString(ctx, argv[0]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, mcstr);
    const pcstr = c.toCString(ctx, argv[1]) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pcstr);

    const m = r.matchRoute(Method.fromSlice(std.mem.span(mcstr)), std.mem.span(pcstr)) orelse return c.JS_NULL;

    const params_obj = c.newObject(ctx);
    for (m.params[0..m.param_count]) |pm| {
        const atom = c.newAtomLen(ctx, pm.name.ptr, pm.name.len);
        const val = c.newStringLen(ctx, pm.value.ptr, pm.value.len);
        _ = c.definePropertyValue(ctx, params_obj, atom, val, c.PROP_C_W_E);
        c.freeAtom(ctx, atom);
    }

    const res_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, res_obj, "handler", c.dupValue(ctx, m.handler), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, res_obj, "params", params_obj, c.PROP_C_W_E);
    return res_obj;
}

// ── URLPattern ──────────────────────────────────────────────────────────────

fn urlPatternFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, urlpattern_class_id) orelse return;
    const r: *RadixRouter = @ptrCast(@alignCast(ptr));
    r.deinit(rt);
    gpa.destroy(r);
}

fn urlPatternConstructor(ctx: ?*c.Context, _: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "URLPattern requires a pattern");
    var pat_owned: ?[]const u8 = null;
    defer if (pat_owned) |_| {};

    var pat_val = argv[0];
    var free_pat = false;
    if (c.isObject(argv[0]) != 0) {
        pat_val = c.getPropertyStr(ctx, argv[0], "pathname");
        free_pat = true;
    }
    defer if (free_pat) c.freeValue(ctx, pat_val);

    const pcstr = c.toCString(ctx, pat_val) orelse return c.JS_EXCEPTION;
    defer c.freeCString(ctx, pcstr);
    const pat_slice = std.mem.span(pcstr);

    const r = gpa.create(RadixRouter) catch return c.throwOutOfMemory(ctx);
    r.* = RadixRouter.init() catch {
        gpa.destroy(r);
        return c.throwOutOfMemory(ctx);
    };
    r.addRoute(ctx, .any, pat_slice, c.JS_TRUE) catch {
        r.deinit(c.getRuntime(ctx));
        gpa.destroy(r);
        return c.throwOutOfMemory(ctx);
    };
    _ = &pat_owned;

    const obj = c.newObjectClass(ctx, @intCast(urlpattern_class_id));
    c.setOpaque(obj, r);
    return obj;
}

fn extractInputPathname(ctx: ?*c.Context, val: c.Value, owned: *?[:0]u8) ?[]const u8 {
    if (c.isObject(val) != 0) {
        const pv = c.getPropertyStr(ctx, val, "pathname");
        defer c.freeValue(ctx, pv);
        const pcstr = c.toCString(ctx, pv) orelse return null;
        defer c.freeCString(ctx, pcstr);
        const dup = gpa.dupeSentinel(u8, std.mem.span(pcstr), 0) catch return null;
        owned.* = dup;
        return dup;
    }
    const cstr = c.toCString(ctx, val) orelse return null;
    defer c.freeCString(ctx, cstr);
    const raw = std.mem.span(cstr);
    // If full URL like https://host/a/b, strip scheme+authority.
    const path = if (std.mem.indexOf(u8, raw, "://")) |sep| blk: {
        const after_host = std.mem.indexOfScalarPos(u8, raw, sep + 3, '/') orelse raw.len;
        break :blk raw[after_host..];
    } else raw;
    const dup = gpa.dupeSentinel(u8, path, 0) catch return null;
    owned.* = dup;
    return dup;
}

fn urlPatternTest(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, urlpattern_class_id) orelse return c.JS_FALSE;
    const r: *const RadixRouter = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_FALSE;
    var owned: ?[:0]u8 = null;
    defer if (owned) |o| gpa.free(o);
    const path = extractInputPathname(ctx, argv[0], &owned) orelse return c.JS_FALSE;
    return if (r.matchRoute(.any, path) != null) c.JS_TRUE else c.JS_FALSE;
}

fn urlPatternExec(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, urlpattern_class_id) orelse return c.JS_NULL;
    const r: *const RadixRouter = @ptrCast(@alignCast(ptr));
    if (argc < 1) return c.JS_NULL;
    var owned: ?[:0]u8 = null;
    defer if (owned) |o| gpa.free(o);
    const path = extractInputPathname(ctx, argv[0], &owned) orelse return c.JS_NULL;
    const m = r.matchRoute(.any, path) orelse return c.JS_NULL;

    const groups = c.newObject(ctx);
    for (m.params[0..m.param_count]) |pm| {
        const atom = c.newAtomLen(ctx, pm.name.ptr, pm.name.len);
        const val = c.newStringLen(ctx, pm.value.ptr, pm.value.len);
        _ = c.definePropertyValue(ctx, groups, atom, val, c.PROP_C_W_E);
        c.freeAtom(ctx, atom);
    }

    const pn_obj = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, pn_obj, "input", c.newStringLen(ctx, path.ptr, path.len), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, pn_obj, "groups", groups, c.PROP_C_W_E);

    const out = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, out, "pathname", pn_obj, c.PROP_C_W_E);
    return out;
}

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (!isMyClass(ctx, rt, router_class_id, "Router")) {
        router_class_id = 0;
        urlpattern_class_id = 0;
        _ = c.newClassID(rt, &router_class_id);
        _ = c.newClassID(rt, &urlpattern_class_id);

        const rdef: c.ClassDef = .{ .class_name = "Router", .finalizer = routerFinalizer };
        _ = c.newClass(rt, router_class_id, &rdef);

        const udef: c.ClassDef = .{ .class_name = "URLPattern", .finalizer = urlPatternFinalizer };
        _ = c.newClass(rt, urlpattern_class_id, &udef);
    }

    const rproto = c.newObject(ctx);
    defer c.freeValue(ctx, rproto);
    _ = c.definePropertyValueStr(ctx, rproto, "add", c.newCFunction(ctx, routerAdd, "add", 3), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "match", c.newCFunction(ctx, routerMatch, "match", 2), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "get", c.newCFunctionMagic(ctx, routerMethodMagic, "get", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.get)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "post", c.newCFunctionMagic(ctx, routerMethodMagic, "post", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.post)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "put", c.newCFunctionMagic(ctx, routerMethodMagic, "put", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.put)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "delete", c.newCFunctionMagic(ctx, routerMethodMagic, "delete", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.delete)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "patch", c.newCFunctionMagic(ctx, routerMethodMagic, "patch", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.patch)), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, rproto, "all", c.newCFunctionMagic(ctx, routerMethodMagic, "all", 2, c.JS_CFUNC_generic_magic, @backingInt(Method.any)), c.PROP_C_W_E);
    c.setClassProto(ctx, router_class_id, c.dupValue(ctx, rproto));

    const uproto = c.newObject(ctx);
    defer c.freeValue(ctx, uproto);
    _ = c.definePropertyValueStr(ctx, uproto, "test", c.newCFunction(ctx, urlPatternTest, "test", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, uproto, "exec", c.newCFunction(ctx, urlPatternExec, "exec", 1), c.PROP_C_W_E);
    c.setClassProto(ctx, urlpattern_class_id, c.dupValue(ctx, uproto));

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    const r_ctor = c.newCFunction2(ctx, routerConstructor, "Router", 0, c.JS_CFUNC_constructor, 0);
    _ = c.definePropertyValueStr(ctx, r_ctor, "prototype", c.getClassProto(ctx, router_class_id), c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, global, "Router", r_ctor, c.PROP_C_W_E);

    const u_existing = c.getPropertyStr(ctx, global, "URLPattern");
    defer c.freeValue(ctx, u_existing);
    if (c.isUndefined(u_existing) != 0) {
        const u_ctor = c.newCFunction2(ctx, urlPatternConstructor, "URLPattern", 1, c.JS_CFUNC_constructor, 0);
        _ = c.definePropertyValueStr(ctx, u_ctor, "prototype", c.getClassProto(ctx, urlpattern_class_id), c.PROP_CONFIGURABLE);
        _ = c.definePropertyValueStr(ctx, global, "URLPattern", u_ctor, c.PROP_C_W_E);
    }
}

// ── Unit Tests ──────────────────────────────────────────────────────────────

test "router: static, param, wildcard priority and URLPattern" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);
    setup(ctx);

    var rr = try RadixRouter.init();
    defer rr.deinit(rt);

    try rr.addRoute(ctx, .get, "/users/:id/posts", c.newInt32(ctx, 1));
    try rr.addRoute(ctx, .get, "/users/me/posts", c.newInt32(ctx, 2));
    try rr.addRoute(ctx, .get, "/files/*path", c.newInt32(ctx, 3));

    const m_static = rr.matchRoute(.get, "/users/me/posts").?;
    try std.testing.expectEqual(@as(i32, 2), m_static.handler.u.int32);
    try std.testing.expectEqual(@as(usize, 0), m_static.param_count);

    const m_param = rr.matchRoute(.get, "/users/42/posts?foo=1").?;
    try std.testing.expectEqual(@as(i32, 1), m_param.handler.u.int32);
    try std.testing.expectEqual(@as(usize, 1), m_param.param_count);
    try std.testing.expectEqualStrings("id", m_param.params[0].name);
    try std.testing.expectEqualStrings("42", m_param.params[0].value);

    const m_wild = rr.matchRoute(.get, "/files/a/b/c.txt").?;
    try std.testing.expectEqual(@as(i32, 3), m_wild.handler.u.int32);
    try std.testing.expectEqualStrings("path", m_wild.params[0].name);
    try std.testing.expectEqualStrings("a/b/c.txt", m_wild.params[0].value);

    try std.testing.expect(rr.matchRoute(.post, "/users/42/posts") == null);
}

test "router: root, trailing slash, backtracking, .all(), and URLPattern JS" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);
    setup(ctx);

    var rr = try RadixRouter.init();
    defer rr.deinit(rt);

    try rr.addRoute(ctx, .get, "/", c.newInt32(ctx, 10));
    try rr.addRoute(ctx, .get, "/a/b/c", c.newInt32(ctx, 11));
    try rr.addRoute(ctx, .get, "/a/:x/d", c.newInt32(ctx, 12));
    try rr.addRoute(ctx, .any, "/health", c.newInt32(ctx, 13));
    try rr.addRoute(ctx, .get, "/wild/*rest", c.newInt32(ctx, 14));

    try std.testing.expectEqual(@as(i32, 10), rr.matchRoute(.get, "/").?.handler.u.int32);
    // Static /a/b/d doesn't exist, must backtrack into :x and match /a/:x/d.
    const m_bt = rr.matchRoute(.get, "/a/b/d").?;
    try std.testing.expectEqual(@as(i32, 12), m_bt.handler.u.int32);
    try std.testing.expectEqualStrings("b", m_bt.params[0].value);
    // .any matches POST /health
    try std.testing.expectEqual(@as(i32, 13), rr.matchRoute(.post, "/health/").?.handler.u.int32);
    // Empty wildcard remainder
    const m_empty_w = rr.matchRoute(.get, "/wild").?;
    try std.testing.expectEqual(@as(i32, 14), m_empty_w.handler.u.int32);
    try std.testing.expectEqualStrings("", m_empty_w.params[0].value);

    const js =
        \\const r = new Router();
        \\r.get('/users/:id', 'get_user').post('/users', 'create_user').add('DELETE', '/users/:id', 'del_user');
        \\const m1 = r.match('GET', '/users/99');
        \\const m2 = r.match('POST', '/users');
        \\const m3 = r.match('DELETE', '/users/5');
        \\const m4 = r.match('PUT', '/missing');
        \\const p1 = new URLPattern('/items/:id');
        \\const p2 = new URLPattern({ pathname: '/v1/*rest' });
        \\const e1 = p1.exec('https://example.com/items/77?q=1');
        \\const e2 = p2.exec('/v1/a/b');
        \\let rErrs = 0;
        \\for (const fn_ of [
        \\  () => Router.prototype.add.call({}, 'GET', '/', 1),
        \\  () => r.add('GET'),
        \\  () => r.get('/x'),
        \\  () => Router.prototype.match.call({}, 'GET', '/'),
        \\  () => new URLPattern(),
        \\  () => new URLPattern(123),
        \\  () => URLPattern.prototype.test.call({}, '/a'),
        \\]) { try { fn_(); } catch (e) { rErrs++; } }
        \\const rNoArg = r.match('GET');
        \\const pNoArg = p1.test();
        \\const pExecNoArg = p1.exec();
        \\const pObjTest = p1.test({ pathname: '/items/42' });
        \\const pObjId = p1.exec({ pathname: '/items/42' }).pathname.groups.id;
        \\`${m1.handler}:${m1.params.id}:${m2.handler}:${m3.handler}:${m4}:${p1.test('/items/77')}:${p1.test('/nope')}:${e1.pathname.groups.id}:${e2.pathname.groups.rest}:${rErrs}:${rNoArg}:${pNoArg}:${pExecNoArg}:${pObjTest}:${pObjId}`;
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("get_user:99:create_user:del_user:null:true:false:77:a/b:5:null:false:null:true:42", std.mem.span(s));
}

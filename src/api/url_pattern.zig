//! WinterTC URLPattern API (pure Zig compiler + bounded matcher).
//! Supports all 8 URL components, named parameters (`:id`), constrained
//! regex parameters (`:id(\d+)`), wildcards (`*`), optional/repeating
//! groups (`{...}?`, `*`, `+`), string and URLPatternInit inputs, and
//! baseURL resolution. Enforces strict bounds and a step budget on matching
//! so pathological patterns cannot stall the runtime.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;
const whatwg_url = @import("whatwg_url.zig");
const gpa = std.heap.smp_allocator;

pub const MAX_PATTERN_LEN: usize = 4096;
pub const MAX_PARTS: usize = 128;
pub const MAX_GROUPS: usize = 64;
pub const MAX_REGEX_NODES: usize = 512;
pub const MAX_MATCH_STEPS: usize = 16_384;
pub const MAX_DEPTH: usize = 32;

pub const ComponentKind = enum(u8) {
    protocol,
    username,
    password,
    hostname,
    port,
    pathname,
    search,
    hash,
};

pub const COMPONENT_COUNT: usize = 8;
pub const ALL_COMPONENTS = [_]ComponentKind{
    .protocol,
    .username,
    .password,
    .hostname,
    .port,
    .pathname,
    .search,
    .hash,
};

pub fn componentName(kind: ComponentKind) [*:0]const u8 {
    return switch (kind) {
        .protocol => "protocol",
        .username => "username",
        .password => "password",
        .hostname => "hostname",
        .port => "port",
        .pathname => "pathname",
        .search => "search",
        .hash => "hash",
    };
}

fn defaultSeparator(kind: ComponentKind) ?u8 {
    return switch (kind) {
        .pathname => '/',
        .hostname => '.',
        else => null,
    };
}

fn caseInsensitive(kind: ComponentKind) bool {
    return kind == .protocol or kind == .hostname;
}

pub const Modifier = enum(u8) {
    none,
    optional, // ?
    zero_or_more, // *
    one_or_more, // +
};

pub const PartKind = enum(u8) {
    fixed,
    segment_wildcard, // :name with default [^sep]+?
    regexp, // :name(expr)
    full_wildcard, // *
};

pub const Part = struct {
    kind: PartKind = .fixed,
    modifier: Modifier = .none,
    value: []u8 = &.{}, // literal text for fixed, or regex source for regexp
    prefix: []u8 = &.{},
    suffix: []u8 = &.{},
    group_name: []u8 = &.{},
    group_idx: ?u16 = null,
    has_explicit_prefix: bool = false,

    fn deinit(self: *Part, alloc: std.mem.Allocator) void {
        if (self.value.len > 0) alloc.free(self.value);
        if (self.prefix.len > 0) alloc.free(self.prefix);
        if (self.suffix.len > 0) alloc.free(self.suffix);
        if (self.group_name.len > 0) alloc.free(self.group_name);
    }
};

pub const CompiledComponent = struct {
    pattern_str: []u8 = &.{},
    parts: []Part = &.{},
    group_names: [][]u8 = &.{},
    has_regexp_groups: bool = false,
    separator: ?u8 = null,
    ignore_case: bool = false,

    pub fn deinit(self: *CompiledComponent, alloc: std.mem.Allocator) void {
        if (self.pattern_str.len > 0) alloc.free(self.pattern_str);
        for (self.parts) |*p| p.deinit(alloc);
        if (self.parts.len > 0) alloc.free(self.parts);
        for (self.group_names) |gn| alloc.free(gn);
        if (self.group_names.len > 0) alloc.free(self.group_names);
    }
};

pub const ComponentMatch = struct {
    input: []const u8,
    groups: []?[]const u8,
};

pub const PatternResult = struct {
    matched: [COMPONENT_COUNT]ComponentMatch = undefined,

    pub fn deinit(self: *PatternResult, alloc: std.mem.Allocator) void {
        for (&self.matched) |*m| {
            if (m.groups.len > 0) alloc.free(m.groups);
        }
    }
};

pub const PatternInit = struct {
    protocol: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    hostname: ?[]const u8 = null,
    port: ?[]const u8 = null,
    pathname: ?[]const u8 = null,
    search: ?[]const u8 = null,
    hash: ?[]const u8 = null,
    base_url: ?[]const u8 = null,

    fn get(self: PatternInit, kind: ComponentKind) ?[]const u8 {
        return switch (kind) {
            .protocol => self.protocol,
            .username => self.username,
            .password => self.password,
            .hostname => self.hostname,
            .port => self.port,
            .pathname => self.pathname,
            .search => self.search,
            .hash => self.hash,
        };
    }

    fn set(self: *PatternInit, kind: ComponentKind, val: ?[]const u8) void {
        switch (kind) {
            .protocol => self.protocol = val,
            .username => self.username = val,
            .password => self.password = val,
            .hostname => self.hostname = val,
            .port => self.port = val,
            .pathname => self.pathname = val,
            .search => self.search = val,
            .hash => self.hash = val,
        }
    }
};

pub const Error = error{
    InvalidPattern,
    PatternTooLong,
    TooManyParts,
    TooManyGroups,
    InvalidBaseUrl,
    InvalidUrl,
    JsException,
    OutOfMemory,
};

pub const URLPattern = struct {
    components: [COMPONENT_COUNT]CompiledComponent = undefined,
    has_regexp_groups: bool = false,

    pub fn deinit(self: *URLPattern, alloc: std.mem.Allocator) void {
        for (&self.components) |*comp| comp.deinit(alloc);
    }

    pub fn component(self: *const URLPattern, kind: ComponentKind) *const CompiledComponent {
        return &self.components[@backingInt(kind)];
    }

    pub fn compileString(alloc: std.mem.Allocator, input: []const u8, base_url: ?[]const u8) Error!URLPattern {
        if (input.len > MAX_PATTERN_LEN) return error.PatternTooLong;
        if (base_url) |b| {
            if (b.len > MAX_PATTERN_LEN) return error.PatternTooLong;
        }
        var owned_init = try parsePatternString(alloc, input, base_url);
        defer owned_init.deinit(alloc);
        return compileInit(alloc, owned_init.init, null);
    }

    pub fn compileInit(alloc: std.mem.Allocator, init_in: PatternInit, base_override: ?[]const u8) Error!URLPattern {
        var resolved = init_in;
        const base_str = base_override orelse init_in.base_url;

        var parsed_base: ?whatwg_url.ParsedUrl = null;
        defer if (parsed_base) |*b| b.deinit(alloc);

        var port_buf: [8]u8 = undefined;
        var base_port_str: ?[]const u8 = null;

        if (base_str) |bs| {
            if (bs.len > MAX_PATTERN_LEN) return error.PatternTooLong;
            const pb = whatwg_url.parse(alloc, bs, null) catch return error.InvalidBaseUrl;
            parsed_base = pb;
            if (pb.port) |p| {
                base_port_str = std.fmt.bufPrint(&port_buf, "{d}", .{p}) catch null;
            }
        }

        // Determine if any component more specific than each was given,
        // so unspecified components inherit from baseURL or default to "*".
        var defaults: [COMPONENT_COUNT][]const u8 = .{ "*", "*", "*", "*", "*", "*", "*", "*" };
        var path_join_buf: std.ArrayList(u8) = .empty;
        defer path_join_buf.deinit(alloc);

        if (parsed_base) |pb| {
            var seen_earlier = false;
            if (resolved.protocol == null) {
                resolved.protocol = pb.scheme;
            } else if (!std.ascii.eqlIgnoreCase(resolved.protocol.?, pb.scheme)) {
                seen_earlier = true;
            }

            if (!seen_earlier) {
                if (resolved.hostname == null and resolved.port == null and
                    resolved.username == null and resolved.password == null)
                {
                    if (pb.username.len > 0) resolved.username = pb.username;
                    if (pb.password.len > 0) resolved.password = pb.password;
                    if (pb.host.len > 0) resolved.hostname = pb.host;
                    if (base_port_str) |bp| resolved.port = bp;
                } else {
                    if (resolved.username == null) resolved.username = pb.username;
                    if (resolved.password == null) resolved.password = pb.password;
                    if (resolved.hostname == null) resolved.hostname = pb.host;
                    if (resolved.port == null and resolved.hostname != null and
                        std.ascii.eqlIgnoreCase(resolved.hostname.?, pb.host))
                    {
                        resolved.port = base_port_str orelse "";
                    } else if (resolved.port == null) {
                        resolved.port = "*";
                    }
                    seen_earlier = true;
                }
            }

            if (!seen_earlier and resolved.pathname == null) {
                resolved.pathname = pb.path;
            } else if (!seen_earlier) {
                if (resolved.pathname) |pn| {
                    if (pn.len > 0 and pn[0] != '/') {
                        try resolveRelativePathPattern(alloc, pb.path, pn, &path_join_buf);
                        resolved.pathname = path_join_buf.items;
                    }
                }
            }
            if (!seen_earlier and resolved.search == null) {
                if (resolved.pathname != null and parsed_base != null and
                    std.mem.eql(u8, resolved.pathname.?, pb.path))
                {
                    if (pb.has_query) resolved.search = pb.query;
                }
            }
        }

        // Apply protocol/port normalization and wildcard defaults.
        var proto_buf: std.ArrayList(u8) = .empty;
        defer proto_buf.deinit(alloc);
        if (resolved.protocol) |p| {
            const trimmed = stripTrailingColon(p);
            try proto_buf.appendSlice(alloc, trimmed);
            resolved.protocol = proto_buf.items;
        }

        var search_buf: std.ArrayList(u8) = .empty;
        defer search_buf.deinit(alloc);
        if (resolved.search) |s| {
            const trimmed = if (s.len > 0 and s[0] == '?') s[1..] else s;
            try search_buf.appendSlice(alloc, trimmed);
            resolved.search = search_buf.items;
        }

        var hash_buf: std.ArrayList(u8) = .empty;
        defer hash_buf.deinit(alloc);
        if (resolved.hash) |h| {
            const trimmed = if (h.len > 0 and h[0] == '#') h[1..] else h;
            try hash_buf.appendSlice(alloc, trimmed);
            resolved.hash = hash_buf.items;
        }

        // If a protocol is specified as default port match, normalize empty port.
        if (resolved.port == null and resolved.hostname != null and !std.mem.eql(u8, resolved.hostname.?, "*")) {
            if (resolved.protocol) |p| {
                if (whatwg_url.defaultPortForScheme(p) != null) defaults[@backingInt(ComponentKind.port)] = "";
            }
        }

        var out: URLPattern = .{};
        var init_count: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < init_count) : (i += 1) {
                out.components[i].deinit(alloc);
            }
        }

        // If an explicit component is provided (e.g. pathname), unspecified
        // more-specific components remain "*" unless explicitly cleared.
        for (ALL_COMPONENTS, 0..) |kind, i| {
            const raw = resolved.get(kind) orelse defaults[i];
            if (raw.len > MAX_PATTERN_LEN) return error.PatternTooLong;
            out.components[i] = try compileComponent(alloc, kind, raw);
            if (out.components[i].has_regexp_groups) out.has_regexp_groups = true;
            init_count = i + 1;
        }

        return out;
    }

    pub fn matchComponents(
        self: *const URLPattern,
        alloc: std.mem.Allocator,
        inputs: [COMPONENT_COUNT][]const u8,
    ) Error!?PatternResult {
        var result: PatternResult = .{};
        var done_count: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < done_count) : (i += 1) {
                if (result.matched[i].groups.len > 0) alloc.free(result.matched[i].groups);
            }
        }

        for (ALL_COMPONENTS, 0..) |_, i| {
            const comp = &self.components[i];
            const inp = inputs[i];
            const groups = try alloc.alloc(?[]const u8, comp.group_names.len);
            @memset(groups, null);
            var steps: usize = 0;
            if (!matchComponent(comp, inp, groups, &steps)) {
                alloc.free(groups);
                var j: usize = 0;
                while (j < done_count) : (j += 1) {
                    if (result.matched[j].groups.len > 0) alloc.free(result.matched[j].groups);
                }
                return null;
            }
            result.matched[i] = .{ .input = inp, .groups = groups };
            done_count = i + 1;
        }
        return result;
    }
};

fn stripTrailingColon(s: []const u8) []const u8 {
    if (s.len > 0 and s[s.len - 1] == ':') return s[0 .. s.len - 1];
    return s;
}

fn resolveRelativePathPattern(
    alloc: std.mem.Allocator,
    base_path: []const u8,
    rel_path: []const u8,
    out: *std.ArrayList(u8),
) Error!void {
    out.clearRetainingCapacity();
    if (base_path.len == 0) {
        try out.append(alloc, '/');
        try out.appendSlice(alloc, rel_path);
        return;
    }
    const last_slash = std.mem.lastIndexOfScalar(u8, base_path, '/');
    if (last_slash) |idx| {
        try out.appendSlice(alloc, base_path[0 .. idx + 1]);
    } else {
        try out.append(alloc, '/');
    }
    try out.appendSlice(alloc, rel_path);
}

const OwnedPatternInit = struct {
    init: PatternInit = .{},
    bufs: std.ArrayList([]u8) = .empty,

    fn dupe(self: *OwnedPatternInit, alloc: std.mem.Allocator, s: []const u8) Error![]const u8 {
        const d = try alloc.dupe(u8, s);
        self.bufs.append(alloc, d) catch {
            alloc.free(d);
            return error.OutOfMemory;
        };
        return d;
    }

    fn deinit(self: *OwnedPatternInit, alloc: std.mem.Allocator) void {
        for (self.bufs.items) |b| alloc.free(b);
        self.bufs.deinit(alloc);
    }
};

/// Parse a URL pattern string (possibly containing `:name`, `(...)`, `{...}`, `*`)
/// into component pattern strings without letting WHATWG URL percent-encode pattern syntax.
fn parsePatternString(alloc: std.mem.Allocator, raw: []const u8, base_url: ?[]const u8) Error!OwnedPatternInit {
    var out: OwnedPatternInit = .{};
    errdefer out.deinit(alloc);

    if (base_url) |bu| {
        out.init.base_url = try out.dupe(alloc, bu);
    }

    var rest = raw;
    if (rest.len == 0) return out;

    // Extract protocol if present (letters/pattern chars followed by "://" or ":").
    // Must ignore colons belonging to named parameters like ":id".
    const scheme_end = findSchemeColon(rest);
    var has_scheme = false;
    if (scheme_end) |sc| {
        has_scheme = true;
        out.init.protocol = try out.dupe(alloc, rest[0..sc]);
        rest = rest[sc + 1 ..];
    }

    // Extract hash (#...) outside braces/parens.
    if (findTopLevelScalar(rest, '#')) |hi| {
        out.init.hash = try out.dupe(alloc, rest[hi + 1 ..]);
        rest = rest[0..hi];
    }

    // Extract search (?...) outside braces/parens, ignoring trailing modifier '?' on a part.
    if (findSearchStart(rest)) |qi| {
        out.init.search = try out.dupe(alloc, rest[qi + 1 ..]);
        rest = rest[0..qi];
    }

    // Check for authority ("//...").
    var has_authority = false;
    if (std.mem.startsWith(u8, rest, "//")) {
        has_authority = true;
        rest = rest[2..];
    }

    if (has_authority) {
        const auth_end = findTopLevelScalar(rest, '/') orelse rest.len;
        const authority = rest[0..auth_end];
        rest = rest[auth_end..];

        var hostport = authority;
        if (findTopLevelLastScalar(authority, '@')) |at| {
            const userinfo = authority[0..at];
            hostport = authority[at + 1 ..];
            if (findTopLevelScalar(userinfo, ':')) |ci| {
                out.init.username = try out.dupe(alloc, userinfo[0..ci]);
                out.init.password = try out.dupe(alloc, userinfo[ci + 1 ..]);
            } else {
                out.init.username = try out.dupe(alloc, userinfo);
            }
        }

        // Split hostname and port (IPv6 bracket aware and group/paren aware).
        if (hostport.len > 0) {
            if (hostport[0] == '[') {
                const close_b = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidPattern;
                out.init.hostname = try out.dupe(alloc, hostport[0 .. close_b + 1]);
                if (close_b + 1 < hostport.len) {
                    if (hostport[close_b + 1] != ':') return error.InvalidPattern;
                    out.init.port = try out.dupe(alloc, hostport[close_b + 2 ..]);
                }
            } else if (findPortColon(hostport)) |pc| {
                out.init.hostname = try out.dupe(alloc, hostport[0..pc]);
                out.init.port = try out.dupe(alloc, hostport[pc + 1 ..]);
            } else {
                out.init.hostname = try out.dupe(alloc, hostport);
            }
        }

        if (rest.len > 0) {
            out.init.pathname = try out.dupe(alloc, rest);
        } else if (out.init.search == null and out.init.hash == null) {
            out.init.pathname = try out.dupe(alloc, "/");
        }
    } else if (has_scheme) {
        if (rest.len > 0) out.init.pathname = try out.dupe(alloc, rest);
    } else {
        if (base_url == null) return error.InvalidPattern;
        if (rest.len > 0) out.init.pathname = try out.dupe(alloc, rest);
    }

    return out;
}

fn findSchemeColon(s: []const u8) ?usize {
    if (s.len == 0) return null;
    // Leading ":" is a parameter name (e.g. ":id"), never a scheme.
    if (s[0] == ':') return null;
    var brace: usize = 0;
    var paren: usize = 0;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '{') {
            brace += 1;
            continue;
        }
        if (ch == '}' and brace > 0) {
            brace -= 1;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (brace == 0 and paren == 0) {
            if (ch == ':') {
                // Only treat as scheme if followed by "//" or preceded by pure scheme chars / wildcard.
                if (i + 2 < s.len and s[i + 1] == '/' and s[i + 2] == '/') return i;
                if (i > 0 and isValidSchemePrefix(s[0..i])) return i;
                return null;
            }
            if (ch == '/' or ch == '?' or ch == '#') return null;
        }
    }
    return null;
}

fn isValidSchemePrefix(p: []const u8) bool {
    if (p.len == 0) return false;
    if (std.mem.eql(u8, p, "*")) return true;
    if (!std.ascii.isAlphabetic(p[0])) return false;
    for (p[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return false;
    }
    return true;
}

fn findTopLevelScalar(s: []const u8, target: u8) ?usize {
    var brace: usize = 0;
    var paren: usize = 0;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '{') {
            brace += 1;
            continue;
        }
        if (ch == '}' and brace > 0) {
            brace -= 1;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (brace == 0 and paren == 0 and ch == target) return i;
    }
    return null;
}

fn findTopLevelLastScalar(s: []const u8, target: u8) ?usize {
    var found: ?usize = null;
    var brace: usize = 0;
    var paren: usize = 0;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '{') {
            brace += 1;
            continue;
        }
        if (ch == '}' and brace > 0) {
            brace -= 1;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (brace == 0 and paren == 0 and ch == target) found = i;
    }
    return found;
}

fn findSearchStart(s: []const u8) ?usize {
    var brace: usize = 0;
    var paren: usize = 0;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '{') {
            brace += 1;
            continue;
        }
        if (ch == '}' and brace > 0) {
            brace -= 1;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (brace == 0 and paren == 0 and ch == '?') {
            // Distinguish a query string `?a=1` from a group/param optional modifier
            // like `/users/:id?` or `/files/*?` or `{foo}?`.
            if (i > 0) {
                const prev = s[i - 1];
                if (prev == '}' or prev == ')' or prev == '*') {
                    // Only a query string if followed by something that looks like query text
                    // after a separator; in URLPattern, `\\?` escapes literal `?`, while
                    // bare `?` right after `}`, `)`, `*`, or `:name` is a modifier.
                    continue;
                }
                if (isAfterBareParam(s[0..i])) continue;
            }
            return i;
        }
    }
    return null;
}

fn isAfterBareParam(prefix: []const u8) bool {
    var i = prefix.len;
    if (i == 0) return false;
    while (i > 0 and isIdentChar(prefix[i - 1])) : (i -= 1) {}
    if (i == prefix.len) return false;
    return i > 0 and prefix[i - 1] == ':';
}

fn findPortColon(hostport: []const u8) ?usize {
    var brace: usize = 0;
    var paren: usize = 0;
    var escaped = false;
    var i: usize = 0;
    while (i < hostport.len) : (i += 1) {
        const ch = hostport[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '{') {
            brace += 1;
            continue;
        }
        if (ch == '}' and brace > 0) {
            brace -= 1;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (brace == 0 and paren == 0 and ch == ':') {
            // Check if this is a port separator (digits, wildcard, or group after ':').
            // A hostname param like ":sub.example.com" has non-port chars after it.
            const after = hostport[i + 1 ..];
            if (after.len > 0 and (std.ascii.isDigit(after[0]) or after[0] == '*' or after[0] == '{' or after[0] == '(')) {
                return i;
            }
            if (after.len == 0) return i;
        }
    }
    return null;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_' or ch == '$';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$';
}

fn parseModifier(pattern: []const u8, pos: *usize) Modifier {
    if (pos.* >= pattern.len) return .none;
    return switch (pattern[pos.*]) {
        '?' => blk: {
            pos.* += 1;
            break :blk .optional;
        },
        '*' => blk: {
            pos.* += 1;
            break :blk .zero_or_more;
        },
        '+' => blk: {
            pos.* += 1;
            break :blk .one_or_more;
        },
        else => .none,
    };
}

fn parseBalancedParens(pattern: []const u8, start: usize) Error!struct { inner: []const u8, next: usize } {
    assert(start < pattern.len);
    assert(pattern[start] == '(');
    var depth: usize = 1;
    var i = start + 1;
    var escaped = false;
    var in_class = false;
    while (i < pattern.len) : (i += 1) {
        const ch = pattern[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (in_class) {
            if (ch == ']') in_class = false;
            continue;
        }
        if (ch == '[') {
            in_class = true;
            continue;
        }
        if (ch == '(') {
            depth += 1;
            if (depth > MAX_DEPTH) return error.InvalidPattern;
        } else if (ch == ')') {
            depth -= 1;
            if (depth == 0) {
                return .{ .inner = pattern[start + 1 .. i], .next = i + 1 };
            }
        }
    }
    return error.InvalidPattern;
}

pub fn compileComponent(alloc: std.mem.Allocator, kind: ComponentKind, pattern: []const u8) Error!CompiledComponent {
    if (pattern.len > MAX_PATTERN_LEN) return error.PatternTooLong;

    var parts: std.ArrayList(Part) = .empty;
    errdefer {
        for (parts.items) |*p| p.deinit(alloc);
        parts.deinit(alloc);
    }
    var groups: std.ArrayList([]u8) = .empty;
    errdefer {
        for (groups.items) |g| alloc.free(g);
        groups.deinit(alloc);
    }

    const sep = defaultSeparator(kind);
    var has_regexp_groups = false;
    var next_anon: usize = 0;

    var pending_lit: std.ArrayList(u8) = .empty;
    defer pending_lit.deinit(alloc);

    var i: usize = 0;
    while (i < pattern.len) {
        const ch = pattern[i];
        if (ch == '\\') {
            if (i + 1 >= pattern.len) return error.InvalidPattern;
            try pending_lit.append(alloc, pattern[i + 1]);
            i += 2;
            continue;
        }

        if (ch == ':') {
            if (i + 1 >= pattern.len or !isIdentStart(pattern[i + 1])) return error.InvalidPattern;
            var j = i + 2;
            while (j < pattern.len and isIdentChar(pattern[j])) : (j += 1) {}
            const gname = pattern[i + 1 .. j];
            i = j;

            var regex_src: ?[]const u8 = null;
            if (i < pattern.len and pattern[i] == '(') {
                const paren = try parseBalancedParens(pattern, i);
                regex_src = paren.inner;
                i = paren.next;
                has_regexp_groups = true;
            }
            const mod = parseModifier(pattern, &i);

            // Attach trailing single separator char from pending_lit as prefix when optional/repeating.
            var prefix_slice: []const u8 = "";
            if (sep) |sv| {
                if (pending_lit.items.len > 0 and pending_lit.items[pending_lit.items.len - 1] == sv and
                    (mod != .none or pending_lit.items.len == 1))
                {
                    prefix_slice = pending_lit.items[pending_lit.items.len - 1 ..];
                    pending_lit.items.len -= 1;
                }
            }
            if (pending_lit.items.len > 0) {
                try appendFixedPart(alloc, &parts, pending_lit.items);
                pending_lit.clearRetainingCapacity();
            }

            const gidx = try registerGroup(alloc, &groups, gname);
            var p: Part = .{
                .kind = if (regex_src != null) .regexp else .segment_wildcard,
                .modifier = mod,
                .group_idx = gidx,
                .has_explicit_prefix = prefix_slice.len > 0,
            };
            errdefer p.deinit(alloc);
            p.group_name = try alloc.dupe(u8, gname);
            if (prefix_slice.len > 0) p.prefix = try alloc.dupe(u8, prefix_slice);
            if (regex_src) |rs| p.value = try alloc.dupe(u8, rs);
            if (parts.items.len >= MAX_PARTS) return error.TooManyParts;
            try parts.append(alloc, p);
            continue;
        }

        if (ch == '*') {
            i += 1;
            const mod = parseModifier(pattern, &i);
            if (pending_lit.items.len > 0) {
                try appendFixedPart(alloc, &parts, pending_lit.items);
                pending_lit.clearRetainingCapacity();
            }
            var name_buf: [16]u8 = undefined;
            const anon_name = std.fmt.bufPrint(&name_buf, "{d}", .{next_anon}) catch return error.TooManyGroups;
            next_anon += 1;
            const gidx = try registerGroup(alloc, &groups, anon_name);
            var p: Part = .{
                .kind = .full_wildcard,
                .modifier = mod,
                .group_idx = gidx,
            };
            errdefer p.deinit(alloc);
            p.group_name = try alloc.dupe(u8, anon_name);
            if (parts.items.len >= MAX_PARTS) return error.TooManyParts;
            try parts.append(alloc, p);
            continue;
        }

        if (ch == '(') {
            const paren = try parseBalancedParens(pattern, i);
            i = paren.next;
            const mod = parseModifier(pattern, &i);
            if (pending_lit.items.len > 0) {
                try appendFixedPart(alloc, &parts, pending_lit.items);
                pending_lit.clearRetainingCapacity();
            }
            has_regexp_groups = true;
            var name_buf: [16]u8 = undefined;
            const anon_name = std.fmt.bufPrint(&name_buf, "{d}", .{next_anon}) catch return error.TooManyGroups;
            next_anon += 1;
            const gidx = try registerGroup(alloc, &groups, anon_name);
            var p: Part = .{
                .kind = .regexp,
                .modifier = mod,
                .group_idx = gidx,
            };
            errdefer p.deinit(alloc);
            p.group_name = try alloc.dupe(u8, anon_name);
            p.value = try alloc.dupe(u8, paren.inner);
            if (parts.items.len >= MAX_PARTS) return error.TooManyParts;
            try parts.append(alloc, p);
            continue;
        }

        if (ch == '{') {
            if (pending_lit.items.len > 0) {
                try appendFixedPart(alloc, &parts, pending_lit.items);
                pending_lit.clearRetainingCapacity();
            }
            const close_brace = findMatchingBrace(pattern, i) orelse return error.InvalidPattern;
            const inner = pattern[i + 1 .. close_brace];
            i = close_brace + 1;
            const mod = parseModifier(pattern, &i);
            try parseBraceGroup(alloc, inner, mod, &parts, &groups, &next_anon, &has_regexp_groups);
            continue;
        }

        if (ch == '}') return error.InvalidPattern;

        try pending_lit.append(alloc, ch);
        i += 1;
    }

    if (pending_lit.items.len > 0) {
        try appendFixedPart(alloc, &parts, pending_lit.items);
    }

    const pat_copy = try alloc.dupe(u8, pattern);
    errdefer alloc.free(pat_copy);

    return .{
        .pattern_str = pat_copy,
        .parts = try parts.toOwnedSlice(alloc),
        .group_names = try groups.toOwnedSlice(alloc),
        .has_regexp_groups = has_regexp_groups,
        .separator = sep,
        .ignore_case = caseInsensitive(kind),
    };
}

fn findMatchingBrace(pattern: []const u8, start: usize) ?usize {
    var i = start + 1;
    var escaped = false;
    var paren: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const ch = pattern[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (ch == '(') {
            paren += 1;
            continue;
        }
        if (ch == ')' and paren > 0) {
            paren -= 1;
            continue;
        }
        if (paren == 0 and ch == '}') return i;
    }
    return null;
}

fn appendFixedPart(alloc: std.mem.Allocator, parts: *std.ArrayList(Part), text: []const u8) Error!void {
    if (parts.items.len >= MAX_PARTS) return error.TooManyParts;
    const copy = try alloc.dupe(u8, text);
    errdefer alloc.free(copy);
    try parts.append(alloc, .{
        .kind = .fixed,
        .value = copy,
    });
}

fn registerGroup(alloc: std.mem.Allocator, groups: *std.ArrayList([]u8), name: []const u8) Error!u16 {
    for (groups.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return error.InvalidPattern;
    }
    if (groups.items.len >= MAX_GROUPS) return error.TooManyGroups;
    const dup = try alloc.dupe(u8, name);
    errdefer alloc.free(dup);
    try groups.append(alloc, dup);
    return @intCast(groups.items.len - 1);
}

fn parseBraceGroup(
    alloc: std.mem.Allocator,
    inner: []const u8,
    mod: Modifier,
    parts: *std.ArrayList(Part),
    groups: *std.ArrayList([]u8),
    next_anon: *usize,
    has_regexp_groups: *bool,
) Error!void {
    // Supports `{literal}`, `{prefix:name}`, `{prefix:name(regex)suffix}`, `{prefix*suffix}`.
    var prefix_buf: std.ArrayList(u8) = .empty;
    defer prefix_buf.deinit(alloc);
    var suffix_buf: std.ArrayList(u8) = .empty;
    defer suffix_buf.deinit(alloc);

    var p_kind: PartKind = .fixed;
    var gname_slice: []const u8 = "";
    var regex_slice: []const u8 = "";
    var saw_param = false;

    var i: usize = 0;
    while (i < inner.len) {
        const ch = inner[i];
        if (ch == '\\') {
            if (i + 1 >= inner.len) return error.InvalidPattern;
            if (saw_param) try suffix_buf.append(alloc, inner[i + 1]) else try prefix_buf.append(alloc, inner[i + 1]);
            i += 2;
            continue;
        }
        if (!saw_param and ch == ':') {
            if (i + 1 >= inner.len or !isIdentStart(inner[i + 1])) return error.InvalidPattern;
            var j = i + 2;
            while (j < inner.len and isIdentChar(inner[j])) : (j += 1) {}
            gname_slice = inner[i + 1 .. j];
            i = j;
            if (i < inner.len and inner[i] == '(') {
                const paren = try parseBalancedParens(inner, i);
                regex_slice = paren.inner;
                i = paren.next;
                p_kind = .regexp;
                has_regexp_groups.* = true;
            } else {
                p_kind = .segment_wildcard;
            }
            saw_param = true;
            continue;
        }
        if (!saw_param and ch == '*') {
            i += 1;
            p_kind = .full_wildcard;
            saw_param = true;
            continue;
        }
        if (saw_param) try suffix_buf.append(alloc, ch) else try prefix_buf.append(alloc, ch);
        i += 1;
    }

    if (parts.items.len >= MAX_PARTS) return error.TooManyParts;
    if (!saw_param) {
        var p: Part = .{
            .kind = .fixed,
            .modifier = mod,
        };
        errdefer p.deinit(alloc);
        p.value = try alloc.dupe(u8, prefix_buf.items);
        try parts.append(alloc, p);
        return;
    }

    var name_buf: [16]u8 = undefined;
    const final_name = if (gname_slice.len > 0)
        gname_slice
    else blk: {
        const an = std.fmt.bufPrint(&name_buf, "{d}", .{next_anon.*}) catch return error.TooManyGroups;
        next_anon.* += 1;
        break :blk an;
    };
    const gidx = try registerGroup(alloc, groups, final_name);
    var p: Part = .{
        .kind = p_kind,
        .modifier = mod,
        .group_idx = gidx,
        .has_explicit_prefix = prefix_buf.items.len > 0,
    };
    errdefer p.deinit(alloc);
    p.group_name = try alloc.dupe(u8, final_name);
    if (prefix_buf.items.len > 0) p.prefix = try alloc.dupe(u8, prefix_buf.items);
    if (suffix_buf.items.len > 0) p.suffix = try alloc.dupe(u8, suffix_buf.items);
    if (regex_slice.len > 0) p.value = try alloc.dupe(u8, regex_slice);
    try parts.append(alloc, p);
}

// ── Bounded Matching Engine ────────────────────────────────────────

fn eqChar(a: u8, b: u8, ignore_case: bool) bool {
    if (ignore_case) return std.ascii.toLower(a) == std.ascii.toLower(b);
    return a == b;
}

fn startsWithAt(input: []const u8, pos: usize, needle: []const u8, ignore_case: bool) bool {
    if (needle.len == 0) return true;
    if (pos + needle.len > input.len) return false;
    for (needle, 0..) |ch, k| {
        if (!eqChar(input[pos + k], ch, ignore_case)) return false;
    }
    return true;
}

fn matchComponent(
    comp: *const CompiledComponent,
    input: []const u8,
    groups: []?[]const u8,
    steps: *usize,
) bool {
    // Fast path for a single ungrouped full wildcard "*".
    if (comp.parts.len == 1 and comp.parts[0].kind == .full_wildcard and comp.parts[0].modifier == .none and
        comp.parts[0].prefix.len == 0 and comp.parts[0].suffix.len == 0)
    {
        if (comp.parts[0].group_idx) |gi| groups[gi] = input;
        return true;
    }
    return matchParts(comp, 0, input, 0, groups, steps);
}

fn matchParts(
    comp: *const CompiledComponent,
    part_idx: usize,
    input: []const u8,
    pos: usize,
    groups: []?[]const u8,
    steps: *usize,
) bool {
    steps.* += 1;
    if (steps.* > MAX_MATCH_STEPS) return false;

    if (part_idx == comp.parts.len) {
        return pos == input.len;
    }

    const part = &comp.parts[part_idx];
    const allow_zero = part.modifier == .optional or part.modifier == .zero_or_more;
    const allow_repeat = part.modifier == .zero_or_more or part.modifier == .one_or_more;

    if (part.kind == .fixed) {
        if (allow_repeat) {
            return matchFixedRepeat(comp, part_idx, part, input, pos, groups, steps, allow_zero);
        }
        if (startsWithAt(input, pos, part.value, comp.ignore_case)) {
            if (matchParts(comp, part_idx + 1, input, pos + part.value.len, groups, steps)) return true;
        }
        if (allow_zero) {
            return matchParts(comp, part_idx + 1, input, pos, groups, steps);
        }
        return false;
    }

    // Dynamic part: segment_wildcard, regexp, or full_wildcard.
    const saved_group: ?[]const u8 = if (part.group_idx) |gi| groups[gi] else null;

    if (allow_repeat) {
        if (matchDynamicRepeat(comp, part_idx, part, input, pos, groups, steps, pos, 0, allow_zero)) {
            return true;
        }
        if (part.group_idx) |gi| groups[gi] = saved_group;
        return false;
    }

    // Try matching once (prefix + body + suffix).
    if (startsWithAt(input, pos, part.prefix, comp.ignore_case)) {
        const body_start = pos + part.prefix.len;
        if (tryDynamicBody(comp, part_idx, part, input, body_start, groups, steps)) return true;
    }
    if (part.group_idx) |gi| groups[gi] = saved_group;

    // If optional, try skipping entire part.
    if (allow_zero) {
        return matchParts(comp, part_idx + 1, input, pos, groups, steps);
    }
    return false;
}

fn matchFixedRepeat(
    comp: *const CompiledComponent,
    part_idx: usize,
    part: *const Part,
    input: []const u8,
    pos: usize,
    groups: []?[]const u8,
    steps: *usize,
    allow_zero: bool,
) bool {
    if (part.value.len == 0) {
        return matchParts(comp, part_idx + 1, input, pos, groups, steps);
    }
    var count: usize = 0;
    var cur = pos;
    while (startsWithAt(input, cur, part.value, comp.ignore_case)) {
        count += 1;
        cur += part.value.len;
    }
    const min_count: usize = if (allow_zero) 0 else 1;
    var k = count;
    while (true) {
        if (k < min_count) break;
        if (matchParts(comp, part_idx + 1, input, pos + k * part.value.len, groups, steps)) return true;
        if (k == 0) break;
        k -= 1;
    }
    return false;
}

fn tryDynamicBody(
    comp: *const CompiledComponent,
    part_idx: usize,
    part: *const Part,
    input: []const u8,
    body_start: usize,
    groups: []?[]const u8,
    steps: *usize,
) bool {
    switch (part.kind) {
        .segment_wildcard => {
            var max_end = body_start;
            while (max_end < input.len) : (max_end += 1) {
                if (comp.separator) |sep| {
                    if (input[max_end] == sep) break;
                }
            }
            if (max_end == body_start) return false;
            var end = max_end;
            while (end > body_start) : (end -= 1) {
                if (!startsWithAt(input, end, part.suffix, comp.ignore_case)) continue;
                if (part.group_idx) |gi| groups[gi] = input[body_start..end];
                if (matchParts(comp, part_idx + 1, input, end + part.suffix.len, groups, steps)) return true;
            }
            return false;
        },
        .full_wildcard => {
            var end = input.len;
            while (true) {
                if (startsWithAt(input, end, part.suffix, comp.ignore_case)) {
                    if (part.group_idx) |gi| groups[gi] = input[body_start..end];
                    if (matchParts(comp, part_idx + 1, input, end + part.suffix.len, groups, steps)) return true;
                }
                if (end == body_start) break;
                end -= 1;
            }
            return false;
        },
        .regexp => {
            var end = input.len;
            while (true) {
                if (startsWithAt(input, end, part.suffix, comp.ignore_case)) {
                    if (matchBoundedRegex(part.value, input[body_start..end], comp.ignore_case, steps)) {
                        if (part.group_idx) |gi| groups[gi] = input[body_start..end];
                        if (matchParts(comp, part_idx + 1, input, end + part.suffix.len, groups, steps)) return true;
                    }
                }
                if (end == body_start) break;
                end -= 1;
            }
            return false;
        },
        .fixed => unreachable,
    }
}

fn matchDynamicRepeat(
    comp: *const CompiledComponent,
    part_idx: usize,
    part: *const Part,
    input: []const u8,
    cur: usize,
    groups: []?[]const u8,
    steps: *usize,
    group_start: usize,
    reps: usize,
    allow_zero: bool,
) bool {
    steps.* += 1;
    if (steps.* > MAX_MATCH_STEPS) return false;

    const min_reps: usize = if (allow_zero) 0 else 1;
    const saved = if (part.group_idx) |gi| groups[gi] else null;

    // For repeating parts (like /:path*), prefix precedes each segment while
    // the captured group holds everything from after the first prefix through
    // the end of the last segment.
    const next_prefix_ok = startsWithAt(input, cur, part.prefix, comp.ignore_case);
    if (next_prefix_ok) {
        const body_start = cur + part.prefix.len;
        const cap_start = if (reps == 0) body_start else group_start;
        if (reps < MAX_PATTERN_LEN) {
            var max_end = input.len;
            if (part.kind == .segment_wildcard) {
                max_end = body_start;
                while (max_end < input.len) : (max_end += 1) {
                    if (comp.separator) |sep| {
                        if (input[max_end] == sep) break;
                    }
                }
            }
            const min_end = if (part.kind == .segment_wildcard) body_start + 1 else body_start;
            if (max_end >= min_end) {
                var end = max_end;
                while (true) {
                    if (end == cur and part.prefix.len == 0 and part.suffix.len == 0) {
                        // Avoid zero-progress infinite recursion.
                    } else if (startsWithAt(input, end, part.suffix, comp.ignore_case)) {
                        const seg_ok = switch (part.kind) {
                            .segment_wildcard => end > body_start,
                            .full_wildcard => true,
                            .regexp => matchBoundedRegex(part.value, input[body_start..end], comp.ignore_case, steps),
                            .fixed => unreachable,
                        };
                        if (seg_ok) {
                            const next_pos = end + part.suffix.len;
                            if (part.group_idx) |gi| groups[gi] = input[cap_start..end];
                            if (matchDynamicRepeat(comp, part_idx, part, input, next_pos, groups, steps, cap_start, reps + 1, allow_zero)) {
                                return true;
                            }
                            if (part.group_idx) |gi| groups[gi] = saved;
                        }
                    }
                    if (end <= min_end) break;
                    end -= 1;
                }
            }
        }
    }

    if (reps >= min_reps) {
        if (reps == 0) {
            if (part.group_idx) |gi| groups[gi] = null;
        }
        return matchParts(comp, part_idx + 1, input, cur, groups, steps);
    }
    return false;
}

// ── Bounded Mini-Regex Engine (zero ReDoS) ─────────────────────────

const RegexMatcher = struct {
    pattern: []const u8,
    input: []const u8,
    ignore_case: bool,
    steps: *usize,

    fn matchFull(self: *RegexMatcher) bool {
        // Split top-level alternation `a|b|c`.
        var start: usize = 0;
        var i: usize = 0;
        var depth: usize = 0;
        var in_class = false;
        var escaped = false;
        while (i <= self.pattern.len) : (i += 1) {
            if (i < self.pattern.len) {
                const ch = self.pattern[i];
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (ch == '\\') {
                    escaped = true;
                    continue;
                }
                if (in_class) {
                    if (ch == ']') in_class = false;
                    continue;
                }
                if (ch == '[') {
                    in_class = true;
                    continue;
                }
                if (ch == '(') {
                    depth += 1;
                    continue;
                }
                if (ch == ')' and depth > 0) {
                    depth -= 1;
                    continue;
                }
                if (ch != '|' or depth != 0) continue;
            }
            if (self.matchSeq(start, i, 0, self.input.len, 0)) return true;
            start = i + 1;
        }
        return false;
    }

    fn matchSeq(self: *RegexMatcher, p_start: usize, p_end: usize, i_pos: usize, i_end: usize, depth: usize) bool {
        self.steps.* += 1;
        if (self.steps.* > MAX_MATCH_STEPS or depth > MAX_DEPTH) return false;
        if (p_start == p_end) return i_pos == i_end;

        // Parse one atom [p_start..atom_end] and optional quantifier.
        var atom_end = p_start;
        if (self.pattern[p_start] == '^') {
            return i_pos == 0 and self.matchSeq(p_start + 1, p_end, i_pos, i_end, depth);
        }
        if (self.pattern[p_start] == '$') {
            return i_pos == i_end and self.matchSeq(p_start + 1, p_end, i_pos, i_end, depth);
        }

        if (self.pattern[p_start] == '(') {
            var d: usize = 1;
            var k = p_start + 1;
            var esc = false;
            var ic = false;
            while (k < p_end) : (k += 1) {
                const ch = self.pattern[k];
                if (esc) {
                    esc = false;
                    continue;
                }
                if (ch == '\\') {
                    esc = true;
                    continue;
                }
                if (ic) {
                    if (ch == ']') ic = false;
                    continue;
                }
                if (ch == '[') {
                    ic = true;
                    continue;
                }
                if (ch == '(') d += 1 else if (ch == ')') {
                    d -= 1;
                    if (d == 0) break;
                }
            }
            if (k >= p_end) return false;
            atom_end = k + 1;
        } else if (self.pattern[p_start] == '[') {
            var k = p_start + 1;
            if (k < p_end and self.pattern[k] == '^') k += 1;
            if (k < p_end and self.pattern[k] == ']') k += 1;
            var esc = false;
            while (k < p_end) : (k += 1) {
                if (esc) {
                    esc = false;
                    continue;
                }
                if (self.pattern[k] == '\\') {
                    esc = true;
                    continue;
                }
                if (self.pattern[k] == ']') break;
            }
            if (k >= p_end) return false;
            atom_end = k + 1;
        } else if (self.pattern[p_start] == '\\') {
            if (p_start + 1 >= p_end) return false;
            atom_end = p_start + 2;
        } else {
            atom_end = p_start + 1;
        }

        var q_min: usize = 1;
        var q_max: usize = 1;
        var next_p = atom_end;
        var lazy = false;

        if (next_p < p_end) {
            switch (self.pattern[next_p]) {
                '?' => {
                    q_min = 0;
                    q_max = 1;
                    next_p += 1;
                },
                '*' => {
                    q_min = 0;
                    q_max = self.input.len - i_pos;
                    next_p += 1;
                },
                '+' => {
                    q_min = 1;
                    q_max = self.input.len - i_pos;
                    next_p += 1;
                },
                '{' => {
                    if (parseBraceQuantifier(self.pattern[next_p..p_end], self.input.len - i_pos)) |q| {
                        q_min = q.min;
                        q_max = q.max;
                        next_p += q.consumed;
                    }
                },
                else => {},
            }
            if (next_p < p_end and self.pattern[next_p] == '?' and (q_max > q_min)) {
                lazy = true;
                next_p += 1;
            }
        }

        const is_group = self.pattern[p_start] == '(';
        if (!is_group) {
            // Simple single-character atom: fast repetition.
            var max_fit: usize = 0;
            while (max_fit < q_max and i_pos + max_fit < i_end) {
                if (!self.matchAtomChar(p_start, atom_end, self.input[i_pos + max_fit])) break;
                max_fit += 1;
            }
            if (max_fit < q_min) return false;
            if (lazy) {
                var k = q_min;
                while (k <= max_fit) : (k += 1) {
                    if (self.matchSeq(next_p, p_end, i_pos + k, i_end, depth)) return true;
                }
            } else {
                var k = max_fit;
                while (true) {
                    if (self.matchSeq(next_p, p_end, i_pos + k, i_end, depth)) return true;
                    if (k <= q_min) break;
                    k -= 1;
                }
            }
            return false;
        }

        // Grouped sub-pattern: strip non-capturing `(?:...)` prefix if present.
        var grp_start = p_start + 1;
        const grp_end = atom_end - 1;
        if (grp_start + 1 < grp_end and self.pattern[grp_start] == '?' and self.pattern[grp_start + 1] == ':') {
            grp_start += 2;
        }
        return self.matchGroupRepeat(grp_start, grp_end, next_p, p_end, i_pos, i_end, q_min, q_max, 0, depth + 1);
    }

    fn matchGroupRepeat(
        self: *RegexMatcher,
        g_start: usize,
        g_end: usize,
        next_p: usize,
        p_end: usize,
        i_pos: usize,
        i_end: usize,
        q_min: usize,
        q_max: usize,
        reps: usize,
        depth: usize,
    ) bool {
        self.steps.* += 1;
        if (self.steps.* > MAX_MATCH_STEPS or depth > MAX_DEPTH) return false;

        if (reps >= q_min) {
            if (self.matchSeq(next_p, p_end, i_pos, i_end, depth)) return true;
        }
        if (reps >= q_max) return false;

        // Try each length from i_pos+1..=i_end (and empty only when reps < q_min).
        var end = i_end;
        while (end >= i_pos) : (end -= 1) {
            if (end == i_pos and reps >= q_min) break;
            if (self.matchGroupAlt(g_start, g_end, i_pos, end, depth)) {
                if (self.matchGroupRepeat(g_start, g_end, next_p, p_end, end, i_end, q_min, q_max, reps + 1, depth)) {
                    return true;
                }
            }
            if (end == i_pos) break;
        }
        return false;
    }

    fn matchGroupAlt(self: *RegexMatcher, g_start: usize, g_end: usize, i_pos: usize, i_end: usize, depth: usize) bool {
        var start = g_start;
        var i = g_start;
        var d: usize = 0;
        var ic = false;
        var esc = false;
        while (i <= g_end) : (i += 1) {
            if (i < g_end) {
                const ch = self.pattern[i];
                if (esc) {
                    esc = false;
                    continue;
                }
                if (ch == '\\') {
                    esc = true;
                    continue;
                }
                if (ic) {
                    if (ch == ']') ic = false;
                    continue;
                }
                if (ch == '[') {
                    ic = true;
                    continue;
                }
                if (ch == '(') {
                    d += 1;
                    continue;
                }
                if (ch == ')' and d > 0) {
                    d -= 1;
                    continue;
                }
                if (ch != '|' or d != 0) continue;
            }
            if (self.matchSeq(start, i, i_pos, i_end, depth)) return true;
            start = i + 1;
        }
        return false;
    }

    fn matchAtomChar(self: *const RegexMatcher, a_start: usize, a_end: usize, ch: u8) bool {
        const first = self.pattern[a_start];
        if (first == '.') return ch != '\n' and ch != '\r';
        if (first == '\\' and a_start + 1 < a_end) {
            return matchEscapeChar(self.pattern[a_start + 1], ch, self.ignore_case);
        }
        if (first == '[' and a_end >= a_start + 2) {
            return matchCharClass(self.pattern[a_start + 1 .. a_end - 1], ch, self.ignore_case);
        }
        return eqChar(first, ch, self.ignore_case);
    }
};

fn matchEscapeChar(esc: u8, ch: u8, ignore_case: bool) bool {
    return switch (esc) {
        'd' => std.ascii.isDigit(ch),
        'D' => !std.ascii.isDigit(ch),
        'w' => std.ascii.isAlphanumeric(ch) or ch == '_',
        'W' => !(std.ascii.isAlphanumeric(ch) or ch == '_'),
        's' => std.ascii.isWhitespace(ch),
        'S' => !std.ascii.isWhitespace(ch),
        'n' => ch == '\n',
        'r' => ch == '\r',
        't' => ch == '\t',
        else => eqChar(esc, ch, ignore_case),
    };
}

fn matchCharClass(inner: []const u8, ch: u8, ignore_case: bool) bool {
    if (inner.len == 0) return false;
    var i: usize = 0;
    const negated = inner[0] == '^';
    if (negated) i = 1;
    var matched = false;
    while (i < inner.len) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            if (matchEscapeChar(inner[i + 1], ch, ignore_case)) matched = true;
            i += 2;
            continue;
        }
        const lo = inner[i];
        if (i + 2 < inner.len and inner[i + 1] == '-') {
            const hi = inner[i + 2];
            if (ignore_case) {
                const c_lo = std.ascii.toLower(ch);
                if (c_lo >= std.ascii.toLower(lo) and c_lo <= std.ascii.toLower(hi)) matched = true;
            } else {
                if (ch >= lo and ch <= hi) matched = true;
            }
            i += 3;
            continue;
        }
        if (eqChar(lo, ch, ignore_case)) matched = true;
        i += 1;
    }
    return if (negated) !matched else matched;
}

fn parseBraceQuantifier(s: []const u8, max_cap: usize) ?struct { min: usize, max: usize, consumed: usize } {
    if (s.len < 3 or s[0] != '{') return null;
    const close = std.mem.indexOfScalar(u8, s, '}') orelse return null;
    const inner = s[1..close];
    if (inner.len == 0) return null;
    if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
        const min_s = inner[0..comma];
        const max_s = inner[comma + 1 ..];
        const min_v = if (min_s.len == 0) 0 else std.fmt.parseInt(usize, min_s, 10) catch return null;
        const max_v = if (max_s.len == 0) max_cap else std.fmt.parseInt(usize, max_s, 10) catch return null;
        if (max_v < min_v) return null;
        return .{ .min = min_v, .max = @min(max_v, max_cap), .consumed = close + 1 };
    }
    const exact = std.fmt.parseInt(usize, inner, 10) catch return null;
    return .{ .min = exact, .max = @min(exact, max_cap), .consumed = close + 1 };
}

fn matchBoundedRegex(pattern: []const u8, input: []const u8, ignore_case: bool, steps: *usize) bool {
    var m: RegexMatcher = .{
        .pattern = pattern,
        .input = input,
        .ignore_case = ignore_case,
        .steps = steps,
    };
    return m.matchFull();
}

// ── QuickJS Bindings ───────────────────────────────────────────────

pub var url_pattern_class_id: c.ClassID = 0;

fn finalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    _ = rt;
    if (c.getOpaque(val, url_pattern_class_id)) |ptr| {
        const pat: *URLPattern = @ptrCast(@alignCast(ptr));
        pat.deinit(gpa);
        gpa.destroy(pat);
    }
}

fn dupJsString(ctx: ?*c.Context, val: c.Value) Error!?[]u8 {
    if (c.isUndefined(val) != 0) return null;
    var len: usize = 0;
    const cs = c.toCStringLen(ctx, &len, val) orelse return error.JsException;
    defer c.freeCString(ctx, cs);
    if (len > MAX_PATTERN_LEN) return error.PatternTooLong;
    return try gpa.dupe(u8, cs[0..len]);
}

const JsInitStorage = struct {
    init: PatternInit = .{},
    bufs: [9]?[]u8 = @splat(null),

    fn deinit(self: *JsInitStorage) void {
        for (&self.bufs) |*b| {
            if (b.*) |s| {
                gpa.free(s);
                b.* = null;
            }
        }
    }
};

fn readJsInit(ctx: ?*c.Context, obj: c.Value) Error!JsInitStorage {
    var st: JsInitStorage = .{};
    errdefer st.deinit();

    for (ALL_COMPONENTS, 0..) |kind, i| {
        const v = c.getPropertyStr(ctx, obj, componentName(kind));
        defer c.freeValue(ctx, v);
        if (c.isException(v) != 0) return error.JsException;
        if (c.isUndefined(v) == 0) {
            const s = (try dupJsString(ctx, v)) orelse continue;
            st.bufs[i] = s;
            st.init.set(kind, s);
        }
    }
    const bv = c.getPropertyStr(ctx, obj, "baseURL");
    defer c.freeValue(ctx, bv);
    if (c.isException(bv) != 0) return error.JsException;
    if (c.isUndefined(bv) == 0) {
        if (try dupJsString(ctx, bv)) |s| {
            st.bufs[8] = s;
            st.init.base_url = s;
        }
    }
    return st;
}

fn patternCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (c.isUndefined(new_target) != 0) {
        return c.throwTypeError(ctx, "URLPattern constructor requires 'new'");
    }

    var compiled: URLPattern = undefined;
    if (argc == 0 or c.isUndefined(argv[0]) != 0) {
        compiled = URLPattern.compileInit(gpa, .{}, null) catch |err| return throwPatternError(ctx, err);
    } else if (c.isObject(argv[0]) != 0 and c.isNull(argv[0]) == 0) {
        var init_st = readJsInit(ctx, argv[0]) catch |err| return throwPatternError(ctx, err);
        defer init_st.deinit();
        var base_opt: ?[]u8 = null;
        defer if (base_opt) |b| gpa.free(b);
        if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
            base_opt = dupJsString(ctx, argv[1]) catch |err| return throwPatternError(ctx, err);
        }
        compiled = URLPattern.compileInit(gpa, init_st.init, base_opt) catch |err| return throwPatternError(ctx, err);
    } else {
        const input_s = (dupJsString(ctx, argv[0]) catch |err| return throwPatternError(ctx, err)) orelse "";
        defer gpa.free(input_s);
        var base_opt: ?[]u8 = null;
        defer if (base_opt) |b| gpa.free(b);
        if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
            base_opt = dupJsString(ctx, argv[1]) catch |err| return throwPatternError(ctx, err);
        }
        compiled = URLPattern.compileString(gpa, input_s, base_opt) catch |err| return throwPatternError(ctx, err);
    }

    const pat_ptr = gpa.create(URLPattern) catch {
        compiled.deinit(gpa);
        return c.throwOutOfMemory(ctx);
    };
    pat_ptr.* = compiled;

    const proto = c.getPropertyStr(ctx, new_target, "prototype");
    defer c.freeValue(ctx, proto);
    const obj = if (c.isObject(proto) != 0)
        c.newObjectProtoClass(ctx, proto, url_pattern_class_id)
    else
        c.newObjectClass(ctx, url_pattern_class_id);
    if (c.isException(obj) != 0) {
        pat_ptr.deinit(gpa);
        gpa.destroy(pat_ptr);
        return obj;
    }
    c.setOpaque(obj, pat_ptr);
    return obj;
}

fn throwPatternError(ctx: ?*c.Context, err: Error) c.Value {
    return switch (err) {
        error.JsException => c.JS_EXCEPTION,
        error.OutOfMemory => c.throwOutOfMemory(ctx),
        error.PatternTooLong => c.throwRangeError(ctx, "URLPattern input exceeds maximum length"),
        error.TooManyParts => c.throwTypeError(ctx, "URLPattern has too many parts"),
        error.TooManyGroups => c.throwTypeError(ctx, "URLPattern has too many groups"),
        error.InvalidBaseUrl => c.throwTypeError(ctx, "Invalid baseURL in URLPattern"),
        else => if (c.hasException(ctx)) c.JS_EXCEPTION else c.throwTypeError(ctx, "Invalid URLPattern syntax"),
    };
}

const ResolvedTarget = struct {
    inputs: [COMPONENT_COUNT][]const u8 = @splat(""),
    owned_url: ?whatwg_url.ParsedUrl = null,
    port_buf: [8]u8 = undefined,
    proto_buf: ?[]u8 = null,
    search_buf: ?[]u8 = null,
    hash_buf: ?[]u8 = null,
    init_st: JsInitStorage = .{},

    fn deinit(self: *ResolvedTarget) void {
        if (self.owned_url) |*u| u.deinit(gpa);
        if (self.proto_buf) |b| gpa.free(b);
        if (self.search_buf) |b| gpa.free(b);
        if (self.hash_buf) |b| gpa.free(b);
        self.init_st.deinit();
    }
};

fn resolveTargetInputs(ctx: ?*c.Context, argc: c_int, argv: [*c]c.Value, out: *ResolvedTarget) Error!bool {
    if (argc == 0 or c.isUndefined(argv[0]) != 0) {
        return true;
    }
    if (c.isObject(argv[0]) != 0 and c.isNull(argv[0]) == 0) {
        out.init_st = try readJsInit(ctx, argv[0]);
        var base_opt: ?[]u8 = null;
        defer if (base_opt) |b| gpa.free(b);
        if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
            base_opt = try dupJsString(ctx, argv[1]);
        }
        const bstr = base_opt orelse out.init_st.init.base_url;
        if (bstr) |bs| {
            const pb = whatwg_url.parse(gpa, bs, null) catch return false;
            out.owned_url = pb;
            out.inputs[@backingInt(ComponentKind.protocol)] = pb.scheme;
            out.inputs[@backingInt(ComponentKind.username)] = pb.username;
            out.inputs[@backingInt(ComponentKind.password)] = pb.password;
            out.inputs[@backingInt(ComponentKind.hostname)] = pb.host;
            if (pb.port) |p| {
                out.inputs[@backingInt(ComponentKind.port)] = std.fmt.bufPrint(&out.port_buf, "{d}", .{p}) catch "";
            }
            out.inputs[@backingInt(ComponentKind.pathname)] = pb.path;
            if (pb.has_query) out.inputs[@backingInt(ComponentKind.search)] = pb.query;
            if (pb.has_fragment) out.inputs[@backingInt(ComponentKind.hash)] = pb.fragment;
        }
        for (ALL_COMPONENTS, 0..) |kind, i| {
            if (out.init_st.init.get(kind)) |v| {
                out.inputs[i] = switch (kind) {
                    .protocol => stripTrailingColon(v),
                    .search => if (v.len > 0 and v[0] == '?') v[1..] else v,
                    .hash => if (v.len > 0 and v[0] == '#') v[1..] else v,
                    else => v,
                };
            }
        }
        return true;
    }

    const input_s = (try dupJsString(ctx, argv[0])) orelse return false;
    defer gpa.free(input_s);
    var base_opt: ?[]u8 = null;
    defer if (base_opt) |b| gpa.free(b);
    if (argc >= 2 and c.isUndefined(argv[1]) == 0) {
        base_opt = try dupJsString(ctx, argv[1]);
    }
    const pb = whatwg_url.parse(gpa, input_s, base_opt) catch return false;
    out.owned_url = pb;
    out.inputs[@backingInt(ComponentKind.protocol)] = pb.scheme;
    out.inputs[@backingInt(ComponentKind.username)] = pb.username;
    out.inputs[@backingInt(ComponentKind.password)] = pb.password;
    out.inputs[@backingInt(ComponentKind.hostname)] = pb.host;
    if (pb.port) |p| {
        out.inputs[@backingInt(ComponentKind.port)] = std.fmt.bufPrint(&out.port_buf, "{d}", .{p}) catch "";
    }
    out.inputs[@backingInt(ComponentKind.pathname)] = pb.path;
    if (pb.has_query) out.inputs[@backingInt(ComponentKind.search)] = pb.query;
    if (pb.has_fragment) out.inputs[@backingInt(ComponentKind.hash)] = pb.fragment;
    return true;
}

fn patternExec(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var target: ResolvedTarget = .{};
    defer target.deinit();
    const ok = resolveTargetInputs(ctx, argc, argv, &target) catch |err| return throwPatternError(ctx, err);
    if (!ok) return c.JS_NULL;

    const ptr = c.getOpaque2(ctx, this_val, url_pattern_class_id) orelse {
        return c.throwTypeError(ctx, "Expected URLPattern instance");
    };
    const pat: *const URLPattern = @ptrCast(@alignCast(ptr));

    var res = (pat.matchComponents(gpa, target.inputs) catch return c.throwOutOfMemory(ctx)) orelse return c.JS_NULL;
    defer res.deinit(gpa);

    const out = c.newObject(ctx);
    const inputs_arr = c.newArray(ctx);
    const n_inputs: c_int = @min(argc, 2);
    var idx: c_int = 0;
    while (idx < n_inputs) : (idx += 1) {
        _ = c.setPropertyUint32(ctx, inputs_arr, @intCast(idx), c.dupValue(ctx, argv[@intCast(idx)]));
    }
    _ = c.definePropertyValueStr(ctx, out, "inputs", inputs_arr, c.PROP_C_W_E);

    for (ALL_COMPONENTS, 0..) |kind, i| {
        const comp = &pat.components[i];
        const m = res.matched[i];
        const comp_obj = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, comp_obj, "input", c.newStringLen(ctx, m.input.ptr, m.input.len), c.PROP_C_W_E);
        const groups_obj = c.newObject(ctx);
        for (comp.group_names, 0..) |gname, gi| {
            const gval = if (m.groups[gi]) |gs|
                c.newStringLen(ctx, gs.ptr, gs.len)
            else
                c.JS_UNDEFINED;
            const atom = c.newAtomLen(ctx, gname.ptr, gname.len);
            defer c.freeAtom(ctx, atom);
            _ = c.definePropertyValue(ctx, groups_obj, atom, gval, c.PROP_C_W_E);
        }
        _ = c.definePropertyValueStr(ctx, comp_obj, "groups", groups_obj, c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, out, componentName(kind), comp_obj, c.PROP_C_W_E);
    }
    return out;
}

fn patternTest(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    var target: ResolvedTarget = .{};
    defer target.deinit();
    const ok = resolveTargetInputs(ctx, argc, argv, &target) catch |err| return throwPatternError(ctx, err);
    if (!ok) return c.JS_FALSE;

    const ptr = c.getOpaque2(ctx, this_val, url_pattern_class_id) orelse {
        return c.throwTypeError(ctx, "Expected URLPattern instance");
    };
    const pat: *const URLPattern = @ptrCast(@alignCast(ptr));

    var res = (pat.matchComponents(gpa, target.inputs) catch return c.throwOutOfMemory(ctx)) orelse return c.JS_FALSE;
    res.deinit(gpa);
    return c.JS_TRUE;
}

fn getComponentProp(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value, magic: c_int) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, url_pattern_class_id) orelse {
        return c.throwTypeError(ctx, "Expected URLPattern instance");
    };
    const pat: *const URLPattern = @ptrCast(@alignCast(ptr));
    if (magic < 0 or magic >= COMPONENT_COUNT) return c.JS_UNDEFINED;
    const s = pat.components[@intCast(magic)].pattern_str;
    return c.newStringLen(ctx, s.ptr, s.len);
}

fn getHasRegExpGroups(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, url_pattern_class_id) orelse {
        return c.throwTypeError(ctx, "Expected URLPattern instance");
    };
    const pat: *const URLPattern = @ptrCast(@alignCast(ptr));
    return if (pat.has_regexp_groups) c.JS_TRUE else c.JS_FALSE;
}

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    var def = c.ClassDef{
        .class_name = "URLPattern",
        .finalizer = finalizer,
    };
    _ = c.newClassID(rt, &url_pattern_class_id);
    _ = c.newClass(rt, url_pattern_class_id, &def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "test", c.newCFunction(ctx, patternTest, "test", 2), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, proto, "exec", c.newCFunction(ctx, patternExec, "exec", 2), c.PROP_WRITABLE | c.PROP_CONFIGURABLE);

    for (ALL_COMPONENTS, 0..) |kind, i| {
        const name = componentName(kind);
        const atom = c.newAtom(ctx, name);
        defer c.freeAtom(ctx, atom);
        const getter = c.newCFunctionMagic(ctx, getComponentProp, name, 0, c.JS_CFUNC_generic_magic, @intCast(i));
        _ = c.definePropertyGetSet(ctx, proto, atom, getter, c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
    }
    const re_atom = c.newAtom(ctx, "hasRegExpGroups");
    defer c.freeAtom(ctx, re_atom);
    _ = c.definePropertyGetSet(ctx, proto, re_atom, c.newCFunction(ctx, getHasRegExpGroups, "get hasRegExpGroups", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);

    c.setClassProto(ctx, url_pattern_class_id, proto);

    const ctor = c.newCFunction2(ctx, patternCtor, "URLPattern", 2, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "URLPattern", ctor, c.PROP_C_W_E);
}

// ── Unit Tests ─────────────────────────────────────────────────────

test "URLPattern matches named params, regex constraints, and wildcards" {
    const a = std.testing.allocator;
    var pat = try URLPattern.compileString(a, "https://example.com/books/:id(\\d+)/*", null);
    defer pat.deinit(a);
    try std.testing.expect(pat.has_regexp_groups);

    var res = (try pat.matchComponents(a, .{
        "https", "", "", "example.com", "", "/books/42/chapter/1", "", "",
    })).?;
    defer res.deinit(a);
    try std.testing.expectEqualStrings("42", res.matched[@backingInt(ComponentKind.pathname)].groups[0].?);
    try std.testing.expectEqualStrings("chapter/1", res.matched[@backingInt(ComponentKind.pathname)].groups[1].?);

    // Non-digit id must fail regex constraint.
    const miss = try pat.matchComponents(a, .{
        "https", "", "", "example.com", "", "/books/abc/chapter/1", "", "",
    });
    try std.testing.expect(miss == null);
}

test "URLPattern supports baseURL and relative patterns" {
    const a = std.testing.allocator;
    var pat = try URLPattern.compileString(a, "/users/:userId/posts/:postId?", "https://api.example.com");
    defer pat.deinit(a);
    try std.testing.expect(!pat.has_regexp_groups);

    var res1 = (try pat.matchComponents(a, .{
        "https", "", "", "api.example.com", "", "/users/7/posts/99", "", "",
    })).?;
    defer res1.deinit(a);
    try std.testing.expectEqualStrings("7", res1.matched[@backingInt(ComponentKind.pathname)].groups[0].?);
    try std.testing.expectEqualStrings("99", res1.matched[@backingInt(ComponentKind.pathname)].groups[1].?);

    var res2 = (try pat.matchComponents(a, .{
        "https", "", "", "api.example.com", "", "/users/7/posts", "", "",
    })).?;
    defer res2.deinit(a);
    try std.testing.expectEqualStrings("7", res2.matched[@backingInt(ComponentKind.pathname)].groups[0].?);
    try std.testing.expect(res2.matched[@backingInt(ComponentKind.pathname)].groups[1] == null);
}

test "URLPattern supports URLPatternInit and case-insensitive protocol/hostname" {
    const a = std.testing.allocator;
    var pat = try URLPattern.compileInit(a, .{
        .protocol = "https",
        .hostname = ":sub.example.com",
        .pathname = "/files/*.(png|jpg)",
    }, null);
    defer pat.deinit(a);

    var res = (try pat.matchComponents(a, .{
        "HTTPS", "", "", "CDN.EXAMPLE.COM", "", "/files/logo.png", "", "",
    })).?;
    defer res.deinit(a);
    try std.testing.expectEqualStrings("CDN", res.matched[@backingInt(ComponentKind.hostname)].groups[0].?);
}

test "URLPattern bounds pathological regex backtracking" {
    const a = std.testing.allocator;
    var pat = try URLPattern.compileString(a, "https://example.com/:x((a+)+b)", null);
    defer pat.deinit(a);
    const miss = try pat.matchComponents(a, .{
        "https", "", "", "example.com", "", "/aaaaaaaaaaaaaaaaaaaaaa!", "", "",
    });
    try std.testing.expect(miss == null);
}

test "URLPattern covers userinfo, IPv6, repeating groups, baseURL search/hash, and regex syntax" {
    const a = std.testing.allocator;

    // Userinfo + IPv6 host + port (colons inside IPv6 literals escaped per URLPattern syntax)
    var p_ipv6 = try URLPattern.compileString(a, "https://user:pass@[\\:\\:1]:8443/api/:v", null);
    defer p_ipv6.deinit(a);
    const m1_opt = try p_ipv6.matchComponents(a, .{
        "https", "user", "pass", "[::1]", "8443", "/api/v1", "", "",
    });
    try std.testing.expect(m1_opt != null);
    var m1 = m1_opt.?;
    defer m1.deinit(a);
    try std.testing.expectEqualStrings("v1", m1.matched[@backingInt(ComponentKind.pathname)].groups[0].?);

    // Username without password + IPv6 without port + invalid IPv6 hostport
    var p_user = try URLPattern.compileString(a, "https://alice@[2001\\:db8\\:\\:1]/x", null);
    defer p_user.deinit(a);
    try std.testing.expectError(error.InvalidPattern, URLPattern.compileString(a, "https://[::1/x", null));
    try std.testing.expectError(error.InvalidPattern, URLPattern.compileString(a, "https://[::1]abc/x", null));

    // BaseURL joining relative pathname, search, and hash
    var p_rel = try URLPattern.compileString(a, "items/:id/view?q=1#top", "https://example.com/shop/index");
    defer p_rel.deinit(a);
    const m2_opt = try p_rel.matchComponents(a, .{
        "https", "", "", "example.com", "", "/shop/items/9/view", "q=1", "top",
    });
    try std.testing.expect(m2_opt != null);
    var m2 = m2_opt.?;
    defer m2.deinit(a);
    try std.testing.expectEqualStrings("9", m2.matched[@backingInt(ComponentKind.pathname)].groups[0].?);

    // Repeating groups: zero_or_more, one_or_more, fixed repeating, prefix/suffix, regex groups
    var p_rep = try URLPattern.compileString(a, "/dir{/:seg([a-z]{1,4})}+", "https://example.com");
    defer p_rep.deinit(a);
    const m3_opt = try p_rep.matchComponents(a, .{
        "https", "", "", "example.com", "", "/dir/ab/cd", "", "",
    });
    try std.testing.expect(m3_opt != null);
    var m3 = m3_opt.?;
    defer m3.deinit(a);
    try std.testing.expect(m3.matched[@backingInt(ComponentKind.pathname)].groups[0] != null);

    var p_zero = try URLPattern.compileString(a, "/r{/:part}*", "https://example.com");
    defer p_zero.deinit(a);
    const m4_opt = try p_zero.matchComponents(a, .{
        "https", "", "", "example.com", "", "/r", "", "",
    });
    try std.testing.expect(m4_opt != null);
    var m4 = m4_opt.?;
    defer m4.deinit(a);
    try std.testing.expect(m4.matched[@backingInt(ComponentKind.pathname)].groups[0] == null);

    var p_fix_rep = try URLPattern.compileString(a, "/{ab}+", "https://example.com");
    defer p_fix_rep.deinit(a);
    const m5_opt = try p_fix_rep.matchComponents(a, .{
        "https", "", "", "example.com", "", "/abab", "", "",
    });
    try std.testing.expect(m5_opt != null);
    var m5 = m5_opt.?;
    defer m5.deinit(a);

    // Rich bounded regex: anchors, char classes, negated class, escapes, non-capturing, alternation, brace quantifiers
    var p_rx = try URLPattern.compileInit(a, .{
        .pathname = "/rx/:code(^\\w{2,4}-[a-f0-9]+-[^0-9\\s]-(?:foo|bar)$)",
        .search = "k=:v(\\W?\\d{1,3})",
        .hash = "h=:h([a-zA-Z]{2,})",
    }, null);
    defer p_rx.deinit(a);
    const m6_opt = try p_rx.matchComponents(a, .{
        "https", "", "", "example.com", "", "/rx/ab_1-dead09-x-foo", "k=!42", "h=OK",
    });
    try std.testing.expect(m6_opt != null);
    var m6 = m6_opt.?;
    defer m6.deinit(a);
    try std.testing.expectEqualStrings("ab_1-dead09-x-foo", m6.matched[@backingInt(ComponentKind.pathname)].groups[0].?);
    try std.testing.expect(p_rx.has_regexp_groups);

    // Case-insensitive char class range + escaped ] inside class + {0,3} quantifier
    var p_ci = try URLPattern.compileInit(a, .{
        .hostname = ":sub([a-z]{0,3}).example.com",
        .pathname = "/c/:x([^\\]0-9]*)",
    }, null);
    defer p_ci.deinit(a);
    const m7_opt = try p_ci.matchComponents(a, .{
        "https", "", "", "API.EXAMPLE.COM", "", "/c/abc", "", "",
    });
    try std.testing.expect(m7_opt != null);
    var m7 = m7_opt.?;
    defer m7.deinit(a);

    // Dynamic segment wildcard repeat backtracking + brace/paren nesting inside regex
    var p_dyn = try URLPattern.compileString(a, "/s{/:x}*", "https://example.com");
    defer p_dyn.deinit(a);
    const m8_opt = try p_dyn.matchComponents(a, .{
        "https", "", "", "example.com", "", "/s/one/two/three", "", "",
    });
    try std.testing.expect(m8_opt != null);
    var m8 = m8_opt.?;
    defer m8.deinit(a);

    var p_nest = try URLPattern.compileString(a, "/n/:x(a{1,2}(b|c))", "https://example.com");
    defer p_nest.deinit(a);
    const m9_opt = try p_nest.matchComponents(a, .{
        "https", "", "", "example.com", "", "/n/aab", "", "",
    });
    try std.testing.expect(m9_opt != null);
    var m9 = m9_opt.?;
    defer m9.deinit(a);

    // Optional fixed group skipped, lazy regex quantifier, anonymous regex param, nested braces/parens in path
    var p_opt_fix = try URLPattern.compileString(a, "/a{/b}?/c", "https://example.com");
    defer p_opt_fix.deinit(a);
    const m10_opt = try p_opt_fix.matchComponents(a, .{
        "https", "", "", "example.com", "", "/a/c", "", "",
    });
    try std.testing.expect(m10_opt != null);
    var m10 = m10_opt.?;
    defer m10.deinit(a);

    var p_lazy = try URLPattern.compileString(a, "/l/([a-z]+?)/:end", "https://example.com");
    defer p_lazy.deinit(a);
    const m11_opt = try p_lazy.matchComponents(a, .{
        "https", "", "", "example.com", "", "/l/abc/ok", "", "",
    });
    try std.testing.expect(m11_opt != null);
    var m11 = m11_opt.?;
    defer m11.deinit(a);

    // Relative pattern with baseURL having no trailing slash and path with query/hash
    var p_base_opt = try URLPattern.compileString(a, "https://{sub}.example.com", null);
    defer p_base_opt.deinit(a);
    const m12_opt = try p_base_opt.matchComponents(a, .{
        "https", "", "", "sub.example.com", "", "/", "", "",
    });
    try std.testing.expect(m12_opt != null);
    var m12 = m12_opt.?;
    defer m12.deinit(a);
}

test "QuickJS URLPattern bindings cover ctor, getters, test, exec, and errors" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const p1 = new URLPattern("https://example.com/users/:id/view?q=:q#top");
        \\  if (p1.protocol !== "https") return "proto";
        \\  if (p1.username !== "*") return "user";
        \\  if (p1.password !== "*") return "pass";
        \\  if (p1.hostname !== "example.com") return "host";
        \\  if (p1.port !== "") return "port:" + p1.port;
        \\  if (p1.pathname !== "/users/:id/view") return "path:" + p1.pathname;
        \\  if (p1.search !== "q=:q") return "search:" + p1.search;
        \\  if (p1.hash !== "top") return "hash:" + p1.hash;
        \\  if (p1.hasRegExpGroups !== false) return "regex";
        \\
        \\  if (!p1.test("https://example.com/users/42/view?q=hi#top")) return "t1";
        \\  if (p1.test("https://example.com/other")) return "t2";
        \\
        \\  const e1 = p1.exec("https://example.com/users/42/view?q=hi#top");
        \\  if (!e1 || e1.pathname.groups.id !== "42" || e1.search.groups.q !== "hi") return "e1";
        \\  if (e1.inputs.length !== 1) return "e1-in";
        \\  if (p1.exec("https://other.example/users/42") !== null) return "e1-miss";
        \\
        \\  const p2 = new URLPattern("/items/:id", "https://example.com");
        \\  if (!p2.test("/items/7", "https://example.com")) return "p2-t";
        \\  const e2 = p2.exec({ pathname: "/items/9", baseURL: "https://example.com" });
        \\  if (!e2 || e2.pathname.groups.id !== "9") return "p2-e";
        \\  if (!p2.test({ pathname: "/items/3" }, "https://example.com")) return "p2-obj";
        \\  if (p2.test("not a url")) return "p2-bad";
        \\
        \\  const p3 = new URLPattern({ pathname: "/api/:v(\\d+)", baseURL: "https://example.com" });
        \\  if (!p3.hasRegExpGroups) return "p3-rx";
        \\  if (!p3.test("https://example.com/api/12")) return "p3-t";
        \\  if (p3.test("https://example.com/api/ab")) return "p3-miss";
        \\
        \\  const p4 = new URLPattern();
        \\  if (!p4.test()) return "p4-empty";
        \\  const p5 = new URLPattern(undefined);
        \\  if (!p5.test("https://example.com/")) return "p5-undef";
        \\
        \\  // Errors: missing new, invalid syntax, oversized input (>4096)
        \\  let threw = 0;
        \\  try { URLPattern("https://example.com"); } catch (e) { if (e instanceof TypeError) threw++; }
        \\  try { new URLPattern("://bad["); } catch (e) { if (e instanceof TypeError) threw++; }
        \\  const big = "/" + "a".repeat(5000);
        \\  try { p3.test(big); } catch (e) { if (e instanceof RangeError) threw++; }
        \\  try { p3.exec(big); } catch (e) { if (e instanceof RangeError) threw++; }
        \\  try { new URLPattern(big); } catch (e) { if (e instanceof RangeError) threw++; }
        \\  if (threw !== 5) return "threw:" + threw;
        \\
        \\  // Wrong receiver on getters and methods
        \\  let badThis = 0;
        \\  try { Object.getOwnPropertyDescriptor(URLPattern.prototype, "pathname").get.call({}); } catch (e) { badThis++; }
        \\  try { Object.getOwnPropertyDescriptor(URLPattern.prototype, "hasRegExpGroups").get.call({}); } catch (e) { badThis++; }
        \\  try { URLPattern.prototype.test.call({}, "https://example.com/"); } catch (e) { badThis++; }
        \\  try { URLPattern.prototype.exec.call({}, "https://example.com/"); } catch (e) { badThis++; }
        \\  if (badThis !== 4) return "badThis:" + badThis;
        \\
        \\  // Invalid object getter throwing inside readJsInit
        \\  try {
        \\    new URLPattern({ get pathname() { throw new Error("boom"); } });
        \\    return "no-getter-err";
        \\  } catch (e) {
        \\    if (e.message !== "boom") return "getter-err";
        \\  }
        \\
        \\  // Invalid baseURL
        \\  try {
        \\    new URLPattern("/x", "not-a-base");
        \\    return "no-base-err";
        \\  } catch (e) {
        \\    if (!(e instanceof TypeError)) return "base-err";
        \\  }
        \\
        \\  return "ok";
        \\})()
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<url_pattern_test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    if (c.isException(res) != 0) {
        const exc = c.getException(ctx);
        defer c.freeValue(ctx, exc);
        if (c.toCString(ctx, exc)) |es| {
            defer c.freeCString(ctx, es);
            std.debug.print("JS exception: {s}\n", .{std.mem.span(es)});
        }
        return error.TestUnexpectedResult;
    }
    const cs = c.toCString(ctx, res) orelse return error.TestUnexpectedResult;
    defer c.freeCString(ctx, cs);
    try std.testing.expectEqualStrings("ok", std.mem.span(cs));
}

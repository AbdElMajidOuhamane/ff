const std = @import("std");
const c = @import("../c.zig").c;
const perm = @import("permissions.zig");

pub fn flag(kind: perm.Kind) []const u8 {
    return switch (kind) {
        .read => "--allow-read",
        .write => "--allow-write",
        .net => "--allow-net",
        .env => "--allow-env",
        .run => "--allow-run",
        .ffi => "--allow-ffi",
    };
}

fn makeError(ctx: ?*c.Context, msg: []const u8) c.Value {
    const err = c.newError(ctx);
    if (c.isException(err) != 0) return err;

    const name = c.newStringLen(ctx, "PermissionDenied", 16);
    _ = c.definePropertyValueStr(ctx, err, "name", name, c.PROP_C_W_E);
    const code = c.newStringLen(ctx, "PERMISSION_DENIED", 17);
    _ = c.definePropertyValueStr(ctx, err, "code", code, c.PROP_C_W_E);
    const m = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.definePropertyValueStr(ctx, err, "message", m, c.PROP_C_W_E);
    return err;
}

/// Build a PermissionDenied Error. Caller owns the value.
pub fn make(ctx: ?*c.Context, api: []const u8, kind: perm.Kind, detail: []const u8) c.Value {
    var msg_buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "{s} requires {s} for '{s}'",
        .{ api, flag(kind), detail },
    ) catch "permission denied";
    return makeError(ctx, msg);
}

/// Build a PermissionDenied Error for a bare flag (FFI has no scope).
pub fn makeBare(ctx: ?*c.Context, api: []const u8, kind: perm.Kind) c.Value {
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "{s} requires {s}",
        .{ api, flag(kind) },
    ) catch "permission denied";
    return makeError(ctx, msg);
}

/// Throw synchronously. Use at every API boundary.
pub fn throw(ctx: ?*c.Context, api: []const u8, kind: perm.Kind, detail: []const u8) c.Value {
    const err = make(ctx, api, kind, detail);
    if (c.isException(err) != 0) return err;
    return c.throw(ctx, err);
}

/// Throw a bare-flag denial (no scope detail).
pub fn throwBare(ctx: ?*c.Context, api: []const u8, kind: perm.Kind) c.Value {
    const err = makeBare(ctx, api, kind);
    if (c.isException(err) != 0) return err;
    return c.throw(ctx, err);
}

test "deny formats and throws PermissionDenied errors for all kinds" {
    try std.testing.expectEqualStrings("--allow-read", flag(.read));
    try std.testing.expectEqualStrings("--allow-write", flag(.write));
    try std.testing.expectEqualStrings("--allow-net", flag(.net));
    try std.testing.expectEqualStrings("--allow-env", flag(.env));
    try std.testing.expectEqualStrings("--allow-run", flag(.run));
    try std.testing.expectEqualStrings("--allow-ffi", flag(.ffi));

    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);

    const e1 = make(ctx, "fs.readFile", .read, "/etc/hosts");
    try std.testing.expect(c.isError(ctx, e1) != 0);
    c.freeValue(ctx, e1);

    const e2 = makeBare(ctx, "ffi.dlopen", .ffi);
    try std.testing.expect(c.isError(ctx, e2) != 0);
    c.freeValue(ctx, e2);

    const r1 = throw(ctx, "fetch", .net, "example.com:443");
    try std.testing.expect(c.isException(r1) != 0);
    c.freeValue(ctx, c.getException(ctx));

    const r2 = throwBare(ctx, "ffi.read", .ffi);
    try std.testing.expect(c.isException(r2) != 0);
    c.freeValue(ctx, c.getException(ctx));
}

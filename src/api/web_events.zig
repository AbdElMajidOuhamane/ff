//! WinterTC Web Events & Exceptions: DOMException, Event, CustomEvent, EventTarget.
//! TigerStyle bounds: MAX_LISTENERS_PER_TARGET = 256, packed 1-byte ListenerFlags,
//! GC-traced listener callbacks (.gc_mark + .finalizer), zero leaks.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("../c.zig").c;

const gpa = std.heap.smp_allocator;

pub const MAX_LISTENERS_PER_TARGET: usize = 256;

var event_target_class_id: c.ClassID = 0;

const CodeEntry = struct {
    name: [:0]const u8,
    const_name: ?[:0]const u8,
    code: u16,
};

const DOM_EXCEPTION_CODES = [_]CodeEntry{
    .{ .name = "IndexSizeError", .const_name = "INDEX_SIZE_ERR", .code = 1 },
    .{ .name = "DOMStringSizeError", .const_name = "DOMSTRING_SIZE_ERR", .code = 2 },
    .{ .name = "HierarchyRequestError", .const_name = "HIERARCHY_REQUEST_ERR", .code = 3 },
    .{ .name = "WrongDocumentError", .const_name = "WRONG_DOCUMENT_ERR", .code = 4 },
    .{ .name = "InvalidCharacterError", .const_name = "INVALID_CHARACTER_ERR", .code = 5 },
    .{ .name = "NoDataAllowedError", .const_name = "NO_DATA_ALLOWED_ERR", .code = 6 },
    .{ .name = "NoModificationAllowedError", .const_name = "NO_MODIFICATION_ALLOWED_ERR", .code = 7 },
    .{ .name = "NotFoundError", .const_name = "NOT_FOUND_ERR", .code = 8 },
    .{ .name = "NotSupportedError", .const_name = "NOT_SUPPORTED_ERR", .code = 9 },
    .{ .name = "InUseAttributeError", .const_name = "INUSE_ATTRIBUTE_ERR", .code = 10 },
    .{ .name = "InvalidStateError", .const_name = "INVALID_STATE_ERR", .code = 11 },
    .{ .name = "SyntaxError", .const_name = "SYNTAX_ERR", .code = 12 },
    .{ .name = "InvalidModificationError", .const_name = "INVALID_MODIFICATION_ERR", .code = 13 },
    .{ .name = "NamespaceError", .const_name = "NAMESPACE_ERR", .code = 14 },
    .{ .name = "InvalidAccessError", .const_name = "INVALID_ACCESS_ERR", .code = 15 },
    .{ .name = "ValidationError", .const_name = "VALIDATION_ERR", .code = 16 },
    .{ .name = "TypeMismatchError", .const_name = "TYPE_MISMATCH_ERR", .code = 17 },
    .{ .name = "SecurityError", .const_name = "SECURITY_ERR", .code = 18 },
    .{ .name = "NetworkError", .const_name = "NETWORK_ERR", .code = 19 },
    .{ .name = "AbortError", .const_name = "ABORT_ERR", .code = 20 },
    .{ .name = "URLMismatchError", .const_name = "URL_MISMATCH_ERR", .code = 21 },
    .{ .name = "QuotaExceededError", .const_name = "QUOTA_EXCEEDED_ERR", .code = 22 },
    .{ .name = "TimeoutError", .const_name = "TIMEOUT_ERR", .code = 23 },
    .{ .name = "InvalidNodeTypeError", .const_name = "INVALID_NODE_TYPE_ERR", .code = 24 },
    .{ .name = "DataCloneError", .const_name = "DATA_CLONE_ERR", .code = 25 },
};

pub fn domExceptionCode(name: []const u8) u16 {
    if (std.mem.eql(u8, name, "DOMStringSizeError")) return 0;
    for (DOM_EXCEPTION_CODES) |entry| {
        if (std.mem.eql(u8, name, entry.name)) return entry.code;
    }
    return 0;
}

// ── DOMException ─────────────────────────────────────────────────────────────

fn checkDomExBrand(ctx: ?*c.Context, this_val: c.Value) bool {
    if (c.isObject(this_val) == 0) {
        _ = c.throwTypeError(ctx, "Illegal invocation");
        return false;
    }
    const probe = c.getPropertyStr(ctx, this_val, "_domName");
    defer c.freeValue(ctx, probe);
    if (c.isUndefined(probe) != 0) {
        _ = c.throwTypeError(ctx, "Illegal invocation");
        return false;
    }
    return true;
}

fn domExNameGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (!checkDomExBrand(ctx, this_val)) return c.JS_EXCEPTION;
    return c.getPropertyStr(ctx, this_val, "_domName");
}

fn domExMessageGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (!checkDomExBrand(ctx, this_val)) return c.JS_EXCEPTION;
    return c.getPropertyStr(ctx, this_val, "_domMsg");
}

fn domExCodeGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (!checkDomExBrand(ctx, this_val)) return c.JS_EXCEPTION;
    return c.getPropertyStr(ctx, this_val, "_domCode");
}

fn domExceptionCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const obj = c.newError(ctx);
    if (c.isException(obj) != 0) return obj;

    if (c.isUndefined(new_target) == 0) {
        const proto = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isObject(proto) != 0) {
            _ = c.setPrototype(ctx, obj, proto);
        }
        c.freeValue(ctx, proto);
    }

    const msg_val = if (argc >= 1 and c.isUndefined(argv[0]) == 0)
        c.toString(ctx, argv[0])
    else
        c.newStringLen(ctx, "", 0);
    if (c.isException(msg_val) != 0) {
        c.freeValue(ctx, obj);
        return msg_val;
    }
    _ = c.definePropertyValueStr(ctx, obj, "_domMsg", msg_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);

    const name_val = if (argc >= 2 and c.isUndefined(argv[1]) == 0)
        c.toString(ctx, argv[1])
    else
        c.newStringLen(ctx, "Error", 5);
    if (c.isException(name_val) != 0) {
        c.freeValue(ctx, obj);
        return name_val;
    }
    var nlen: usize = 0;
    const nptr = c.toCStringLen(ctx, &nlen, name_val);
    const code: u16 = if (nptr) |p| blk: {
        defer c.freeCString(ctx, p);
        break :blk domExceptionCode(p[0..nlen]);
    } else 0;

    _ = c.definePropertyValueStr(ctx, obj, "_domName", name_val, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "_domCode", c.newInt32(ctx, @intCast(code)), c.PROP_CONFIGURABLE);
    return obj;
}

// ── Event & CustomEvent ──────────────────────────────────────────────────────

fn eventIsTrustedGetter(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    if (c.isObject(this_val) == 0) return c.JS_FALSE;
    const t = c.getPropertyStr(ctx, this_val, "_trusted");
    defer c.freeValue(ctx, t);
    return if (c.toBool(ctx, t) > 0) c.JS_TRUE else c.JS_FALSE;
}

fn initEventProps(ctx: ?*c.Context, obj: c.Value, type_val: c.Value, init_val: c.Value) bool {
    const type_str = c.toString(ctx, type_val);
    if (c.isException(type_str) != 0) return false;
    _ = c.definePropertyValueStr(ctx, obj, "type", type_str, c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);

    var bubbles = false;
    var cancelable = false;
    var composed = false;
    if (c.isObject(init_val) != 0) {
        const b = c.getPropertyStr(ctx, init_val, "bubbles");
        bubbles = c.toBool(ctx, b) > 0;
        c.freeValue(ctx, b);
        const ca = c.getPropertyStr(ctx, init_val, "cancelable");
        cancelable = c.toBool(ctx, ca) > 0;
        c.freeValue(ctx, ca);
        const co = c.getPropertyStr(ctx, init_val, "composed");
        composed = c.toBool(ctx, co) > 0;
        c.freeValue(ctx, co);
    }

    _ = c.definePropertyValueStr(ctx, obj, "bubbles", if (bubbles) c.JS_TRUE else c.JS_FALSE, c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "cancelable", if (cancelable) c.JS_TRUE else c.JS_FALSE, c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "composed", if (composed) c.JS_TRUE else c.JS_FALSE, c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "defaultPrevented", c.JS_FALSE, c.PROP_WRITABLE | c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "target", c.JS_NULL, c.PROP_WRITABLE | c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "currentTarget", c.JS_NULL, c.PROP_WRITABLE | c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "srcElement", c.JS_NULL, c.PROP_WRITABLE | c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "eventPhase", c.newInt32(ctx, 0), c.PROP_WRITABLE | c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "_trusted", c.JS_FALSE, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "_inPassive", c.JS_FALSE, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    const trusted_atom = c.newAtomLen(ctx, "isTrusted", 9);
    const shared_getter = c.getPropertyStr(ctx, obj, "_itg");
    const getter_fn = if (c.isFunction(ctx, shared_getter) != 0)
        shared_getter
    else blk: {
        c.freeValue(ctx, shared_getter);
        break :blk c.newCFunction(ctx, eventIsTrustedGetter, "get isTrusted", 0);
    };
    _ = c.definePropertyGetSet(ctx, obj, trusted_atom, getter_fn, c.JS_UNDEFINED, c.PROP_ENUMERABLE);
    c.freeAtom(ctx, trusted_atom);
    var ts_val: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts_val);
    const ts = @as(f64, @floatFromInt(ts_val.sec)) * 1000.0 + @as(f64, @floatFromInt(ts_val.nsec)) / 1_000_000.0;
    _ = c.definePropertyValueStr(ctx, obj, "timeStamp", c.newFloat64(ctx, ts), c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "_stopped", c.JS_FALSE, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    _ = c.definePropertyValueStr(ctx, obj, "_immediateStopped", c.JS_FALSE, c.PROP_WRITABLE | c.PROP_CONFIGURABLE);
    return true;
}

fn eventCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "Event constructor requires a type argument");
    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;
    if (c.isUndefined(new_target) == 0) {
        const proto = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isObject(proto) != 0) _ = c.setPrototype(ctx, obj, proto);
        c.freeValue(ctx, proto);
    }
    const init_val = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
    if (!initEventProps(ctx, obj, argv[0], init_val)) {
        c.freeValue(ctx, obj);
        return c.JS_EXCEPTION;
    }
    return obj;
}

fn customEventCtor(ctx: ?*c.Context, new_target: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    if (argc < 1) return c.throwTypeError(ctx, "CustomEvent constructor requires a type argument");
    const obj = c.newObject(ctx);
    if (c.isException(obj) != 0) return obj;
    if (c.isUndefined(new_target) == 0) {
        const proto = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isObject(proto) != 0) _ = c.setPrototype(ctx, obj, proto);
        c.freeValue(ctx, proto);
    }
    const init_val = if (argc >= 2) argv[1] else c.JS_UNDEFINED;
    if (!initEventProps(ctx, obj, argv[0], init_val)) {
        c.freeValue(ctx, obj);
        return c.JS_EXCEPTION;
    }
    const detail = if (c.isObject(init_val) != 0) blk: {
        const d = c.getPropertyStr(ctx, init_val, "detail");
        if (c.isUndefined(d) != 0) {
            c.freeValue(ctx, d);
            break :blk c.JS_NULL;
        }
        break :blk d;
    } else c.JS_NULL;
    _ = c.definePropertyValueStr(ctx, obj, "detail", detail, c.PROP_ENUMERABLE | c.PROP_CONFIGURABLE);
    return obj;
}

fn eventPreventDefault(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const passive_val = c.getPropertyStr(ctx, this_val, "_inPassive");
    const in_passive = c.toBool(ctx, passive_val) > 0;
    c.freeValue(ctx, passive_val);
    if (in_passive) return c.JS_UNDEFINED;
    const cancelable_val = c.getPropertyStr(ctx, this_val, "cancelable");
    const cancelable = c.toBool(ctx, cancelable_val) > 0;
    c.freeValue(ctx, cancelable_val);
    if (cancelable) {
        _ = c.setPropertyStr(ctx, this_val, "defaultPrevented", c.JS_TRUE);
    }
    return c.JS_UNDEFINED;
}

fn eventStopPropagation(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    _ = c.setPropertyStr(ctx, this_val, "_stopped", c.JS_TRUE);
    return c.JS_UNDEFINED;
}

fn eventStopImmediatePropagation(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    _ = c.setPropertyStr(ctx, this_val, "_stopped", c.JS_TRUE);
    _ = c.setPropertyStr(ctx, this_val, "_immediateStopped", c.JS_TRUE);
    return c.JS_UNDEFINED;
}

fn eventComposedPath(ctx: ?*c.Context, this_val: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const arr = c.newArray(ctx);
    const cur = c.getPropertyStr(ctx, this_val, "currentTarget");
    if (c.isObject(cur) != 0) {
        _ = c.setPropertyUint32(ctx, arr, 0, cur);
    } else {
        c.freeValue(ctx, cur);
    }
    return arr;
}

// ── EventTarget ──────────────────────────────────────────────────────────────

const ListenerFlags = packed struct(u8) {
    capture: bool = false,
    once: bool = false,
    passive: bool = false,
    removed: bool = false,
    _pad: u4 = 0,
};

comptime {
    assert(@sizeOf(ListenerFlags) == 1);
}

const Listener = struct {
    type_atom: c.Atom,
    callback: c.Value,
    flags: ListenerFlags,
};

const TargetData = struct {
    listeners: std.ArrayListUnmanaged(Listener) = .empty,
    dispatch_depth: u16 = 0,

    fn compact(self: *TargetData, rt: ?*c.Runtime) void {
        if (self.dispatch_depth > 0) return;
        var i: usize = 0;
        while (i < self.listeners.items.len) {
            if (self.listeners.items[i].flags.removed) {
                const l = self.listeners.orderedRemove(i);
                if (rt) |r| {
                    c.freeAtomRT(r, l.type_atom);
                    c.freeValueRT(r, l.callback);
                }
            } else {
                i += 1;
            }
        }
    }
};

fn eventTargetFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, event_target_class_id) orelse return;
    const td: *TargetData = @ptrCast(@alignCast(ptr));
    for (td.listeners.items) |l| {
        if (rt) |r| {
            c.freeAtomRT(r, l.type_atom);
            c.freeValueRT(r, l.callback);
        }
    }
    td.listeners.deinit(gpa);
    gpa.destroy(td);
}

fn eventTargetGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, event_target_class_id) orelse return;
    const td: *const TargetData = @ptrCast(@alignCast(ptr));
    for (td.listeners.items) |l| {
        c.markValue(rt, l.callback, mark_func);
    }
}

fn eventTargetCtor(ctx: ?*c.Context, new_target: c.Value, _: c_int, _: [*c]c.Value) callconv(.c) c.Value {
    const td = gpa.create(TargetData) catch return c.throwOutOfMemory(ctx);
    td.* = .{};
    const obj = c.newObjectClass(ctx, event_target_class_id);
    if (c.isException(obj) != 0) {
        gpa.destroy(td);
        return obj;
    }
    if (c.isUndefined(new_target) == 0) {
        const proto = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isObject(proto) != 0) _ = c.setPrototype(ctx, obj, proto);
        c.freeValue(ctx, proto);
    }
    _ = c.setOpaque(obj, td);
    return obj;
}

fn parseAddOptions(ctx: ?*c.Context, opt_val: c.Value) ListenerFlags {
    var flags: ListenerFlags = .{};
    if (c.isUndefined(opt_val) != 0 or c.isNull(opt_val) != 0) return flags;
    if (c.isObject(opt_val) != 0) {
        const cap = c.getPropertyStr(ctx, opt_val, "capture");
        flags.capture = c.toBool(ctx, cap) > 0;
        c.freeValue(ctx, cap);
        const once = c.getPropertyStr(ctx, opt_val, "once");
        flags.once = c.toBool(ctx, once) > 0;
        c.freeValue(ctx, once);
        const passive = c.getPropertyStr(ctx, opt_val, "passive");
        flags.passive = c.toBool(ctx, passive) > 0;
        c.freeValue(ctx, passive);
    } else {
        flags.capture = c.toBool(ctx, opt_val) > 0;
    }
    return flags;
}

fn parseRemoveOptions(ctx: ?*c.Context, opt_val: c.Value) ListenerFlags {
    var flags: ListenerFlags = .{};
    if (c.isUndefined(opt_val) != 0 or c.isNull(opt_val) != 0) return flags;
    if (c.isObject(opt_val) != 0) {
        const cap = c.getPropertyStr(ctx, opt_val, "capture");
        flags.capture = c.toBool(ctx, cap) > 0;
        c.freeValue(ctx, cap);
    } else {
        flags.capture = c.toBool(ctx, opt_val) > 0;
    }
    return flags;
}

fn sameJsValue(a: c.Value, b: c.Value) bool {
    return a.tag == b.tag and a.u.ptr == b.u.ptr;
}

fn signalRemoveCb(
    ctx: ?*c.Context,
    _: c.Value,
    _: c_int,
    _: [*c]c.Value,
    _: c_int,
    data: [*c]c.Value,
) callconv(.c) c.Value {
    const target = data[0];
    var rem_args = [_]c.Value{ data[1], data[2], data[3] };
    return removeEventListener(ctx, target, 3, &rem_args);
}

fn addEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, event_target_class_id) orelse
        return c.throwTypeError(ctx, "Illegal invocation");
    const td: *TargetData = @ptrCast(@alignCast(ptr));
    if (argc < 2) return c.JS_UNDEFINED;

    const opt_val = if (argc >= 3) argv[2] else c.JS_UNDEFINED;
    var sig_val: c.Value = c.JS_UNDEFINED;
    if (c.isObject(opt_val) != 0) {
        sig_val = c.getPropertyStr(ctx, opt_val, "signal");
        if (c.isUndefined(sig_val) == 0) {
            if (c.isObject(sig_val) == 0) {
                c.freeValue(ctx, sig_val);
                return c.throwTypeError(ctx, "Failed to read 'signal' property: not an AbortSignal");
            }
            const aborted_val = c.getPropertyStr(ctx, sig_val, "aborted");
            const aborted = c.toBool(ctx, aborted_val) > 0;
            c.freeValue(ctx, aborted_val);
            if (aborted) {
                c.freeValue(ctx, sig_val);
                return c.JS_UNDEFINED;
            }
        } else {
            c.freeValue(ctx, sig_val);
            sig_val = c.JS_UNDEFINED;
        }
    }
    defer if (c.isUndefined(sig_val) == 0) c.freeValue(ctx, sig_val);

    const flags = parseAddOptions(ctx, opt_val);
    if (c.isNull(argv[1]) != 0 or c.isUndefined(argv[1]) != 0) return c.JS_UNDEFINED;
    if (c.isFunction(ctx, argv[1]) == 0 and c.isObject(argv[1]) == 0) return c.JS_UNDEFINED;

    const atom = c.valueToAtom(ctx, argv[0]);
    if (atom == 0) return c.JS_EXCEPTION;

    for (td.listeners.items) |l| {
        if (!l.flags.removed and l.type_atom == atom and l.flags.capture == flags.capture and sameJsValue(l.callback, argv[1])) {
            c.freeAtom(ctx, atom);
            return c.JS_UNDEFINED;
        }
    }

    if (td.listeners.items.len >= MAX_LISTENERS_PER_TARGET) {
        c.freeAtom(ctx, atom);
        return c.throwRangeError(ctx, "EventTarget listener limit exceeded");
    }

    td.listeners.append(gpa, .{
        .type_atom = atom,
        .callback = c.dupValue(ctx, argv[1]),
        .flags = flags,
    }) catch {
        c.freeAtom(ctx, atom);
        return c.throwOutOfMemory(ctx);
    };

    if (c.isObject(sig_val) != 0) {
        const add_fn = c.getPropertyStr(ctx, sig_val, "addEventListener");
        defer c.freeValue(ctx, add_fn);
        if (c.isFunction(ctx, add_fn) != 0) {
            const cap_flag = if (flags.capture) c.JS_TRUE else c.JS_FALSE;
            var rdata = [_]c.Value{ this_val, argv[0], argv[1], cap_flag };
            const remover = c.newCFunctionData(ctx, signalRemoveCb, 0, 0, 4, &rdata);
            defer c.freeValue(ctx, remover);
            const ev_type = c.newStringLen(ctx, "abort", 5);
            defer c.freeValue(ctx, ev_type);
            const opts = c.newObject(ctx);
            _ = c.definePropertyValueStr(ctx, opts, "once", c.JS_TRUE, c.PROP_C_W_E);
            defer c.freeValue(ctx, opts);
            var add_args = [_]c.Value{ ev_type, remover, opts };
            const r = c.call(ctx, add_fn, sig_val, 3, &add_args);
            c.freeValue(ctx, r);
        }
    }
    return c.JS_UNDEFINED;
}

fn removeEventListener(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, event_target_class_id) orelse
        return c.throwTypeError(ctx, "Illegal invocation");
    const td: *TargetData = @ptrCast(@alignCast(ptr));
    if (argc < 2) return c.JS_UNDEFINED;
    if (c.isNull(argv[1]) != 0 or c.isUndefined(argv[1]) != 0) return c.JS_UNDEFINED;

    const atom = c.valueToAtom(ctx, argv[0]);
    if (atom == 0) return c.JS_EXCEPTION;
    defer c.freeAtom(ctx, atom);

    const flags = parseRemoveOptions(ctx, if (argc >= 3) argv[2] else c.JS_UNDEFINED);
    for (td.listeners.items) |*l| {
        if (!l.flags.removed and l.type_atom == atom and l.flags.capture == flags.capture and sameJsValue(l.callback, argv[1])) {
            l.flags.removed = true;
            break;
        }
    }
    td.compact(c.getRuntime(ctx));
    return c.JS_UNDEFINED;
}

fn dispatchEvent(ctx: ?*c.Context, this_val: c.Value, argc: c_int, argv: [*c]c.Value) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, event_target_class_id) orelse
        return c.throwTypeError(ctx, "Illegal invocation");
    const td: *TargetData = @ptrCast(@alignCast(ptr));
    if (argc < 1 or c.isObject(argv[0]) == 0) {
        return c.throwTypeError(ctx, "dispatchEvent requires an Event object");
    }
    const ev = argv[0];
    const type_val = c.getPropertyStr(ctx, ev, "type");
    defer c.freeValue(ctx, type_val);
    const atom = c.valueToAtom(ctx, type_val);
    if (atom == 0) return c.JS_EXCEPTION;
    defer c.freeAtom(ctx, atom);

    _ = c.setPropertyStr(ctx, ev, "target", c.dupValue(ctx, this_val));
    _ = c.setPropertyStr(ctx, ev, "currentTarget", c.dupValue(ctx, this_val));
    _ = c.setPropertyStr(ctx, ev, "eventPhase", c.newInt32(ctx, 2));

    td.dispatch_depth += 1;
    defer {
        td.dispatch_depth -= 1;
        td.compact(c.getRuntime(ctx));
    }

    const initial_len = td.listeners.items.len;
    for (0..initial_len) |i| {
        if (i >= td.listeners.items.len) break;
        const imm_val = c.getPropertyStr(ctx, ev, "_immediateStopped");
        const imm = c.toBool(ctx, imm_val) > 0;
        c.freeValue(ctx, imm_val);
        if (imm) break;

        if (td.listeners.items[i].flags.removed) continue;
        if (td.listeners.items[i].type_atom != atom) continue;

        const cb = c.dupValue(ctx, td.listeners.items[i].callback);
        defer c.freeValue(ctx, cb);
        const is_passive = td.listeners.items[i].flags.passive;
        if (td.listeners.items[i].flags.once) {
            td.listeners.items[i].flags.removed = true;
        }

        if (is_passive) {
            _ = c.setPropertyStr(ctx, ev, "_inPassive", c.JS_TRUE);
        }
        var args = [_]c.Value{ev};
        if (c.isFunction(ctx, cb) != 0) {
            const ret = c.call(ctx, cb, this_val, 1, &args);
            if (c.isException(ret) != 0) {
                const exc = c.getException(ctx);
                c.freeValue(ctx, exc);
            } else {
                c.freeValue(ctx, ret);
            }
        } else if (c.isObject(cb) != 0) {
            const handle_fn = c.getPropertyStr(ctx, cb, "handleEvent");
            defer c.freeValue(ctx, handle_fn);
            if (c.isFunction(ctx, handle_fn) != 0) {
                const ret = c.call(ctx, handle_fn, cb, 1, &args);
                if (c.isException(ret) != 0) {
                    const exc = c.getException(ctx);
                    c.freeValue(ctx, exc);
                } else {
                    c.freeValue(ctx, ret);
                }
            }
        }
        if (is_passive) {
            _ = c.setPropertyStr(ctx, ev, "_inPassive", c.JS_FALSE);
        }
    }

    _ = c.setPropertyStr(ctx, ev, "currentTarget", c.JS_NULL);
    _ = c.setPropertyStr(ctx, ev, "eventPhase", c.newInt32(ctx, 0));

    const dp_val = c.getPropertyStr(ctx, ev, "defaultPrevented");
    const dp = c.toBool(ctx, dp_val) > 0;
    c.freeValue(ctx, dp_val);
    return if (!dp) c.JS_TRUE else c.JS_FALSE;
}

// ── Setup ────────────────────────────────────────────────────────────────────

pub fn setToStringTag(ctx: ?*c.Context, proto: c.Value, tag: []const u8) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    const sym_ctor = c.getPropertyStr(ctx, global, "Symbol");
    defer c.freeValue(ctx, sym_ctor);
    const sym_tag = c.getPropertyStr(ctx, sym_ctor, "toStringTag");
    defer c.freeValue(ctx, sym_tag);
    const atom = c.valueToAtom(ctx, sym_tag);
    if (atom == 0) return;
    defer c.freeAtom(ctx, atom);
    _ = c.definePropertyValue(ctx, proto, atom, c.newStringLen(ctx, tag.ptr, tag.len), c.PROP_CONFIGURABLE);
}

pub fn setup(ctx: ?*c.Context) void {
    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);

    // 1. DOMException
    {
        const dom_proto = c.newObject(ctx);
        const err_ctor = c.getPropertyStr(ctx, global, "Error");
        if (c.isObject(err_ctor) != 0) {
            const err_proto = c.getPropertyStr(ctx, err_ctor, "prototype");
            if (c.isObject(err_proto) != 0) {
                _ = c.setPrototype(ctx, dom_proto, err_proto);
            }
            c.freeValue(ctx, err_proto);
        }
        c.freeValue(ctx, err_ctor);

        const dom_ctor = c.newCFunction2(ctx, domExceptionCtor, "DOMException", 2, c.JS_CFUNC_constructor, 0);
        for (DOM_EXCEPTION_CODES) |entry| {
            if (entry.const_name) |cname| {
                _ = c.definePropertyValueStr(ctx, dom_ctor, cname.ptr, c.newInt32(ctx, @intCast(entry.code)), c.PROP_ENUMERABLE);
                _ = c.definePropertyValueStr(ctx, dom_proto, cname.ptr, c.newInt32(ctx, @intCast(entry.code)), c.PROP_ENUMERABLE);
            }
        }
        const name_atom = c.newAtomLen(ctx, "name", 4);
        _ = c.definePropertyGetSet(ctx, dom_proto, name_atom, c.newCFunction(ctx, domExNameGetter, "get name", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
        c.freeAtom(ctx, name_atom);
        const msg_atom = c.newAtomLen(ctx, "message", 7);
        _ = c.definePropertyGetSet(ctx, dom_proto, msg_atom, c.newCFunction(ctx, domExMessageGetter, "get message", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
        c.freeAtom(ctx, msg_atom);
        const code_atom = c.newAtomLen(ctx, "code", 4);
        _ = c.definePropertyGetSet(ctx, dom_proto, code_atom, c.newCFunction(ctx, domExCodeGetter, "get code", 0), c.JS_UNDEFINED, c.PROP_CONFIGURABLE | c.PROP_ENUMERABLE);
        c.freeAtom(ctx, code_atom);
        setToStringTag(ctx, dom_proto, "DOMException");
        _ = c.setConstructor(ctx, dom_ctor, dom_proto);
        c.freeValue(ctx, dom_proto);
        _ = c.definePropertyValueStr(ctx, global, "DOMException", dom_ctor, c.PROP_C_W_E);
    }

    // 2. Event & CustomEvent
    {
        const ev_proto = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, ev_proto, "preventDefault", c.newCFunction(ctx, eventPreventDefault, "preventDefault", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, ev_proto, "stopPropagation", c.newCFunction(ctx, eventStopPropagation, "stopPropagation", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, ev_proto, "stopImmediatePropagation", c.newCFunction(ctx, eventStopImmediatePropagation, "stopImmediatePropagation", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, ev_proto, "composedPath", c.newCFunction(ctx, eventComposedPath, "composedPath", 0), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, ev_proto, "_itg", c.newCFunction(ctx, eventIsTrustedGetter, "get isTrusted", 0), c.PROP_CONFIGURABLE);
        setToStringTag(ctx, ev_proto, "Event");

        const ev_ctor = c.newCFunction2(ctx, eventCtor, "Event", 2, c.JS_CFUNC_constructor, 0);
        _ = c.setConstructor(ctx, ev_ctor, ev_proto);
        _ = c.definePropertyValueStr(ctx, global, "Event", ev_ctor, c.PROP_C_W_E);

        const ce_proto = c.newObject(ctx);
        _ = c.setPrototype(ctx, ce_proto, ev_proto);
        c.freeValue(ctx, ev_proto);
        setToStringTag(ctx, ce_proto, "CustomEvent");
        const ce_ctor = c.newCFunction2(ctx, customEventCtor, "CustomEvent", 2, c.JS_CFUNC_constructor, 0);
        _ = c.setConstructor(ctx, ce_ctor, ce_proto);
        c.freeValue(ctx, ce_proto);
        _ = c.definePropertyValueStr(ctx, global, "CustomEvent", ce_ctor, c.PROP_C_W_E);
    }

    // 3. EventTarget
    {
        var def = c.ClassDef{
            .class_name = "EventTarget",
            .finalizer = eventTargetFinalizer,
            .gc_mark = eventTargetGcMark,
        };
        _ = c.newClassID(c.getRuntime(ctx), &event_target_class_id);
        _ = c.newClass(c.getRuntime(ctx), event_target_class_id, &def);

        const proto = c.newObject(ctx);
        _ = c.definePropertyValueStr(ctx, proto, "addEventListener", c.newCFunction(ctx, addEventListener, "addEventListener", 3), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, proto, "removeEventListener", c.newCFunction(ctx, removeEventListener, "removeEventListener", 3), c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, proto, "dispatchEvent", c.newCFunction(ctx, dispatchEvent, "dispatchEvent", 1), c.PROP_C_W_E);
        setToStringTag(ctx, proto, "EventTarget");

        const ctor = c.newCFunction2(ctx, eventTargetCtor, "EventTarget", 0, c.JS_CFUNC_constructor, 0);
        _ = c.setConstructor(ctx, ctor, proto);
        c.setClassProto(ctx, event_target_class_id, proto);
        _ = c.definePropertyValueStr(ctx, global, "EventTarget", ctor, c.PROP_C_W_E);
    }
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "domExceptionCode maps standard names and returns 0 for unknown" {
    try std.testing.expectEqual(@as(u16, 20), domExceptionCode("AbortError"));
    try std.testing.expectEqual(@as(u16, 23), domExceptionCode("TimeoutError"));
    try std.testing.expectEqual(@as(u16, 8), domExceptionCode("NotFoundError"));
    try std.testing.expectEqual(@as(u16, 18), domExceptionCode("SecurityError"));
    try std.testing.expectEqual(@as(u16, 0), domExceptionCode("CustomError"));
}

test "QuickJS DOMException, Event, CustomEvent, EventTarget" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const js =
        \\(() => {
        \\  const ex0 = new DOMException();
        \\  if (ex0.name !== 'Error' || ex0.code !== 0) return 'ex0';
        \\  const ex = new DOMException('aborted', 'AbortError');
        \\  if (!(ex instanceof DOMException) || !(ex instanceof Error)) return 'ex_inst';
        \\  if (ex.code !== 20 || ex.name !== 'AbortError' || ex.message !== 'aborted') return 'ex_props';
        \\  if (DOMException.ABORT_ERR !== 20) return 'ex_const';
        \\  try { new Event(); return 'ev_noarg'; } catch {}
        \\  try { new CustomEvent(); return 'ce_noarg'; } catch {}
        \\  const ceUndef = new CustomEvent('u', { detail: undefined });
        \\  if (ceUndef.detail !== null) return 'ce_undef';
        \\
        \\  const et = new EventTarget();
        \\  const log = [];
        \\  const fn1 = (e) => { log.push('a:' + e.detail); e.preventDefault(); e.stopPropagation(); };
        \\  const fn2 = { handleEvent(e) { log.push('b'); e.stopImmediatePropagation(); } };
        \\  const fn3 = () => { log.push('c'); };
        \\  et.addEventListener('ping', fn1, { once: true });
        \\  et.addEventListener('ping', fn1, { once: true }); // dedup
        \\  et.addEventListener('ping', fn2);
        \\  et.addEventListener('ping', fn3);
        \\  const ce = new CustomEvent('ping', { cancelable: true, detail: 42 });
        \\  const notCanceled = et.dispatchEvent(ce);
        \\  if (notCanceled !== false || !ce.defaultPrevented) return 'prevent';
        \\  if (log.join(',') !== 'a:42,b') return 'log1:' + log.join(',');
        \\  et.removeEventListener('ping', fn2);
        \\  et.dispatchEvent(new Event('ping'));
        \\  if (log.join(',') !== 'a:42,b,c') return 'log2:' + log.join(',');
        \\
        \\  // Boolean capture + { signal } pre-aborted & live-abort + error listeners
        \\  let capHits = 0;
        \\  const capFn = () => { capHits++; };
        \\  et.addEventListener('cap', capFn, true);
        \\  et.addEventListener('cap', null);
        \\  et.addEventListener('cap', () => { throw new Error('fn_boom'); });
        \\  et.addEventListener('cap', { handleEvent() { throw new Error('obj_boom'); } });
        \\  et.dispatchEvent(new Event('cap'));
        \\  et.removeEventListener('cap', capFn, true);
        \\  if (capHits !== 1) return 'cap';
        \\
        \\  let sigHits = 0;
        \\  const mockSig = { aborted: false, addEventListener(_, cb) { this._cb = cb; }, abort() { this.aborted = true; this._cb(); } };
        \\  et.addEventListener('sig', () => { sigHits++; }, { signal: mockSig });
        \\  et.addEventListener('sig', () => { sigHits += 10; }, { signal: { aborted: true } });
        \\  et.dispatchEvent(new Event('sig'));
        \\  mockSig.abort();
        \\  et.dispatchEvent(new Event('sig'));
        \\  if (sigHits !== 1) return 'sig';
        \\
        \\  try { EventTarget.prototype.addEventListener.call({}); return 'bad_add'; } catch {}
        \\  try { EventTarget.prototype.removeEventListener.call({}); return 'bad_rem'; } catch {}
        \\  try { EventTarget.prototype.dispatchEvent.call({}); return 'bad_disp'; } catch {}
        \\  try { et.dispatchEvent('not-obj'); return 'bad_ev'; } catch {}
        \\  globalThis.__et_keep = et;
        \\  return 'ok';
        \\})()
    ;
    const res = c.eval(ctx, js.ptr, js.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, res);
    const s = c.toCString(ctx, res).?;
    defer c.freeCString(ctx, s);
    try std.testing.expectEqualStrings("ok", std.mem.span(s));
    c.runGC(rt);
}

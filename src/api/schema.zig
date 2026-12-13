const std = @import("std");
const c = @import("../c.zig").c;

pub const MAX_SCHEMA_DEPTH: usize = 16;
pub const MAX_SCHEMA_ERRORS: usize = 32;
pub const MAX_PATH_BYTES: usize = 256;
pub const MAX_ENUM_ITEMS: usize = 256;
pub const MAX_ARRAY_VALIDATE: usize = 10_000;
pub const MAX_PROPS_VALIDATE: usize = 256;

var schema_class_id: c.ClassID = 0;

const SchemaState = struct {
    def: c.Value,
};

const ValidationCtx = struct {
    errors_arr: c.Value,
    error_count: u32 = 0,
    path_buf: [MAX_PATH_BYTES]u8 = undefined,
    path_len: usize = 0,
};

pub fn isEmail(s: []const u8) bool {
    std.debug.assert(s.len <= 1024 * 1024);
    if (s.len < 3 or s.len > 254) return false;
    const at_idx = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (at_idx == 0 or at_idx + 1 >= s.len) return false;
    const local = s[0..at_idx];
    const domain = s[at_idx + 1 ..];
    if (std.mem.indexOfScalar(u8, domain, '@') != null) return false;
    if (local[0] == '.' or local[local.len - 1] == '.') return false;
    const dot_idx = std.mem.lastIndexOfScalar(u8, domain, '.') orelse return false;
    if (dot_idx == 0 or dot_idx + 1 >= domain.len) return false;
    for (s) |ch| {
        if (ch <= 0x20 or ch >= 0x7f) return false;
    }
    return true;
}

pub fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |ch, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (ch != '-') return false;
        } else if (!std.ascii.isHex(ch)) {
            return false;
        }
    }
    return true;
}

pub fn isUrl(s: []const u8) bool {
    if (s.len < 8 or s.len > 2048) return false;
    const rest = if (std.mem.startsWith(u8, s, "https://"))
        s[8..]
    else if (std.mem.startsWith(u8, s, "http://"))
        s[7..]
    else
        return false;
    if (rest.len == 0) return false;
    const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    if (host_end == 0) return false;
    for (s) |ch| {
        if (ch <= 0x20 or ch >= 0x7f) return false;
    }
    return true;
}

pub fn isIsoDate(s: []const u8) bool {
    if (s.len < 10 or s.len > 64) return false;
    const digits = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9 };
    for (digits) |idx| {
        if (!std.ascii.isDigit(s[idx])) return false;
    }
    if (s[4] != '-' or s[7] != '-') return false;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return false;
    if (month < 1 or month > 12 or day < 1 or day > 31) return false;
    if (s.len == 10) return true;
    return s[10] == 'T' or s[10] == ' ';
}

fn pushPathSegment(vctx: *ValidationCtx, seg: []const u8, is_index: bool) usize {
    const prev = vctx.path_len;
    if (is_index) {
        if (vctx.path_len + seg.len + 2 <= MAX_PATH_BYTES) {
            vctx.path_buf[vctx.path_len] = '[';
            vctx.path_len += 1;
            @memcpy(vctx.path_buf[vctx.path_len .. vctx.path_len + seg.len], seg);
            vctx.path_len += seg.len;
            vctx.path_buf[vctx.path_len] = ']';
            vctx.path_len += 1;
        }
    } else if (vctx.path_len == 0) {
        const copy_len = @min(seg.len, MAX_PATH_BYTES);
        @memcpy(vctx.path_buf[0..copy_len], seg[0..copy_len]);
        vctx.path_len = copy_len;
    } else if (vctx.path_len + 1 + seg.len <= MAX_PATH_BYTES) {
        vctx.path_buf[vctx.path_len] = '.';
        vctx.path_len += 1;
        @memcpy(vctx.path_buf[vctx.path_len .. vctx.path_len + seg.len], seg);
        vctx.path_len += seg.len;
    }
    return prev;
}

fn pushError(ctx: ?*c.Context, vctx: *ValidationCtx, msg: []const u8) void {
    std.debug.assert(vctx.error_count <= MAX_SCHEMA_ERRORS);
    if (vctx.error_count >= MAX_SCHEMA_ERRORS) return;

    const entry = c.newObject(ctx);
    if (c.isException(entry) != 0) return;
    const path_slice = if (vctx.path_len == 0) "$" else vctx.path_buf[0..vctx.path_len];
    const path_val = c.newStringLen(ctx, path_slice.ptr, path_slice.len);
    const msg_val = c.newStringLen(ctx, msg.ptr, msg.len);
    _ = c.definePropertyValueStr(ctx, entry, "path", path_val, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, entry, "message", msg_val, c.PROP_C_W_E);
    _ = c.setPropertyUint32(ctx, vctx.errors_arr, vctx.error_count, entry);
    vctx.error_count += 1;
    std.debug.assert(vctx.error_count <= MAX_SCHEMA_ERRORS);
}

fn getPropBool(ctx: ?*c.Context, obj: c.Value, name: [*:0]const u8, default_val: bool) bool {
    const v = c.getPropertyStr(ctx, obj, name);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isException(v) != 0) return default_val;
    return c.toBool(ctx, v) > 0;
}

fn getPropF64(ctx: ?*c.Context, obj: c.Value, name: [*:0]const u8) ?f64 {
    const v = c.getPropertyStr(ctx, obj, name);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isException(v) != 0) return null;
    var out: f64 = 0;
    if (c.toFloat64(ctx, &out, v) != 0) return null;
    return out;
}

fn getPropU32(ctx: ?*c.Context, obj: c.Value, name: [*:0]const u8) ?u32 {
    const v = c.getPropertyStr(ctx, obj, name);
    defer c.freeValue(ctx, v);
    if (c.isUndefined(v) != 0 or c.isException(v) != 0) return null;
    var out: u32 = 0;
    if (c.toUint32(ctx, &out, v) != 0) return null;
    return out;
}

fn valuesEqual(ctx: ?*c.Context, a: c.Value, b: c.Value) bool {
    if (c.isString(a) != 0 and c.isString(b) != 0) {
        var alen: usize = 0;
        var blen: usize = 0;
        const aptr = c.toCStringLen(ctx, &alen, a) orelse return false;
        defer c.freeCString(ctx, aptr);
        const bptr = c.toCStringLen(ctx, &blen, b) orelse return false;
        defer c.freeCString(ctx, bptr);
        return std.mem.eql(u8, aptr[0..alen], bptr[0..blen]);
    }
    if (c.isNumber(a) != 0 and c.isNumber(b) != 0) {
        var af: f64 = 0;
        var bf: f64 = 0;
        if (c.toFloat64(ctx, &af, a) != 0 or c.toFloat64(ctx, &bf, b) != 0) return false;
        return af == bf;
    }
    if (c.isBool(a) != 0 and c.isBool(b) != 0) {
        return c.toBool(ctx, a) == c.toBool(ctx, b);
    }
    if (c.isNull(a) != 0 and c.isNull(b) != 0) return true;
    return false;
}

fn validateEnum(ctx: ?*c.Context, enum_arr: c.Value, val: c.Value, vctx: *ValidationCtx) void {
    const len_val = c.getPropertyStr(ctx, enum_arr, "length");
    defer c.freeValue(ctx, len_val);
    var arr_len: u32 = 0;
    if (c.toUint32(ctx, &arr_len, len_val) != 0) return;

    const bound = @min(@as(usize, arr_len), MAX_ENUM_ITEMS);
    var i: u32 = 0;
    while (i < bound) : (i += 1) {
        const item = c.getPropertyUint32(ctx, enum_arr, i);
        defer c.freeValue(ctx, item);
        if (valuesEqual(ctx, item, val)) return;
    }
    pushError(ctx, vctx, "value is not in enum");
}

fn validateString(ctx: ?*c.Context, schema: c.Value, val: c.Value, vctx: *ValidationCtx) void {
    if (c.isString(val) == 0) {
        pushError(ctx, vctx, "expected string");
        return;
    }
    var len: usize = 0;
    const ptr = c.toCStringLen(ctx, &len, val) orelse {
        pushError(ctx, vctx, "invalid string");
        return;
    };
    defer c.freeCString(ctx, ptr);
    const s = ptr[0..len];

    if (getPropU32(ctx, schema, "minLength")) |min_l| {
        if (len < min_l) pushError(ctx, vctx, "string shorter than minLength");
    }
    if (getPropU32(ctx, schema, "maxLength")) |max_l| {
        if (len > max_l) pushError(ctx, vctx, "string longer than maxLength");
    }

    const fmt_val = c.getPropertyStr(ctx, schema, "format");
    defer c.freeValue(ctx, fmt_val);
    if (c.isString(fmt_val) != 0) {
        var fmt_len: usize = 0;
        const fmt_ptr = c.toCStringLen(ctx, &fmt_len, fmt_val) orelse return;
        defer c.freeCString(ctx, fmt_ptr);
        const fmt_s = fmt_ptr[0..fmt_len];
        const ok = if (std.mem.eql(u8, fmt_s, "email"))
            isEmail(s)
        else if (std.mem.eql(u8, fmt_s, "uuid"))
            isUuid(s)
        else if (std.mem.eql(u8, fmt_s, "url"))
            isUrl(s)
        else if (std.mem.eql(u8, fmt_s, "iso-date") or std.mem.eql(u8, fmt_s, "date-time"))
            isIsoDate(s)
        else
            true;
        if (!ok) pushError(ctx, vctx, "string does not match format");
    }
}

fn validateNumber(
    ctx: ?*c.Context,
    schema: c.Value,
    val: c.Value,
    vctx: *ValidationCtx,
    require_int: bool,
) void {
    if (c.isNumber(val) == 0) {
        pushError(ctx, vctx, if (require_int) "expected integer" else "expected number");
        return;
    }
    var num: f64 = 0;
    if (c.toFloat64(ctx, &num, val) != 0 or std.math.isNan(num) or !std.math.isFinite(num)) {
        pushError(ctx, vctx, "expected finite number");
        return;
    }
    if (require_int and @floor(num) != num) {
        pushError(ctx, vctx, "expected integer");
        return;
    }
    if (getPropF64(ctx, schema, "min")) |min_v| {
        if (num < min_v) pushError(ctx, vctx, "number below min");
    }
    if (getPropF64(ctx, schema, "max")) |max_v| {
        if (num > max_v) pushError(ctx, vctx, "number above max");
    }
}

fn validateArray(
    ctx: ?*c.Context,
    schema: c.Value,
    val: c.Value,
    vctx: *ValidationCtx,
    depth: usize,
) void {
    if (c.isArray(ctx, val) == 0) {
        pushError(ctx, vctx, "expected array");
        return;
    }
    const len_val = c.getPropertyStr(ctx, val, "length");
    defer c.freeValue(ctx, len_val);
    var arr_len: u32 = 0;
    if (c.toUint32(ctx, &arr_len, len_val) != 0) {
        pushError(ctx, vctx, "invalid array length");
        return;
    }
    if (getPropU32(ctx, schema, "minItems")) |min_i| {
        if (arr_len < min_i) pushError(ctx, vctx, "array shorter than minItems");
    }
    if (getPropU32(ctx, schema, "maxItems")) |max_i| {
        if (arr_len > max_i) pushError(ctx, vctx, "array longer than maxItems");
    }

    const items_schema = c.getPropertyStr(ctx, schema, "items");
    defer c.freeValue(ctx, items_schema);
    if (c.isObject(items_schema) == 0) return;

    const bound = @min(@as(usize, arr_len), MAX_ARRAY_VALIDATE);
    var i: u32 = 0;
    while (i < bound and vctx.error_count < MAX_SCHEMA_ERRORS) : (i += 1) {
        var idx_buf: [16]u8 = undefined;
        const idx_s = std.fmt.bufPrint(&idx_buf, "{d}", .{i}) catch continue;
        const prev = pushPathSegment(vctx, idx_s, true);
        defer vctx.path_len = prev;

        const elem = c.getPropertyUint32(ctx, val, i);
        defer c.freeValue(ctx, elem);
        validateNode(ctx, items_schema, elem, vctx, depth + 1);
    }
}

fn validateObject(
    ctx: ?*c.Context,
    schema: c.Value,
    val: c.Value,
    vctx: *ValidationCtx,
    depth: usize,
) void {
    if (c.isObject(val) == 0 or c.isArray(ctx, val) != 0 or c.isNull(val) != 0 or c.isFunction(ctx, val) != 0) {
        pushError(ctx, vctx, "expected object");
        return;
    }

    const props_schema = c.getPropertyStr(ctx, schema, "properties");
    defer c.freeValue(ctx, props_schema);
    if (c.isObject(props_schema) != 0) {
        var ptab: [*c]c.PropertyEnum = null;
        var plen: u32 = 0;
        if (c.getOwnPropertyNames(ctx, &ptab, &plen, props_schema, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) == 0) {
            defer c.freePropertyEnum(ctx, ptab, plen);
            const bound = @min(@as(usize, plen), MAX_PROPS_VALIDATE);
            var i: usize = 0;
            while (i < bound and vctx.error_count < MAX_SCHEMA_ERRORS) : (i += 1) {
                const atom = ptab[i].atom;
                const key_cstr = c.atomToCString(ctx, atom) orelse continue;
                defer c.freeCString(ctx, key_cstr);
                const key_slice = std.mem.span(key_cstr);

                const prev = pushPathSegment(vctx, key_slice, false);
                defer vctx.path_len = prev;

                const sub_schema = c.getProperty(ctx, props_schema, atom);
                defer c.freeValue(ctx, sub_schema);
                const sub_val = c.getProperty(ctx, val, atom);
                defer c.freeValue(ctx, sub_val);
                validateNode(ctx, sub_schema, sub_val, vctx, depth + 1);
            }
        }
    }

    if (!getPropBool(ctx, schema, "additionalProperties", true) and c.isObject(props_schema) != 0) {
        var vtab: [*c]c.PropertyEnum = null;
        var vlen: u32 = 0;
        if (c.getOwnPropertyNames(ctx, &vtab, &vlen, val, c.GPN_STRING_MASK | c.GPN_ENUM_ONLY) == 0) {
            defer c.freePropertyEnum(ctx, vtab, vlen);
            const bound = @min(@as(usize, vlen), MAX_PROPS_VALIDATE);
            var i: usize = 0;
            while (i < bound and vctx.error_count < MAX_SCHEMA_ERRORS) : (i += 1) {
                const atom = vtab[i].atom;
                const defined = c.getProperty(ctx, props_schema, atom);
                defer c.freeValue(ctx, defined);
                if (c.isUndefined(defined) != 0) {
                    const key_cstr = c.atomToCString(ctx, atom) orelse continue;
                    defer c.freeCString(ctx, key_cstr);
                    const prev = pushPathSegment(vctx, std.mem.span(key_cstr), false);
                    defer vctx.path_len = prev;
                    pushError(ctx, vctx, "unexpected additional property");
                }
            }
        }
    }
}

fn validateNode(
    ctx: ?*c.Context,
    schema: c.Value,
    val: c.Value,
    vctx: *ValidationCtx,
    depth: usize,
) void {
    std.debug.assert(vctx.error_count <= MAX_SCHEMA_ERRORS);
    if (vctx.error_count >= MAX_SCHEMA_ERRORS) return;
    if (depth > MAX_SCHEMA_DEPTH) {
        pushError(ctx, vctx, "maximum schema depth exceeded");
        return;
    }
    if (c.isObject(schema) == 0) {
        pushError(ctx, vctx, "invalid schema node");
        return;
    }

    if (c.isUndefined(val) != 0) {
        if (!getPropBool(ctx, schema, "optional", false)) {
            pushError(ctx, vctx, "required value is missing");
        }
        return;
    }
    if (c.isNull(val) != 0) {
        if (getPropBool(ctx, schema, "nullable", false)) return;
    }

    const enum_val = c.getPropertyStr(ctx, schema, "enum");
    defer c.freeValue(ctx, enum_val);
    if (c.isArray(ctx, enum_val) != 0) {
        validateEnum(ctx, enum_val, val, vctx);
    }

    const type_val = c.getPropertyStr(ctx, schema, "type");
    defer c.freeValue(ctx, type_val);
    if (c.isString(type_val) == 0) return;

    var tlen: usize = 0;
    const tptr = c.toCStringLen(ctx, &tlen, type_val) orelse return;
    defer c.freeCString(ctx, tptr);
    const ts = tptr[0..tlen];

    if (std.mem.eql(u8, ts, "any")) return;
    if (std.mem.eql(u8, ts, "string")) return validateString(ctx, schema, val, vctx);
    if (std.mem.eql(u8, ts, "number")) return validateNumber(ctx, schema, val, vctx, false);
    if (std.mem.eql(u8, ts, "integer")) return validateNumber(ctx, schema, val, vctx, true);
    if (std.mem.eql(u8, ts, "boolean")) {
        if (c.isBool(val) == 0) pushError(ctx, vctx, "expected boolean");
        return;
    }
    if (std.mem.eql(u8, ts, "array")) return validateArray(ctx, schema, val, vctx, depth);
    if (std.mem.eql(u8, ts, "object")) return validateObject(ctx, schema, val, vctx, depth);
    pushError(ctx, vctx, "unsupported schema type");
}

fn runValidate(ctx: ?*c.Context, schema: c.Value, val: c.Value) c.Value {
    std.debug.assert(ctx != null);
    const errors_arr = c.newArray(ctx);
    if (c.isException(errors_arr) != 0) return errors_arr;

    var vctx = ValidationCtx{ .errors_arr = errors_arr };
    validateNode(ctx, schema, val, &vctx, 0);

    const out = c.newObject(ctx);
    if (c.isException(out) != 0) {
        c.freeValue(ctx, errors_arr);
        return out;
    }
    if (vctx.error_count == 0) {
        c.freeValue(ctx, errors_arr);
        _ = c.definePropertyValueStr(ctx, out, "ok", c.JS_TRUE, c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, out, "data", c.dupValue(ctx, val), c.PROP_C_W_E);
    } else {
        _ = c.definePropertyValueStr(ctx, out, "ok", c.JS_FALSE, c.PROP_C_W_E);
        _ = c.definePropertyValueStr(ctx, out, "errors", errors_arr, c.PROP_C_W_E);
    }
    return out;
}

fn jsValidate(
    ctx: ?*c.Context,
    _: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    if (argc < 2 or c.isObject(argv[0]) == 0) {
        return c.throwTypeError(ctx, "validate(schema, value) requires a schema object and value");
    }
    return runValidate(ctx, argv[0], argv[1]);
}

fn schemaGcMark(rt: ?*c.Runtime, val: c.Value, mark_func: ?*const c.MarkFunc) callconv(.c) void {
    const ptr = c.getOpaque(val, schema_class_id) orelse return;
    const state: *SchemaState = @ptrCast(@alignCast(ptr));
    c.markValue(rt, state.def, mark_func);
}

fn schemaFinalizer(rt: ?*c.Runtime, val: c.Value) callconv(.c) void {
    const ptr = c.getOpaque(val, schema_class_id) orelse return;
    const state: *SchemaState = @ptrCast(@alignCast(ptr));
    c.freeValueRT(rt, state.def);
    std.heap.smp_allocator.destroy(state);
}

fn jsSchemaConstructor(
    ctx: ?*c.Context,
    new_target: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    std.debug.assert(ctx != null);
    if (argc < 1 or c.isObject(argv[0]) == 0) {
        return c.throwTypeError(ctx, "new Schema(definition) requires an object");
    }
    const state = std.heap.smp_allocator.create(SchemaState) catch return c.throwOutOfMemory(ctx);
    state.* = .{ .def = c.dupValue(ctx, argv[0]) };

    const proto = if (c.isUndefined(new_target) == 0) blk: {
        const p = c.getPropertyStr(ctx, new_target, "prototype");
        if (c.isException(p) != 0 or c.isObject(p) == 0) {
            c.freeValue(ctx, p);
            break :blk c.getClassProto(ctx, schema_class_id);
        }
        break :blk p;
    } else c.getClassProto(ctx, schema_class_id);
    defer c.freeValue(ctx, proto);

    const obj = c.newObjectProtoClass(ctx, proto, schema_class_id);
    if (c.isException(obj) != 0) {
        c.freeValue(ctx, state.def);
        std.heap.smp_allocator.destroy(state);
        return obj;
    }
    c.setOpaque(obj, state);
    return obj;
}

fn jsSchemaSafeParse(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, schema_class_id) orelse return c.JS_EXCEPTION;
    const state: *SchemaState = @ptrCast(@alignCast(ptr));
    const val = if (argc >= 1) argv[0] else c.JS_UNDEFINED;
    return runValidate(ctx, state.def, val);
}

fn jsSchemaParse(
    ctx: ?*c.Context,
    this_val: c.Value,
    argc: c_int,
    argv: [*c]c.Value,
) callconv(.c) c.Value {
    const ptr = c.getOpaque2(ctx, this_val, schema_class_id) orelse return c.JS_EXCEPTION;
    const state: *SchemaState = @ptrCast(@alignCast(ptr));
    const val = if (argc >= 1) argv[0] else c.JS_UNDEFINED;

    const res = runValidate(ctx, state.def, val);
    if (c.isException(res) != 0) return res;
    defer c.freeValue(ctx, res);

    const ok_val = c.getPropertyStr(ctx, res, "ok");
    defer c.freeValue(ctx, ok_val);
    if (c.toBool(ctx, ok_val) > 0) {
        return c.dupValue(ctx, val);
    }

    const errors_val = c.getPropertyStr(ctx, res, "errors");
    defer c.freeValue(ctx, errors_val);
    const first = c.getPropertyUint32(ctx, errors_val, 0);
    defer c.freeValue(ctx, first);
    const path_v = c.getPropertyStr(ctx, first, "path");
    defer c.freeValue(ctx, path_v);
    const msg_v = c.getPropertyStr(ctx, first, "message");
    defer c.freeValue(ctx, msg_v);

    const path_opt = c.toCString(ctx, path_v);
    defer if (path_opt) |p| c.freeCString(ctx, p);
    const msg_opt = c.toCString(ctx, msg_v);
    defer if (msg_opt) |m| c.freeCString(ctx, m);
    const path_c: [*c]const u8 = path_opt orelse "$";
    const msg_c: [*c]const u8 = msg_opt orelse "validation failed";
    return c.throwTypeError(ctx, "Schema validation failed at %s: %s", path_c, msg_c);
}

const schema_class_def = c.ClassDef{
    .class_name = "Schema",
    .finalizer = schemaFinalizer,
    .gc_mark = schemaGcMark,
    .call = null,
    .exotic = null,
};

pub fn setup(ctx: ?*c.Context) void {
    const rt = c.getRuntime(ctx);
    if (schema_class_id == 0) {
        _ = c.newClassID(rt, &schema_class_id);
    }
    _ = c.newClass(rt, schema_class_id, &schema_class_def);

    const proto = c.newObject(ctx);
    _ = c.definePropertyValueStr(ctx, proto, "safeParse", c.newCFunction(ctx, jsSchemaSafeParse, "safeParse", 1), c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, proto, "parse", c.newCFunction(ctx, jsSchemaParse, "parse", 1), c.PROP_C_W_E);
    c.setClassProto(ctx, schema_class_id, c.dupValue(ctx, proto));

    const ctor = c.newCFunction2(ctx, jsSchemaConstructor, "Schema", 1, c.JS_CFUNC_constructor, 0);
    _ = c.setConstructor(ctx, ctor, proto);
    c.freeValue(ctx, proto);

    const global = c.getGlobalObject(ctx);
    defer c.freeValue(ctx, global);
    _ = c.definePropertyValueStr(ctx, global, "Schema", ctor, c.PROP_C_W_E);
    _ = c.definePropertyValueStr(ctx, global, "validate", c.newCFunction(ctx, jsValidate, "validate", 2), c.PROP_C_W_E);
}

test "format validators email uuid url isoDate edge cases" {
    try std.testing.expect(isEmail("alice@example.com"));
    try std.testing.expect(!isEmail("a"));
    try std.testing.expect(!isEmail("not-an-email"));
    try std.testing.expect(!isEmail("@b.com"));
    try std.testing.expect(!isEmail("a@b@c.com"));
    try std.testing.expect(!isEmail(".a@b.com"));
    try std.testing.expect(!isEmail("a.@b.com"));
    try std.testing.expect(!isEmail("a@bcom"));
    try std.testing.expect(!isEmail("a@b.c\x01"));

    try std.testing.expect(isUuid("550e8400-e29b-41d4-a716-446655440000"));
    try std.testing.expect(!isUuid("short"));
    try std.testing.expect(!isUuid("550e8400x-e29b-41d4-a716-44665544000"));
    try std.testing.expect(!isUuid("550e8400-e29b-41d4-a716-44665544000g"));

    try std.testing.expect(isUrl("https://fairyfly.dev/docs"));
    try std.testing.expect(isUrl("http://localhost:8080/a?b=1"));
    try std.testing.expect(!isUrl("http://"));
    try std.testing.expect(!isUrl("https:///path"));
    try std.testing.expect(!isUrl("https://a.com/x\x01"));
    try std.testing.expect(!isUrl("ftp://example.com"));

    try std.testing.expect(isIsoDate("2026-12-06"));
    try std.testing.expect(isIsoDate("2026-12-06 12:00:00"));
    try std.testing.expect(isIsoDate("2026-12-06T12:00:00Z"));
    try std.testing.expect(!isIsoDate("2026"));
    try std.testing.expect(!isIsoDate("abcd-12-06"));
    try std.testing.expect(!isIsoDate("2026/12/06"));
    try std.testing.expect(!isIsoDate("2026-13-01"));
    try std.testing.expect(!isIsoDate("2026-12-32"));
}

test "Schema JS parse, safeParse, all types, limits, and GC" {
    const rt = c.newRuntime() orelse return error.OutOfMemory;
    defer c.freeRuntime(rt);
    const ctx = c.newContext(rt) orelse return error.OutOfMemory;
    defer c.freeContext(ctx);
    setup(ctx);

    const script =
        \\const User = new Schema({
        \\  type: "object",
        \\  additionalProperties: false,
        \\  properties: {
        \\    anyField: { type: "any", optional: true },
        \\    nilField: { type: "string", nullable: true },
        \\    email: { type: "string", format: "email", minLength: 5, maxLength: 50 },
        \\    uuid: { type: "string", format: "uuid" },
        \\    url: { type: "string", format: "url" },
        \\    dt: { type: "string", format: "date-time" },
        \\    unkFmt: { type: "string", format: "custom" },
        \\    score: { type: "number", min: 0, max: 100 },
        \\    age: { type: "integer", min: 18, max: 120 },
        \\    active: { type: "boolean" },
        \\    role: { enum: ["admin", 1, true, null] },
        \\    tags: { type: "array", items: { type: "string", minLength: 2 }, minItems: 1, maxItems: 3 }
        \\  }
        \\});
        \\const good = {
        \\  nilField: null, email: "a@b.com",
        \\  uuid: "550e8400-e29b-41d4-a716-446655440000",
        \\  url: "https://fairyfly.dev", dt: "2026-12-06T00:00:00Z",
        \\  unkFmt: "ok", score: 99.5, age: 25, active: true, role: 1, tags: ["zig"]
        \\};
        \\const parsed = User.parse(good);
        \\const bad1 = User.safeParse({
        \\  nilField: 123, email: "x", uuid: "bad", url: "bad", dt: "bad",
        \\  score: NaN, age: 12.5, active: "yes", role: false, tags: [1], extra: 1
        \\});
        \\const badBounds = validate({
        \\  type: "object",
        \\  properties: {
        \\    s: { type: "string", maxLength: 2 },
        \\    n: { type: "number", min: 10 },
        \\    n2: { type: "number", max: 5 },
        \\    a: { type: "array", minItems: 2, maxItems: 1 },
        \\    b: { type: "bogus" },
        \\    req: { type: "string" }
        \\  }
        \\}, { s: "abcd", n: 1, n2: 9, a: [1], b: 1 });
        \\const badTypes = [
        \\  validate({ type: "number" }, "x").ok,
        \\  validate({ type: "array" }, {}).ok,
        \\  validate({ type: "object" }, []).ok,
        \\  validate({ type: "object" }, () => {}).ok,
        \\  validate({ enum: [null, true, 1, "a"] }, null).ok,
        \\  validate({ enum: [null] }, 2).ok
        \\];
        \\let depthSchema = { type: "object" };
        \\for (let i = 0; i < 20; i++) depthSchema = { type: "object", properties: { child: depthSchema } };
        \\let depthVal = {};
        \\for (let i = 0; i < 20; i++) depthVal = { child: depthVal };
        \\const tooDeep = validate(depthSchema, depthVal);
        \\const manyErrs = validate({ type: "array", items: { type: "integer" } }, new Array(40).fill("x"));
        \\let threw1 = false, threw2 = false, threw3 = false, threw4 = false;
        \\try { new Schema(); } catch (_) { threw1 = true; }
        \\try { validate(1, 2); } catch (_) { threw2 = true; }
        \\try { User.parse({ email: "bad" }); } catch (_) { threw3 = true; }
        \\try { validate({ type: "string" }, 1); threw4 = true; } catch (_) {}
        \\const httpOk = validate({ type: "string", format: "url" }, "http://example.com").ok;
        \\const enumStrOk = validate({ type: "string", enum: ["a", "b"] }, "b").ok && !validate({ type: "string", enum: ["a", "b"] }, "c").ok;
        \\const badProtoSchema = Reflect.construct(Schema, [{ type: "string" }], Object.assign(function(){}, { prototype: 123 }));
        \\parsed.age === 25 && !bad1.ok && !badBounds.ok && !badTypes[0] && !badTypes[1] &&
        \\!badTypes[2] && !badTypes[3] && badTypes[4] && !badTypes[5] &&
        \\!tooDeep.ok && manyErrs.errors.length === 32 && threw1 && threw2 && threw3 && threw4 &&
        \\httpOk && enumStrOk && badProtoSchema.safeParse("hi").ok
    ;
    const val = c.eval(ctx, script, script.len, "<test>", c.EVAL_TYPE_GLOBAL);
    defer c.freeValue(ctx, val);
    try std.testing.expect(c.isException(val) == 0);
    try std.testing.expect(c.toBool(ctx, val) > 0);
    c.runGC(rt);
}

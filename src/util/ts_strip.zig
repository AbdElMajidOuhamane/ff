//! Pure-Zig, zero-allocation, space-preserving TypeScript type stripper.
//! Replaces erasable type syntax with ASCII spaces while preserving every
//! `\n` and `\r` so runtime stack traces retain exact 1:1 line numbers.

const std = @import("std");
const assert = std.debug.assert;

pub const MAX_NEST_DEPTH: usize = 64;

pub fn isTypeScriptPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

fn isIdentStart(b: u8) bool {
    return std.ascii.isAlphabetic(b) or b == '_' or b == '$' or b >= 0x80;
}

fn isIdentChar(b: u8) bool {
    return isIdentStart(b) or std.ascii.isDigit(b);
}

fn blankRange(buf: []u8, start: usize, end: usize) void {
    assert(start <= end);
    assert(end <= buf.len);
    for (buf[start..end]) |*ch| {
        if (ch.* != '\n' and ch.* != '\r') ch.* = ' ';
    }
}

const ContextKind = enum(u8) {
    block,
    object_lit,
    class_body,
    paren_params,
    paren_expr,
    bracket,
};

const TokKind = enum(u8) {
    none,
    ident,
    kw_import,
    kw_export,
    kw_type,
    kw_interface,
    kw_declare,
    kw_function,
    kw_class,
    kw_var_decl,
    kw_implements,
    kw_as,
    kw_satisfies,
    kw_return_like,
    rparen,
    rbracket,
    lbrace,
    rbrace,
    semi,
    comma,
    colon,
    qmark,
    bang,
    eq,
    arrow,
    other,
};

const Scanner = struct {
    buf: []u8,
    pos: usize = 0,
    prev_tok: TokKind = .none,
    prev_word: []const u8 = "",
    prev_kw_start: usize = 0,
    pending_class: bool = false,
    in_case: bool = false,
    ternary_stack: [MAX_NEST_DEPTH + 1]u16 = @splat(0),
    stack: [MAX_NEST_DEPTH]ContextKind = undefined,
    depth: usize = 0,

    fn curCtx(self: *const Scanner) ContextKind {
        if (self.depth == 0) return .block;
        return self.stack[self.depth - 1];
    }

    fn pushCtx(self: *Scanner, kind: ContextKind) void {
        if (self.depth < MAX_NEST_DEPTH) {
            self.stack[self.depth] = kind;
            self.depth += 1;
            self.ternary_stack[self.depth] = 0;
        }
    }

    fn popCtx(self: *Scanner) void {
        if (self.depth > 0) self.depth -= 1;
    }

    fn skipWhitespace(self: *Scanner) bool {
        var saw_nl = false;
        while (self.pos < self.buf.len) : (self.pos += 1) {
            const b = self.buf[self.pos];
            if (b == '\n' or b == '\r') {
                saw_nl = true;
            } else if (b != ' ' and b != '\t' and b != 0x0B and b != 0x0C) {
                break;
            }
        }
        return saw_nl;
    }

    fn peekNonWs(self: *const Scanner) ?u8 {
        var p = self.pos;
        while (p < self.buf.len) : (p += 1) {
            const b = self.buf[p];
            if (b != ' ' and b != '\t' and b != '\n' and b != '\r') return b;
        }
        return null;
    }

    fn skipString(self: *Scanner, quote: u8) void {
        assert(self.pos < self.buf.len);
        assert(self.buf[self.pos] == quote);
        self.pos += 1;
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            self.pos += 1;
            if (b == '\\' and self.pos < self.buf.len) {
                self.pos += 1;
            } else if (b == quote) {
                break;
            }
        }
    }

    fn skipLineComment(self: *Scanner) void {
        while (self.pos < self.buf.len and self.buf[self.pos] != '\n') : (self.pos += 1) {}
    }

    fn skipBlockComment(self: *Scanner) void {
        self.pos += 2;
        while (self.pos + 1 < self.buf.len) : (self.pos += 1) {
            if (self.buf[self.pos] == '*' and self.buf[self.pos + 1] == '/') {
                self.pos += 2;
                return;
            }
        }
        self.pos = self.buf.len;
    }

    fn skipTemplate(self: *Scanner) void {
        assert(self.pos < self.buf.len);
        assert(self.buf[self.pos] == '`');
        self.pos += 1;
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            if (b == '\\' and self.pos + 1 < self.buf.len) {
                self.pos += 2;
            } else if (b == '`') {
                self.pos += 1;
                return;
            } else if (b == '$' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '{') {
                self.pos += 2;
                const saved_depth = self.depth;
                self.pushCtx(.block);
                while (self.pos < self.buf.len and self.depth > saved_depth) {
                    self.step();
                }
            } else {
                self.pos += 1;
            }
        }
    }

    fn skipBalanced(self: *Scanner, open: u8, close: u8) void {
        assert(self.pos < self.buf.len);
        assert(self.buf[self.pos] == open);
        var nest: usize = 0;
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            if (b == '\'' or b == '"') {
                self.skipString(b);
            } else if (b == '`') {
                self.skipTemplate();
            } else if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '/') {
                self.skipLineComment();
            } else if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '*') {
                self.skipBlockComment();
            } else {
                if (b == open) {
                    nest += 1;
                } else if (b == close) {
                    nest -= 1;
                    if (nest == 0) {
                        self.pos += 1;
                        return;
                    }
                }
                self.pos += 1;
            }
        }
    }

    fn skipGenericAngles(self: *Scanner) bool {
        assert(self.pos < self.buf.len);
        assert(self.buf[self.pos] == '<');
        var nest: usize = 0;
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            if (b == '\'' or b == '"') {
                self.skipString(b);
            } else if (b == '`') {
                self.skipTemplate();
            } else if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '/') {
                self.skipLineComment();
            } else if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '*') {
                self.skipBlockComment();
            } else if (b == ';' or b == '\n') {
                return false;
            } else if (b == '=' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '>') {
                self.pos += 2;
            } else if (b == '<') {
                nest += 1;
                self.pos += 1;
            } else if (b == '>') {
                nest -= 1;
                self.pos += 1;
                if (nest == 0) return true;
            } else {
                self.pos += 1;
            }
        }
        return false;
    }

    fn isTypeBraceLookahead(self: *Scanner) bool {
        const saved = self.pos;
        defer self.pos = saved;
        self.pos += 1;
        var d: usize = 1;
        while (self.pos < self.buf.len and d > 0) {
            const c = self.buf[self.pos];
            if (c == '\'' or c == '"') {
                self.skipString(c);
                continue;
            }
            if (c == '`') {
                self.skipTemplate();
                continue;
            }
            if (c == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '/') {
                self.skipLineComment();
                continue;
            }
            if (c == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '*') {
                self.skipBlockComment();
                continue;
            }
            if (c == '{') d += 1 else if (c == '}') d -= 1;
            self.pos += 1;
        }
        if (d != 0) return false;
        while (self.pos < self.buf.len and (self.buf[self.pos] == ' ' or self.buf[self.pos] == '\t' or self.buf[self.pos] == '\r' or self.buf[self.pos] == '\n')) {
            self.pos += 1;
        }
        if (self.pos >= self.buf.len) return false;
        const nxt = self.buf[self.pos];
        if (nxt == '{' or nxt == '|' or nxt == '&' or nxt == '[') return true;
        return nxt == '=' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '>';
    }

    fn skipTypeExpr(self: *Scanner, stop_on_eq: bool, stop_on_brace: bool) void {
        var angle_depth: usize = 0;
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var brace_depth: usize = 0;
        var expecting_type = true;
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            if (b == '\'' or b == '"') {
                self.skipString(b);
                expecting_type = false;
                continue;
            }
            if (b == '`') {
                self.skipTemplate();
                expecting_type = false;
                continue;
            }
            if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '/') {
                self.skipLineComment();
                continue;
            }
            if (b == '/' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '*') {
                self.skipBlockComment();
                continue;
            }
            if (angle_depth == 0 and paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                if (b == ',' or b == ';' or b == ')' or b == ']') break;
                if (b == '}') break;
                if (b == '{' and stop_on_brace) {
                    if (!expecting_type or !self.isTypeBraceLookahead()) break;
                }
                if (b == '=' and self.pos + 1 < self.buf.len and self.buf[self.pos + 1] == '>') {
                    // `=>` inside type expression is a function type unless this is an arrow return type `): T => {`
                    if (stop_on_brace) break;
                    self.pos += 2;
                    expecting_type = true;
                    continue;
                }
                if (b == '=' and stop_on_eq) break;
                if (b == '\n' and !stop_on_eq and !stop_on_brace) break;
                if (b == '|' or b == '&') {
                    expecting_type = true;
                } else if (b != ' ' and b != '\t' and b != '\r' and b != '\n') {
                    expecting_type = false;
                }
            }
            switch (b) {
                '<' => angle_depth += 1,
                '>' => if (angle_depth > 0) {
                    angle_depth -= 1;
                },
                '(' => paren_depth += 1,
                ')' => if (paren_depth > 0) {
                    paren_depth -= 1;
                },
                '[' => bracket_depth += 1,
                ']' => if (bracket_depth > 0) {
                    bracket_depth -= 1;
                },
                '{' => brace_depth += 1,
                '}' => if (brace_depth > 0) {
                    brace_depth -= 1;
                },
                else => {},
            }
            self.pos += 1;
        }
    }

    fn classifyKeyword(word: []const u8) TokKind {
        if (std.mem.eql(u8, word, "import")) return .kw_import;
        if (std.mem.eql(u8, word, "export")) return .kw_export;
        if (std.mem.eql(u8, word, "type")) return .kw_type;
        if (std.mem.eql(u8, word, "interface")) return .kw_interface;
        if (std.mem.eql(u8, word, "declare")) return .kw_declare;
        if (std.mem.eql(u8, word, "function")) return .kw_function;
        if (std.mem.eql(u8, word, "class")) return .kw_class;
        if (std.mem.eql(u8, word, "const") or std.mem.eql(u8, word, "let") or std.mem.eql(u8, word, "var")) return .kw_var_decl;
        if (std.mem.eql(u8, word, "implements")) return .kw_implements;
        if (std.mem.eql(u8, word, "as")) return .kw_as;
        if (std.mem.eql(u8, word, "satisfies")) return .kw_satisfies;
        if (std.mem.eql(u8, word, "return") or std.mem.eql(u8, word, "throw") or std.mem.eql(u8, word, "case") or std.mem.eql(u8, word, "default")) return .kw_return_like;
        return .ident;
    }

    fn stripStatementToSemiOrBrace(self: *Scanner, start: usize, allow_brace: bool) void {
        while (self.pos < self.buf.len) {
            const b = self.buf[self.pos];
            if (b == '\'' or b == '"') {
                self.skipString(b);
            } else if (b == '`') {
                self.skipTemplate();
            } else if (b == ';') {
                self.pos += 1;
                break;
            } else if (b == '{') {
                self.skipBalanced('{', '}');
                if (allow_brace) break;
            } else if (b == '\n' and !allow_brace) {
                break;
            } else {
                self.pos += 1;
            }
        }
        blankRange(self.buf, start, self.pos);
        self.prev_tok = .semi;
    }

    fn handleKeyword(self: *Scanner, start: usize, kw: TokKind) bool {
        if (kw == .kw_interface and (self.prev_tok == .none or self.prev_tok == .semi or self.prev_tok == .rbrace or self.prev_tok == .kw_export or self.prev_tok == .kw_declare)) {
            const stmt_start = if (self.prev_tok == .kw_export or self.prev_tok == .kw_declare) self.prev_kw_start else start;
            self.stripStatementToSemiOrBrace(stmt_start, true);
            return true;
        }
        if (kw == .kw_declare and (self.prev_tok == .none or self.prev_tok == .semi or self.prev_tok == .rbrace or self.prev_tok == .kw_export)) {
            const stmt_start = if (self.prev_tok == .kw_export) self.prev_kw_start else start;
            self.stripStatementToSemiOrBrace(stmt_start, true);
            return true;
        }
        if (kw == .kw_type) {
            const nxt = self.peekNonWs();
            if (self.prev_tok == .kw_import or self.prev_tok == .kw_export) {
                self.stripStatementToSemiOrBrace(self.prev_kw_start, false);
                return true;
            }
            if ((self.prev_tok == .none or self.prev_tok == .semi or self.prev_tok == .rbrace) and nxt != null and isIdentStart(nxt.?)) {
                self.stripStatementToSemiOrBrace(start, false);
                return true;
            }
            if (self.curCtx() == .object_lit and (self.prev_tok == .lbrace or self.prev_tok == .comma) and nxt != null and isIdentStart(nxt.?)) {
                while (self.pos < self.buf.len and self.buf[self.pos] != ',' and self.buf[self.pos] != '}') : (self.pos += 1) {}
                if (self.pos < self.buf.len and self.buf[self.pos] == ',') self.pos += 1;
                blankRange(self.buf, start, self.pos);
                return true;
            }
        }
        if (kw == .kw_implements and self.curCtx() != .object_lit) {
            while (self.pos < self.buf.len and self.buf[self.pos] != '{') : (self.pos += 1) {}
            blankRange(self.buf, start, self.pos);
            return true;
        }
        if (kw == .kw_as or kw == .kw_satisfies) {
            if (self.prev_tok == .ident or self.prev_tok == .rparen or self.prev_tok == .rbracket or self.prev_tok == .rbrace) {
                self.skipTypeExpr(true, false);
                blankRange(self.buf, start, self.pos);
                return true;
            }
        }
        if (self.curCtx() == .class_body and (std.mem.eql(u8, self.prev_word, "public") or
            std.mem.eql(u8, self.prev_word, "private") or
            std.mem.eql(u8, self.prev_word, "protected") or
            std.mem.eql(u8, self.prev_word, "readonly") or
            std.mem.eql(u8, self.prev_word, "override") or
            std.mem.eql(u8, self.prev_word, "abstract")))
        {
            const nxt = self.peekNonWs();
            if (nxt != null and nxt.? != '(' and nxt.? != ':') {
                blankRange(self.buf, start, self.pos);
                return true;
            }
        }
        return false;
    }

    fn step(self: *Scanner) void {
        _ = self.skipWhitespace();
        if (self.pos >= self.buf.len) return;
        const start = self.pos;
        const b = self.buf[self.pos];

        if (b == '\'' or b == '"') {
            self.skipString(b);
            self.prev_tok = .ident;
            return;
        }
        if (b == '`') {
            self.skipTemplate();
            self.prev_tok = .ident;
            return;
        }
        if (b == '/' and self.pos + 1 < self.buf.len) {
            if (self.buf[self.pos + 1] == '/') {
                self.skipLineComment();
                return;
            }
            if (self.buf[self.pos + 1] == '*') {
                self.skipBlockComment();
                return;
            }
        }
        if (isIdentStart(b)) {
            self.pos += 1;
            while (self.pos < self.buf.len and isIdentChar(self.buf[self.pos])) : (self.pos += 1) {}
            const word = self.buf[start..self.pos];
            self.prev_word = word;
            const kw = classifyKeyword(word);
            if (!self.handleKeyword(start, kw)) {
                if (kw == .kw_class) self.pending_class = true;
                if (std.mem.eql(u8, word, "case")) self.in_case = true;
                if (kw == .kw_export or kw == .kw_import or kw == .kw_declare) {
                    self.prev_kw_start = start;
                }
                self.prev_tok = kw;
            }
            return;
        }
        self.stepPunct(start, b);
    }

    fn stepBraceOpen(self: *Scanner) void {
        std.debug.assert(self.depth <= self.stack.len);
        const is_ctrl_block = self.prev_tok == .ident and
            (std.mem.eql(u8, self.prev_word, "try") or
                std.mem.eql(u8, self.prev_word, "catch") or
                std.mem.eql(u8, self.prev_word, "else") or
                std.mem.eql(u8, self.prev_word, "finally") or
                std.mem.eql(u8, self.prev_word, "do"));
        const kind: ContextKind = if (self.pending_class or self.prev_tok == .kw_class or self.curCtx() == .class_body) blk: {
            self.pending_class = false;
            break :blk .class_body;
        } else if (self.prev_tok == .rparen or self.prev_tok == .arrow or self.prev_tok == .semi or self.prev_tok == .none or self.prev_tok == .lbrace or self.prev_tok == .rbrace or is_ctrl_block)
            .block
        else
            .object_lit;
        self.pushCtx(kind);
        self.prev_tok = .lbrace;
    }

    fn stepColon(self: *Scanner, start: usize) void {
        std.debug.assert(start < self.pos);
        std.debug.assert(self.pos <= self.buf.len);
        if (self.curCtx() == .object_lit) {
            self.prev_tok = .colon;
            return;
        }
        if (self.in_case) {
            self.in_case = false;
            self.prev_tok = .colon;
            return;
        }
        if (self.ternary_stack[self.depth] > 0) {
            self.ternary_stack[self.depth] -= 1;
            self.prev_tok = .colon;
            return;
        }
        const in_type_pos = self.prev_tok == .ident or self.prev_tok == .rparen or self.prev_tok == .rbracket or self.prev_tok == .qmark or self.prev_tok == .bang;
        if (in_type_pos) {
            const is_ret = self.prev_tok == .rparen;
            self.skipTypeExpr(true, is_ret);
            blankRange(self.buf, start, self.pos);
            return;
        }
        self.prev_tok = .colon;
    }

    fn stepPunct(self: *Scanner, start: usize, b: u8) void {
        std.debug.assert(self.pos < self.buf.len);
        self.pos += 1;
        switch (b) {
            '{' => self.stepBraceOpen(),
            '}' => {
                self.popCtx();
                self.prev_tok = .rbrace;
            },
            '(' => {
                const is_params = self.prev_tok == .ident or self.prev_tok == .kw_function or self.prev_tok == .eq or self.prev_tok == .comma or self.prev_tok == .lbrace or self.prev_tok == .kw_return_like;
                self.pushCtx(if (is_params) .paren_params else .paren_expr);
                self.prev_tok = .other;
            },
            ')' => {
                self.popCtx();
                self.prev_tok = .rparen;
            },
            '[' => {
                self.pushCtx(.bracket);
                self.prev_tok = .other;
            },
            ']' => {
                self.popCtx();
                self.prev_tok = .rbracket;
            },
            ';' => {
                self.ternary_stack[self.depth] = 0;
                self.in_case = false;
                self.prev_tok = .semi;
            },
            ',' => self.prev_tok = .comma,
            '?' => {
                if (self.pos < self.buf.len and self.buf[self.pos] == '?') {
                    self.pos += 1;
                    self.prev_tok = .other;
                } else if (self.pos < self.buf.len and self.buf[self.pos] == '.') {
                    self.prev_tok = .other;
                } else if (self.curCtx() == .paren_params and self.prev_tok == .ident and
                    (self.peekNonWs() == ':' or self.peekNonWs() == ',' or self.peekNonWs() == ')' or self.peekNonWs() == '='))
                {
                    blankRange(self.buf, start, self.pos);
                    self.prev_tok = .qmark;
                } else {
                    self.ternary_stack[self.depth] +|= 1;
                    self.prev_tok = .qmark;
                }
            },
            '!' => {
                const is_eq = self.pos < self.buf.len and self.buf[self.pos] == '=';
                const prev_ok = self.prev_tok == .ident or self.prev_tok == .rparen or self.prev_tok == .rbracket;
                const nxt = self.peekNonWs();
                const nxt_ok = if (nxt) |ch| switch (ch) {
                    '.', '[', '(', ')', ']', '}', ',', ';', ':' => true,
                    else => false,
                } else false;
                if (!is_eq and prev_ok and nxt_ok) {
                    blankRange(self.buf, start, self.pos);
                    self.prev_tok = .bang;
                } else {
                    self.prev_tok = .other;
                }
            },
            ':' => self.stepColon(start),
            '<' => {
                if (self.prev_tok == .ident or self.prev_tok == .kw_function or self.prev_tok == .kw_class or self.prev_tok == .eq) {
                    const save = self.pos - 1;
                    self.pos = save;
                    if (self.skipGenericAngles()) {
                        const nxt = self.peekNonWs();
                        if (nxt == '(' or nxt == '{') {
                            blankRange(self.buf, save, self.pos);
                            return;
                        }
                    }
                    self.pos = save + 1;
                }
                self.prev_tok = .other;
            },
            '=' => {
                if (self.pos < self.buf.len and self.buf[self.pos] == '>') {
                    self.pos += 1;
                    self.prev_tok = .arrow;
                } else {
                    self.prev_tok = .eq;
                }
            },
            else => self.prev_tok = .other,
        }
    }
};

pub fn stripTypesInPlace(buf: []u8) void {
    var scanner = Scanner{ .buf = buf };
    while (scanner.pos < buf.len) {
        const before = scanner.pos;
        scanner.step();
        if (scanner.pos == before) scanner.pos += 1;
    }
    assert(scanner.pos == buf.len);
}

test "isTypeScriptPath detects .ts, .mts, .cts" {
    try std.testing.expect(isTypeScriptPath("app.ts"));
    try std.testing.expect(isTypeScriptPath("mod.mts"));
    try std.testing.expect(isTypeScriptPath("cjs.cts"));
    try std.testing.expect(!isTypeScriptPath("app.js"));
    try std.testing.expect(!isTypeScriptPath("app.mjs"));
}

test "stripTypesInPlace strips TS types while preserving newlines and objects" {
    var src = (
        \\import type { Foo } from "./foo.ts";
        \\interface User { id: number; name: string; }
        \\type ID = string | number;
        \\const obj = { a: 1, b: "x: string" };
        \\function greet<T>(name: T, count: number = 1): string {
        \\  const x: ID = name as string;
        \\  return `${x}:${count}`;
        \\}
    ).*;
    const orig_newlines = std.mem.count(u8, &src, "\n");
    stripTypesInPlace(&src);
    try std.testing.expectEqual(orig_newlines, std.mem.count(u8, &src, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, &src, "interface") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "import type") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "a: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "\"x: string\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "function greet") != null);
}

test "stripTypesInPlace blanks leading export/import on export interface, export type, import type" {
    var mod = (
        \\export interface User { id: number; name: string; }
        \\export type Role = "admin" | "user";
        \\export function f(u: User): void {}
    ).*;
    stripTypesInPlace(&mod);
    try std.testing.expect(std.mem.indexOf(u8, &mod, "export interface") == null);
    try std.testing.expect(std.mem.indexOf(u8, &mod, "export type") == null);
    try std.testing.expect(std.mem.indexOf(u8, &mod, "export function f(u") != null);

    var imp = (
        \\import type { User } from "./mod.js";
        \\const x = 1;
    ).*;
    stripTypesInPlace(&imp);
    try std.testing.expect(std.mem.indexOf(u8, &imp, "import") == null);
    try std.testing.expect(std.mem.indexOf(u8, &imp, "const x = 1;") != null);
}

test "stripTypesInPlace handles declare, class modifiers, implements, satisfies, comments, and inline import type" {
    var src = (
        \\/* block comment */
        \\declare const ENV: string;
        \\import { a, type B, c } from "./m.js";
        \\class Foo extends Bar implements Baz, Qux {
        \\  public x: number = 1;
        \\  private y?: string;
        \\  protected readonly z!: boolean;
        \\  override m(): void {}
        \\  abstract n(): void;
        \\}
        \\const v = { k: 1 } satisfies Record<string, number>;
        \\/* unterminated
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "declare") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "implements") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "satisfies") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "private") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "class Foo extends Bar") != null);
}

test "stripTypesInPlace handles ?., ??, !=, and postfix !" {
    var src = (
        \\const a = obj?.data!.token ?? "fallback";
        \\const b: string = a !== "x" ? a : "y";
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "obj?.data .token ?? \"fallback\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, ": string") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "a !== \"x\" ? a : \"y\";") != null);
}

test "stripTypesInPlace handles multiline import type and multiline type alias" {
    var src = (
        \\import type {
        \\  ApiResponse,
        \\  Task,
        \\} from "./types.js";
        \\type Box = {
        \\  x: number;
        \\};
        \\const ok = true;
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "ApiResponse") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "types.js") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "Box") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "const ok = true;") != null);
}

test "stripTypesInPlace handles object type literals in as assertions" {
    var src = (
        \\const u = (x as { url: string }).url;
        \\const s = `${x as { a: number }}`;
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "url: string") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "a: number") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, ").url;") != null);
}

test "stripTypesInPlace preserves switch case colons" {
    var src = (
        \\function f(cmd: string): number {
        \\  switch (cmd) {
        \\    case "help": return 1;
        \\    case FOO: return 2;
        \\    default: return 3;
        \\  }
        \\}
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "case \"help\": return 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "case FOO: return 2;") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "default: return 3;") != null);
}

test "stripTypesInPlace does not confuse < comparison with generic before =>" {
    var src = (
        \\for (let i = 0; i < n; i++) {}
        \\const f = (x: number): void => {};
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "for (let i = 0; i < n; i++) {}") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "=> {};") != null);
}

test "stripTypesInPlace preserves ternary ? inside parenthesized expressions" {
    var src = (
        \\const out = (a.b ? c() : "") + (d ? e : "");
        \\function f(x?: number, y?): void {}
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "a.b ? c() : \"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "d ? e : \"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "function f(x         , y )") != null);
}

test "stripTypesInPlace tracks ternary depth across nested objects and arrow blocks" {
    var src = (
        \\const items: Item[] = ok
        \\  ? arr.map((l) => { const x = 1; return x ? { k: l } : { k: "" }; })
        \\  : [];
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, ": [];") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "{ k: l } : { k: \"\" }") != null);
}

test "stripTypesInPlace strips function type params, object return types, and try/else blocks" {
    var src = (
        \\async function waitUntil(pred: () => boolean, timeoutMs = 4000): Promise<boolean> { return pred(); }
        \\function renderFrame(): { frame: string; row: number } { return { frame: "ok", row: 1 }; }
        \\try { const x: number = 1; } catch { const y: string = "a"; }
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "async function waitUntil(pred               , timeoutMs = 4000)                   { return pred(); }") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "function renderFrame()                                 { return { frame: \"ok\", row: 1 }; }") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "try { const x         = 1; } catch { const y         = \"a\"; }") != null);
}

test "stripTypesInPlace handles templates in types, arrow type return, newline type, and implements" {
    var src = (
        \\interface I { k: `a`; }
        \\type T1 = `b`
        \\const fn = (a: { x: `c` } => number) => 1;
        \\let fn2: { x: `c` } => number;
        \\class C implements I { k = "a"; }
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "interface") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "implements") == null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "class C") != null);
}

test "stripTypesInPlace skips strings, comments, and templates inside annotations and generics" {
    var src = (
        \\type S = "a" | /* c */ `t` // eol
        \\function g<T extends "x" /* c1 */ // c2
        \\  | `y`>(a: Map<string /* k */, number>): (x: number) => void {
        \\  return () => {};
        \\}
        \\interface J { a: "v"; /* inner */ // line
        \\  b: `w`; }
    ).*;
    stripTypesInPlace(&src);
    try std.testing.expect(std.mem.indexOf(u8, &src, "function g") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "return () => {};") != null);
    try std.testing.expect(std.mem.indexOf(u8, &src, "interface") == null);
}

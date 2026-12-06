//! Expressions, by precedence (`??`, `or`, `and`, `not`, comparisons, `+`, `*`, unary, postfix,
//! primary), struct literals and strings with `{...}` parts.

const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");

const Tag = lexer.Tag;
const Token = lexer.Token;
const Span = ast.Span;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Parser = parser.Parser;
const ParseError = parser.ParseError;
const span = Parser.span;
const describe = Parser.describe;
const fail = Parser.fail;
const keywordText = Parser.keywordText;
const header = Parser.header;

pub fn parseExpr(p: *Parser) ParseError!*Expr {
    try p.enter();
    defer p.depth -= 1;
    return p.parseDefault();
}

pub fn parseDefault(p: *Parser) ParseError!*Expr {
    const lhs = try p.parseOr();
    if (p.peek() == .question_question) {
        _ = p.advance();
        try p.enter();
        defer p.depth -= 1;
        const rhs = try p.parseDefault(); // right-associative
        return p.newExpr(lhs.span.to(rhs.span), .{ .default = .{ .lhs = lhs, .rhs = rhs } });
    }
    return lhs;
}

pub fn parseOr(p: *Parser) ParseError!*Expr {
    var lhs = try p.parseAnd();
    const base = p.depth;
    defer p.depth = base;
    while (p.peek() == .kw_or) {
        try p.enter();
        _ = p.advance();
        const rhs = try p.parseAnd();
        lhs = try p.newExpr(lhs.span.to(rhs.span), .{ .binary = .{ .op = .@"or", .lhs = lhs, .rhs = rhs } });
    }
    return lhs;
}

pub fn parseAnd(p: *Parser) ParseError!*Expr {
    var lhs = try p.parseNot();
    const base = p.depth;
    defer p.depth = base;
    while (p.peek() == .kw_and) {
        try p.enter();
        _ = p.advance();
        const rhs = try p.parseNot();
        lhs = try p.newExpr(lhs.span.to(rhs.span), .{ .binary = .{ .op = .@"and", .lhs = lhs, .rhs = rhs } });
    }
    return lhs;
}

pub fn parseNot(p: *Parser) ParseError!*Expr {
    if (p.peek() == .kw_not) {
        try p.enter();
        defer p.depth -= 1;
        const t = p.advance();
        const operand = try p.parseNot();
        return p.newExpr(span(t).to(operand.span), .{ .unary = .{ .op = .not, .operand = operand } });
    }
    if (p.peek() == .bang) {
        return p.fail("E022", span(p.tok()), "write `not x`", "rite spells logical not as `not`", .{});
    }
    return p.parseCompare();
}

pub fn parseCompare(p: *Parser) ParseError!*Expr {
    const lhs = try p.parseAdd();
    const op: ?ast.BinOp = switch (p.peek()) {
        .eq_eq => .eq,
        .bang_eq => .ne,
        .lt => .lt,
        .lt_eq => .le,
        .gt => .gt,
        .gt_eq => .ge,
        else => null,
    };
    if (op) |o| {
        _ = p.advance();
        const rhs = try p.parseAdd();
        switch (p.peek()) {
            .eq_eq, .bang_eq, .lt, .lt_eq, .gt, .gt_eq => return p.fail("E023", span(p.tok()), "split it: `a < b and b < c`", "comparisons can't be chained", .{}),
            else => {},
        }
        return p.newExpr(lhs.span.to(rhs.span), .{ .binary = .{ .op = o, .lhs = lhs, .rhs = rhs } });
    }
    if (p.peek() == .eq and !p.no_struct_lit) {} // assignment handled by the statement parser
    return lhs;
}

pub fn parseAdd(p: *Parser) ParseError!*Expr {
    var lhs = try p.parseMul();
    const base = p.depth;
    defer p.depth = base;
    while (true) {
        const op: ast.BinOp = switch (p.peek()) {
            .plus => .add,
            .minus => .sub,
            else => return lhs,
        };
        try p.enter();
        _ = p.advance();
        const rhs = try p.parseMul();
        lhs = try p.newExpr(lhs.span.to(rhs.span), .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
    }
}

pub fn parseMul(p: *Parser) ParseError!*Expr {
    var lhs = try p.parseUnary();
    const base = p.depth;
    defer p.depth = base;
    while (true) {
        const op: ast.BinOp = switch (p.peek()) {
            .star => .mul,
            .slash => .div,
            .percent => .mod,
            .slash_slash => return p.fail("E031", span(p.tok()), "write `a / b`: on two Ints `/` already gives a whole number (`7 / 2 == 3`)", "rite has no `//`", .{}),
            else => return lhs,
        };
        try p.enter();
        _ = p.advance();
        const rhs = try p.parseUnary();
        lhs = try p.newExpr(lhs.span.to(rhs.span), .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
    }
}

pub fn parseUnary(p: *Parser) ParseError!*Expr {
    if (p.peek() == .minus) {
        const t = p.advance();
        // `-9223372036854775808`: i64's minimum, whose digits alone don't fit in an i64
        if (p.peek() == .int and !isPostfixTag(p.peekAt(1))) {
            const digits = p.tok();
            if ((std.fmt.parseInt(u64, p.text(digits), 0) catch 0) == @as(u64, 1) << 63) {
                _ = p.advance();
                return p.newExpr(span(t).to(span(digits)), .{ .int = std.math.minInt(i64) });
            }
        }
        try p.enter();
        defer p.depth -= 1;
        const operand = try p.parseUnary();
        // fold `-<literal>` into one literal
        switch (operand.kind) {
            .int => |v| {
                // `--9223372036854775808` is 2^63
                if (v == std.math.minInt(i64)) return p.fail("E025", span(t).to(operand.span), "use a Float (e.g. `1e20`), which keeps about 16 digits", "this number doesn't fit in a 64-bit Int", .{});
                return p.newExpr(span(t).to(operand.span), .{ .int = -v });
            },
            .float => |v| return p.newExpr(span(t).to(operand.span), .{ .float = -v }),
            else => {},
        }
        return p.newExpr(span(t).to(operand.span), .{ .unary = .{ .op = .neg, .operand = operand } });
    }
    return p.parsePostfix();
}

pub fn parsePostfix(p: *Parser) ParseError!*Expr {
    var e = try p.parsePrimary();
    const base = p.depth;
    defer p.depth = base;
    while (true) {
        if (isPostfixTag(p.peek())) try p.enter();
        switch (p.peek()) {
            .l_paren => {
                _ = p.advance();
                const saved = p.no_struct_lit;
                p.no_struct_lit = false;
                defer p.no_struct_lit = saved;
                var args: std.ArrayList(*Expr) = .empty;
                while (p.peek() != .r_paren) {
                    if (p.peek() == .ident and p.peekAt(1) == .eq) {
                        return p.fail("E024", span(p.tok()), "pass arguments by position, in the order the function declares them", "rite has no named arguments", .{});
                    }
                    try args.append(p.arena, try p.parseExpr());
                    if (!p.eat(.comma)) break;
                }
                const close = try p.expect(.r_paren, "to close the call");
                e = try p.newExpr(e.span.to(span(close)), .{ .call = .{ .callee = e, .args = try args.toOwnedSlice(p.arena) } });
            },
            .l_bracket => {
                _ = p.advance();
                const saved = p.no_struct_lit;
                p.no_struct_lit = false;
                defer p.no_struct_lit = saved;
                var lo: ?*Expr = null;
                if (p.peek() != .dot_dot) lo = try p.parseExpr();
                if (p.eat(.dot_dot)) {
                    var hi: ?*Expr = null;
                    if (p.peek() != .r_bracket) hi = try p.parseExpr();
                    const close = try p.expect(.r_bracket, "to close the slice");
                    e = try p.newExpr(e.span.to(span(close)), .{ .slice = .{ .obj = e, .lo = lo, .hi = hi } });
                } else {
                    const close = try p.expect(.r_bracket, "to close the index");
                    e = try p.newExpr(e.span.to(span(close)), .{ .index = .{ .obj = e, .index = lo.? } });
                }
            },
            .dot => {
                const dot = p.advance();
                // editor mode: `re.` being typed at the end of a line stays a field with no name
                // (reported), so the rest of the function is still checked and completion after
                // the dot knows `re`
                if (p.recover and p.peek() != .ident and endsLine(p, span(dot).end)) {
                    _ = p.expectIdent("a field or method name") catch {};
                    // one syntax error per file, as `rite check` reports
                    p.silent = true;
                    // the lexer dropped the newline after the dot (a statement can't end there),
                    // so the next line's `let`, `if`, ... would run into this statement: end it
                    // here, and the function around it still parses
                    switch (p.peek()) {
                        .newline, .eof, .r_brace => {},
                        else => p.line_end_at = p.pos,
                    }
                    const at: Span = .{ .start = span(dot).end, .end = span(dot).end };
                    e = try p.newExpr(e.span.to(span(dot)), .{ .field = .{ .obj = e, .name = "", .name_span = at } });
                    continue;
                }
                const name = try p.expectIdent("a field or method name");
                e = try p.newExpr(e.span.to(span(name)), .{ .field = .{ .obj = e, .name = p.text(name), .name_span = span(name) } });
            },
            .question => {
                const q = p.advance();
                e = try p.newExpr(e.span.to(span(q)), .{ .try_ = e });
            },
            else => return e,
        }
    }
}

/// Nothing but spaces (or a comment) between `from` and the next token's line: a dangling `x.`.
fn endsLine(p: *Parser, from: u32) bool {
    const next = p.tok();
    if (next.tag == .eof or next.tag == .newline) return true;
    return std.mem.indexOfScalar(u8, p.src[from..next.start], '\n') != null;
}

pub fn parsePrimary(p: *Parser) ParseError!*Expr {
    const t = p.tok();
    switch (t.tag) {
        .int => {
            _ = p.advance();
            const v = std.fmt.parseInt(i64, p.text(t), 0) catch |err| switch (err) {
                error.Overflow => return p.fail("E025", span(t), "use a Float (e.g. `1e20`), which keeps about 16 digits", "this number doesn't fit in a 64-bit Int", .{}),
                error.InvalidCharacter => return p.fail("E025", span(t), "write digits like `42`, `1_000`, `0xff` or `0o755` (octal digits are 0 to 7)", "this isn't a valid number", .{}),
            };
            return p.newExpr(span(t), .{ .int = v });
        },
        .float => {
            _ = p.advance();
            var buf: [128]u8 = undefined;
            var n: usize = 0;
            for (p.text(t)) |c| {
                if (c == '_') continue;
                if (n == buf.len) return p.fail("E025", span(t), "shorten it, or write it with an exponent, e.g. `1.5e30`", "this number is too long", .{});
                buf[n] = c;
                n += 1;
            }
            const v = std.fmt.parseFloat(f64, buf[0..n]) catch return p.fail("E025", span(t), "write digits like `42`, `1_000`, `0xff`, `0o755`, `3.14` or `1e9`", "this isn't a valid number", .{});
            return p.newExpr(span(t), .{ .float = v });
        },
        .string => {
            _ = p.advance();
            return p.parseString(t);
        },
        .kw_true, .kw_false => {
            _ = p.advance();
            return p.newExpr(span(t), .{ .bool_ = t.tag == .kw_true });
        },
        .kw_none => {
            _ = p.advance();
            return p.newExpr(span(t), .none_);
        },
        .kw_self => {
            _ = p.advance();
            return p.newExpr(span(t), .self_);
        },
        .ident => {
            _ = p.advance();
            const name = p.text(t);
            if (std.mem.eql(u8, name, "fail") and p.peek() == .l_paren) {
                _ = p.advance();
                const msg = try p.parseExpr();
                var kind: ?*Expr = null;
                if (p.eat(.comma) and p.peek() != .r_paren) {
                    kind = try p.parseExpr();
                    _ = p.eat(.comma);
                }
                const close = try p.expect(.r_paren, "to close `fail(...)`");
                return p.newExpr(span(t).to(span(close)), .{ .fail = .{ .msg = msg, .kind = kind } });
            }
            if (std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "nil") or std.mem.eql(u8, name, "None")) {
                return p.fail("E026", span(t), "write `none`", "rite's empty value is `none`", .{});
            }
            if (std.mem.eql(u8, name, "True") or std.mem.eql(u8, name, "False")) {
                return p.fail("E026", span(t), p.diags.fmtHint("write `{s}`", .{if (name[0] == 'T') "true" else "false"}), "booleans are lowercase", .{});
            }
            if (!p.no_struct_lit and p.peek() == .l_brace and std.ascii.isUpper(name[0])) {
                return p.parseStructLit(null, t);
            }
            if (!p.no_struct_lit and p.peek() == .dot and p.peekAt(1) == .ident and p.peekAt(2) == .l_brace and
                std.ascii.isUpper(p.text(p.tokens[p.pos + 1])[0]))
            {
                // `util.Point { ... }`: a struct from another file
                _ = p.advance();
                const tn = p.advance();
                return p.parseStructLit(t, tn);
            }
            return p.newExpr(span(t), .{ .ident = name });
        },
        .l_paren => {
            _ = p.advance();
            const saved = p.no_struct_lit;
            p.no_struct_lit = false;
            defer p.no_struct_lit = saved;
            const inner = try p.parseExpr();
            if (p.peek() == .comma) {
                return p.fail("E027", span(p.tok()), "use a struct, or a List if all items share a type", "rite has no tuples", .{});
            }
            _ = try p.expect(.r_paren, "to close the parenthesis");
            return inner;
        },
        .l_bracket => {
            _ = p.advance();
            // inside `[...]` a struct literal is fine again, even in an `if`/`for` header
            const saved = p.no_struct_lit;
            p.no_struct_lit = false;
            defer p.no_struct_lit = saved;
            var items: std.ArrayList(*Expr) = .empty;
            while (p.peek() != .r_bracket) {
                try items.append(p.arena, try p.parseExpr());
                if (!p.eat(.comma)) break;
            }
            const close = try p.expect(.r_bracket, "to close the list");
            return p.newExpr(span(t).to(span(close)), .{ .list = try items.toOwnedSlice(p.arena) });
        },
        .l_brace => {
            _ = p.advance();
            const saved = p.no_struct_lit;
            p.no_struct_lit = false;
            defer p.no_struct_lit = saved;
            var entries: std.ArrayList(ast.MapEntry) = .empty;
            p.skipNewlines();
            while (p.peek() != .r_brace) {
                const k = try p.parseExpr();
                _ = try p.expect(.colon, "between a key and its value");
                p.skipNewlines();
                const v = try p.parseExpr();
                try entries.append(p.arena, .{ .key = k, .value = v });
                p.skipNewlines();
                if (!p.eat(.comma)) break;
                p.skipNewlines();
            }
            p.skipNewlines();
            const close = try p.expect(.r_brace, "to close the map");
            return p.newExpr(span(t).to(span(close)), .{ .map = try entries.toOwnedSlice(p.arena) });
        },
        .pipe => {
            _ = p.advance();
            var params: std.ArrayList(ast.Param) = .empty;
            while (p.peek() != .pipe) {
                const n = try p.expectIdent("a closure parameter");
                var ty: ?*ast.TypeExpr = null;
                if (p.eat(.colon)) ty = try p.parseValueType();
                try params.append(p.arena, .{ .name = p.text(n), .span = span(n), .ty = ty });
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.pipe, "to close the closure's parameters");
            if (p.peek() == .l_brace) {
                return p.fail("E028", span(p.tok()), "write a named function for longer logic", "a closure body is a single expression", .{});
            }
            const body = try p.parseExpr();
            return p.newExpr(span(t).to(body.span), .{ .closure = .{ .params = try params.toOwnedSlice(p.arena), .body = body } });
        },
        else => {},
    }
    if (keywordText(t.tag)) |kw| {
        return p.fail("E001", span(t), "put a value here: a number, a string, a name or a call", "expected a value, found the keyword `{s}`", .{kw});
    }
    return p.fail("E001", span(t), "put a value here: a number, a string, a name or a call", "expected a value, found {s}", .{describe(t.tag)});
}

pub fn parseStructLit(p: *Parser, module: ?Token, name: Token) ParseError!*Expr {
    _ = p.advance(); // {
    var fields: std.ArrayList(ast.FieldInit) = .empty;
    p.skipNewlines();
    while (p.peek() != .r_brace) {
        const f = try p.expectIdent("a field name");
        _ = try p.expect(.colon, "after the field name");
        p.skipNewlines();
        const v = try p.parseExpr();
        try fields.append(p.arena, .{ .name = p.text(f), .name_span = span(f), .value = v });
        p.skipNewlines();
        if (!p.eat(.comma)) break;
        p.skipNewlines();
    }
    p.skipNewlines();
    const close = try p.expect(.r_brace, "to close the struct literal");
    const first = module orelse name;
    return p.newExpr(span(first).to(span(close)), .{ .struct_lit = .{
        .name = p.text(name),
        .fields = try fields.toOwnedSlice(p.arena),
        .module = if (module) |m| p.text(m) else null,
        .module_span = if (module) |m| span(m) else .{ .start = 0, .end = 0 },
    } });
}

/// Split a string token into literal parts (unescaped) and `{expr}` parts (parsed).
pub fn parseString(p: *Parser, t: Token) ParseError!*Expr {
    const raw = p.src[t.start + 1 .. t.end - 1];
    const base = t.start + 1;
    var parts: std.ArrayList(ast.StrPart) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\\') {
            if (i + 1 >= raw.len) return p.fail("E029", span(t), "write `\\\\` for a backslash", "a string can't end with a lone backslash", .{});
            const e = raw[i + 1];
            const out: u8 = switch (e) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '0' => 0,
                '\\' => '\\',
                '"' => '"',
                '{' => '{',
                '}' => '}',
                else => {
                    const s: Span = .{ .start = base + @as(u32, @intCast(i)), .end = base + @as(u32, @intCast(i + 2)) };
                    return p.fail("E029", s, "escapes are \\n \\t \\r \\0 \\\\ \\\" \\{ \\}", "unknown escape `\\{c}`", .{e});
                },
            };
            try lit.append(p.arena, out);
            i += 2;
            continue;
        }
        if (c == '{' and i + 1 < raw.len and raw[i + 1] == '{') {
            try lit.append(p.arena, '{');
            i += 2;
            continue;
        }
        if (c == '}' and i + 1 < raw.len and raw[i + 1] == '}') {
            try lit.append(p.arena, '}');
            i += 2;
            continue;
        }
        if (c == '}') {
            const s: Span = .{ .start = base + @as(u32, @intCast(i)), .end = base + @as(u32, @intCast(i + 1)) };
            return p.fail("E029", s, "write `}}` for a literal brace", "unmatched `}}` in a string", .{});
        }
        if (c == '{') {
            if (lit.items.len > 0) {
                try parts.append(p.arena, .{ .lit = try lit.toOwnedSlice(p.arena) });
            }
            // find the matching close brace, skipping nested strings and braces
            var depth: u32 = 1;
            var j = i + 1;
            while (j < raw.len) : (j += 1) {
                const d = raw[j];
                if (d == '"') {
                    j += 1;
                    while (j < raw.len and raw[j] != '"') : (j += 1) {
                        if (raw[j] == '\\') j += 1;
                    }
                } else if (d == '{') depth += 1 else if (d == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (j >= raw.len) {
                const s: Span = .{ .start = base + @as(u32, @intCast(i)), .end = base + @as(u32, @intCast(i + 1)) };
                return p.fail("E029", s, "close it with `}`, or write `{{` for a literal brace", "this `{{` in a string is never closed", .{});
            }
            const inner_start = base + @as(u32, @intCast(i + 1));
            const inner_end = base + @as(u32, @intCast(j));
            const e = try p.parseSub(inner_start, inner_end);
            try parts.append(p.arena, .{ .expr = e });
            i = j + 1;
            continue;
        }
        try lit.append(p.arena, c);
        i += 1;
    }
    if (lit.items.len > 0) try parts.append(p.arena, .{ .lit = try lit.toOwnedSlice(p.arena) });
    return p.newExpr(span(t), .{ .string = try parts.toOwnedSlice(p.arena) });
}

/// Parse the expression in src[start..end] (an interpolation) with a nested parser that shares
/// the source, so spans stay correct.
pub fn parseSub(p: *Parser, start: u32, end: u32) ParseError!*Expr {
    const slice = p.src[start..end];
    if (std.mem.trim(u8, slice, " ").len == 0) {
        return p.fail("E029", .{ .start = start - 1, .end = end + 1 }, "put an expression inside, or write `{{}}` for literal braces", "empty `{{}}` in a string", .{});
    }
    const r = lexer.tokenize(p.arena, slice) catch return error.OutOfMemory;
    if (r.err) |e| {
        return p.fail("E000", .{ .start = start + e.pos, .end = start + e.pos + 1 }, e.fix, "{s}", .{e.message});
    }
    // shift tokens to absolute positions; drop newlines (interpolations are one expression)
    var toks: std.ArrayList(Token) = .empty;
    for (r.tokens) |tk| {
        if (tk.tag == .newline) continue;
        try toks.append(p.arena, .{ .tag = tk.tag, .start = tk.start + start, .end = tk.end + start });
    }
    var sub: Parser = .{ .arena = p.arena, .src = p.src, .tokens = toks.items, .diags = p.diags, .depth = p.depth, .recover = p.recover, .silent = p.silent };
    const e = try sub.parseExpr();
    if (sub.peek() != .eof) {
        return p.fail("E029", span(sub.tok()), "put one expression inside `{...}`; for literal braces write `{{` and `}}`", "unexpected {s} inside `{{...}}`", .{describe(sub.peek())});
    }
    return e;
}

/// A token that continues the expression before it as a call, index, field or `?`.
pub fn isPostfixTag(tag: Tag) bool {
    return switch (tag) {
        .l_paren, .l_bracket, .dot, .question => true,
        else => false,
    };
}

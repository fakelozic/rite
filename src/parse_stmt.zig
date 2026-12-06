//! Statements: blocks, `let`/`var`, assignment, `if`, `for`, `while`, `match` and its patterns.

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

pub fn parseBlock(p: *Parser) ParseError!ast.Block {
    try p.enter();
    defer p.depth -= 1;
    const open = try p.expect(.l_brace, "to open the block");
    var stmts: std.ArrayList(*Stmt) = .empty;
    p.skipNewlines();
    while (p.peek() != .r_brace) {
        if (p.peek() == .eof) return p.fail("E013", span(open), "add the missing `}`", "this block is never closed", .{});
        try stmts.append(p.arena, try p.parseStmt());
        p.skipNewlines();
    }
    const close = p.advance();
    return .{ .stmts = try stmts.toOwnedSlice(p.arena), .span = span(open).to(span(close)) };
}

/// A statement ends at a newline, or right before a `}` that closes its block.
pub fn endStmt(p: *Parser, what: []const u8) ParseError!void {
    if (p.peek() == .r_brace) return;
    if (p.line_end_at == p.pos) {
        p.line_end_at = null;
        return;
    }
    _ = try p.expect(.newline, what);
}

pub fn header(p: *Parser) ParseError!*Expr {
    const saved = p.no_struct_lit;
    p.no_struct_lit = true;
    defer p.no_struct_lit = saved;
    return p.parseExpr();
}

pub fn parseStmt(p: *Parser) ParseError!*Stmt {
    const t = p.tok();
    switch (t.tag) {
        .kw_let, .kw_var => {
            _ = p.advance();
            if (t.tag == .kw_let and p.peek() == .kw_var) {
                return p.fail("E014", span(p.tok()), "use `var x = ...` for a variable you change, `let x = ...` otherwise", "`let var` is not a thing", .{});
            }
            const name = try p.expectIdent("a variable name");
            var ty: ?*ast.TypeExpr = null;
            if (p.eat(.colon)) ty = try p.parseValueType();
            if (p.peek() != .eq) {
                return p.fail("E015", span(p.tok()), p.diags.fmtHint("give it a starting value: `{s} {s} = ...`", .{ p.text(t), p.text(name) }), "a variable needs a value when it's declared", .{});
            }
            _ = p.advance();
            const value = try p.parseExpr();
            try p.endStmt("the declaration");
            return p.create(Stmt, .{ .span = span(t).to(value.span), .kind = .{ .let = .{
                .name = p.text(name),
                .name_span = span(name),
                .mutable = t.tag == .kw_var,
                .ty = ty,
                .value = value,
            } } });
        },
        .slash_slash => return p.fail("E032", span(t), "start the comment with `#`", "`//` is not a comment in rite", .{}),
        .kw_if => return p.parseIf(),
        .kw_while => return p.fail("E030", span(t), "write `for cond { ... }`; `for { ... }` repeats until `break`", "rite has no `while`: `for` is the only loop", .{}),
        .kw_for => return p.parseFor(),
        .kw_break => {
            _ = p.advance();
            try p.endStmt("`break`");
            return p.create(Stmt, .{ .span = span(t), .kind = .break_ });
        },
        .kw_continue => {
            _ = p.advance();
            try p.endStmt("`continue`");
            return p.create(Stmt, .{ .span = span(t), .kind = .continue_ });
        },
        .kw_return => {
            _ = p.advance();
            var value: ?*Expr = null;
            if (p.peek() != .newline and p.peek() != .r_brace) value = try p.parseExpr();
            try p.endStmt("`return`");
            return p.create(Stmt, .{ .span = if (value) |v| span(t).to(v.span) else span(t), .kind = .{ .return_ = value } });
        },
        .kw_match => return p.parseMatch(),
        .l_brace => {
            const b = try p.parseBlock();
            return p.create(Stmt, .{ .span = b.span, .kind = .{ .block = b } });
        },
        .kw_fn => return p.fail("E016", span(t), "move the function to the top level; for a short one-line function use a closure `|x| ...` as an argument", "functions can't be declared inside functions", .{}),
        else => {},
    }
    const target = try p.parseExpr();
    const op: ?ast.AssignOp = switch (p.peek()) {
        .eq => .set,
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .percent_eq => .mod,
        .slash_slash_eq => return p.fail("E031", span(p.tok()), "write `a /= b`: on two Ints `/` already gives a whole number", "rite has no `//=`", .{}),
        else => null,
    };
    if (op) |o| {
        _ = p.advance();
        const value = try p.parseExpr();
        try p.endStmt("the assignment");
        return p.create(Stmt, .{ .span = target.span.to(value.span), .kind = .{ .assign = .{ .target = target, .op = o, .value = value } } });
    }
    if (p.peek() == .eq_eq) {} // a comparison as a statement is caught by the checker
    try p.endStmt("the expression");
    return p.create(Stmt, .{ .span = target.span, .kind = .{ .expr = target } });
}

pub fn parseIf(p: *Parser) ParseError!*Stmt {
    // counted on top of its blocks: an `else if` chain nests one `if` inside the last `else`
    try p.enter();
    defer p.depth -= 1;
    const t = p.advance();
    if (p.peek() == .kw_let) {
        _ = p.advance();
        const name = try p.expectIdent("a name for the unwrapped value");
        _ = try p.expect(.eq, "in `if let`");
        const value = try p.header();
        const then = try p.parseBlock();
        const else_ = try p.parseElse();
        return p.create(Stmt, .{ .span = span(t).to(then.span), .kind = .{ .if_let = .{
            .name = p.text(name),
            .name_span = span(name),
            .value = value,
            .then = then,
            .else_ = else_,
        } } });
    }
    if (p.peek() == .l_paren) {
        // allowed, but `if (x) {` is just a parenthesised expression; nothing to do
    }
    const cond = try p.header();
    if (p.peek() == .colon) {
        return p.fail("E017", span(p.tok()), "rite uses braces: `if cond { ... }`", "expected `{{` after the condition, found `:`", .{});
    }
    const then = try p.parseBlock();
    const else_ = try p.parseElse();
    return p.create(Stmt, .{ .span = span(t).to(then.span), .kind = .{ .if_ = .{ .cond = cond, .then = then, .else_ = else_ } } });
}

pub fn parseElse(p: *Parser) ParseError!?ast.Block {
    // `else` may sit on the line after `}`
    const save = p.pos;
    p.skipNewlines();
    if (p.peek() != .kw_else) {
        p.pos = save;
        return null;
    }
    _ = p.advance();
    if (p.peek() == .kw_if) {
        const nested = try p.parseIf();
        const stmts = try p.arena.alloc(*Stmt, 1);
        stmts[0] = nested;
        return .{ .stmts = stmts, .span = nested.span };
    }
    return try p.parseBlock();
}

/// True when the tokens after `for` are loop variables followed by `in`:
/// `x in`, `_ in`, `(a, b) in`. Anything else is a condition.
pub fn forHasNames(p: *Parser) bool {
    if (p.peek() == .ident or p.peek() == .underscore) return p.peekAt(1) == .kw_in or p.peekAt(1) == .comma;
    if (p.peek() != .l_paren) return false;
    var k: u32 = 1;
    while (true) : (k += 2) {
        if (p.peekAt(k) != .ident and p.peekAt(k) != .underscore) return false;
        switch (p.peekAt(k + 1)) {
            .comma => {},
            .r_paren => return p.peekAt(k + 2) == .kw_in,
            else => return false,
        }
    }
}

pub fn parseFor(p: *Parser) ParseError!*Stmt {
    const t = p.advance();
    if (p.peek() == .l_brace or !p.forHasNames()) {
        const cond = if (p.peek() == .l_brace)
            try p.create(Expr, .{ .span = span(t), .kind = .{ .bool_ = true } })
        else
            try p.header();
        const body = try p.parseBlock();
        return p.create(Stmt, .{ .span = span(t).to(body.span), .kind = .{ .for_cond = .{ .cond = cond, .body = body } } });
    }
    var names: std.ArrayList(ast.Param) = .empty;
    if (p.eat(.l_paren)) {
        while (true) {
            // `_` skips the key or the value: `for (_, v) in m`
            const n = if (p.peek() == .underscore) p.advance() else try p.expectIdent("a loop variable");
            try names.append(p.arena, .{ .name = p.text(n), .span = span(n), .ty = null });
            if (!p.eat(.comma)) break;
        }
        _ = try p.expect(.r_paren, "after the loop variables");
    } else {
        const n = if (p.peek() == .underscore) p.advance() else try p.expectIdent("a loop variable");
        try names.append(p.arena, .{ .name = p.text(n), .span = span(n), .ty = null });
        if (p.peek() == .comma) {
            return p.fail("E018", span(p.tok()), "write `for (k, v) in m`", "several loop variables go in parentheses", .{});
        }
    }
    _ = try p.expect(.kw_in, "after the loop variable");
    const first = try p.header();
    if (p.peek() == .dot_dot or p.peek() == .dot_dot_eq) {
        const inclusive = p.advance().tag == .dot_dot_eq;
        const hi = try p.header();
        const body = try p.parseBlock();
        if (names.items.len != 1) return p.fail("E019", span(t), "write `for i in 0..n`; for a list's positions and items, loop over `0..xs.len()` and read `xs[i]`", "a range gives one number per step: use one loop variable", .{});
        return p.create(Stmt, .{ .span = span(t).to(body.span), .kind = .{ .for_range = .{
            .name = names.items[0].name,
            .name_span = names.items[0].span,
            .lo = first,
            .hi = hi,
            .inclusive = inclusive,
            .body = body,
        } } });
    }
    const body = try p.parseBlock();
    return p.create(Stmt, .{ .span = span(t).to(body.span), .kind = .{ .for_each = .{
        .names = try names.toOwnedSlice(p.arena),
        .iter = first,
        .body = body,
    } } });
}

pub fn parseMatch(p: *Parser) ParseError!*Stmt {
    const t = p.advance();
    const subject = try p.header();
    _ = try p.expect(.l_brace, "to open the match");
    var arms: std.ArrayList(ast.Arm) = .empty;
    p.skipNewlines();
    while (p.peek() != .r_brace) {
        const pat = try p.parsePattern();
        _ = try p.expect(.fat_arrow, "after the pattern");
        var body: ast.Block = undefined;
        if (p.peek() == .l_brace) {
            body = try p.parseBlock();
            if (p.peek() != .r_brace) {
                _ = p.eat(.comma);
                _ = try p.expect(.newline, "the match arm");
            }
        } else {
            const st = try p.parseStmt();
            const stmts = try p.arena.alloc(*Stmt, 1);
            stmts[0] = st;
            body = .{ .stmts = stmts, .span = st.span };
        }
        try arms.append(p.arena, .{ .pattern = pat, .body = body });
        p.skipNewlines();
    }
    const close = p.advance();
    if (arms.items.len == 0) return p.fail("E020", span(t), "add arms such as `1 => ...`, and `_ => ...` for every other value", "a match needs at least one arm", .{});
    return p.create(Stmt, .{ .span = span(t).to(span(close)), .kind = .{ .match = .{ .subject = subject, .arms = try arms.toOwnedSlice(p.arena) } } });
}

pub fn parsePattern(p: *Parser) ParseError!ast.Pattern {
    const t = p.tok();
    switch (t.tag) {
        .underscore => {
            _ = p.advance();
            return .{ .span = span(t), .kind = .wildcard };
        },
        .kw_none => {
            _ = p.advance();
            return .{ .span = span(t), .kind = .none_ };
        },
        .int, .minus => {
            const e = try p.parseUnary();
            const v: i64 = switch (e.kind) {
                .int => |v| v,
                .unary => |u| if (u.operand.kind == .int) -u.operand.kind.int else return p.fail("E021", e.span, "write the number itself, e.g. `2 =>`; to compare with a computed value use `if`", "a pattern must be a plain number", .{}),
                else => return p.fail("E021", e.span, "write the number itself, e.g. `2 =>`; to compare with a computed value use `if`", "a pattern must be a plain number", .{}),
            };
            return .{ .span = e.span, .kind = .{ .int = v } };
        },
        .string => {
            const e = try p.parsePrimary();
            if (e.kind.string.len > 1 or (e.kind.string.len == 1 and e.kind.string[0] != .lit)) {
                return p.fail("E021", e.span, "compare with a variable using `if s == other { ... }`", "a pattern string can't interpolate", .{});
            }
            const s = if (e.kind.string.len == 0) "" else e.kind.string[0].lit;
            return .{ .span = e.span, .kind = .{ .string = s } };
        },
        .ident => {
            _ = p.advance();
            var binds: std.ArrayList(ast.Param) = .empty;
            var end = span(t);
            // `Shape.circle(r)`, `ErrorKind.not_found`, `fs.Kind.file`: the type in front is
            // optional (the checker makes sure it is the matched value's type)
            var name_tok = t;
            var qual: ?*ast.TypeExpr = null;
            if (p.peek() == .dot) {
                var parts: [3]Token = .{ t, undefined, undefined };
                var n: usize = 1;
                while (p.peek() == .dot) {
                    _ = p.advance();
                    const part = try p.expectIdent("a variant name after `.`");
                    if (n == parts.len) return p.fail("E021", span(t).to(span(part)), p.diags.fmtHint("write the variant's name alone: `{s} =>`", .{p.text(part)}), "a pattern is a variant, `Type.variant` or `module.Type.variant`", .{});
                    parts[n] = part;
                    n += 1;
                }
                name_tok = parts[n - 1];
                end = span(name_tok);
                qual = try p.create(ast.TypeExpr, if (n == 2)
                    .{ .span = span(t), .kind = .{ .name = p.text(t) } }
                else
                    .{ .span = span(t).to(span(parts[1])), .kind = .{ .qualified = .{ .module = p.text(t), .module_span = span(t), .name = p.text(parts[1]), .name_span = span(parts[1]) } } });
            }
            if (p.eat(.l_paren)) {
                while (p.peek() != .r_paren) {
                    const b = if (p.peek() == .underscore) p.advance() else try p.expectIdent("a name to bind");
                    try binds.append(p.arena, .{ .name = p.text(b), .span = span(b), .ty = null });
                    if (!p.eat(.comma)) break;
                }
                end = span(try p.expect(.r_paren, "after the pattern's names"));
            }
            return .{ .span = span(t).to(end), .kind = .{ .variant = .{ .name = p.text(name_tok), .binds = try binds.toOwnedSlice(p.arena), .qual = qual } } };
        },
        else => return p.fail("E021", span(t), "patterns are a variant like `circle(r)`, `some(v)`, `none`, a number, a string, or `_`", "expected a pattern, found {s}", .{describe(t.tag)}),
    }
}

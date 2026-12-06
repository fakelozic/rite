//! Declarations: `const`, `fn`, `struct`, `enum`, and types.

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

pub fn parseDecl(p: *Parser) ParseError!ast.Decl {
    const t = p.tok();
    switch (t.tag) {
        .kw_fn => return .{ .func = try p.parseFn(false) },
        .kw_struct => return .{ .struct_ = try p.parseStruct() },
        .kw_enum => return .{ .enum_ = try p.parseEnum() },
        .kw_const => return p.parseConst(),
        .kw_pub => {
            _ = p.advance();
            const n = p.tok();
            switch (n.tag) {
                .kw_fn => {
                    const f = try p.parseFn(false);
                    f.public = true;
                    f.decl_span = span(t).to(f.decl_span);
                    return .{ .func = f };
                },
                .kw_struct => {
                    const sd = try p.parseStruct();
                    sd.public = true;
                    sd.decl_span = span(t).to(sd.decl_span);
                    return .{ .struct_ = sd };
                },
                .kw_enum => {
                    const ed = try p.parseEnum();
                    ed.public = true;
                    ed.decl_span = span(t).to(ed.decl_span);
                    return .{ .enum_ = ed };
                },
                .kw_const => {
                    var d = try p.parseConst();
                    d.const_.public = true;
                    d.const_.decl_span = span(t).to(d.const_.decl_span);
                    return d;
                },
                .kw_use => return p.fail("E034", span(t), "remove `pub`; a file that needs this module `use`s it itself", "a `use` line can't be `pub`", .{}),
                else => return p.fail("E034", span(t), "put `pub` right before `fn`, `struct`, `enum` or `const`, or remove it", "`pub` must be followed by `fn`, `struct`, `enum` or `const`, not {s}", .{describe(n.tag)}),
            }
        },
        .kw_use => {
            _ = p.advance();
            if (p.peek() == .string) {
                // `use "./util.rite"` or `use "./util.rite" as name`: the loader checks the path
                const pt = p.advance();
                const raw = p.text(pt);
                var u: ast.Use = .{ .span = span(t), .path = raw[1 .. raw.len - 1], .path_span = span(pt) };
                if (p.peek() == .ident and std.mem.eql(u8, p.text(p.tok()), "as")) {
                    _ = p.advance();
                    const n = try p.expectIdent("the module's name after `as`");
                    u.alias = p.text(n);
                    u.alias_span = span(n);
                }
                _ = try p.expect(.newline, "the `use` line");
                return .{ .use = u };
            }
            var names: std.ArrayList([]const u8) = .empty;
            var spans: std.ArrayList(Span) = .empty;
            while (true) {
                const n = try p.expectIdent("a module name");
                try names.append(p.arena, p.text(n));
                try spans.append(p.arena, span(n));
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.newline, "the `use` line");
            return .{ .use = .{ .names = try names.toOwnedSlice(p.arena), .name_spans = try spans.toOwnedSlice(p.arena), .span = span(t) } };
        },
        .kw_allow => {
            _ = p.advance();
            const kind = try p.expectIdent("read, write, run or net");
            const k = p.text(kind);
            if (!(std.mem.eql(u8, k, "read") or std.mem.eql(u8, k, "write") or std.mem.eql(u8, k, "run") or std.mem.eql(u8, k, "net"))) {
                return p.fail("E004", span(kind), "use `allow read`, `allow write`, `allow run` or `allow net`", "unknown permission `{s}`", .{k});
            }
            const target = try p.expect(.string, "after the permission");
            _ = try p.expect(.newline, "the `allow` line");
            const raw = p.text(target);
            return .{ .allow = .{ .kind = k, .target = raw[1 .. raw.len - 1], .span = span(t).to(span(target)) } };
        },
        .kw_let, .kw_var => return p.fail("E005", span(t), "use `const NAME = value` at the top level, or move this into a function", "`{s}` is only allowed inside functions", .{p.text(t)}),
        else => return p.fail("E006", span(t), "the top level holds `fn`, `struct`, `enum`, `const`, `use` and `allow`; statements go inside `fn main()`", "expected a declaration, found {s}", .{describe(t.tag)}),
    }
}

pub fn parseConst(p: *Parser) ParseError!ast.Decl {
    const t = p.advance();
    const name = try p.expectIdent("a constant name");
    if (p.peek() == .colon) {
        return p.fail("E003", span(p.tok()), "write `const NAME = value`; the type comes from the value", "constants don't take a type annotation", .{});
    }
    _ = try p.expect(.eq, "after the constant's name");
    const value = try p.parseExpr();
    _ = try p.expect(.newline, "the constant");
    return .{ .const_ = .{ .name = p.text(name), .span = span(name), .decl_span = span(t).to(value.span), .value = value } };
}

/// The type of a value (a parameter, variable, field, type argument): `T!` isn't one, since
/// only a function's result can be an error.
pub fn parseValueType(p: *Parser) ParseError!*ast.TypeExpr {
    const ty = try p.parseType();
    if (p.peek() == .bang) {
        const b = p.advance();
        return p.fail("E035", span(b), "handle the error where it happens: `f()?` passes it up, `f() ?? x` gives a default, `match f() { ok(v) => ... err(e) => ... }` looks at it", "only a function's result can be an error (`-> T!`); a value can't hold one", .{});
    }
    return ty;
}

pub fn parseType(p: *Parser) ParseError!*ast.TypeExpr {
    try p.enter();
    defer p.depth -= 1;
    const name_tok = try p.expectIdent("a type");
    var te = try p.create(ast.TypeExpr, .{ .span = span(name_tok), .kind = .{ .name = p.text(name_tok) } });
    if (p.peek() == .dot and p.peekAt(1) == .ident) {
        // `util.Point`: a type from another file
        _ = p.advance();
        const tn = p.advance();
        te.* = .{ .span = span(name_tok).to(span(tn)), .kind = .{ .qualified = .{
            .module = p.text(name_tok),
            .module_span = span(name_tok),
            .name = p.text(tn),
            .name_span = span(tn),
        } } };
    } else if (p.peek() == .l_bracket) {
        _ = p.advance();
        var args: std.ArrayList(*ast.TypeExpr) = .empty;
        while (true) {
            try args.append(p.arena, try p.parseValueType());
            if (!p.eat(.comma)) break;
        }
        const close = try p.expect(.r_bracket, "to close the type's parameters");
        te = try p.create(ast.TypeExpr, .{
            .span = span(name_tok).to(span(close)),
            .kind = .{ .generic = .{ .name = p.text(name_tok), .args = try args.toOwnedSlice(p.arena) } },
        });
    } else if (p.peek() == .lt) {
        return p.fail("E007", span(p.tok()), p.diags.fmtHint("write `{s}[...]`", .{p.text(name_tok)}), "type parameters use square brackets", .{});
    }
    if (p.peek() == .question_question) {
        return p.fail("E008", span(p.tok()), "use a single `?`", "an optional can't be optional again", .{});
    }
    while (p.peek() == .question) {
        const q = p.advance();
        if (te.kind == .optional) {
            return p.fail("E008", span(q), "use a single `?`", "an optional can't be optional again", .{});
        }
        te = try p.create(ast.TypeExpr, .{ .span = te.span.to(span(q)), .kind = .{ .optional = te } });
    }
    return te;
}

pub fn parseFn(p: *Parser, in_struct: bool) ParseError!*ast.FnDecl {
    const kw = try p.expect(.kw_fn, "");
    const name = try p.expectIdent("a function name");
    _ = try p.expect(.l_paren, "after the function's name");
    var params: std.ArrayList(ast.Param) = .empty;
    var has_self = false;
    var self_mutable = false;
    if (p.peek() == .kw_var and p.peekAt(1) == .kw_self) {
        _ = p.advance();
        self_mutable = true;
    }
    if (p.peek() == .kw_self) {
        const s = p.advance();
        if (!in_struct) return p.fail("E009", span(s), "declare the function inside the struct, or remove `self`", "`self` only exists in methods", .{});
        has_self = true;
        if (p.peek() != .r_paren) _ = try p.expect(.comma, "after `self`");
    }
    while (p.peek() != .r_paren) {
        const pn = try p.expectIdent("a parameter name");
        if (p.peek() != .colon) {
            return p.fail("E010", span(pn), p.diags.fmtHint("write `{s}: Int` (or whatever type it is)", .{p.text(pn)}), "parameter `{s}` needs a type", .{p.text(pn)});
        }
        _ = p.advance();
        const ty = try p.parseValueType();
        try params.append(p.arena, .{ .name = p.text(pn), .span = span(pn), .ty = ty });
        if (!p.eat(.comma)) break;
    }
    _ = try p.expect(.r_paren, "to close the parameter list");
    var ret: ?*ast.TypeExpr = null;
    var fallible = false;
    if (p.eat(.arrow)) {
        ret = try p.parseType();
        if (p.eat(.bang)) fallible = true;
    } else if (p.eat(.bang)) {
        fallible = true;
    } else if (p.peek() == .colon) {
        return p.fail("E011", span(p.tok()), "write `-> Type`", "the return type comes after `->`", .{});
    }
    const body_at = p.tok();
    const body = p.parseBlock() catch |e| {
        if (e == error.Syntax and p.recover) p.sig_fn = try p.create(ast.FnDecl, .{
            .name = p.text(name),
            .span = span(name),
            .decl_span = span(kw).to(span(body_at)),
            .params = try params.toOwnedSlice(p.arena),
            .has_self = has_self,
            .self_mutable = self_mutable,
            .ret = ret,
            .fallible = fallible,
            .body = .{ .stmts = &.{}, .span = span(body_at) },
            .broken = true,
        });
        return e;
    };
    return p.create(ast.FnDecl, .{
        .name = p.text(name),
        .span = span(name),
        .decl_span = span(kw).to(body.span),
        .params = try params.toOwnedSlice(p.arena),
        .has_self = has_self,
        .self_mutable = self_mutable,
        .ret = ret,
        .fallible = fallible,
        .body = body,
    });
}

pub fn parseStruct(p: *Parser) ParseError!*ast.StructDecl {
    const kw = p.advance();
    const name = try p.expectIdent("a struct name");
    _ = try p.expect(.l_brace, "to open the struct");
    var fields: std.ArrayList(ast.Field) = .empty;
    var methods: std.ArrayList(*ast.FnDecl) = .empty;
    p.skipNewlines();
    while (p.peek() != .r_brace) {
        if (p.peek() == .kw_pub) {
            return p.fail("E034", span(p.tok()), p.diags.fmtHint("remove this `pub`; to show the struct to other files, write `pub struct {s}`", .{p.text(name)}), "the fields and methods of a `pub struct` are all visible, so they don't take `pub`", .{});
        }
        if (p.peek() == .kw_fn) {
            try methods.append(p.arena, try p.parseFn(true));
        } else {
            const fname = try p.expectIdent("a field name");
            _ = try p.expect(.colon, "after the field's name");
            const ty = try p.parseValueType();
            try fields.append(p.arena, .{ .name = p.text(fname), .span = span(fname), .decl_span = span(fname).to(ty.span), .ty = ty });
            _ = p.eat(.comma);
        }
        p.skipNewlines();
    }
    const close = p.advance();
    return p.create(ast.StructDecl, .{
        .name = p.text(name),
        .span = span(name),
        .decl_span = span(kw).to(span(close)),
        .fields = try fields.toOwnedSlice(p.arena),
        .methods = try methods.toOwnedSlice(p.arena),
    });
}

pub fn parseEnum(p: *Parser) ParseError!*ast.EnumDecl {
    const kw = p.advance();
    const name = try p.expectIdent("an enum name");
    _ = try p.expect(.l_brace, "to open the enum");
    var variants: std.ArrayList(ast.Variant) = .empty;
    p.skipNewlines();
    while (p.peek() != .r_brace) {
        const vname = try p.expectIdent("a variant name");
        var fields: std.ArrayList(ast.Field) = .empty;
        var vend = span(vname);
        if (p.eat(.l_paren)) {
            while (p.peek() != .r_paren) {
                const fname = try p.expectIdent("a field name");
                _ = try p.expect(.colon, "after the field's name");
                const ty = try p.parseValueType();
                try fields.append(p.arena, .{ .name = p.text(fname), .span = span(fname), .decl_span = span(fname).to(ty.span), .ty = ty });
                if (!p.eat(.comma)) break;
            }
            vend = span(try p.expect(.r_paren, "to close the variant's fields"));
        }
        try variants.append(p.arena, .{ .name = p.text(vname), .span = span(vname), .decl_span = span(vname).to(vend), .fields = try fields.toOwnedSlice(p.arena) });
        _ = p.eat(.comma);
        p.skipNewlines();
    }
    const close = p.advance();
    if (variants.items.len == 0) return p.fail("E012", span(name), "add at least one variant", "enum `{s}` has no variants", .{p.text(name)});
    return p.create(ast.EnumDecl, .{ .name = p.text(name), .span = span(name), .decl_span = span(kw).to(span(close)), .variants = try variants.toOwnedSlice(p.arena) });
}

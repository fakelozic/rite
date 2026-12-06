//! Recursive-descent parser with precedence climbing for expressions. Stops at the first syntax
//! error (the checker, by contrast, reports every problem it finds).
//!
//! `parseRecover` is the editor's entry: on a syntax error it skips to the next top-level
//! declaration and goes on, so the declarations that did parse can still be checked. It still
//! reports only the first error (one mistake, one error), and that error is always the one
//! `parse` would report for the same text.

const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");

const Tag = lexer.Tag;
const Token = lexer.Token;
const Span = ast.Span;
const Expr = ast.Expr;
const Stmt = ast.Stmt;

pub const ParseError = error{ Syntax, OutOfMemory };

/// How deep expressions, blocks and types may nest (E033). Every step that makes the tree one
/// level deeper counts: a `(`, a block, an `if`, a type parameter, and each operator, call, `.`,
/// index or `?` in a chain like `a + b + c`. The checker and interpreter walk the tree
/// recursively, so this keeps them, and the parser itself, far from the end of the stack on any
/// input (an editor checks whatever text is in the buffer).
pub const max_nesting = 256;

pub const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    tokens: []const Token,
    pos: u32 = 0,
    diags: *diag.List,
    /// `Name {` is a struct literal except in `if`/`while`/`for`/`match` headers, where `{` opens the body.
    no_struct_lit: bool = false,
    /// current nesting (see `max_nesting`)
    depth: u32 = 0,
    /// editor mode (`parseRecover`): a declaration that fails becomes a stub and parsing goes on
    recover: bool = false,
    /// set after the first error in editor mode: later failures add no diagnostics
    silent: bool = false,
    /// editor mode: a function whose signature parsed but whose body didn't (kept as its stub)
    sig_fn: ?*ast.FnDecl = null,

    // ---------- token helpers ----------

    fn peek(p: *Parser) Tag {
        return p.tokens[p.pos].tag;
    }

    fn peekAt(p: *Parser, k: u32) Tag {
        const i = @min(p.pos + k, @as(u32, @intCast(p.tokens.len - 1)));
        return p.tokens[i].tag;
    }

    fn tok(p: *Parser) Token {
        return p.tokens[p.pos];
    }

    fn text(p: *Parser, t: Token) []const u8 {
        return p.src[t.start..t.end];
    }

    fn span(t: Token) Span {
        return .{ .start = t.start, .end = t.end };
    }

    fn advance(p: *Parser) Token {
        const t = p.tokens[p.pos];
        if (t.tag != .eof) p.pos += 1;
        return t;
    }

    fn eat(p: *Parser, tag: Tag) bool {
        if (p.peek() == tag) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    fn skipNewlines(p: *Parser) void {
        while (p.peek() == .newline) _ = p.advance();
    }

    fn describe(tag: Tag) []const u8 {
        return switch (tag) {
            .ident => "a name",
            .int, .float => "a number",
            .string => "a string",
            .newline => "the end of the line",
            .eof => "the end of the file",
            .l_paren => "`(`",
            .r_paren => "`)`",
            .l_bracket => "`[`",
            .r_bracket => "`]`",
            .l_brace => "`{`",
            .r_brace => "`}`",
            .comma => "`,`",
            .colon => "`:`",
            .eq => "`=`",
            .fat_arrow => "`=>`",
            .arrow => "`->`",
            .kw_in => "`in`",
            .pipe => "`|`",
            else => @tagName(tag),
        };
    }

    fn fail(p: *Parser, code: []const u8, s: Span, hint: ?[]const u8, comptime fmt: []const u8, args: anytype) ParseError {
        if (!p.silent) p.diags.addHint(code, s, hint, fmt, args);
        return error.Syntax;
    }

    /// Go one level deeper (see `max_nesting`); pair every successful call with `p.depth -= 1`.
    fn enter(p: *Parser) ParseError!void {
        if (p.depth >= max_nesting) {
            return p.fail("E033", span(p.tok()), "split it up: put the inner part in a `let` or its own function (a long `else if` chain reads better as a `match`)", "this is nested too deeply (more than {d} levels)", .{max_nesting});
        }
        p.depth += 1;
    }

    fn expect(p: *Parser, tag: Tag, what: []const u8) ParseError!Token {
        if (p.peek() == tag) return p.advance();
        const t = p.tok();
        if (tag == .newline and t.tag != .newline) {
            return p.fail("E001", span(t), "put each statement on its own line", "expected the end of the statement after {s}, found {s}", .{ what, describe(t.tag) });
        }
        return p.fail("E001", span(t), p.diags.fmtHint("add {s} {s}", .{ describe(tag), what }), "expected {s} {s}, found {s}", .{ describe(tag), what, describe(t.tag) });
    }

    fn expectIdent(p: *Parser, what: []const u8) ParseError!Token {
        if (p.peek() == .ident) return p.advance();
        const t = p.tok();
        if (keywordText(t.tag)) |kw| {
            return p.fail("E002", span(t), "choose another name", "`{s}` is a keyword and can't be used as {s}", .{ kw, what });
        }
        return p.fail("E001", span(t), p.diags.fmtHint("write {s} here", .{what}), "expected {s}, found {s}", .{ what, describe(t.tag) });
    }

    fn keywordText(tag: Tag) ?[]const u8 {
        const name = @tagName(tag);
        if (std.mem.startsWith(u8, name, "kw_")) return name[3..];
        return null;
    }

    fn create(p: *Parser, comptime T: type, v: T) ParseError!*T {
        const ptr = try p.arena.create(T);
        ptr.* = v;
        return ptr;
    }

    fn newExpr(p: *Parser, s: Span, kind: Expr.Kind) ParseError!*Expr {
        return p.create(Expr, .{ .span = s, .kind = kind });
    }

    // ---------- program ----------

    pub fn parseProgram(p: *Parser) ParseError!ast.Program {
        var decls: std.ArrayList(ast.Decl) = .empty;
        p.skipNewlines();
        while (p.peek() != .eof) {
            if (!p.recover) {
                try decls.append(p.arena, try p.parseDecl());
                p.skipNewlines();
                continue;
            }
            const start = p.pos;
            p.sig_fn = null;
            p.depth = 0;
            p.no_struct_lit = false;
            const d = p.parseDecl() catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Syntax => blk: {
                    p.silent = true;
                    p.pos = p.syncPoint(start);
                    break :blk try p.stub(start);
                },
            };
            try decls.append(p.arena, d);
            p.skipNewlines();
        }
        return .{ .decls = try decls.toOwnedSlice(p.arena) };
    }

    /// Editor mode: where to go on after a declaration starting at token `start` failed: the next
    /// `fn`, `struct`, `enum`, `const`, `use`, `allow` or `pub` at the very start of a line
    /// (top-level code isn't indented, methods are), or the end of the file.
    fn syncPoint(p: *Parser, start: u32) u32 {
        const last: u32 = @intCast(p.tokens.len - 1); // eof
        var i = start + 1;
        while (i < last) : (i += 1) {
            const t = p.tokens[i];
            switch (t.tag) {
                .kw_fn, .kw_struct, .kw_enum, .kw_const, .kw_use, .kw_allow, .kw_pub => {
                    if (t.start == 0 or p.src[t.start - 1] == '\n') return i;
                },
                else => {},
            }
        }
        return last;
    }

    /// Editor mode: the stub for the declaration from token `start` up to `p.pos` (the sync point).
    /// A function whose signature parsed keeps it (with an empty body); anything else keeps only
    /// its name, when the name was read.
    fn stub(p: *Parser, start: u32) ParseError!ast.Decl {
        const first = p.tokens[start];
        var end = p.pos;
        while (end > start + 1 and p.tokens[end - 1].tag == .newline) end -= 1;
        const decl_span = span(first).to(span(p.tokens[end - 1]));
        // `pub fn ...`: the keyword after `pub` says what it is
        const last: u32 = @intCast(p.tokens.len - 1);
        const public = first.tag == .kw_pub;
        const kind_tok = if (public) p.tokens[@min(start + 1, last)] else first;
        if (kind_tok.tag == .kw_fn) if (p.sig_fn) |f| {
            f.decl_span = decl_span;
            f.public = public;
            return .{ .func = f };
        };
        const name_tok = p.tokens[@min(start + @as(u32, if (public) 2 else 1), last)];
        const named = name_tok.tag == .ident and switch (kind_tok.tag) {
            .kw_fn, .kw_struct, .kw_enum, .kw_const, .kw_let, .kw_var => true,
            else => false,
        };
        return .{ .broken = .{
            .kind = switch (kind_tok.tag) {
                .kw_fn => .func,
                .kw_struct => .struct_,
                .kw_enum => .enum_,
                .kw_const, .kw_let, .kw_var => .const_,
                else => .other,
            },
            .name = if (named) p.text(name_tok) else null,
            .span = if (named) span(name_tok) else span(first),
            .decl_span = decl_span,
        } };
    }

    fn parseDecl(p: *Parser) ParseError!ast.Decl {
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

    fn parseConst(p: *Parser) ParseError!ast.Decl {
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
    fn parseValueType(p: *Parser) ParseError!*ast.TypeExpr {
        const ty = try p.parseType();
        if (p.peek() == .bang) {
            const b = p.advance();
            return p.fail("E035", span(b), "handle the error where it happens: `f()?` passes it up, `f() ?? x` gives a default, `match f() { ok(v) => ... err(e) => ... }` looks at it", "only a function's result can be an error (`-> T!`); a value can't hold one", .{});
        }
        return ty;
    }

    fn parseType(p: *Parser) ParseError!*ast.TypeExpr {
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

    fn parseFn(p: *Parser, in_struct: bool) ParseError!*ast.FnDecl {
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

    fn parseStruct(p: *Parser) ParseError!*ast.StructDecl {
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

    fn parseEnum(p: *Parser) ParseError!*ast.EnumDecl {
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

    // ---------- statements ----------

    fn parseBlock(p: *Parser) ParseError!ast.Block {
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
    fn endStmt(p: *Parser, what: []const u8) ParseError!void {
        if (p.peek() == .r_brace) return;
        _ = try p.expect(.newline, what);
    }

    fn header(p: *Parser) ParseError!*Expr {
        const saved = p.no_struct_lit;
        p.no_struct_lit = true;
        defer p.no_struct_lit = saved;
        return p.parseExpr();
    }

    fn parseStmt(p: *Parser) ParseError!*Stmt {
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

    fn parseIf(p: *Parser) ParseError!*Stmt {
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

    fn parseElse(p: *Parser) ParseError!?ast.Block {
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
    fn forHasNames(p: *Parser) bool {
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

    fn parseFor(p: *Parser) ParseError!*Stmt {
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

    fn parseMatch(p: *Parser) ParseError!*Stmt {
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

    fn parsePattern(p: *Parser) ParseError!ast.Pattern {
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

    // ---------- expressions ----------

    pub fn parseExpr(p: *Parser) ParseError!*Expr {
        try p.enter();
        defer p.depth -= 1;
        return p.parseDefault();
    }

    fn parseDefault(p: *Parser) ParseError!*Expr {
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

    fn parseOr(p: *Parser) ParseError!*Expr {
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

    fn parseAnd(p: *Parser) ParseError!*Expr {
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

    fn parseNot(p: *Parser) ParseError!*Expr {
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

    fn parseCompare(p: *Parser) ParseError!*Expr {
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

    fn parseAdd(p: *Parser) ParseError!*Expr {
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

    fn parseMul(p: *Parser) ParseError!*Expr {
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

    fn parseUnary(p: *Parser) ParseError!*Expr {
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

    fn parsePostfix(p: *Parser) ParseError!*Expr {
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
                    _ = p.advance();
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

    fn parsePrimary(p: *Parser) ParseError!*Expr {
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

    fn parseStructLit(p: *Parser, module: ?Token, name: Token) ParseError!*Expr {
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
    fn parseString(p: *Parser, t: Token) ParseError!*Expr {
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
    fn parseSub(p: *Parser, start: u32, end: u32) ParseError!*Expr {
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
};

/// A token that continues the expression before it as a call, index, field or `?`.
fn isPostfixTag(tag: Tag) bool {
    return switch (tag) {
        .l_paren, .l_bracket, .dot, .question => true,
        else => false,
    };
}

pub fn parse(arena: std.mem.Allocator, src: []const u8, diags: *diag.List) ParseError!ast.Program {
    const r = try lexer.tokenize(arena, src);
    if (r.err) |e| {
        diags.addHint("E000", .{ .start = e.pos, .end = e.pos + 1 }, e.fix, "{s}", .{e.message});
        return error.Syntax;
    }
    var p: Parser = .{ .arena = arena, .src = src, .tokens = r.tokens, .diags = diags };
    return p.parseProgram();
}

/// The editor's parse: never fails on bad input. Gives every declaration that parsed, plus a stub
/// (`ast.Decl.broken`, or a `FnDecl` with `broken = true` when the signature parsed) for each one
/// that didn't. At most one diagnostic is added, and it is exactly what `parse` would report.
///
/// Lexer errors: the lexer stops at a bad character (or an unclosed string). Its error is the one
/// reported, as in `parse`; the parser then sees the tokens before it, an `invalid` token where it
/// stopped (so the declaration around it breaks there instead of running into the next one), and
/// the tokens from the next line that starts a top-level declaration, lexed again from there.
pub fn parseRecover(arena: std.mem.Allocator, src: []const u8, diags: *diag.List) error{OutOfMemory}!ast.Program {
    var toks: std.ArrayList(Token) = .empty;
    var lex_failed = false;
    var off: u32 = 0;
    while (true) {
        const r = try lexer.tokenizeOpts(arena, src[off..], .{ .editor = true });
        for (r.tokens[0 .. r.tokens.len - 1]) |t| {
            try toks.append(arena, .{ .tag = t.tag, .start = t.start + off, .end = t.end + off });
        }
        const e = r.err orelse break;
        const at = off + e.pos;
        if (!lex_failed) diags.addHint("E000", .{ .start = at, .end = at + 1 }, e.fix, "{s}", .{e.message});
        lex_failed = true;
        try toks.append(arena, .{ .tag = .invalid, .start = at, .end = @min(at + 1, @as(u32, @intCast(src.len))) });
        off = nextDeclLine(src, at) orelse break;
    }
    const n: u32 = @intCast(src.len);
    try toks.append(arena, .{ .tag = .eof, .start = n, .end = n });
    var p: Parser = .{ .arena = arena, .src = src, .tokens = toks.items, .diags = diags, .recover = true, .silent = lex_failed };
    return p.parseProgram() catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => unreachable, // editor mode turns every syntax error into a stub
    };
}

/// The start of the first line after `pos` that begins with a top-level keyword, if any.
fn nextDeclLine(src: []const u8, pos: u32) ?u32 {
    const starts = [_][]const u8{ "fn", "struct", "enum", "const", "use", "allow", "pub" };
    var i: usize = pos;
    while (std.mem.findScalarPos(u8, src, i, '\n')) |nl| {
        i = nl + 1;
        for (starts) |kw| {
            if (std.mem.startsWith(u8, src[i..], kw) and (i + kw.len == src.len or !isIdentByte(src[i + kw.len]))) return @intCast(i);
        }
    }
    return null;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// ---------- tests ----------

fn parseOk(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diags: diag.List = .{ .gpa = arena_state.allocator() };
    _ = parse(arena_state.allocator(), src, &diags) catch |e| {
        for (diags.items.items) |d| std.debug.print("{s}: {s}\n", .{ d.code, d.message });
        return e;
    };
}

fn parseErr(src: []const u8, code: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diags: diag.List = .{ .gpa = arena_state.allocator() };
    if (parse(arena_state.allocator(), src, &diags)) |_| {
        return error.TestExpectedError;
    } else |_| {
        try std.testing.expectEqualStrings(code, diags.items.items[0].code);
    }
}

test "parses the spec's examples" {
    try parseOk(
        \\const LIMIT = 200
        \\struct Point {
        \\    x: Int
        \\    y: Int
        \\    fn dist2(self) -> Int { return self.x * self.x + self.y * self.y }
        \\}
        \\enum Shape {
        \\    circle(r: Float)
        \\    rect(w: Float, h: Float)
        \\    empty
        \\}
        \\fn area(s: Shape) -> Float {
        \\    match s {
        \\        circle(r) => return 3.14159 * r * r
        \\        rect(w, h) => return w * h
        \\        empty => return 0.0
        \\    }
        \\}
        \\fn parse_port(s: Str) -> Int! {
        \\    let n = s.to_int() ?? fail("not a number: {s}")
        \\    if n < 1 or n > 65535 { fail("out of range: {n}") }
        \\    return n
        \\}
        \\fn main()! {
        \\    var total: Int = 0
        \\    let p = Point { x: 3, y: 4 }
        \\    for i in 0..10 { total += i }
        \\    let m: Map[Str, List[Int]] = {
        \\        "a": [1, 2],
        \\        "b": []
        \\    }
        \\    for (k, v) in m { print("{k}={v.len()}") }
        \\    if let v = m.get("a") { print(v) } else { print("none") }
        \\    let port = parse_port("80")?
        \\    let xs = [3, 1, 2]
        \\    xs.sort_by(|a, b| a < b)
        \\    print("{p.dist2()} {xs[0..2]} {{literal}}")
        \\}
    );
}

test "syntax errors have codes" {
    try parseErr("fn main() { let x = 1; }", "E000");
    try parseErr("fn main() { let x }", "E015");
    try parseErr("fn f(x) {}", "E010");
    try parseErr("fn main() { if x: { } }", "E017");
    try parseErr("fn main() { let y = None }", "E026");
    try parseErr("fn main() { let y = (1, 2) }", "E027");
    try parseErr("fn main() { if 1 < 2 < 3 { } }", "E023");
    try parseErr("let x = 1", "E005");
    try parseErr("print(1)", "E006");
    try parseErr("fn main() { f(x = 1) }", "E024");
    try parseErr("fn main() { let s = \"a {\" }", "E000");
    try parseErr("fn main() { let s = \"a }\" }", "E029");
    try parseErr("fn main() { let s = \"a {}\" }", "E029");
}

test "declarations keep their name span and their full span" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\const LIMIT = 2 + 3
        \\struct Point {
        \\    x: Int
        \\    tags: List[Str]?
        \\    fn sum(var self, d: Int) -> Int! {
        \\        return self.x + d
        \\    }
        \\}
        \\enum Shape {
        \\    circle(r: Float)
        \\    empty
        \\}
        \\fn main() {
        \\}
        \\
    ;
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parse(arena, src, &diags);
    const t = std.testing;
    const cut = struct {
        fn f(s: []const u8, sp: Span) []const u8 {
            return s[sp.start..sp.end];
        }
    }.f;
    const k = prog.decls[0].const_;
    try t.expectEqualStrings("LIMIT", cut(src, k.span));
    try t.expectEqualStrings("const LIMIT = 2 + 3", cut(src, k.decl_span));
    const st = prog.decls[1].struct_;
    try t.expectEqualStrings("Point", cut(src, st.span));
    try t.expect(std.mem.startsWith(u8, cut(src, st.decl_span), "struct Point {"));
    try t.expect(std.mem.endsWith(u8, cut(src, st.decl_span), "    }\n}"));
    try t.expectEqualStrings("tags", cut(src, st.fields[1].span));
    try t.expectEqualStrings("tags: List[Str]?", cut(src, st.fields[1].decl_span));
    const m = st.methods[0];
    try t.expectEqualStrings("sum", cut(src, m.span));
    try t.expect(std.mem.startsWith(u8, cut(src, m.decl_span), "fn sum(var self"));
    try t.expect(std.mem.endsWith(u8, cut(src, m.decl_span), "return self.x + d\n    }"));
    const en = prog.decls[2].enum_;
    try t.expectEqualStrings("Shape", cut(src, en.span));
    try t.expectEqualStrings("enum Shape {\n    circle(r: Float)\n    empty\n}", cut(src, en.decl_span));
    try t.expectEqualStrings("circle(r: Float)", cut(src, en.variants[0].decl_span));
    try t.expectEqualStrings("r: Float", cut(src, en.variants[0].fields[0].decl_span));
    try t.expectEqualStrings("empty", cut(src, en.variants[1].decl_span));
    const f = prog.decls[3].func;
    try t.expectEqualStrings("main", cut(src, f.span));
    try t.expectEqualStrings("fn main() {\n}", cut(src, f.decl_span));
}

test "struct literals inside list and map literals in headers; `_` in map loops" {
    try parseOk("fn main() {\n    for x in [C { n: 1 }] {\n    }\n    if {\"a\": C { n: 1 }}.len() > 0 {\n    }\n}\n");
    try parseOk("fn main() {\n    for (_, v) in m {\n    }\n    for (k, _) in m {\n    }\n}\n");
    // a bare struct literal in a header is still the body's `{`
    try parseErr("fn main() {\n    if c == C { n: 1 } {\n    }\n}\n", "E001");
}

test "i64's minimum can be written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parse(arena, "const A = -9223372036854775808\nconst B = -0x8000_0000_0000_0000\n", &diags);
    try std.testing.expectEqual(std.math.minInt(i64), prog.decls[0].const_.value.kind.int);
    try std.testing.expectEqual(std.math.minInt(i64), prog.decls[1].const_.value.kind.int);
    try parseOk("fn main() {\n    match n {\n        -9223372036854775808 => print(1)\n        _ => print(2)\n    }\n}\n");
    try parseErr("const A = 9223372036854775808\n", "E025");
    try parseErr("const A = --9223372036854775808\n", "E025");
    try parseErr("const A = -9223372036854775809\n", "E025");
}

/// `parseRecover` must give exactly the diagnostic `parse` gives (or none when `parse` succeeds).
fn expectSameFirstError(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d1: diag.List = .{ .gpa = arena };
    var d2: diag.List = .{ .gpa = arena };
    const ok = if (parse(arena, src, &d1)) |_| true else |_| false;
    _ = try parseRecover(arena, src, &d2);
    try std.testing.expectEqual(d1.items.items.len, d2.items.items.len);
    try std.testing.expectEqual(ok, d2.items.items.len == 0);
    if (!ok) {
        const a = d1.items.items[0];
        const b = d2.items.items[0];
        try std.testing.expectEqualStrings(a.code, b.code);
        try std.testing.expectEqualStrings(a.message, b.message);
        try std.testing.expectEqual(a.span, b.span);
    }
}

test "parseRecover: skips a broken declaration and keeps the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\let top = 1
        \\fn a(n: Int) -> Int {
        \\    let x = (n +
        \\}
        \\fn b() -> Int {
        \\    return 1
        \\}
        \\struct P {
        \\    x: Int
        \\    y Int
        \\    fn m(self) {
        \\    }
        \\}
        \\fn main() {
        \\    print(b())
        \\}
        \\
    ;
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parseRecover(arena, src, &diags);
    const t = std.testing;
    try t.expectEqual(@as(usize, 1), diags.items.items.len);
    try t.expectEqual(@as(usize, 5), prog.decls.len);
    // `let` at the top level is an error (E005, the one reported) but keeps its name
    try t.expectEqualStrings("E005", diags.items.items[0].code);
    try t.expectEqualStrings("top", prog.decls[0].broken.name.?);
    // the signature parsed, so `a` keeps it, with an empty body
    const a = prog.decls[1].func;
    try t.expect(a.broken);
    try t.expectEqualStrings("a", a.name);
    try t.expectEqual(@as(usize, 1), a.params.len);
    try t.expectEqual(@as(usize, 0), a.body.stmts.len);
    try t.expectEqualStrings("fn a(n: Int) -> Int {\n    let x = (n +\n}", src[a.decl_span.start..a.decl_span.end]);
    try t.expectEqualStrings("b", prog.decls[2].func.name);
    try t.expect(!prog.decls[2].func.broken);
    // a struct keeps only its name; the method inside it is not a sync point (it's indented)
    const p = prog.decls[3].broken;
    try t.expectEqual(.struct_, p.kind);
    try t.expectEqualStrings("P", p.name.?);
    try t.expectEqualStrings("P", src[p.span.start..p.span.end]);
    try t.expect(std.mem.endsWith(u8, src[p.decl_span.start..p.decl_span.end], "    }\n}"));
    try t.expectEqualStrings("main", prog.decls[4].func.name);
    // the first error is the one `parse` reports
    try expectSameFirstError(src);
}

test "parseRecover: the first error is always the one `parse` reports" {
    const cases = [_][]const u8{
        "fn main() {\n    print(1)\n}\n",
        "",
        "fn",
        "fn main(",
        "fn main() {\n    let x =\n}\nfn f() {\n    let = 2\n}\n",
        "struct S {\n    x Int\n}\nfn main() {\n    let s = S { x: 1 }\n}\n",
        "print(1)\nprint(2)\nfn main() {\n}\n",
        "fn main() {\n    let s = \"abc\n}\nfn f() {\n    let y = )\n}\n",
        "fn main() {\n    let x = 1;\n}\nfn f() {\n    @\n}\n",
        "fn main() {\n    let s = \"a {1 +} b\"\n}\n",
        "fn main() {\n    let s = \"a {\"\n}\n",
        "enum E {\n}\nfn main() {\n}\n",
        "fn f(x) {\n}\nfn main() {\n}\n",
        "const A: Int = 1\nconst B = 2\n",
        "use\nallow read\nallow foo \"x\"\n",
        "fn main() {\n    if true {\n        print(1)\n",
    };
    for (cases) |c| try expectSameFirstError(c);
}

test "parseRecover: a lexer error keeps the declarations after it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "fn a() {\n    let s = \"abc\n    print(s)\n}\nfn b() {\n    let x = 1;\n}\nfn main() {\n}\n";
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parseRecover(arena, src, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.items.len);
    try std.testing.expectEqualStrings("E000", diags.items.items[0].code);
    try std.testing.expectEqual(@as(usize, 3), prog.decls.len);
    try std.testing.expect(prog.decls[0].func.broken);
    try std.testing.expect(prog.decls[1].func.broken);
    try std.testing.expect(!prog.decls[2].func.broken);
    try expectSameFirstError(src);
}

test "nesting deeper than max_nesting is E033, not a stack overflow" {
    const gpa = std.testing.allocator;
    const n = 10_000;
    const shapes = [_]struct { open: []const u8, mid: []const u8, close: []const u8, pre: []const u8, post: []const u8 }{
        .{ .pre = "fn main() {\n    let x = ", .open = "(", .mid = "1", .close = ")", .post = "\n}\n" },
        .{ .pre = "fn main() {\n    let x = ", .open = "[", .mid = "1", .close = "]", .post = "\n}\n" },
        .{ .pre = "fn main() {\n", .open = "if true {\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n", .open = "{\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n    print(", .open = "not ", .mid = "true", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(", .open = "-", .mid = "x", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(1", .open = " + 1", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(true", .open = " or true", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(a", .open = " ?? a", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(s", .open = ".len()", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    let f = ", .open = "|x| ", .mid = "x", .close = "", .post = "\n}\n" },
        .{ .pre = "fn main() {\n    if x == 0 {\n    }", .open = " else if x == 1 {\n    }", .mid = "", .close = "", .post = "\n}\n" },
        .{ .pre = "fn f(x: ", .open = "List[", .mid = "Int", .close = "]", .post = ") {\n}\n" },
    };
    for (shapes) |sh| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, sh.pre);
        for (0..n) |_| try buf.appendSlice(gpa, sh.open);
        try buf.appendSlice(gpa, sh.mid);
        for (0..n) |_| try buf.appendSlice(gpa, sh.close);
        try buf.appendSlice(gpa, sh.post);
        try parseErr(buf.items, "E033");
        try expectSameFirstError(buf.items);
    }
}

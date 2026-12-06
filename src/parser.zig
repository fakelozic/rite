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
    /// editor mode: the index of the token after a dangling `re.` when it is on a later line;
    /// the statement ends there as if at a newline (`parse_expr.zig`, `endStmt`)
    line_end_at: ?u32 = null,
    /// editor mode: a function whose signature parsed but whose body didn't (kept as its stub)
    sig_fn: ?*ast.FnDecl = null,

    // Each part of the grammar lives in its own file; these aliases let every part call the
    // others as `p.name(...)`.

    // parse_decl.zig
    pub const parseDecl = @import("parse_decl.zig").parseDecl;
    pub const parseConst = @import("parse_decl.zig").parseConst;
    pub const parseValueType = @import("parse_decl.zig").parseValueType;
    pub const parseType = @import("parse_decl.zig").parseType;
    pub const parseFn = @import("parse_decl.zig").parseFn;
    pub const parseStruct = @import("parse_decl.zig").parseStruct;
    pub const parseEnum = @import("parse_decl.zig").parseEnum;

    // parse_stmt.zig
    pub const parseBlock = @import("parse_stmt.zig").parseBlock;
    pub const endStmt = @import("parse_stmt.zig").endStmt;
    pub const header = @import("parse_stmt.zig").header;
    pub const parseStmt = @import("parse_stmt.zig").parseStmt;
    pub const parseIf = @import("parse_stmt.zig").parseIf;
    pub const parseElse = @import("parse_stmt.zig").parseElse;
    pub const forHasNames = @import("parse_stmt.zig").forHasNames;
    pub const parseFor = @import("parse_stmt.zig").parseFor;
    pub const parseMatch = @import("parse_stmt.zig").parseMatch;
    pub const parsePattern = @import("parse_stmt.zig").parsePattern;

    // parse_expr.zig
    pub const parseExpr = @import("parse_expr.zig").parseExpr;
    pub const parseDefault = @import("parse_expr.zig").parseDefault;
    pub const parseOr = @import("parse_expr.zig").parseOr;
    pub const parseAnd = @import("parse_expr.zig").parseAnd;
    pub const parseNot = @import("parse_expr.zig").parseNot;
    pub const parseCompare = @import("parse_expr.zig").parseCompare;
    pub const parseAdd = @import("parse_expr.zig").parseAdd;
    pub const parseMul = @import("parse_expr.zig").parseMul;
    pub const parseUnary = @import("parse_expr.zig").parseUnary;
    pub const parsePostfix = @import("parse_expr.zig").parsePostfix;
    pub const parsePrimary = @import("parse_expr.zig").parsePrimary;
    pub const parseStructLit = @import("parse_expr.zig").parseStructLit;
    pub const parseString = @import("parse_expr.zig").parseString;
    pub const parseSub = @import("parse_expr.zig").parseSub;

    // ---------- token helpers ----------

    pub fn peek(p: *Parser) Tag {
        return p.tokens[p.pos].tag;
    }

    pub fn peekAt(p: *Parser, k: u32) Tag {
        const i = @min(p.pos + k, @as(u32, @intCast(p.tokens.len - 1)));
        return p.tokens[i].tag;
    }

    pub fn tok(p: *Parser) Token {
        return p.tokens[p.pos];
    }

    pub fn text(p: *Parser, t: Token) []const u8 {
        return p.src[t.start..t.end];
    }

    pub fn span(t: Token) Span {
        return .{ .start = t.start, .end = t.end };
    }

    pub fn advance(p: *Parser) Token {
        const t = p.tokens[p.pos];
        if (t.tag != .eof) p.pos += 1;
        return t;
    }

    pub fn eat(p: *Parser, tag: Tag) bool {
        if (p.peek() == tag) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    pub fn skipNewlines(p: *Parser) void {
        while (p.peek() == .newline) _ = p.advance();
    }

    pub fn describe(tag: Tag) []const u8 {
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

    pub fn fail(p: *Parser, code: []const u8, s: Span, hint: ?[]const u8, comptime fmt: []const u8, args: anytype) ParseError {
        if (!p.silent) p.diags.addHint(code, s, hint, fmt, args);
        return error.Syntax;
    }

    /// Go one level deeper (see `max_nesting`); pair every successful call with `p.depth -= 1`.
    pub fn enter(p: *Parser) ParseError!void {
        if (p.depth >= max_nesting) {
            return p.fail("E033", span(p.tok()), "split it up: put the inner part in a `let` or its own function (a long `else if` chain reads better as a `match`)", "this is nested too deeply, or a chain of operators or `else if`s is too long (more than {d} levels)", .{max_nesting});
        }
        p.depth += 1;
    }

    pub fn expect(p: *Parser, tag: Tag, what: []const u8) ParseError!Token {
        if (p.peek() == tag) return p.advance();
        const t = p.tok();
        if (tag == .newline and t.tag != .newline) {
            return p.fail("E001", span(t), "put each statement on its own line", "expected the end of the statement after {s}, found {s}", .{ what, describe(t.tag) });
        }
        return p.fail("E001", span(t), p.diags.fmtHint("add {s} {s}", .{ describe(tag), what }), "expected {s} {s}, found {s}", .{ describe(tag), what, describe(t.tag) });
    }

    pub fn expectIdent(p: *Parser, what: []const u8) ParseError!Token {
        if (p.peek() == .ident) return p.advance();
        const t = p.tok();
        if (keywordText(t.tag)) |kw| {
            return p.fail("E002", span(t), "choose another name", "`{s}` is a keyword and can't be used as {s}", .{ kw, what });
        }
        return p.fail("E001", span(t), p.diags.fmtHint("write {s} here", .{what}), "expected {s}, found {s}", .{ what, describe(t.tag) });
    }

    pub fn keywordText(tag: Tag) ?[]const u8 {
        const name = @tagName(tag);
        if (std.mem.startsWith(u8, name, "kw_")) return name[3..];
        return null;
    }

    pub fn create(p: *Parser, comptime T: type, v: T) ParseError!*T {
        const ptr = try p.arena.create(T);
        ptr.* = v;
        return ptr;
    }

    pub fn newExpr(p: *Parser, s: Span, kind: Expr.Kind) ParseError!*Expr {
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
    pub fn syncPoint(p: *Parser, start: u32) u32 {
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
    pub fn stub(p: *Parser, start: u32) ParseError!ast.Decl {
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
};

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
pub fn nextDeclLine(src: []const u8, pos: u32) ?u32 {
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

pub fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

// ---------- tests ----------

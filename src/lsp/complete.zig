//! Completion v0: the names that can be written at a cursor. Locals in scope there (parameters,
//! earlier `let`s of the enclosing blocks, loop and match bindings inside their bodies, closure
//! parameters inside the closure) come first, then the file's top-level names, built-in
//! functions and types, and keywords. Each name once; an inner name hides an outer one.
//! After `name.` the members of what `name` means there (`members.zig`); nothing inside a `#`
//! comment or the text of a string (inside a string's `{...}` it is code again).

const std = @import("std");
const ast = @import("../ast.zig");
const T = @import("../types.zig");
const lexer = @import("../lexer.zig");
const check_decl = @import("../check_decl.zig");
const index = @import("index.zig");
const members = @import("members.zig");

const Span = ast.Span;
const Expr = ast.Expr;
const World = index.find.World;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Kind = enum { keyword, function, variable, constant, struct_, enum_, module, type_ };

pub const Item = struct {
    label: []const u8,
    kind: Kind,
    /// a type or signature, "" when unknown
    detail: []const u8 = "",
    /// a variable's or constant's type, for member completion (not sent)
    ty: T.Id = 0,
};

const builtin_fns = [_][2][]const u8{
    .{ "print", "fn print(s: Str)" },
    .{ "eprint", "fn eprint(s: Str)" },
    .{ "exit", "fn exit(code: Int)" },
    .{ "fail", "fail(message: Str) or fail(message: Str, kind: ErrorKind)" },
};
const builtin_types = [_][]const u8{ "Int", "Float", "Str", "Bool", "List", "Map" };

/// What can be written at byte `off` of file `file`.
pub fn items(arena: Allocator, w: World, file: u32, off_in: u32) Allocator.Error![]Item {
    if (file >= w.g.files.len) return &.{};
    const src = w.g.files[file].src;
    const off = @min(off_in, @as(u32, @intCast(src.len)));
    var word = off;
    while (word > 0 and isIdent(src[word - 1])) word -= 1;
    if (where(src, off) != .code) return &.{};
    // `name.`: the name before the dot (nothing for `f().`, `xs[0].` or `1.`)
    var recv: ?[]const u8 = null;
    if (word > 0 and src[word - 1] == '.') {
        var s = word - 1;
        while (s > 0 and isIdent(src[s - 1])) s -= 1;
        const name = src[s .. word - 1];
        if (name.len == 0 or std.ascii.isDigit(name[0]) or (s > 0 and src[s - 1] == '.')) return &.{};
        recv = name;
    }

    var c: Collect = .{ .arena = arena, .w = w, .file = file, .off = off, .src = src };
    if (w.g.files[file].prog) |prog| {
        for (prog.decls) |d| switch (d) {
            .func => |fd| c.fnDecl(fd),
            .struct_ => |sd| for (sd.methods) |m| c.fnDecl(m),
            .const_ => |k| c.expr(k.value),
            else => {},
        };
        if (c.oom) return error.OutOfMemory;
        // each local's latest declaration wins (shadowing), innermost scope last
        std.mem.reverse(Item, c.out.items);
        for (prog.decls) |d| try c.topLevel(d);
    }
    if (recv) |name| return members.of(arena, w, name, c.out.items);
    for (builtin_fns) |b| try c.add(.{ .label = b[0], .kind = .function, .detail = b[1] });
    for (builtin_types) |t| try c.add(.{ .label = t, .kind = .type_, .detail = "built-in type" });
    try c.add(.{ .label = "ErrorKind", .kind = .enum_, .detail = "built-in enum" });
    for (lexer.keywordNames()) |k| {
        if (eql(u8, k, "while") or eql(u8, k, "_")) continue; // `while` exists only to say "use for"
        try c.add(.{ .label = k, .kind = .keyword });
    }
    return c.out.items;
}

fn isIdent(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

pub const Where = enum { code, string, comment };

/// Is the cursor at `off` in code, in the text of a string, or in a `#` comment? Read from the
/// start of the cursor's line (a string never spans lines): `"..."` is text, `{...}` inside it
/// is code again (strings nest there), `{{` is a plain brace, `\` skips the next byte.
pub fn where(src: []const u8, off: u32) Where {
    var i: usize = off;
    while (i > 0 and src[i - 1] != '\n') i -= 1;
    // what each open string or `{...}` is: true for a string, false for an interpolation
    var stack: [32]bool = undefined;
    var n: usize = 0;
    // `{` depth inside the innermost interpolation (a map literal or block there)
    var depth: [32]u32 = undefined;
    while (i < off) : (i += 1) {
        const ch = src[i];
        const in_str = n > 0 and stack[n - 1];
        if (in_str) switch (ch) {
            '\\' => i += 1,
            '"' => n -= 1,
            '{' => if (i + 1 < src.len and src[i + 1] == '{') {
                i += 1;
            } else if (n < stack.len) {
                stack[n] = false;
                depth[n] = 0;
                n += 1;
            },
            else => {},
        } else switch (ch) {
            '#' => return .comment,
            '"' => if (n < stack.len) {
                stack[n] = true;
                n += 1;
            },
            '{' => if (n > 0) {
                depth[n - 1] += 1;
            },
            '}' => if (n > 0) {
                if (depth[n - 1] == 0) n -= 1 else depth[n - 1] -= 1;
            },
            else => {},
        }
    }
    return if (n > 0 and stack[n - 1]) .string else .code;
}

test "where the cursor is: code, string text, comment" {
    const cases = [_]struct { []const u8, Where }{
        .{ "re.", .code },
        .{ "print(\"use regex.", .string },
        .{ "print(\"use regex. then\") re.", .code },
        .{ "print(\"{re.", .code },
        .{ "print(\"{m.text} and re.", .string },
        .{ "print(\"{{re.", .string },
        .{ "print(\"{x + \"y {re.", .code },
        .{ "print(\"{x + \"y {z} re.", .string },
        .{ "print(\"{x + \"y\"} re.", .string },
        .{ "print(\"a\\\"b re.", .string },
        .{ "x = 1 # re.", .comment },
        .{ "print(\"# re.", .string },
        .{ "print(\"{m} # re.", .string },
        .{ "f({\"a\": 1}) re.", .code },
        .{ "print(\"{ {\"a\": 1}[\"a\"] } re.", .string },
        .{ "print(\"{ {\"a\": re.", .code },
        .{ "let s = \"x\"\nre.", .code },
    };
    for (cases) |cs| {
        const got = where(cs[0], @intCast(cs[0].len));
        if (got != cs[1]) {
            std.debug.print("{s}: want {t}, got {t}\n", .{ cs[0], cs[1], got });
            return error.TestUnexpectedResult;
        }
    }
}

const Collect = struct {
    arena: Allocator,
    w: World,
    file: u32,
    off: u32,
    src: []const u8,
    /// the locals found by the scope walk come first (in source order, then reversed)
    out: std.ArrayList(Item) = .empty,
    /// the scope walk ran out of memory (its functions can't return errors)
    oom: bool = false,

    /// Adds `it` unless a name with the same label is already there.
    fn add(c: *Collect, it: Item) Allocator.Error!void {
        if (it.label.len == 0) return;
        for (c.out.items) |x| if (eql(u8, x.label, it.label)) return;
        try c.out.append(c.arena, it);
    }

    /// A local in scope at the cursor, declared at `s`; its type from the checker's log.
    fn local(c: *Collect, name: []const u8, s: Span) void {
        if (name.len == 0 or eql(u8, name, "_")) return;
        var detail: []const u8 = "";
        var ty: T.Id = 0;
        for (c.w.an.locals) |l| {
            if (l.file == c.file and l.local.span.start == s.start and eql(u8, l.local.name, name)) {
                if (l.local.ty != 0 and l.local.ty != T.invalid) {
                    detail = c.w.an.types.name(c.arena, l.local.ty);
                    ty = l.local.ty;
                }
                break;
            }
        }
        // the later declaration of a name hides the earlier one: drop the earlier
        for (c.out.items, 0..) |x, i| if (eql(u8, x.label, name)) {
            _ = c.out.orderedRemove(i);
            break;
        };
        c.out.append(c.arena, .{ .label = name, .kind = .variable, .detail = detail, .ty = ty }) catch {
            c.oom = true;
        };
    }

    /// Inside a `{ }` block: after its `{` and before its `}` (or the end of a cut-off file).
    fn inside(c: *const Collect, s: Span) bool {
        return s.start < c.off and (c.off < s.end or s.end >= c.src.len);
    }

    fn touches(c: *const Collect, s: Span) bool {
        return s.start <= c.off and c.off <= s.end;
    }

    fn fnDecl(c: *Collect, fd: *ast.FnDecl) void {
        if (!c.touches(fd.decl_span)) return;
        for (fd.params) |p| c.local(p.name, p.span);
        c.block(fd.body);
    }

    fn block(c: *Collect, b: ast.Block) void {
        if (!c.inside(b.span)) return;
        c.stmts(b.stmts);
    }

    fn stmts(c: *Collect, list: []*ast.Stmt) void {
        for (list) |s| {
            if (s.span.end < c.off) {
                // a whole statement before the cursor: only a `let` stays in scope after it
                if (s.kind == .let) c.local(s.kind.let.name, s.kind.let.name_span);
            } else if (s.span.start < c.off) {
                c.stmt(s);
            } else break;
        }
    }

    fn stmt(c: *Collect, s: *ast.Stmt) void {
        switch (s.kind) {
            .let => |l| c.expr(l.value),
            .assign => |a| {
                c.expr(a.target);
                c.expr(a.value);
            },
            .expr => |e| c.expr(e),
            .return_ => |r| if (r) |e| c.expr(e),
            .if_ => |i| {
                c.expr(i.cond);
                c.block(i.then);
                if (i.else_) |b| c.block(b);
            },
            .if_let => |i| {
                c.expr(i.value);
                if (c.inside(i.then.span)) {
                    c.local(i.name, i.name_span);
                    c.block(i.then);
                }
                if (i.else_) |b| c.block(b);
            },
            .for_cond => |l| {
                c.expr(l.cond);
                c.block(l.body);
            },
            .for_range => |l| {
                c.expr(l.lo);
                c.expr(l.hi);
                if (c.inside(l.body.span)) {
                    c.local(l.name, l.name_span);
                    c.block(l.body);
                }
            },
            .for_each => |l| {
                c.expr(l.iter);
                if (c.inside(l.body.span)) {
                    for (l.names) |p| c.local(p.name, p.span);
                    c.block(l.body);
                }
            },
            .match => |m| {
                c.expr(m.subject);
                for (m.arms) |arm| {
                    // after the pattern, up to the end of the arm's body
                    if (arm.pattern.span.end > c.off or c.off > arm.body.span.end) continue;
                    if (arm.pattern.kind == .variant) for (arm.pattern.kind.variant.binds) |b| c.local(b.name, b.span);
                    c.stmts(arm.body.stmts);
                }
            },
            .block => |b| c.block(b),
            .break_, .continue_ => {},
        }
    }

    /// Closure parameters are in scope inside the closure's body.
    fn expr(c: *Collect, e: *Expr) void {
        if (!c.touches(e.span)) return;
        switch (e.kind) {
            .int, .float, .bool_, .none_, .ident, .self_ => {},
            .string => |parts| for (parts) |p| switch (p) {
                .expr => |x| c.expr(x),
                .lit => {},
            },
            .list => |xs| for (xs) |x| c.expr(x),
            .map => |es| for (es) |me| {
                c.expr(me.key);
                c.expr(me.value);
            },
            .unary => |u| c.expr(u.operand),
            .binary => |b| {
                c.expr(b.lhs);
                c.expr(b.rhs);
            },
            .call => |x| {
                c.expr(x.callee);
                for (x.args) |a| c.expr(a);
            },
            .field => |x| c.expr(x.obj),
            .index => |x| {
                c.expr(x.obj);
                c.expr(x.index);
            },
            .slice => |x| {
                c.expr(x.obj);
                if (x.lo) |lo| c.expr(lo);
                if (x.hi) |hi| c.expr(hi);
            },
            .try_ => |x| c.expr(x),
            .default => |d| {
                c.expr(d.lhs);
                c.expr(d.rhs);
            },
            .struct_lit => |sl| for (sl.fields) |f| c.expr(f.value),
            .closure => |cl| if (c.touches(cl.body.span)) {
                for (cl.params) |p| c.local(p.name, p.span);
                c.expr(cl.body);
            },
            .fail => |x| {
                c.expr(x.msg);
                if (x.kind) |k| c.expr(k);
            },
        }
    }

    fn topLevel(c: *Collect, d: ast.Decl) Allocator.Error!void {
        switch (d) {
            .func => |fd| {
                var detail: []const u8 = "";
                if (fd.id < c.w.an.funcs.len and c.w.an.funcs[fd.id].decl == fd) {
                    var aw: std.Io.Writer.Allocating = .init(c.arena);
                    index.fnSignature(&aw.writer, c.arena, c.w, fd.id) catch return error.OutOfMemory;
                    detail = aw.written();
                }
                try c.add(.{ .label = fd.name, .kind = .function, .detail = detail });
            },
            .struct_ => |sd| try c.add(.{ .label = sd.name, .kind = .struct_, .detail = "struct" }),
            .enum_ => |ed| try c.add(.{ .label = ed.name, .kind = .enum_, .detail = "enum" }),
            .const_ => |k| {
                var detail: []const u8 = "";
                var ty: T.Id = 0;
                for (c.w.an.consts) |ci| if (ci.file == c.file and ci.span.start == k.span.start) {
                    if (ci.ty != 0 and ci.ty != T.invalid) {
                        detail = c.w.an.types.name(c.arena, ci.ty);
                        ty = ci.ty;
                    }
                };
                try c.add(.{ .label = k.name, .kind = .constant, .detail = detail, .ty = ty });
            },
            .use => |u| {
                if (u.path) |p| {
                    // a file whose name can't be a module name (E303) gives no name to write
                    const name = u.alias orelse check_decl.moduleStem(p);
                    if (check_decl.validModuleName(name)) try c.add(.{ .label = name, .kind = .module, .detail = p });
                } else for (u.names) |n| try c.add(.{ .label = n, .kind = .module, .detail = "built-in module" });
            },
            .broken => |b| if (b.name) |n| try c.add(.{ .label = n, .kind = switch (b.kind) {
                .func, .other => .function,
                .struct_ => .struct_,
                .enum_ => .enum_,
                .const_ => .constant,
            } }),
            .allow => {},
        }
    }
};

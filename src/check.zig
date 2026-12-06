//! The checker: resolves every name, gives every expression a type, enforces the strict rules,
//! and records where locals live (slots) so the interpreter never looks names up. It reports every
//! problem it finds, each with a code and, wherever possible, the exact fix.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;

pub const FnInfo = struct {
    decl: *ast.FnDecl,
    params: []Id,
    ret: Id,
    fallible: bool,
    /// set for methods: the struct they belong to
    owner: ?u32,
};

pub const ConstInfo = struct { name: []const u8, ty: Id, value: *Expr, span: Span };

/// How a local came to exist; decides whether it can change and what to say when it can't.
const LocalKind = enum { let_, var_, param, self_, self_mut, loop, bind };

const Local = struct { name: []const u8, ty: Id, kind: LocalKind, span: Span, slot: u32 };

pub const Checked = struct {
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    main: u32,
};

/// What `analyze` gives an editor: everything the checker learned, even when the program has
/// errors. `Expr.ty` (0 = never checked, `T.invalid` = broken) and `Expr.res` in `prog` stay
/// readable. Everything lives in the arena passed to `analyze`.
pub const Analysis = struct {
    prog: ast.Program,
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// `main`'s index in `funcs`, if there is one
    main: ?u32,
    /// every diagnostic in the list when the check ended (parser diagnostics included, if any)
    diags: []const diag.Diag,
};

const MethodSig = struct { builtin: ast.Builtin, params: []const Id, ret: Id, closure: bool = false };

pub const Checker = struct {
    arena: std.mem.Allocator,
    diags: *diag.List,
    types: T.Table,
    funcs: std.ArrayList(FnInfo) = .empty,
    func_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    consts: std.ArrayList(ConstInfo) = .empty,
    const_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    type_by_name: std.StringHashMapUnmanaged(Id) = .empty,
    /// where each struct or enum name was declared
    type_span: std.StringHashMapUnmanaged(Span) = .empty,
    // per-function state
    locals: std.ArrayList(Local) = .empty,
    scope_marks: std.ArrayList(usize) = .empty,
    next_slot: u32 = 0,
    loop_depth: u32 = 0,
    cur: ?*const FnInfo = null,
    /// source text, for line numbers in messages
    diags_src: []const u8 = "",
    /// unknown names already reported, so a misspelled name gives one error, not one per use
    unknown_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// names of declarations that didn't parse (`ast.Decl.broken`, editor recovery only): a use
    /// of one has an unknown type and gives no error, since the syntax error already said why
    broken: std.StringHashMapUnmanaged(void) = .empty,

    fn err(c: *Checker, code: []const u8, s: Span, fix: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        c.diags.addHint(code, s, fix, fmt, args);
    }

    fn hint(c: *Checker, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        return c.diags.fmtHint(fmt, args);
    }

    fn tname(c: *Checker, id: Id) []const u8 {
        return c.types.name(c.arena, id);
    }

    // ---------- declarations ----------

    /// Check the program; `null` when there is any diagnostic (see `analyze` for the rest).
    pub fn checkProgram(c: *Checker, prog: ast.Program) !?Checked {
        const main_id = try c.run(prog);
        if (c.diags.items.items.len > 0) return null;
        return .{ .types = c.types, .funcs = c.funcs.items, .consts = c.consts.items, .main = main_id.? };
    }

    /// Run every check and report into `c.diags`; returns `main`'s function index, if declared.
    fn run(c: *Checker, prog: ast.Program) !?u32 {
        // a struct or enum whose name was taken: reported once here, then skipped, so the later
        // passes never mistake it for the type that owns the name
        const dup_type = try c.arena.alloc(bool, prog.decls.len);
        @memset(dup_type, false);
        for (prog.decls) |d| switch (d) {
            .broken => |b| if (b.name) |n| try c.broken.put(c.arena, n, {}),
            else => {},
        };
        // 1. type names
        for (prog.decls, 0..) |d, di| switch (d) {
            .struct_ => |s| {
                if (c.declaredAnywhere(s.name)) |prev| {
                    c.err("E101", s.span, "give each one its own name; rite has no overloading", "`{s}` is already declared on line {d}", .{ s.name, diag.position(c.diags_src, prev.start).line });
                    dup_type[di] = true;
                    continue;
                }
                c.refuseBuiltinName(s.name, s.span);
                const idx: u32 = @intCast(c.types.structs.items.len);
                try c.types.structs.append(c.arena, .{ .name = s.name, .field_names = &.{}, .field_types = &.{} });
                try c.type_by_name.put(c.arena, s.name, try c.types.structType(idx));
                try c.type_span.put(c.arena, s.name, s.span);
            },
            .enum_ => |e| {
                if (c.declaredAnywhere(e.name)) |_| {
                    c.err("E101", e.span, "give each one its own name; rite has no overloading", "`{s}` is already declared", .{e.name});
                    dup_type[di] = true;
                    continue;
                }
                c.refuseBuiltinName(e.name, e.span);
                const idx: u32 = @intCast(c.types.enums.items.len);
                try c.types.enums.append(c.arena, .{ .name = e.name, .variants = &.{} });
                try c.type_by_name.put(c.arena, e.name, try c.types.enumType(idx));
                try c.type_span.put(c.arena, e.name, e.span);
            },
            else => {},
        };
        // 2. fields, variants, function signatures
        for (prog.decls, 0..) |d, di| switch (d) {
            .struct_ => |s| {
                if (dup_type[di]) continue;
                const sid = c.type_by_name.get(s.name) orelse continue;
                const idx = c.types.get(sid).struct_;
                const names = try c.arena.alloc([]const u8, s.fields.len);
                const tys = try c.arena.alloc(Id, s.fields.len);
                for (s.fields, 0..) |f, i| {
                    for (s.fields[0..i]) |g| if (std.mem.eql(u8, g.name, f.name)) c.err("E102", f.span, "remove the duplicate, or rename it", "field `{s}` is declared twice", .{f.name});
                    names[i] = f.name;
                    tys[i] = c.resolveType(f.ty);
                }
                c.types.structs.items[idx].field_names = names;
                c.types.structs.items[idx].field_types = tys;
                for (s.methods) |m| {
                    for (s.fields) |f| if (std.mem.eql(u8, f.name, m.name)) c.err("E102", m.span, "rename the method, e.g. to a verb", "`{s}` is both a field and a method", .{m.name});
                    if (c.types.structs.items[idx].methods.get(m.name)) |_| {
                        c.err("E102", m.span, "remove the duplicate, or rename it", "method `{s}` is declared twice", .{m.name});
                        continue;
                    }
                    const fid = try c.addFn(m, idx);
                    try c.types.structs.items[idx].methods.put(c.arena, m.name, fid);
                }
            },
            .enum_ => |e| {
                if (dup_type[di]) continue;
                const eid = c.type_by_name.get(e.name) orelse continue;
                const idx = c.types.get(eid).enum_;
                const vs = try c.arena.alloc(T.VariantInfo, e.variants.len);
                for (e.variants, 0..) |v, i| {
                    for (e.variants[0..i]) |w| if (std.mem.eql(u8, w.name, v.name)) c.err("E102", v.span, "remove the duplicate, or rename it", "variant `{s}` is declared twice", .{v.name});
                    const names = try c.arena.alloc([]const u8, v.fields.len);
                    const tys = try c.arena.alloc(Id, v.fields.len);
                    for (v.fields, 0..) |f, j| {
                        names[j] = f.name;
                        tys[j] = c.resolveType(f.ty);
                    }
                    vs[i] = .{ .name = v.name, .field_names = names, .field_types = tys };
                }
                c.types.enums.items[idx].variants = vs;
            },
            .func => |f| {
                if (c.declaredAnywhere(f.name)) |_| {
                    c.err("E101", f.span, "give each one its own name; rite has no overloading", "`{s}` is already declared", .{f.name});
                    continue;
                }
                // still declared, so its calls resolve to it and give no further errors
                c.refuseBuiltinName(f.name, f.span);
                const fid = try c.addFn(f, null);
                try c.func_by_name.put(c.arena, f.name, fid);
            },
            else => {},
        };
        // 3. constants (in order; a constant may use earlier ones)
        for (prog.decls) |d| switch (d) {
            .const_ => |k| {
                if (c.declaredAnywhere(k.name)) |_| {
                    c.err("E101", k.span, "give each one its own name; rite has no overloading", "`{s}` is already declared", .{k.name});
                    continue;
                }
                c.resetFn(null);
                const ty = c.checkExpr(k.value, null);
                if (ty == T.none_lit) {
                    c.err("E104", k.value.span, "give it a real value, e.g. `const PORT = 8080`; a value that may be missing is a `T?` variable inside a function", "a constant can't be `none`", .{});
                } else if (!isConstExpr(k.value)) {
                    c.err("E103", k.value.span, "compute it inside `main`, or use a `let` there", "a constant must be a literal or arithmetic on literals and other constants", .{});
                }
                const id: u32 = @intCast(c.consts.items.len);
                try c.consts.append(c.arena, .{ .name = k.name, .ty = ty, .value = k.value, .span = k.span });
                try c.const_by_name.put(c.arena, k.name, id);
            },
            .use => |u| for (u.names) |n| {
                c.err("E105", u.span, "modules arrive in a later version; v0 has the built-ins listed in the spec", "module `{s}` isn't available yet", .{n});
            },
            .allow => |a| {
                c.err("E105", a.span, "remove this line for now", "`allow {s}` isn't enforced yet in v0, so it isn't accepted", .{a.kind});
            },
            else => {},
        };
        // 4. bodies
        for (c.funcs.items) |*f| c.checkFn(f);

        const main_id = c.func_by_name.get("main");
        if (main_id) |m| {
            const f = c.funcs.items[m];
            if (f.params.len != 0) c.err("E106", f.decl.span, "write `fn main()` (read arguments with the `env` module, coming later)", "`main` takes no parameters", .{});
            if (f.ret != T.unit) c.err("E106", f.decl.span, "remove the return type; exit codes come from errors (1) and crashes (2)", "`main` returns nothing", .{});
        } else if (c.diags.items.items.len == 0) {
            c.err("E107", .{ .start = 0, .end = 0 }, "add `fn main() { ... }`", "the program has no `main` function", .{});
        }
        return main_id;
    }

    fn addFn(c: *Checker, f: *ast.FnDecl, owner: ?u32) !u32 {
        const params = try c.arena.alloc(Id, f.params.len);
        for (f.params, 0..) |p, i| {
            for (f.params[0..i]) |q| if (std.mem.eql(u8, q.name, p.name)) c.err("E102", p.span, "rename one of them", "parameter `{s}` is declared twice", .{p.name});
            params[i] = c.resolveType(p.ty.?);
        }
        const ret = if (f.ret) |r| c.resolveType(r) else T.unit;
        const id: u32 = @intCast(c.funcs.items.len);
        f.id = id;
        try c.funcs.append(c.arena, .{ .decl = f, .params = params, .ret = ret, .fallible = f.fallible, .owner = owner });
        return id;
    }

    /// `fn print`, `struct Str`, `enum List`, ...: the name is taken by a built-in function or type,
    /// and one of the two would silently win.
    fn refuseBuiltinName(c: *Checker, name: []const u8, s: Span) void {
        const builtins = [_][]const u8{ "print", "fail", "Int", "Float", "Str", "Bool", "List", "Map" };
        for (builtins) |b| if (std.mem.eql(u8, name, b)) {
            const kind = if (std.ascii.isUpper(b[0])) "type" else "function";
            c.err("E101", s, c.hint("pick another name; `{s}` is built in", .{name}), "`{s}` is already a built-in {s}", .{ name, kind });
            return;
        };
    }

    fn declaredAnywhere(c: *Checker, name: []const u8) ?Span {
        if (c.func_by_name.get(name)) |f| return c.funcs.items[f].decl.span;
        if (c.const_by_name.get(name)) |k| return c.consts.items[k].span;
        if (c.type_span.get(name)) |s| return s;
        return null;
    }

    fn resolveType(c: *Checker, te: *ast.TypeExpr) Id {
        switch (te.kind) {
            .name => |n| {
                if (std.mem.eql(u8, n, "Int")) return T.int;
                if (std.mem.eql(u8, n, "Float")) return T.float;
                if (std.mem.eql(u8, n, "Bool")) return T.bool_;
                if (std.mem.eql(u8, n, "Str")) return T.str;
                if (c.type_by_name.get(n)) |id| return id;
                if (c.broken.contains(n)) return T.invalid;
                if (std.mem.eql(u8, n, "List") or std.mem.eql(u8, n, "Map")) {
                    c.err("E110", te.span, c.hint("write `{s}[...]` with the element type", .{n}), "`{s}` needs type parameters", .{n});
                    return T.invalid;
                }
                const py: ?[]const u8 = if (std.mem.eql(u8, n, "int")) "Int" else if (std.mem.eql(u8, n, "float")) "Float" else if (std.mem.eql(u8, n, "bool")) "Bool" else if (std.mem.eql(u8, n, "str") or std.mem.eql(u8, n, "String") or std.mem.eql(u8, n, "string")) "Str" else if (std.mem.eql(u8, n, "list") or std.mem.eql(u8, n, "Vec") or std.mem.eql(u8, n, "Array")) "List[T]" else if (std.mem.eql(u8, n, "dict") or std.mem.eql(u8, n, "HashMap") or std.mem.eql(u8, n, "Dict")) "Map[K, V]" else if (std.mem.eql(u8, n, "Optional") or std.mem.eql(u8, n, "Option")) "T?" else null;
                if (py) |p| {
                    c.err("E110", te.span, c.hint("write `{s}`", .{p}), "unknown type `{s}`", .{n});
                } else {
                    c.err("E110", te.span, c.suggest(n, typeCandidates(c)) orelse c.typeFix(), "unknown type `{s}`", .{n});
                }
                return T.invalid;
            },
            .generic => |g| {
                if (std.mem.eql(u8, g.name, "List")) {
                    if (g.args.len != 1) {
                        c.err("E110", te.span, "write `List[T]`", "`List` takes one type", .{});
                        return T.invalid;
                    }
                    const e = c.resolveType(g.args[0]);
                    if (e != T.invalid and c.types.get(e) == .optional) {
                        c.err("E112", g.args[0].span, "keep only the present values in the list, or use an enum with an empty case", "list items can't be optional: `xs.get(i)` would give an optional of an optional", .{});
                    }
                    return c.types.list(e) catch T.invalid;
                }
                if (std.mem.eql(u8, g.name, "Map")) {
                    if (g.args.len != 2) {
                        c.err("E110", te.span, "write `Map[K, V]`", "`Map` takes two types", .{});
                        return T.invalid;
                    }
                    const k = c.resolveType(g.args[0]);
                    const v = c.resolveType(g.args[1]);
                    if (k != T.invalid and !c.types.isMapKey(k)) {
                        c.err("E111", g.args[0].span, "use Int, Str or Bool as the key", "a map key can't be `{s}`", .{c.tname(k)});
                    }
                    if (v != T.invalid and c.types.get(v) == .optional) {
                        c.err("E112", g.args[1].span, "leave the key out (or `m.remove(k)`) for a missing value; `m.get(k)` gives `none` for it", "map values can't be optional: `m.get(k)` would give an optional of an optional", .{});
                    }
                    return c.types.map(k, v) catch T.invalid;
                }
                if (std.mem.eql(u8, g.name, "Option") or std.mem.eql(u8, g.name, "Optional")) {
                    c.err("E110", te.span, "write `T?`", "optionals are written with `?`", .{});
                    return T.invalid;
                }
                c.err("E110", te.span, c.hint("write `{s}` without `[...]`", .{g.name}), "`{s}` doesn't take type parameters", .{g.name});
                return T.invalid;
            },
            .optional => |inner| {
                const i = c.resolveType(inner);
                if (i == T.invalid) return T.invalid;
                return c.types.optional(i) catch T.invalid;
            },
        }
    }

    // ---------- scopes ----------

    fn resetFn(c: *Checker, f: ?*const FnInfo) void {
        c.locals.clearRetainingCapacity();
        c.scope_marks.clearRetainingCapacity();
        c.next_slot = 0;
        c.loop_depth = 0;
        c.cur = f;
    }

    fn pushScope(c: *Checker) void {
        c.scope_marks.append(c.arena, c.locals.items.len) catch {};
    }

    fn popScope(c: *Checker) void {
        const m = c.scope_marks.pop() orelse return;
        c.locals.shrinkRetainingCapacity(m);
    }

    /// Declare a local; returns its slot. Refuses shadowing anything visible.
    fn declare(c: *Checker, name: []const u8, s: Span, ty: Id, kind: LocalKind) u32 {
        const slot = c.next_slot;
        c.next_slot += 1;
        if (std.mem.eql(u8, name, "_")) return slot;
        if (c.lookupLocal(name)) |prev| {
            const p = diag.position(c.diags_src, prev.span.start);
            c.err("E120", s, c.hint("give it a new name, e.g. `{s}2`, or assign to the existing one with `{s} = ...`", .{ name, name }), "`{s}` is already declared on line {d}; rite doesn't allow shadowing", .{ name, p.line });
        } else if (c.declaredAnywhere(name) != null) {
            c.err("E120", s, "choose another name", "`{s}` is already a top-level name", .{name});
        }
        c.locals.append(c.arena, .{ .name = name, .ty = ty, .kind = kind, .span = s, .slot = slot }) catch {};
        return slot;
    }

    fn lookupLocal(c: *Checker, name: []const u8) ?*Local {
        var i = c.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.locals.items[i].name, name)) return &c.locals.items[i];
        }
        return null;
    }

    // ---------- functions and statements ----------

    fn checkFn(c: *Checker, f: *FnInfo) void {
        c.resetFn(f);
        c.pushScope();
        if (f.decl.has_self) {
            const sid = c.types.structType(f.owner.?) catch T.invalid;
            _ = c.declare("self", f.decl.span, sid, if (f.decl.self_mutable) .self_mut else .self_);
        }
        for (f.decl.params, 0..) |*p, i| p.slot = c.declare(p.name, p.span, f.params[i], .param);
        c.checkBlockNoScope(f.decl.body);
        c.popScope();
        // a body that didn't parse (editor recovery) is empty: nothing to say about its returns
        if (f.ret != T.unit and !f.decl.broken and !blockExits(f.decl.body)) {
            c.err("E130", f.decl.span, c.hint("end every path with `return <{s}>`", .{c.tname(f.ret)}), "function `{s}` can reach its end without returning a value", .{f.decl.name});
        }
        f.decl.locals = c.next_slot;
    }

    fn checkBlock(c: *Checker, b: ast.Block) void {
        c.pushScope();
        c.checkBlockNoScope(b);
        c.popScope();
    }

    fn checkBlockNoScope(c: *Checker, b: ast.Block) void {
        for (b.stmts, 0..) |s, i| {
            c.checkStmt(s);
            if (i + 1 < b.stmts.len and stmtExits(s)) {
                c.err("E131", b.stmts[i + 1].span, "remove it, or move it before the line that leaves", "this code can never run", .{});
                break;
            }
        }
    }

    fn checkStmt(c: *Checker, s: *Stmt) void {
        switch (s.kind) {
            .let => |*l| {
                var want: ?Id = null;
                if (l.ty) |te| want = c.resolveType(te);
                const got = c.checkExpr(l.value, want);
                if (want) |w| c.expectType(l.value, got, w, c.hint("the value of `{s}`", .{l.name}) orelse "the value");
                var ty = want orelse got;
                if (want == null) {
                    if (got == T.none_lit) {
                        c.err("E140", l.value.span, c.hint("say what it may hold: `{s} {s}: Int? = none`", .{ if (l.mutable) "var" else "let", l.name }), "`none` needs a type", .{});
                        ty = T.invalid;
                    } else if (got == T.unit) {
                        c.err("E141", l.value.span, "call it as a statement on its own line", "this returns nothing, so there's no value to store", .{});
                        ty = T.invalid;
                    } else if (got == T.never) {
                        ty = T.invalid;
                    }
                }
                if (ty != T.invalid and c.isFallible(ty)) {
                    c.err("E142", l.value.span, "add `?` to hand the error up, `?? default` to use a fallback, or `match` on ok/err", "this call can fail and the error isn't handled", .{});
                    ty = c.types.get(ty).fallible;
                }
                l.slot = c.declare(l.name, l.name_span, ty, if (l.mutable) .var_ else .let_);
            },
            .assign => |a| c.checkAssign(s, a.target, a.op, a.value),
            .expr => |e| {
                const ty = c.checkExpr(e, null);
                switch (e.kind) {
                    .call, .fail => {
                        if (c.isFallible(ty)) {
                            c.err("E142", e.span, "add `?` to hand the error up, `?? default`, or `match` on ok/err", "this call can fail and the error isn't handled", .{});
                        }
                    },
                    .try_ => {},
                    .binary => |b| if (b.op == .eq) {
                        c.err("E143", e.span, "write `=` to assign", "a comparison on its own line does nothing", .{});
                    } else c.err("E143", e.span, "store it with `let x = ...`, or remove the line", "this value is computed and thrown away", .{}),
                    else => c.err("E143", e.span, "store it with `let x = ...`, or remove the line", "this value is computed and thrown away", .{}),
                }
            },
            .if_ => |i| {
                c.expectBool(i.cond, "an `if` condition");
                c.checkBlock(i.then);
                if (i.else_) |e| c.checkBlock(e);
            },
            .if_let => |*il| {
                const vt = c.checkExpr(il.value, null);
                var inner: Id = T.invalid;
                switch (c.types.get(vt)) {
                    .optional => |o| inner = o,
                    .invalid => {},
                    .fallible => c.err("E144", il.value.span, "use `match` with `ok(v)` and `err(e)`, or `?`", "`if let` unwraps an optional, but this is a call that can fail", .{}),
                    else => c.err("E144", il.value.span, c.hint("use `let {s} = ...` directly; it's never `none`", .{il.name}), "`if let` needs an optional, but this is `{s}`", .{c.tname(vt)}),
                }
                c.pushScope();
                il.slot = c.declare(il.name, il.name_span, inner, .bind);
                c.checkBlockNoScope(il.then);
                c.popScope();
                if (il.else_) |e| c.checkBlock(e);
            },
            .for_cond => |w| {
                c.expectBool(w.cond, "a `for` condition");
                c.loop_depth += 1;
                c.checkBlock(w.body);
                c.loop_depth -= 1;
            },
            .for_range => |*fr| {
                const lt = c.checkExpr(fr.lo, T.int);
                const ht = c.checkExpr(fr.hi, T.int);
                if (lt != T.int and lt != T.invalid) c.err("E150", fr.lo.span, c.rangeHint(lt) orelse "use Int bounds: `for i in 0..n`", "a range needs Int bounds, not `{s}`", .{c.tname(lt)});
                if (ht != T.int and ht != T.invalid) c.err("E150", fr.hi.span, c.rangeHint(ht) orelse "use Int bounds: `for i in 0..n`", "a range needs Int bounds, not `{s}`", .{c.tname(ht)});
                c.pushScope();
                fr.slot = c.declare(fr.name, fr.name_span, T.int, .loop);
                c.loop_depth += 1;
                c.checkBlockNoScope(fr.body);
                c.loop_depth -= 1;
                c.popScope();
            },
            .for_each => |fe| {
                const it = c.checkExpr(fe.iter, null);
                c.pushScope();
                switch (c.types.get(it)) {
                    .list => |e| {
                        if (fe.names.len != 1) {
                            c.err("E151", s.span, "loop over a list with one name: `for x in xs`", "a List gives one value per step", .{});
                        }
                        for (fe.names) |*n| n.slot = c.declare(n.name, n.span, e, .loop);
                    },
                    .map => |m| {
                        if (fe.names.len != 2) {
                            c.err("E151", s.span, "write `for (k, v) in m`, or loop over `m.keys()`", "a Map gives a key and a value per step", .{});
                            for (fe.names) |*n| n.slot = c.declare(n.name, n.span, T.invalid, .loop);
                        } else {
                            fe.names[0].slot = c.declare(fe.names[0].name, fe.names[0].span, m.k, .loop);
                            fe.names[1].slot = c.declare(fe.names[1].name, fe.names[1].span, m.v, .loop);
                        }
                    },
                    .invalid => for (fe.names) |*n| {
                        n.slot = c.declare(n.name, n.span, T.invalid, .loop);
                    },
                    .str => {
                        c.err("E152", fe.iter.span, "loop over `s.split(\"\")` for characters, or `s.lines()` for lines", "a Str can't be looped over directly", .{});
                        for (fe.names) |*n| n.slot = c.declare(n.name, n.span, T.invalid, .loop);
                    },
                    .int => {
                        c.err("E152", fe.iter.span, "write `for i in 0..n`", "an Int can't be looped over", .{});
                        for (fe.names) |*n| n.slot = c.declare(n.name, n.span, T.invalid, .loop);
                    },
                    else => {
                        c.err("E152", fe.iter.span, "loop over a List, a Map or a range `0..n`", "`{s}` can't be looped over; loop over a List or a Map", .{c.tname(it)});
                        for (fe.names) |*n| n.slot = c.declare(n.name, n.span, T.invalid, .loop);
                    },
                }
                c.loop_depth += 1;
                c.checkBlockNoScope(fe.body);
                c.loop_depth -= 1;
                c.popScope();
            },
            .break_, .continue_ => if (c.loop_depth == 0) {
                c.err("E153", s.span, "to leave a function early, use `return`", "`{s}` is only allowed inside a loop", .{if (s.kind == .break_) "break" else "continue"});
            },
            .return_ => |v| {
                const f = c.cur orelse return;
                if (v) |e| {
                    if (f.ret == T.unit) {
                        _ = c.checkExpr(e, null);
                        c.err("E154", e.span, c.hint("declare it: `fn {s}(...) -> <type>`", .{f.decl.name}), "function `{s}` returns nothing, but this returns a value", .{f.decl.name});
                    } else {
                        const t = c.checkExpr(e, f.ret);
                        c.expectType(e, t, f.ret, "the return value");
                    }
                } else if (f.ret != T.unit) {
                    c.err("E154", s.span, c.hint("write `return <{s}>`", .{c.tname(f.ret)}), "function `{s}` must return a `{s}`", .{ f.decl.name, c.tname(f.ret) });
                }
            },
            .match => |m| c.checkMatch(s, m.subject, m.arms),
            .block => |b| c.checkBlock(b),
        }
    }

    fn rangeHint(c: *Checker, t: Id) ?[]const u8 {
        if (t == T.float) return "convert with `Int(x)`";
        if (c.types.get(t) == .list) return "loop over the list directly: `for x in xs`, or `for i in 0..xs.len()`";
        return null;
    }

    fn checkAssign(c: *Checker, s: *Stmt, target: *Expr, op: ast.AssignOp, value: *Expr) void {
        _ = s;
        var tt: Id = T.invalid;
        switch (target.kind) {
            .ident => |name| {
                if (c.lookupLocal(name)) |l| {
                    target.res = .{ .local = l.slot };
                    target.ty = l.ty;
                    tt = l.ty;
                    c.requireMutable(target, "assigning");
                } else if (c.const_by_name.get(name) != null) {
                    c.err("E160", target.span, "use a `var` inside the function", "`{s}` is a constant and can't be changed", .{name});
                    return;
                } else if (c.broken.contains(name)) {
                    _ = c.checkExpr(value, null);
                    return;
                } else {
                    c.err("E161", target.span, c.hint("declare it first: `var {s} = ...`", .{name}), "`{s}` isn't declared", .{name});
                    // declare it as if `var` had been written, so later uses don't repeat the error
                    const vt = c.checkExpr(value, null);
                    target.res = .{ .local = c.declare(name, target.span, if (vt == T.none_lit) T.invalid else vt, .var_) };
                    return;
                }
            },
            .field => {
                tt = c.checkExpr(target, null);
                if (target.res != .field) {
                    if (tt != T.invalid) c.err("E162", target.span, "assign to a field of a struct value, e.g. `p.x = 1`", "only struct fields can be assigned", .{});
                } else c.requireMutable(target, "assigning");
            },
            .index => |ix| {
                const ot = c.checkExpr(ix.obj, null);
                switch (c.types.get(ot)) {
                    .list => |e| {
                        const it = c.checkExpr(ix.index, T.int);
                        if (it != T.int and it != T.invalid) c.err("E170", ix.index.span, "use an Int position; `Int(x)` truncates a Float", "a List index must be an Int, not `{s}`", .{c.tname(it)});
                        tt = e;
                    },
                    .map => |m| {
                        const kt = c.checkExpr(ix.index, m.k);
                        c.expectType(ix.index, kt, m.k, "the key");
                        tt = m.v;
                        if (op != .set) {
                            // `m[k] += 1` reads a key that may be missing
                            c.err("E163", target.span, "write `m[k] = (m.get(k) ?? 0) + 1`", "`m[k] {s}` reads a key that may not exist", .{assignOpText(op)});
                        }
                    },
                    .str => {
                        c.err("E164", target.span, "build a new string, e.g. with `replace` or interpolation", "strings can't be changed in place", .{});
                        return;
                    },
                    .invalid => return,
                    else => {
                        c.err("E164", target.span, "only a List (`xs[i] = v`) or a Map (`m[k] = v`) changes through `[...]`", "`{s}` can't be indexed", .{c.tname(ot)});
                        return;
                    },
                }
                target.ty = tt;
                c.requireMutable(target, "assigning");
            },
            else => {
                c.err("E162", target.span, "assign to a variable, a field, or `xs[i]` / `m[k]`", "this can't be assigned to", .{});
                _ = c.checkExpr(value, null);
                return;
            },
        }
        const vt = c.checkExpr(value, if (tt == T.invalid) null else tt);
        if (op == .set) {
            c.expectType(value, vt, tt, "the new value");
            return;
        }
        // compound: same rules as the binary operator
        const bop: ast.BinOp = switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .set => unreachable,
        };
        if (tt == T.invalid or vt == T.invalid) return;
        const r = c.arith(bop, tt, vt, target.span.to(value.span), target, value);
        // every arithmetic result has its operands' type, so `x op= y` never changes x's type
        // (E165, which reported that, is retired); `never` comes from `x += fail("...")`
        std.debug.assert(r == T.invalid or r == T.never or r == tt);
    }

    /// Values are values: a change must go through a `var` (or `var self`). `place` is the
    /// expression being changed (`x`, `p.pos.x`, `xs[i]`, the receiver of `push`, ...).
    fn requireMutable(c: *Checker, place: *Expr, action: []const u8) void {
        var e = place;
        while (true) switch (e.kind) {
            .field => |f| e = f.obj,
            .index => |ix| e = ix.obj,
            .ident, .self_ => break,
            else => {
                c.err("E166", place.span, "store it in a `var` first, change that, and use it", "this is a temporary value, so {s} it would change nothing", .{action});
                return;
            },
        };
        const name = if (e.kind == .ident) e.kind.ident else "self";
        const l = c.lookupLocal(name) orelse {
            if (c.const_by_name.get(name) != null) {
                c.err("E160", place.span, c.hint("copy it into a variable: `var my_{s} = {s}`", .{ name, name }), "`{s}` is a constant and can't be changed", .{name});
            }
            return;
        };
        const fname = if (c.cur) |f| f.decl.name else "this";
        switch (l.kind) {
            .var_, .self_mut => {},
            .let_ => c.err("E160", place.span, c.hint("declare it with `var {s} = ...` instead of `let`", .{name}), "{s} needs `{s}` to be changeable, but it was declared with `let`", .{ action, name }),
            .param => c.err("E160", place.span, c.hint("parameters are read-only copies: make one you can change with `var out = {s}`, change `out`, and return it", .{name}), "{s} would change parameter `{s}`; parameters can't change", .{ action, name }),
            .self_ => c.err("E160", place.span, c.hint("let the method change its struct: `fn {s}(var self, ...)`", .{fname}), "{s} would change `self`, but this method takes `self`, not `var self`", .{action}),
            .loop => c.err("E160", place.span, "change the collection by position instead: `for i in 0..xs.len() { xs[i] = ... }`", "`{s}` is a copy of the current item, so {s} it would change nothing", .{ name, action }),
            .bind => c.err("E160", place.span, c.hint("copy it into a `var` first: `var my_{s} = {s}`", .{ name, name }), "`{s}` was unpacked from a value and can't change", .{name}),
        }
    }

    fn checkMatch(c: *Checker, s: *Stmt, subject: *Expr, arms: []ast.Arm) void {
        const st = c.checkExpr(subject, null);
        var wildcard = false;
        switch (c.types.get(st)) {
            .enum_ => |ei| {
                const info = c.types.enums.items[ei];
                const seen = c.arena.alloc(bool, info.variants.len) catch return;
                @memset(seen, false);
                for (arms) |*arm| {
                    c.pushScope();
                    switch (arm.pattern.kind) {
                        .wildcard => wildcard = true,
                        .variant => |v| {
                            const idx = variantIndex(info, v.name);
                            if (idx) |vi| {
                                arm.pattern.index = vi;
                                if (seen[vi]) c.err("E180", arm.pattern.span, "remove this arm", "`{s}` is already matched above", .{v.name});
                                seen[vi] = true;
                                const fields = info.variants[vi].field_types;
                                if (v.binds.len != fields.len) {
                                    c.err("E181", arm.pattern.span, c.hint("`{s}` has {d} field(s): write {s}", .{ v.name, fields.len, c.variantShape(info.variants[vi]) }), "wrong number of names for `{s}`", .{v.name});
                                }
                                for (v.binds, 0..) |*b, j| b.slot = c.declare(b.name, b.span, if (j < fields.len) fields[j] else T.invalid, .bind);
                            } else {
                                c.err("E182", arm.pattern.span, c.suggest(v.name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ info.name, v.name });
                            }
                        },
                        else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{info.name}),
                    }
                    c.checkBlockNoScope(arm.body);
                    c.popScope();
                }
                if (!wildcard) {
                    var missing: std.ArrayList(u8) = .empty;
                    for (seen, 0..) |ok, i| if (!ok) {
                        if (missing.items.len > 0) missing.appendSlice(c.arena, ", ") catch {};
                        missing.appendSlice(c.arena, info.variants[i].name) catch {};
                    };
                    if (missing.items.len > 0) {
                        c.err("E184", s.span, c.hint("add arms for: {s} (or `_ =>` for the rest)", .{missing.items}), "this match doesn't cover every variant of `{s}`", .{info.name});
                    }
                }
            },
            .optional, .fallible => {
                const is_opt = c.types.get(st) == .optional;
                const inner = if (is_opt) c.types.get(st).optional else c.types.get(st).fallible;
                var got_a = false;
                var got_b = false;
                for (arms) |*arm| {
                    c.pushScope();
                    switch (arm.pattern.kind) {
                        .wildcard => wildcard = true,
                        .none_ => if (is_opt) {
                            arm.pattern.index = 1;
                            got_b = true;
                        } else c.err("E183", arm.pattern.span, "use `err(e)`", "a call that can fail has `ok(v)` and `err(e)`, not `none`", .{}),
                        .variant => |v| {
                            const a_name: []const u8 = if (is_opt) "some" else "ok";
                            const b_name: []const u8 = if (is_opt) "none" else "err";
                            if (std.mem.eql(u8, v.name, a_name)) {
                                arm.pattern.index = 0;
                                got_a = true;
                                if (v.binds.len != 1) c.err("E181", arm.pattern.span, c.hint("write `{s}(v)`", .{a_name}), "`{s}` holds one value", .{a_name});
                                if (inner == T.unit) for (v.binds) |b| if (!std.mem.eql(u8, b.name, "_")) {
                                    c.err("E141", b.span, "write `ok(_)`", "this call returns nothing, so `ok` has no value to name", .{});
                                };
                                for (v.binds) |*b| b.slot = c.declare(b.name, b.span, inner, .bind);
                            } else if (!is_opt and std.mem.eql(u8, v.name, b_name)) {
                                arm.pattern.index = 1;
                                got_b = true;
                                if (v.binds.len != 1) c.err("E181", arm.pattern.span, "write `err(e)`; the error's text is `e.message`", "`err` holds one value", .{});
                                for (v.binds) |*b| b.slot = c.declare(b.name, b.span, T.err, .bind);
                            } else {
                                c.err("E182", arm.pattern.span, c.hint("use `{s}(v)` and `{s}`", .{ a_name, if (is_opt) "none" else "err(e)" }), "`{s}` isn't a pattern for `{s}`", .{ v.name, c.tname(st) });
                            }
                        },
                        else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{c.tname(st)}),
                    }
                    c.checkBlockNoScope(arm.body);
                    c.popScope();
                }
                if (!wildcard and !(got_a and got_b)) {
                    c.err("E184", s.span, if (is_opt) "add both `some(v) =>` and `none =>`" else "add both `ok(v) =>` and `err(e) =>`", "this match doesn't cover every case", .{});
                }
            },
            .int, .str => {
                for (arms) |*arm| {
                    c.pushScope();
                    switch (arm.pattern.kind) {
                        .wildcard => wildcard = true,
                        .int => if (st != T.int) c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern is a number, but the value is a `{s}`", .{c.tname(st)}),
                        .string => if (st != T.str) c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern is a string, but the value is a `{s}`", .{c.tname(st)}),
                        else => c.err("E183", arm.pattern.span, "use a pattern of the value's type: variants for an enum, numbers for an Int, strings for a Str", "this pattern doesn't fit a `{s}`", .{c.tname(st)}),
                    }
                    c.checkBlockNoScope(arm.body);
                    c.popScope();
                }
                if (!wildcard) c.err("E184", s.span, "add `_ => ...` for every other value", "a match on `{s}` needs a `_` arm", .{c.tname(st)});
            },
            .invalid => for (arms) |arm| {
                c.pushScope();
                switch (arm.pattern.kind) {
                    .variant => |v| for (v.binds) |*b| {
                        b.slot = c.declare(b.name, b.span, T.invalid, .bind);
                    },
                    else => {},
                }
                c.checkBlockNoScope(arm.body);
                c.popScope();
            },
            else => c.err("E185", subject.span, "match on an enum, an optional, a call that can fail, an Int or a Str", "can't match on `{s}`", .{c.tname(st)}),
        }
        // a wildcard must be last
        for (arms, 0..) |arm, i| if (arm.pattern.kind == .wildcard and i + 1 < arms.len) {
            c.err("E186", arms[i + 1].pattern.span, "move `_ =>` to the end", "arms after `_` can never match", .{});
            break;
        };
    }

    fn variantShape(c: *Checker, v: T.VariantInfo) []const u8 {
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(c.arena, v.name) catch {};
        if (v.field_names.len > 0) {
            b.append(c.arena, '(') catch {};
            for (v.field_names, 0..) |n, i| {
                if (i > 0) b.appendSlice(c.arena, ", ") catch {};
                b.appendSlice(c.arena, n) catch {};
            }
            b.append(c.arena, ')') catch {};
        }
        return b.items;
    }

    // ---------- expressions ----------

    fn isFallible(c: *Checker, t: Id) bool {
        return c.types.get(t) == .fallible;
    }

    fn expectBool(c: *Checker, e: *Expr, what: []const u8) void {
        const t = c.checkExpr(e, T.bool_);
        if (t == T.bool_ or t == T.invalid or t == T.never) return;
        const h: ?[]const u8 = switch (c.types.get(t)) {
            .list, .map => "compare the length: `xs.len() > 0`",
            .str => "compare: `s.len() > 0` or `s == \"...\"`",
            .int => "compare: `n != 0`",
            .optional => "unwrap it with `if let v = x { ... }`, or compare `x != none`",
            .fallible => "handle the error first: `?`, `?? default` or `match`",
            else => null,
        };
        c.err("E200", e.span, h orelse "compare to get a Bool, e.g. `x == y` or `n > 0`", "{s} must be a Bool, not `{s}`", .{ what, c.tname(t) });
    }

    /// Report a mismatch between `got` and `want` (both already computed).
    fn expectType(c: *Checker, e: *Expr, got: Id, want: Id, what: []const u8) void {
        if (got == want or got == T.invalid or want == T.invalid or got == T.never) return;
        if (c.types.get(want) == .optional) {
            const inner = c.types.get(want).optional;
            if (got == inner or got == T.none_lit) return;
        }
        var h: ?[]const u8 = null;
        if (got == T.int and want == T.float) h = c.hint("convert it: `Float(...)`", .{})
        else if (got == T.float and want == T.int) h = "convert it: `Int(...)` (cuts off the fraction)"
        else if (want == T.str and (got == T.int or got == T.float or got == T.bool_)) h = "convert it: `Str(...)`, or use `\"{...}\"`"
        else if (got == T.str and want == T.int) h = "parse it: `s.to_int() ?? 0`"
        else if (c.types.get(got) == .optional and c.types.get(got).optional == want) h = "unwrap it: `x ?? default` or `if let v = x { ... }`"
        else if (c.types.get(got) == .fallible) h = "handle the error: add `?`, `?? default`, or `match`";
        c.err("E201", e.span, h orelse c.hint("give a `{s}` here", .{c.tname(want)}), "{s} should be `{s}`, but this is `{s}`", .{ what, c.tname(want), c.tname(got) });
    }

    /// An item of a list literal, or a key or value of a map literal, must be a value: a call
    /// that can fail must be handled first (E142) and a call that returns nothing has no value
    /// (E141). Gives the type the item counts as from here on, so one mistake gives one error.
    fn itemValue(c: *Checker, e: *Expr, t: Id, what: []const u8) Id {
        if (t == T.unit) {
            c.err("E141", e.span, "call it as a statement on its own line, and put a value here", "this returns nothing, so there's no value to put in the {s}", .{what});
            return T.invalid;
        }
        if (c.isFallible(t)) {
            c.err("E142", e.span, "add `?` to hand the error up, `?? default` to use a fallback, or `match` on ok/err", "this call can fail and the error isn't handled", .{});
            const inner = c.types.get(t).fallible;
            return if (inner == T.unit) T.invalid else inner;
        }
        return t;
    }

    pub fn checkExpr(c: *Checker, e: *Expr, want: ?Id) Id {
        const t = c.checkExprInner(e, want);
        e.ty = t;
        return t;
    }

    fn checkExprInner(c: *Checker, e: *Expr, want: ?Id) Id {
        switch (e.kind) {
            .int => return T.int,
            .float => return T.float,
            .bool_ => return T.bool_,
            .none_ => {
                if (want) |w| if (c.types.get(w) == .optional) return w;
                return T.none_lit;
            },
            .string => |parts| {
                for (parts) |p| switch (p) {
                    .lit => {},
                    .expr => |x| {
                        const t = c.checkExpr(x, null);
                        if (t == T.unit) c.err("E210", x.span, "call it on its own line first", "this returns nothing, so there's nothing to put in the string", .{});
                        if (c.isFallible(t)) c.err("E142", x.span, "add `?` or `?? default`", "this call can fail and the error isn't handled", .{});
                        if (c.types.get(t) == .closure) c.err("E210", x.span, "print a value instead, e.g. the result of a call", "a closure can't be printed", .{});
                    },
                };
                return T.str;
            },
            .self_ => {
                if (c.lookupLocal("self")) |l| {
                    e.res = .{ .local = l.slot };
                    return l.ty;
                }
                c.err("E211", e.span, "pass the value as a parameter, or move the function into the struct as a method", "`self` only exists inside a method", .{});
                return T.invalid;
            },
            .ident => |name| {
                if (c.lookupLocal(name)) |l| {
                    e.res = .{ .local = l.slot };
                    return l.ty;
                }
                if (c.const_by_name.get(name)) |k| {
                    e.res = .{ .global_const = k };
                    return c.consts.items[k].ty;
                }
                if (c.func_by_name.get(name)) |_| {
                    c.err("E212", e.span, c.hint("call it: `{s}(...)`; to pass behaviour, use a closure `|x| {s}(x)`", .{ name, name }), "`{s}` is a function, not a value", .{name});
                    return T.invalid;
                }
                if (c.type_by_name.get(name)) |_| {
                    c.err("E212", e.span, "build a value of it: `Name { field: ... }` for a struct, `Name.variant` for an enum", "`{s}` is a type, not a value", .{name});
                    return T.invalid;
                }
                if (c.broken.contains(name)) return T.invalid;
                c.unknownName(name, e.span);
                return T.invalid;
            },
            .list => |items| {
                var elem: ?Id = null;
                if (want) |w| if (c.types.get(w) == .list) {
                    elem = c.types.get(w).list;
                };
                if (items.len == 0) {
                    if (elem) |el| return c.types.list(el) catch T.invalid;
                    c.err("E213", e.span, "give it a type: `let xs: List[Int] = []`", "an empty list needs a type", .{});
                    return T.invalid;
                }
                for (items) |it| {
                    const t = c.itemValue(it, c.checkExpr(it, elem), "list");
                    if (t == T.invalid) continue;
                    if (elem) |el| {
                        c.expectType(it, t, el, "every item of the list");
                    } else if (t == T.none_lit or c.types.get(t) == .optional) {
                        c.err("E112", it.span, "keep only the present values: `if let v = x { xs.push(v) }`", "list items can't be optional: `xs.get(i)` would give an optional of an optional", .{});
                        return T.invalid;
                    } else elem = t;
                }
                return c.types.list(elem orelse return T.invalid) catch T.invalid;
            },
            .map => |entries| {
                var kt: ?Id = null;
                var vt: ?Id = null;
                if (want) |w| if (c.types.get(w) == .map) {
                    kt = c.types.get(w).map.k;
                    vt = c.types.get(w).map.v;
                };
                if (entries.len == 0) {
                    if (kt != null and vt != null) return c.types.map(kt.?, vt.?) catch T.invalid;
                    c.err("E213", e.span, "give it a type: `let m: Map[Str, Int] = {}`", "an empty map needs a type", .{});
                    return T.invalid;
                }
                for (entries) |en| {
                    const k = c.itemValue(en.key, c.checkExpr(en.key, kt), "map");
                    if (kt) |x| c.expectType(en.key, k, x, "every key") else if (k != T.invalid) {
                        if (!c.types.isMapKey(k)) c.err("E111", en.key.span, "use Int, Str or Bool keys", "a map key can't be `{s}`", .{c.tname(k)});
                        kt = k;
                    }
                    const v = c.itemValue(en.value, c.checkExpr(en.value, vt), "map");
                    if (vt) |x| c.expectType(en.value, v, x, "every value") else if (v != T.invalid) {
                        if (v == T.none_lit or c.types.get(v) == .optional) {
                            c.err("E112", en.value.span, "leave the key out for a missing value; `m.get(k)` gives `none` for it", "map values can't be optional: `m.get(k)` would give an optional of an optional", .{});
                            return T.invalid;
                        }
                        vt = v;
                    }
                }
                return c.types.map(kt orelse return T.invalid, vt orelse return T.invalid) catch T.invalid;
            },
            .unary => |u| {
                switch (u.op) {
                    .not => {
                        c.expectBool(u.operand, "the operand of `not`");
                        return T.bool_;
                    },
                    .neg => {
                        const t = c.checkExpr(u.operand, want);
                        if (t == T.int or t == T.float or t == T.invalid) return t;
                        c.err("E220", e.span, "convert it to a number first, e.g. `s.to_int() ?? 0`", "`-` needs an Int or a Float, not `{s}`", .{c.tname(t)});
                        return T.invalid;
                    },
                }
            },
            .binary => |b| {
                if (b.op == .@"and" or b.op == .@"or") {
                    c.expectBool(b.lhs, "the left side of `and`/`or`");
                    c.expectBool(b.rhs, "the right side of `and`/`or`");
                    return T.bool_;
                }
                const lt = c.checkExpr(b.lhs, null);
                const rt = c.checkExpr(b.rhs, if (lt != T.invalid and lt != T.none_lit) lt else null);
                if (lt == T.invalid or rt == T.invalid) return if (isCompare(b.op)) T.bool_ else T.invalid;
                switch (b.op) {
                    .eq, .ne => {
                        // `x == none` on an optional is allowed
                        const lo = c.types.get(lt) == .optional;
                        const ro = c.types.get(rt) == .optional;
                        if ((lo and rt == T.none_lit) or (ro and lt == T.none_lit)) return T.bool_;
                        if (lt == T.none_lit and rt == T.none_lit) {
                            c.err("E221", e.span, c.hint("write `{s}`; to test a value, compare an optional with `none`: `x == none`", .{if (b.op == .eq) "true" else "false"}), "comparing `none` with `none` is always {s}", .{if (b.op == .eq) "true" else "false"});
                            return T.bool_;
                        }
                        if (lt == T.none_lit or rt == T.none_lit) {
                            c.err("E221", e.span, "only optionals (`T?`) can be `none`", "comparing a `{s}` with `none` is always {s}", .{ c.tname(if (lt == T.none_lit) rt else lt), if (b.op == .eq) "false" else "true" });
                            return T.bool_;
                        }
                        if (lt != rt) {
                            c.err("E221", e.span, c.compareHint(lt, rt) orelse "compare two values of the same type", "can't compare `{s}` with `{s}`", .{ c.tname(lt), c.tname(rt) });
                        } else if (!c.types.isEquatable(lt)) {
                            c.err("E221", e.span, "compare a field instead, e.g. `a.id == b.id`", "values of type `{s}` can't be compared", .{c.tname(lt)});
                        }
                        return T.bool_;
                    },
                    .lt, .le, .gt, .ge => {
                        if (lt != rt) {
                            c.err("E221", e.span, c.compareHint(lt, rt) orelse "compare two values of the same type", "can't compare `{s}` with `{s}`", .{ c.tname(lt), c.tname(rt) });
                        } else if (!c.types.isOrdered(lt)) {
                            c.err("E221", e.span, "order by a number or text instead, e.g. `a.len() < b.len()` or `a.name < b.name`", "`{s}` only works on Int, Float and Str, not `{s}`", .{ b.op.text(), c.tname(lt) });
                        }
                        return T.bool_;
                    },
                    else => return c.arith(b.op, lt, rt, e.span, b.lhs, b.rhs),
                }
            },
            .call => |call| return c.checkCall(e, call.callee, call.args, want),
            .field => |f| return c.checkField(e, f.obj, f.name, f.name_span),
            .index => |ix| {
                const ot = c.checkExpr(ix.obj, null);
                switch (c.types.get(ot)) {
                    .list => |el| {
                        const it = c.checkExpr(ix.index, T.int);
                        if (ix.index.kind == .int and ix.index.kind.int < 0) {
                            c.err("E172", ix.index.span, "count from the end explicitly: `xs[xs.len() - 1]`, or use `xs.last()`", "a List index can't be negative", .{});
                        }
                        if (it != T.int and it != T.invalid) {
                            const h: ?[]const u8 = if (it == T.float) "use `//` for whole-number division, or `Int(x)`" else null;
                            c.err("E170", ix.index.span, h orelse "use an Int position", "a List index must be an Int, not `{s}`", .{c.tname(it)});
                        }
                        return el;
                    },
                    .map => |m| {
                        const kt = c.checkExpr(ix.index, m.k);
                        c.expectType(ix.index, kt, m.k, "the key");
                        return m.v;
                    },
                    .str => {
                        _ = c.checkExpr(ix.index, T.int);
                        c.err("E171", e.span, "take a slice: `s[i..i+1]`", "a Str can't be indexed by position", .{});
                        return T.invalid;
                    },
                    .optional => {
                        _ = c.checkExpr(ix.index, null);
                        c.err("E171", ix.obj.span, "unwrap it first: `if let v = x { ... }` or `x ?? default`", "this is optional (`{s}`) and may be `none`", .{c.tname(ot)});
                        return T.invalid;
                    },
                    .invalid => {
                        _ = c.checkExpr(ix.index, null);
                        return T.invalid;
                    },
                    else => {
                        _ = c.checkExpr(ix.index, null);
                        c.err("E171", e.span, "index a List (`xs[i]`) or a Map (`m[k]`)", "`{s}` can't be indexed", .{c.tname(ot)});
                        return T.invalid;
                    },
                }
            },
            .slice => |sl| {
                const ot = c.checkExpr(sl.obj, null);
                if (sl.lo) |lo| {
                    const t = c.checkExpr(lo, T.int);
                    if (t != T.int and t != T.invalid) c.err("E170", lo.span, "use Int bounds; `Int(x)` truncates a Float", "slice bounds must be Ints", .{});
                }
                if (sl.hi) |hi| {
                    const t = c.checkExpr(hi, T.int);
                    if (t != T.int and t != T.invalid) c.err("E170", hi.span, "use Int bounds; `Int(x)` truncates a Float", "slice bounds must be Ints", .{});
                }
                switch (c.types.get(ot)) {
                    .list, .str, .invalid => return ot,
                    else => {
                        c.err("E171", e.span, "slice a List or a Str: `xs[a..b]`", "`{s}` can't be sliced", .{c.tname(ot)});
                        return T.invalid;
                    },
                }
            },
            .try_ => |inner| {
                const t = c.checkExpr(inner, null);
                const f = c.cur;
                switch (c.types.get(t)) {
                    .fallible => |ok| {
                        if (f == null or !f.?.fallible) {
                            const fname = if (f) |x| x.decl.name else "this";
                            c.err("E230", e.span, c.hint("mark the function as able to fail: `fn {s}(...) -> T!` (or `fn main()!`), or use `?? default` / `match` here", .{fname}), "`?` hands the error up, but `{s}` can't fail", .{fname});
                        }
                        return ok;
                    },
                    .optional => {
                        c.err("E231", e.span, "use `x ?? default`, or `if let v = x { ... }`", "`?` is for calls that can fail; this is an optional", .{});
                        return c.types.get(t).optional;
                    },
                    .invalid => return T.invalid,
                    else => {
                        c.err("E231", e.span, "remove the `?`", "this can't fail, so `?` does nothing", .{});
                        return t;
                    },
                }
            },
            .default => |d| {
                const lt = c.checkExpr(d.lhs, null);
                const inner: Id = switch (c.types.get(lt)) {
                    .optional => |o| o,
                    .fallible => |o| o,
                    .invalid => {
                        _ = c.checkExpr(d.rhs, null);
                        return T.invalid;
                    },
                    .none_lit => {
                        c.err("E232", d.lhs.span, "write the right side directly", "`none ?? x` is just `x`", .{});
                        return c.checkExpr(d.rhs, want);
                    },
                    else => {
                        _ = c.checkExpr(d.rhs, null);
                        c.err("E232", e.span, "remove `?? ...`: the left side is never empty", "`??` needs an optional or a call that can fail on the left, but this is `{s}`", .{c.tname(lt)});
                        return lt;
                    },
                };
                const rt = c.checkExpr(d.rhs, inner);
                c.expectType(d.rhs, rt, inner, "the fallback after `??`");
                return inner;
            },
            .struct_lit => |sl| {
                const sid = c.type_by_name.get(sl.name) orelse {
                    if (!c.broken.contains(sl.name)) c.err("E240", e.span, c.suggest(sl.name, typeCandidates(c)) orelse c.typeFix(), "unknown struct `{s}`", .{sl.name});
                    for (sl.fields) |f| _ = c.checkExpr(f.value, null);
                    return T.invalid;
                };
                if (c.types.get(sid) != .struct_) {
                    c.err("E240", e.span, c.hint("build an enum value with `{s}.variant(...)`", .{sl.name}), "`{s}` is an enum, not a struct", .{sl.name});
                    return T.invalid;
                }
                const info = c.types.structs.items[c.types.get(sid).struct_];
                const seen = c.arena.alloc(bool, info.field_names.len) catch return T.invalid;
                @memset(seen, false);
                for (sl.fields) |f| {
                    const idx = indexOf(info.field_names, f.name) orelse {
                        c.err("E241", f.name_span, c.suggest(f.name, info.field_names) orelse c.oneOf("fields", info.field_names), "`{s}` has no field `{s}`", .{ sl.name, f.name });
                        _ = c.checkExpr(f.value, null);
                        continue;
                    };
                    if (seen[idx]) c.err("E241", f.name_span, "remove one of them", "field `{s}` is given twice", .{f.name});
                    seen[idx] = true;
                    const vt = c.checkExpr(f.value, info.field_types[idx]);
                    c.expectType(f.value, vt, info.field_types[idx], "this field");
                }
                for (seen, 0..) |ok, i| if (!ok) {
                    c.err("E242", e.span, c.hint("add `{s}: ...`", .{info.field_names[i]}), "field `{s}` is missing", .{info.field_names[i]});
                };
                return sid;
            },
            .closure => {
                c.err("E250", e.span, "a closure is only allowed as the argument of `sort_by_key`, e.g. `xs.sort_by_key(|x| x.size)`", "a closure can't be used here", .{});
                return T.invalid;
            },
            .fail => |msg| {
                const t = c.checkExpr(msg, T.str);
                if (t != T.str and t != T.invalid) c.err("E251", msg.span, "pass a message: `fail(\"...\")`", "`fail` takes a Str, not `{s}`", .{c.tname(t)});
                const f = c.cur;
                if (f == null or !f.?.fallible) {
                    const fname = if (f) |x| x.decl.name else "this";
                    c.err("E252", e.span, c.hint("mark it: `fn {s}(...) -> T!` (or `fn main()!`)", .{fname}), "`fail` is only allowed in a function that can fail, and `{s}` can't", .{fname});
                }
                return T.never;
            },
        }
    }

    fn compareHint(c: *Checker, a: Id, b: Id) ?[]const u8 {
        if ((a == T.int and b == T.float) or (a == T.float and b == T.int)) return "convert one side: `Float(n)`";
        if ((a == T.int and b == T.str) or (a == T.str and b == T.int)) return "parse the string first: `s.to_int() ?? 0`, or compare with a number literal";
        if (c.types.get(a) == .optional or c.types.get(b) == .optional) return "unwrap the optional first: `x ?? default` or `if let v = x`";
        return null;
    }

    fn arith(c: *Checker, op: ast.BinOp, lt: Id, rt: Id, s: Span, lhs: *Expr, rhs: *Expr) Id {
        if (lt == T.never or rt == T.never) {
            // `bad() + fail("x")`: the result never exists, but `bad()` still runs first, and its
            // error must be handled
            const other, const other_t = if (lt == T.never) .{ rhs, rt } else .{ lhs, lt };
            if (c.isFallible(other_t)) {
                c.err("E142", other.span, "add `?` to hand the error up, `?? default` to use a fallback, or `match` on ok/err", "this call can fail and the error isn't handled", .{});
            }
            return T.never;
        }
        if (op == .add and lt == T.str and rt == T.str) return T.str;
        if (op == .add and lt == rt and c.types.get(lt) == .list) return lt;
        // `/` on Ints truncates toward zero and `%` is the matching remainder (Go, Rust, C);
        // on Floats `/` is ordinary division and `%` truncates too.
        if (lt == T.int and rt == T.int) return T.int;
        if (lt == T.float and rt == T.float) return T.float;
        var h: ?[]const u8 = null;
        if ((lt == T.int and rt == T.float) or (lt == T.float and rt == T.int)) {
            h = "convert the Int: `Float(n)`";
        } else if (lt == T.str or rt == T.str) {
            h = if (op == .add) "use interpolation: `\"text {value}\"`, or `Str(x)`" else null;
        } else if (c.types.get(lt) == .optional or c.types.get(rt) == .optional) {
            h = "unwrap the optional first: `(x ?? 0)` or `if let v = x`";
        } else if (c.types.get(lt) == .fallible or c.types.get(rt) == .fallible) {
            h = "handle the error first: `?` or `?? default`";
        }
        c.err("E261", s, h orelse "use two Ints or two Floats; `+` also joins two Strs or two Lists", "`{s}` doesn't work on `{s}` and `{s}`", .{ op.text(), c.tname(lt), c.tname(rt) });
        return T.invalid;
    }

    fn checkField(c: *Checker, e: *Expr, obj: *Expr, name: []const u8, name_span: Span) Id {
        // `Shape.empty`: a variant with no fields
        if (obj.kind == .ident) {
            if (c.lookupLocal(obj.kind.ident) == null) if (c.type_by_name.get(obj.kind.ident)) |tid| {
                switch (c.types.get(tid)) {
                    .enum_ => |ei| {
                        const info = c.types.enums.items[ei];
                        const vi = variantIndex(info, name) orelse {
                            c.err("E182", name_span, c.suggest(name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ info.name, name });
                            return T.invalid;
                        };
                        if (info.variants[vi].field_types.len > 0) {
                            c.err("E243", e.span, c.hint("build it with its fields: `{s}.{s}`", .{ info.name, c.variantShape(info.variants[vi]) }), "variant `{s}` needs its fields", .{name});
                        }
                        e.res = .{ .variant = .{ .enum_ty = tid, .index = vi } };
                        return tid;
                    },
                    else => {
                        c.err("E244", e.span, "build a value first, then read the field from it", "`{s}` is a type; build a value with `{s} {{ ... }}`", .{ obj.kind.ident, obj.kind.ident });
                        return T.invalid;
                    },
                }
            };
        }
        const ot = c.checkExpr(obj, null);
        switch (c.types.get(ot)) {
            .struct_ => |si| {
                const info = c.types.structs.items[si];
                if (indexOf(info.field_names, name)) |idx| {
                    e.res = .{ .field = @intCast(idx) };
                    return info.field_types[idx];
                }
                if (info.methods.get(name)) |_| {
                    c.err("E245", e.span, c.hint("call it: `.{s}()`", .{name}), "`{s}` is a method", .{name});
                    return T.invalid;
                }
                c.err("E245", name_span, c.suggest(name, info.field_names) orelse c.oneOf("fields", info.field_names), "`{s}` has no field `{s}`", .{ info.name, name });
                return T.invalid;
            },
            .err => {
                if (std.mem.eql(u8, name, "message")) {
                    e.res = .{ .field = 0 };
                    return T.str;
                }
                c.err("E245", name_span, "use `e.message`", "an error has only `.message`", .{});
                return T.invalid;
            },
            .invalid => return T.invalid,
            .optional => {
                c.err("E245", obj.span, "unwrap it first: `if let v = x { v.field }`", "this is optional (`{s}`) and may be `none`", .{c.tname(ot)});
                return T.invalid;
            },
            .fallible => {
                c.err("E245", obj.span, "handle the error first: `?` or `?? default`", "this call can fail; its result isn't available yet", .{});
                return T.invalid;
            },
            else => {
                if (c.methodSig(ot, name) != null) {
                    c.err("E245", e.span, c.hint("call it: `.{s}()`", .{name}), "`{s}` is a method", .{name});
                } else {
                    c.err("E245", name_span, c.methodHint(ot, name) orelse c.hint("`{s}` has no fields; its methods are in `rite spec`", .{c.tname(ot)}), "`{s}` has no field `{s}`", .{ c.tname(ot), name });
                }
                return T.invalid;
            },
        }
    }

    fn checkArgs(c: *Checker, call_span: Span, what: []const u8, args: []*Expr, params: []const Id) void {
        if (args.len != params.len) {
            c.err("E270", call_span, c.hint("pass {d} argument(s), in the declared order", .{params.len}), "{s} takes {d} argument(s), but {d} were given", .{ what, params.len, args.len });
            for (args) |a| _ = c.checkExpr(a, null);
            return;
        }
        for (args, params) |a, p| {
            const t = c.checkExpr(a, p);
            c.expectType(a, t, p, "this argument");
        }
    }

    fn checkCall(c: *Checker, e: *Expr, callee: *Expr, args: []*Expr, want: ?Id) Id {
        _ = want;
        switch (callee.kind) {
            .ident => |name| {
                if (c.lookupLocal(name) != null) {
                    c.err("E271", callee.span, c.hint("use it without `()`: `{s}`", .{name}), "`{s}` is a variable, not a function", .{name});
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                }
                if (c.func_by_name.get(name)) |fid| {
                    const f = c.funcs.items[fid];
                    callee.res = .{ .func = fid };
                    c.checkArgs(e.span, name, args, f.params);
                    return if (f.fallible) c.types.fallible(f.ret) catch T.invalid else f.ret;
                }
                if (std.mem.eql(u8, name, "print")) {
                    callee.res = .{ .builtin = .print };
                    if (args.len != 1) {
                        c.err("E270", e.span, "print one value; join several with interpolation: `print(\"{a} {b}\")`", "`print` takes 1 argument, but {d} were given", .{args.len});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.unit;
                    }
                    const t = c.checkExpr(args[0], null);
                    if (t == T.unit) c.err("E210", args[0].span, "call it on its own line first", "this returns nothing, so there's nothing to print", .{});
                    if (c.isFallible(t)) c.err("E142", args[0].span, "add `?` or `?? default`", "this call can fail and the error isn't handled", .{});
                    return T.unit;
                }
                if (std.mem.eql(u8, name, "Int") or std.mem.eql(u8, name, "Float") or std.mem.eql(u8, name, "Str")) {
                    if (args.len != 1) {
                        c.err("E270", e.span, "pass exactly one value", "`{s}(...)` takes 1 argument", .{name});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    }
                    const t = c.checkExpr(args[0], null);
                    if (t == T.invalid) return if (name[0] == 'I') T.int else if (name[0] == 'F') T.float else T.str;
                    if (name[0] == 'I') {
                        callee.res = .{ .conversion = .to_int };
                        if (t == T.str) c.err("E272", e.span, "parse it: `s.to_int() ?? 0` (a string may not be a number)", "`Int(...)` can't take a Str", .{}) else if (t != T.float and t != T.int and t != T.bool_) c.err("E272", e.span, "`Int(...)` takes a Float (truncating), a Bool or an Int", "`Int(...)` can't take a `{s}`", .{c.tname(t)});
                        return T.int;
                    }
                    if (name[0] == 'F') {
                        callee.res = .{ .conversion = .to_float };
                        if (t == T.str) c.err("E272", e.span, "parse it: `s.to_float() ?? 0.0`", "`Float(...)` can't take a Str", .{}) else if (t != T.int and t != T.float) c.err("E272", e.span, "`Float(...)` takes an Int or a Float", "`Float(...)` can't take a `{s}`", .{c.tname(t)});
                        return T.float;
                    }
                    callee.res = .{ .conversion = .to_str };
                    if (t == T.unit or c.isFallible(t) or c.types.get(t) == .closure) c.err("E272", e.span, "handle the error first (`?` or `?? default`), or call it on its own line", "`Str(...)` can't take this", .{});
                    return T.str;
                }
                if (c.type_by_name.get(name)) |tid| {
                    const h = switch (c.types.get(tid)) {
                        .struct_ => c.hint("build it with `{s} {{ field: value, ... }}`", .{name}),
                        else => c.hint("build it with `{s}.variant(...)`", .{name}),
                    };
                    c.err("E273", callee.span, h, "`{s}` is a type, not a function", .{name});
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                }
                if (c.broken.contains(name)) {
                    // declared, but didn't parse: the syntax error already covers it
                } else if (builtinFreeHint(name)) |h| {
                    c.err("E274", callee.span, h, "rite has no `{s}(...)` function", .{name});
                } else {
                    c.unknownName(name, callee.span);
                }
                for (args) |a| _ = c.checkExpr(a, null);
                return T.invalid;
            },
            .field => |f| {
                // enum constructor: `Shape.circle(1.0)`
                if (f.obj.kind == .ident and c.lookupLocal(f.obj.kind.ident) == null) {
                    if (c.type_by_name.get(f.obj.kind.ident)) |tid| {
                        if (c.types.get(tid) == .enum_) {
                            const info = c.types.enums.items[c.types.get(tid).enum_];
                            const vi = variantIndex(info, f.name) orelse {
                                c.err("E182", f.name_span, c.suggest(f.name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ info.name, f.name });
                                for (args) |a| _ = c.checkExpr(a, null);
                                return T.invalid;
                            };
                            callee.res = .{ .variant = .{ .enum_ty = tid, .index = vi } };
                            const v = info.variants[vi];
                            if (v.field_types.len == 0) {
                                c.err("E243", e.span, c.hint("write `{s}.{s}` without `()`", .{ info.name, v.name }), "variant `{s}` has no fields", .{v.name});
                                return tid;
                            }
                            c.checkArgs(e.span, f.name, args, v.field_types);
                            return tid;
                        }
                    }
                }
                const ot = c.checkExpr(f.obj, null);
                switch (c.types.get(ot)) {
                    .struct_ => |si| {
                        const info = c.types.structs.items[si];
                        if (info.methods.get(f.name)) |fid| {
                            const m = c.funcs.items[fid];
                            if (!m.decl.has_self) {
                                c.err("E275", f.name_span, c.hint("add `self` as its first parameter: `fn {s}(self, ...)`", .{f.name}), "`{s}` doesn't take `self`, so it can't be called on a value", .{f.name});
                            }
                            callee.res = .{ .method = .{ .func = fid } };
                            if (m.decl.self_mutable) c.requireMutable(f.obj, c.hint("calling `{s}` (a `var self` method)", .{f.name}) orelse "this call");
                            c.checkArgs(e.span, f.name, args, m.params);
                            return if (m.fallible) c.types.fallible(m.ret) catch T.invalid else m.ret;
                        }
                        if (indexOf(info.field_names, f.name)) |_| {
                            c.err("E275", e.span, c.hint("read it without `()`: `.{s}`", .{f.name}), "`{s}` is a field, not a method", .{f.name});
                        } else {
                            var names: std.ArrayList([]const u8) = .empty;
                            for (info.methods.keys()) |k| names.append(c.arena, k) catch {};
                            c.err("E276", f.name_span, c.suggest(f.name, names.items) orelse c.oneOf("methods", names.items), "`{s}` has no method `{s}`", .{ info.name, f.name });
                        }
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    },
                    .invalid => {
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    },
                    .optional => {
                        c.err("E276", f.obj.span, c.hint("unwrap it first: `if let v = x {{ v.{s}(...) }}` or `(x ?? default).{s}(...)`", .{ f.name, f.name }), "this is optional (`{s}`) and may be `none`", .{c.tname(ot)});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    },
                    .fallible => {
                        c.err("E276", f.obj.span, "handle the error first: `x()?.method()` or `(x() ?? default).method()`", "this call can fail; its result isn't available yet", .{});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    },
                    else => {},
                }
                const sig = c.methodSig(ot, f.name) orelse {
                    c.err("E276", f.name_span, c.methodHint(ot, f.name) orelse c.hint("`{s}` has no such method; its methods are in `rite spec`", .{c.tname(ot)}), "`{s}` has no method `{s}`", .{ c.tname(ot), f.name });
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                };
                callee.res = .{ .builtin = sig.builtin };
                switch (sig.builtin) {
                    .list_push, .list_pop, .list_sort, .list_sort_by_key, .list_reverse, .map_remove => c.requireMutable(f.obj, c.hint("`{s}`", .{f.name}) orelse "this call"),
                    else => {},
                }
                if (sig.closure) {
                    // sort_by_key(|x| x.size): the parameter gets the element type
                    if (args.len != 1 or args[0].kind != .closure) {
                        c.err("E277", e.span, "pass a closure: `xs.sort_by_key(|x| x.size)`", "`sort_by_key` takes one closure that gives the key to sort by", .{});
                        for (args) |a| if (a.kind != .closure) {
                            _ = c.checkExpr(a, null);
                        };
                        return T.unit;
                    }
                    const cl = &args[0].kind.closure;
                    if (cl.params.len != 1) {
                        c.err("E277", args[0].span, "write `|x| key`; for descending order sort, then `reverse()`", "the closure takes 1 parameter", .{});
                        return T.unit;
                    }
                    const elem = sig.params[0];
                    c.pushScope();
                    for (cl.params) |*p| {
                        var pt = elem;
                        if (p.ty) |te| {
                            pt = c.resolveType(te);
                            if (pt != elem and pt != T.invalid) c.err("E201", te.span, c.hint("write `{s}`, or leave the type out", .{c.tname(elem)}), "the parameter should be `{s}`", .{c.tname(elem)});
                        }
                        p.slot = c.declare(p.name, p.span, elem, .param);
                    }
                    const kt = c.checkExpr(cl.body, null);
                    if (kt != T.invalid and !c.types.isOrdered(kt)) {
                        c.err("E277", cl.body.span, "give an Int, Float or Str key, e.g. `|x| x.size` or `|x| x.name`", "the key must be Int, Float or Str, not `{s}`", .{c.tname(kt)});
                    }
                    c.popScope();
                    args[0].ty = c.types.closure(&.{elem}, kt) catch T.invalid;
                    return T.unit;
                }
                c.checkArgs(e.span, f.name, args, sig.params);
                if (sig.builtin == .list_sort or sig.builtin == .list_contains) {
                    const el = c.types.get(ot).list;
                    if (sig.builtin == .list_sort and !c.types.isOrdered(el)) {
                        c.err("E278", e.span, "use `sort_by_key(|x| x.field)` and say what to sort by", "`sort` needs Int, Float or Str items, not `{s}`", .{c.tname(el)});
                    }
                    if (sig.builtin == .list_contains and !c.types.isEquatable(el)) {
                        c.err("E278", e.span, "loop and compare a field instead, e.g. `x.id == wanted`", "items of type `{s}` can't be compared", .{c.tname(el)});
                    }
                }
                return sig.ret;
            },
            else => {
                _ = c.checkExpr(callee, null);
                c.err("E279", callee.span, "only functions and methods are called; remove the `()`", "this can't be called", .{});
                for (args) |a| _ = c.checkExpr(a, null);
                return T.invalid;
            },
        }
    }

    fn methodSig(c: *Checker, recv: Id, name: []const u8) ?MethodSig {
        const eq = std.mem.eql;
        const ty = c.types.get(recv);
        const opt_int = c.types.optional(T.int) catch return null;
        switch (ty) {
            .str => {
                const strs = c.types.list(T.str) catch return null;
                if (eq(u8, name, "len")) return .{ .builtin = .str_len, .params = &.{}, .ret = T.int };
                if (eq(u8, name, "upper_ascii")) return .{ .builtin = .str_upper, .params = &.{}, .ret = T.str };
                if (eq(u8, name, "lower_ascii")) return .{ .builtin = .str_lower, .params = &.{}, .ret = T.str };
                if (eq(u8, name, "trim")) return .{ .builtin = .str_trim, .params = &.{}, .ret = T.str };
                if (eq(u8, name, "starts_with")) return .{ .builtin = .str_starts_with, .params = &.{T.str}, .ret = T.bool_ };
                if (eq(u8, name, "ends_with")) return .{ .builtin = .str_ends_with, .params = &.{T.str}, .ret = T.bool_ };
                if (eq(u8, name, "contains")) return .{ .builtin = .str_contains, .params = &.{T.str}, .ret = T.bool_ };
                if (eq(u8, name, "find")) return .{ .builtin = .str_find, .params = &.{T.str}, .ret = opt_int };
                if (eq(u8, name, "split")) return .{ .builtin = .str_split, .params = &.{T.str}, .ret = strs };
                if (eq(u8, name, "lines")) return .{ .builtin = .str_lines, .params = &.{}, .ret = strs };
                if (eq(u8, name, "replace")) return .{ .builtin = .str_replace, .params = &.{ T.str, T.str }, .ret = T.str };
                if (eq(u8, name, "to_int")) return .{ .builtin = .str_to_int, .params = &.{}, .ret = opt_int };
                if (eq(u8, name, "to_float")) return .{ .builtin = .str_to_float, .params = &.{}, .ret = c.types.optional(T.float) catch return null };
            },
            .list => |el| {
                const opt_el = c.types.optional(el) catch return null;
                const p1 = c.arena.alloc(Id, 1) catch return null;
                p1[0] = el;
                if (eq(u8, name, "len")) return .{ .builtin = .list_len, .params = &.{}, .ret = T.int };
                if (eq(u8, name, "push")) return .{ .builtin = .list_push, .params = p1, .ret = T.unit };
                if (eq(u8, name, "pop")) return .{ .builtin = .list_pop, .params = &.{}, .ret = opt_el };
                if (eq(u8, name, "get")) return .{ .builtin = .list_get, .params = &.{T.int}, .ret = opt_el };
                if (eq(u8, name, "first")) return .{ .builtin = .list_first, .params = &.{}, .ret = opt_el };
                if (eq(u8, name, "last")) return .{ .builtin = .list_last, .params = &.{}, .ret = opt_el };
                if (eq(u8, name, "contains")) return .{ .builtin = .list_contains, .params = p1, .ret = T.bool_ };
                if (eq(u8, name, "sort")) return .{ .builtin = .list_sort, .params = &.{}, .ret = T.unit };
                if (eq(u8, name, "sort_by_key")) return .{ .builtin = .list_sort_by_key, .params = p1, .ret = T.unit, .closure = true };
                if (eq(u8, name, "reverse")) return .{ .builtin = .list_reverse, .params = &.{}, .ret = T.unit };
                if (eq(u8, name, "join") and el == T.str) return .{ .builtin = .list_join, .params = &.{T.str}, .ret = T.str };
            },
            .map => |m| {
                const pk = c.arena.alloc(Id, 1) catch return null;
                pk[0] = m.k;
                if (eq(u8, name, "len")) return .{ .builtin = .map_len, .params = &.{}, .ret = T.int };
                if (eq(u8, name, "get")) return .{ .builtin = .map_get, .params = pk, .ret = c.types.optional(m.v) catch return null };
                if (eq(u8, name, "has")) return .{ .builtin = .map_has, .params = pk, .ret = T.bool_ };
                if (eq(u8, name, "remove")) return .{ .builtin = .map_remove, .params = pk, .ret = T.unit };
                if (eq(u8, name, "keys")) return .{ .builtin = .map_keys, .params = &.{}, .ret = c.types.list(m.k) catch return null };
                if (eq(u8, name, "values")) return .{ .builtin = .map_values, .params = &.{}, .ret = c.types.list(m.v) catch return null };
            },
            else => {},
        }
        return null;
    }

    /// A fix for a method name that doesn't exist: other languages' spellings first, then the
    /// closest real method.
    fn methodHint(c: *Checker, recv: Id, name: []const u8) ?[]const u8 {
        const ty = c.types.get(recv);
        const pairs = [_][2][]const u8{
            .{ "append", "push" },          .{ "add", "push" },            .{ "startswith", "starts_with" },
            .{ "startsWith", "starts_with" }, .{ "endswith", "ends_with" }, .{ "endsWith", "ends_with" },
            .{ "strip", "trim" },           .{ "lstrip", "trim" },         .{ "rstrip", "trim" },
            .{ "trim_start", "trim" },      .{ "trim_end", "trim" },       .{ "toUpperCase", "upper_ascii" },
            .{ "toLowerCase", "lower_ascii" }, .{ "to_upper", "upper_ascii" }, .{ "to_lower", "lower_ascii" },
            .{ "upper", "upper_ascii" },    .{ "lower", "lower_ascii" },   .{ "sort_by", "sort_by_key" },
            .{ "sort_by_key_desc", "sort_by_key" }, .{ "at", "get" },
            .{ "includes", "contains" },    .{ "index", "find" },          .{ "indexOf", "find" },
            .{ "splitlines", "lines" },     .{ "length", "len" },          .{ "size", "len" },
            .{ "count", "len" },            .{ "has_key", "has" },         .{ "contains_key", "has" },
            .{ "delete", "remove" },        .{ "parse", "to_int" },        .{ "isdigit", "to_int" },
        };
        for (pairs) |pr| if (std.mem.eql(u8, pr[0], name) and c.methodSig(recv, pr[1]) != null) {
            return c.hint("use `.{s}(...)`", .{pr[1]});
        };
        if (std.mem.eql(u8, name, "items") and ty == .map) return "loop with `for (k, v) in m`";
        if (std.mem.eql(u8, name, "extend") and ty == .list) return "join lists with `a + b`, or push in a loop";
        if (std.mem.eql(u8, name, "format")) return "use interpolation: `\"{x}\"`";
        var names: std.ArrayList([]const u8) = .empty;
        const all = [_][]const u8{ "len", "upper_ascii", "lower_ascii", "trim", "starts_with", "ends_with", "contains", "find", "split", "lines", "replace", "to_int", "to_float", "push", "pop", "first", "last", "sort", "sort_by_key", "reverse", "join", "get", "has", "remove", "keys", "values" };
        for (all) |m| if (c.methodSig(recv, m) != null) names.append(c.arena, m) catch {};
        return c.suggest(name, names.items);
    }

    /// The fix for an unknown type name when no declared one is close.
    fn typeFix(c: *Checker) ?[]const u8 {
        var names: std.ArrayList(u8) = .empty;
        var it = c.type_by_name.keyIterator();
        while (it.next()) |k| names.print(c.arena, ", `{s}`", .{k.*}) catch return null;
        return c.hint("use one of `Int`, `Float`, `Bool`, `Str`, `List[T]`, `Map[K, V]`{s}, or declare it with `struct` or `enum`", .{names.items});
    }

    /// "its fields are: `a`, `b`" (or "it has no fields"), for a fix when nothing is close
    fn oneOf(c: *Checker, what: []const u8, names: []const []const u8) ?[]const u8 {
        if (names.len == 0) return c.hint("it has no {s}", .{what});
        var buf: std.ArrayList(u8) = .empty;
        for (names, 0..) |n, i| {
            if (i > 0) buf.appendSlice(c.arena, ", ") catch return null;
            buf.print(c.arena, "`{s}`", .{n}) catch return null;
        }
        return c.hint("its {s} are: {s}", .{ what, buf.items });
    }

    fn unknownName(c: *Checker, name: []const u8, s: Span) void {
        const seen = c.unknown_seen.getOrPut(c.arena, name) catch return;
        if (seen.found_existing) return;
        if (builtinFreeHint(name)) |h| {
            c.err("E274", s, h, "rite has no `{s}`", .{name});
            return;
        }
        var cands: std.ArrayList([]const u8) = .empty;
        for (c.locals.items) |l| cands.append(c.arena, l.name) catch {};
        var it = c.func_by_name.keyIterator();
        while (it.next()) |k| cands.append(c.arena, k.*) catch {};
        var it2 = c.const_by_name.keyIterator();
        while (it2.next()) |k| cands.append(c.arena, k.*) catch {};
        c.err("E290", s, c.suggest(name, cands.items) orelse c.hint("declare it first: `let {s} = ...`", .{name}), "`{s}` isn't declared", .{name});
    }

    /// "did you mean `x`?" using edit distance.
    fn suggest(c: *Checker, name: []const u8, cands: []const []const u8) ?[]const u8 {
        var best: ?[]const u8 = null;
        var best_d: usize = std.math.maxInt(usize);
        for (cands) |cand| {
            if (std.mem.eql(u8, cand, name) or std.mem.eql(u8, cand, "_")) continue;
            const d = editDistance(name, cand);
            if (d < best_d) {
                best_d = d;
                best = cand;
            }
        }
        const limit = @max(1, name.len / 3);
        if (best) |b| if (best_d <= limit or (best_d <= 2 and name.len >= 4)) return c.hint("did you mean `{s}`?", .{b});
        return null;
    }
};

fn assignOpText(op: ast.AssignOp) []const u8 {
    return switch (op) {
        .set => "=",
        .add => "+=",
        .sub => "-=",
        .mul => "*=",
        .div => "/=",
        .mod => "%=",
    };
}

fn isCompare(op: ast.BinOp) bool {
    return switch (op) {
        .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };
}

/// Other languages' free functions, with the rite way to say them.
fn builtinFreeHint(name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "len")) return "use the method: `x.len()`";
    if (eq(u8, name, "str") or eq(u8, name, "String")) return "use `Str(x)`, or interpolation `\"{x}\"`";
    if (eq(u8, name, "int")) return "use `Int(x)` for a Float, or `s.to_int() ?? 0` for a Str";
    if (eq(u8, name, "float")) return "use `Float(n)` for an Int, or `s.to_float() ?? 0.0` for a Str";
    if (eq(u8, name, "range")) return "use a range in the loop: `for i in 0..n`";
    if (eq(u8, name, "sorted")) return "sort in place with `xs.sort()` or `xs.sort_by_key(|x| x.size)`";
    if (eq(u8, name, "enumerate")) return "loop over the index: `for i in 0..xs.len() { let x = xs[i] }`";
    if (eq(u8, name, "isinstance") or eq(u8, name, "type") or eq(u8, name, "typeof")) return "types are known before running; use `match` on an enum to tell cases apart";
    if (eq(u8, name, "println") or eq(u8, name, "printf") or eq(u8, name, "console")) return "use `print(x)`";
    if (eq(u8, name, "input") or eq(u8, name, "open")) return "file and input access arrive with the `fs` module (not in v0)";
    if (eq(u8, name, "null") or eq(u8, name, "nil") or eq(u8, name, "None")) return "write `none`";
    if (eq(u8, name, "True")) return "write `true`";
    if (eq(u8, name, "False")) return "write `false`";
    return null;
}

fn typeCandidates(c: *Checker) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    list.appendSlice(c.arena, &.{ "Int", "Float", "Bool", "Str", "List", "Map" }) catch {};
    var it = c.type_by_name.keyIterator();
    while (it.next()) |k| list.append(c.arena, k.*) catch {};
    return list.items;
}

fn variantNames(c: *Checker, info: T.EnumInfo) []const []const u8 {
    const out = c.arena.alloc([]const u8, info.variants.len) catch return &.{};
    for (info.variants, out) |v, *o| o.* = v.name;
    return out;
}

fn variantIndex(info: T.EnumInfo, name: []const u8) ?u32 {
    for (info.variants, 0..) |v, i| if (std.mem.eql(u8, v.name, name)) return @intCast(i);
    return null;
}

fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

fn isConstExpr(e: *Expr) bool {
    return switch (e.kind) {
        .int, .float, .bool_ => true,
        .string => |parts| blk: {
            for (parts) |p| if (p == .expr and !isConstExpr(p.expr)) break :blk false;
            break :blk true;
        },
        .ident => e.res == .global_const,
        .unary => |u| isConstExpr(u.operand),
        .binary => |b| isConstExpr(b.lhs) and isConstExpr(b.rhs),
        else => false,
    };
}

/// Does running this statement always leave the enclosing block (return, fail, or both branches)?
fn stmtExits(s: *Stmt) bool {
    return switch (s.kind) {
        .return_, .break_, .continue_ => true,
        .expr => |e| e.kind == .fail,
        .if_ => |i| if (i.else_) |e| blockExits(i.then) and blockExits(e) else false,
        .if_let => |i| if (i.else_) |e| blockExits(i.then) and blockExits(e) else false,
        .match => |m| blk: {
            // exhaustiveness is checked separately; here, every arm must leave
            for (m.arms) |a| if (!blockExits(a.body)) break :blk false;
            break :blk true;
        },
        .block => |b| blockExits(b),
        .for_cond => |w| w.cond.kind == .bool_ and w.cond.kind.bool_ and !containsBreak(w.body),
        else => false,
    };
}

fn blockExits(b: ast.Block) bool {
    if (b.stmts.len == 0) return false;
    return stmtExits(b.stmts[b.stmts.len - 1]);
}

fn containsBreak(b: ast.Block) bool {
    for (b.stmts) |s| switch (s.kind) {
        .break_ => return true,
        .if_ => |i| if (containsBreak(i.then) or (i.else_ != null and containsBreak(i.else_.?))) return true,
        .if_let => |i| if (containsBreak(i.then) or (i.else_ != null and containsBreak(i.else_.?))) return true,
        .match => |m| for (m.arms) |a| if (containsBreak(a.body)) return true,
        .block => |bb| if (containsBreak(bb)) return true,
        else => {},
    };
    return false;
}

fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len > 64 or b.len > 64) return 99;
    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// Check a parsed program. `null` when there is any diagnostic (they are in `diags`).
pub fn check(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !?Checked {
    var c: Checker = .{ .arena = arena, .diags = diags, .types = try T.Table.init(arena), .diags_src = src };
    return c.checkProgram(prog);
}

/// The same checking as `check`, for editors: the types, functions, constants and the typed
/// program are returned even when there are diagnostics.
pub fn analyze(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !Analysis {
    var c: Checker = .{ .arena = arena, .diags = diags, .types = try T.Table.init(arena), .diags_src = src };
    const main_id = try c.run(prog);
    return .{
        .prog = prog,
        .types = c.types,
        .funcs = c.funcs.items,
        .consts = c.consts.items,
        .main = main_id,
        .diags = diags.items.items,
    };
}

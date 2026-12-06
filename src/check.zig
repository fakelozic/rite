//! The checker: resolves every name, gives every expression a type, enforces the strict rules,
//! and records where locals live (slots) so the interpreter never looks names up. It reports every
//! problem it finds, each with a code and, wherever possible, the exact fix.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");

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
    /// the file that declares it (`loader.Graph.files` index)
    file: u32 = 0,
};

pub const ConstInfo = struct {
    name: []const u8,
    ty: Id,
    value: *Expr,
    span: Span,
    /// the file that declares it (`loader.Graph.files` index)
    file: u32 = 0,
    /// `pub const`
    public: bool = false,
};

/// How a local came to exist; decides whether it can change and what to say when it can't.
const LocalKind = enum { let_, var_, param, self_, self_mut, loop, bind };

const Local = struct { name: []const u8, ty: Id, kind: LocalKind, span: Span, slot: u32 };

/// A checked program, ready to run. Functions and constants of every file are in one table each;
/// `FnInfo.file` and `ConstInfo.file` say where each came from. Constants are in the order they
/// must be computed (a file's constants after those of the files it uses).
pub const Checked = struct {
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// the entry file's `main`
    main: u32,
    /// the built-in types (`fs.Info`, `ErrorKind`, ...)
    lib: stdlib.TypeIds,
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

/// `analyzeGraph`'s result: like `Analysis`, for every file of a loaded program (the typed
/// programs are the graph's own `files[i].prog`).
pub const GraphAnalysis = struct {
    types: T.Table,
    funcs: []FnInfo,
    consts: []ConstInfo,
    /// the entry file's `main`, if there is one
    main: ?u32,
    /// every diagnostic, loader and parser ones included; `Diag.file` says whose
    diags: []const diag.Diag,
};

const MethodSig = struct { builtin: ast.Builtin, params: []const Id, ret: Id, closure: bool = false };

/// A file `use`d by the file being checked, under the name it was given.
const Module = struct {
    /// index in the graph; null when it wasn't loaded (that was reported): its names are
    /// unknown and give no further errors. Also null for a built-in module (`builtin` set).
    file: ?u32,
    /// `use fs`: a built-in module
    builtin: ?stdlib.Module = null,
    /// where the name comes from: the path, or the name after `as`
    span: Span,
    path: []const u8,
};

/// What a name inside a module turned out to be.
const Member = union(enum) {
    func: u32,
    const_: u32,
    type_: Id,
    /// a function of a built-in module (`fs.read`)
    lib_func: *const stdlib.Fn,
    /// not found, or not known (already reported): no further errors
    none,
};

/// The tables every file of a program shares, so a type, function or constant has one id.
const Shared = struct {
    types: T.Table,
    lib: stdlib.TypeIds = .{},
    funcs: std.ArrayList(FnInfo) = .empty,
    consts: std.ArrayList(ConstInfo) = .empty,
};

/// One checker per file. Names (functions, constants, types, modules) are per file; the type,
/// function and constant tables are shared by all files of the program.
pub const Checker = struct {
    arena: std.mem.Allocator,
    diags: *diag.List,
    types: *T.Table,
    funcs: *std.ArrayList(FnInfo),
    consts: *std.ArrayList(ConstInfo),
    /// the built-in types (shared)
    lib: *const stdlib.TypeIds,
    func_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    const_by_name: std.StringHashMapUnmanaged(u32) = .empty,
    type_by_name: std.StringHashMapUnmanaged(Id) = .empty,
    /// where each struct or enum name was declared
    type_span: std.StringHashMapUnmanaged(Span) = .empty,
    /// whether each struct or enum of this file is `pub`
    type_pub: std.StringHashMapUnmanaged(bool) = .empty,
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

    // ---------- files and modules ----------
    /// this file's index in the graph
    file: u32 = 0,
    /// false when the file has a syntax error: other files can't see into it
    parsed: bool = true,
    prog: ast.Program = .{ .decls = &.{} },
    /// every file's checker, by file index
    peers: []const *Checker = &.{},
    /// every file's path, by file index (for messages)
    paths: []const []const u8 = &.{},
    /// module name -> file, from this file's `use "..."` lines
    modules: std.StringHashMapUnmanaged(Module) = .empty,
    /// how this file writes other files' types in messages (`util.`), by file index
    prefixes: []const []const u8 = &.{},
    /// struct or enum declarations whose name was taken (set by `declareTypes`)
    dup_type: []bool = &.{},
    /// this file's constants are declared (`declareConsts` ran)
    consts_done: bool = false,
    /// private types already reported in a `pub` declaration (E305): each is reported once
    leaked: std.StringHashMapUnmanaged(void) = .empty,

    fn err(c: *Checker, code: []const u8, s: Span, fix: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        c.diags.file = c.file;
        c.diags.addHint(code, s, fix, fmt, args);
    }

    fn hint(c: *Checker, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        return c.diags.fmtHint(fmt, args);
    }

    fn tname(c: *Checker, id: Id) []const u8 {
        return c.types.nameIn(c.arena, id, c.prefixes);
    }

    // ---------- declarations ----------
    // A program is checked in phases, each over every file before the next starts: modules,
    // type names, members (fields, variants, signatures), constants (each file after the files
    // it uses), bodies. So a file can name another file's types in its signatures, and its
    // constants can use another file's constants.

    /// Phase 0: the modules this file `use`s. `imports` are the loader's results for its `use`
    /// lines; `loaded` is false when nothing was loaded (one file on its own), and `strict` then
    /// reports each `use` (a check that would run the program must see every file).
    fn declareModules(c: *Checker, imports: []const loader.Import, loaded: bool, strict: bool) !void {
        for (c.prog.decls, 0..) |d, di| {
            if (d != .use) continue;
            const u = d.use;
            const path = u.path orelse {
                try c.declareBuiltinModules(u);
                continue;
            };
            var file: ?u32 = null;
            for (imports) |im| if (im.decl == di) {
                file = im.file;
            };
            if (!loaded and strict) {
                c.err("E301", u.path_span, "check the whole program with `rite check FILE`, which loads every file it uses", "`{s}` isn't loaded: this check sees only one file", .{path});
            }
            const name = u.alias orelse moduleStem(path);
            const nspan = if (u.alias != null) u.alias_span else u.path_span;
            if (loaded and file == null) {
                // the loader already said why this file isn't there: one mistake, one error, so
                // the name only quiets later uses of it
                if (validModuleName(name) and !c.modules.contains(name)) try c.modules.put(c.arena, name, .{ .file = null, .span = nspan, .path = path });
                continue;
            }
            if (!validModuleName(name)) {
                const better = try suggestModuleName(c.arena, name);
                if (u.alias != null) {
                    c.err("E303", nspan, c.hint("write `as {s}`", .{better}), "`{s}` can't name a module: a module name is lowercase letters, digits and `_`, like `util` or `log_file`", .{name});
                } else {
                    c.err("E303", nspan, c.hint("name it with `as`: `use \"{s}\" as {s}`", .{ path, better }), "the file name `{s}` can't be used as a module name (lowercase letters, digits and `_` only)", .{name});
                }
                // still bound, under the name as written if code can say it (`Report.x`), else
                // under the suggested one, so its uses give no second error
                const bound = if (isIdentText(name) and !lexer.isKeyword(name)) name else better;
                if (!c.modules.contains(bound)) try c.modules.put(c.arena, bound, .{ .file = file, .span = nspan, .path = path });
                continue;
            }
            if (c.modules.get(name)) |prev| {
                c.err("E101", nspan, c.hint("give one of them another name with `as`: `use \"{s}\" as {s}2`", .{ path, name }), "the module name `{s}` is already used on line {d}", .{ name, diag.position(c.diags_src, prev.span.start).line });
                continue;
            }
            if (builtinName(name)) {
                c.err("E101", nspan, c.hint("name it with `as`: `use \"{s}\" as {s}_mod`", .{ path, name }), "`{s}` is already a built-in function", .{name});
                continue;
            }
            try c.modules.put(c.arena, name, .{ .file = file, .span = nspan, .path = path });
        }
    }

    /// `use fs, env`: built-in modules, by name.
    fn declareBuiltinModules(c: *Checker, u: ast.Use) !void {
        for (u.names, 0..) |n, ni| {
            const ns = if (ni < u.name_spans.len) u.name_spans[ni] else u.span;
            if (c.modules.get(n)) |prev| {
                c.err("E101", ns, c.hint("remove this `use {s}`; one is enough", .{n}), "the module name `{s}` is already used on line {d}", .{ n, diag.position(c.diags_src, prev.span.start).line });
                continue;
            }
            if (stdlib.moduleByName(n)) |bm| {
                try c.modules.put(c.arena, n, .{ .file = null, .builtin = bm, .span = ns, .path = n });
                continue;
            }
            if (stdlib.isLater(n)) {
                c.err("E105", ns, "it comes in a later version; the built-in modules now are `fs`, `env` and `hash`", "module `{s}` isn't available yet", .{n});
            } else {
                const fix = if (pythonModule(n)) |h| h else if (diag.closest(n, &.{ "fs", "env", "hash" })) |b| c.hint("did you mean `use {s}`?", .{b}) else c.hint("the built-in modules are `fs`, `env` and `hash`; a file of your own is `use \"./{s}.rite\"`", .{n});
                c.err("E105", ns, fix, "there is no built-in module `{s}`", .{n});
            }
            // the mistake is reported: later uses of the name give no more errors
            if (validModuleName(n)) try c.modules.put(c.arena, n, .{ .file = null, .span = ns, .path = n });
        }
    }

    /// Phase 1: struct and enum names.
    fn declareTypes(c: *Checker) !void {
        const prog = c.prog;
        // a struct or enum whose name was taken: reported once here, then skipped, so the later
        // passes never mistake it for the type that owns the name
        c.dup_type = try c.arena.alloc(bool, prog.decls.len);
        @memset(c.dup_type, false);
        for (prog.decls) |d| switch (d) {
            .broken => |b| if (b.name) |n| try c.broken.put(c.arena, n, {}),
            else => {},
        };
        for (prog.decls, 0..) |d, di| switch (d) {
            .struct_ => |s| {
                if (c.declaredAnywhere(s.name)) |prev| {
                    c.err("E101", s.span, "give each one its own name; rite has no overloading", "`{s}` is already declared on line {d}", .{ s.name, diag.position(c.diags_src, prev.start).line });
                    c.dup_type[di] = true;
                    continue;
                }
                c.refuseBuiltinName(s.name, s.span);
                const idx: u32 = @intCast(c.types.structs.items.len);
                try c.types.structs.append(c.arena, .{ .name = s.name, .field_names = &.{}, .field_types = &.{}, .file = c.file });
                try c.type_by_name.put(c.arena, s.name, try c.types.structType(idx));
                try c.type_span.put(c.arena, s.name, s.span);
                try c.type_pub.put(c.arena, s.name, s.public);
            },
            .enum_ => |e| {
                if (c.declaredAnywhere(e.name)) |_| {
                    c.err("E101", e.span, "give each one its own name; rite has no overloading", "`{s}` is already declared", .{e.name});
                    c.dup_type[di] = true;
                    continue;
                }
                c.refuseBuiltinName(e.name, e.span);
                const idx: u32 = @intCast(c.types.enums.items.len);
                try c.types.enums.append(c.arena, .{ .name = e.name, .variants = &.{}, .file = c.file });
                try c.type_by_name.put(c.arena, e.name, try c.types.enumType(idx));
                try c.type_span.put(c.arena, e.name, e.span);
                try c.type_pub.put(c.arena, e.name, e.public);
            },
            else => {},
        };
    }

    /// Phase 2: fields, variants, function signatures.
    fn declareMembers(c: *Checker) !void {
        for (c.prog.decls, 0..) |d, di| switch (d) {
            .struct_ => |s| {
                if (c.dup_type[di]) continue;
                const sid = c.type_by_name.get(s.name) orelse continue;
                const idx = c.types.get(sid).struct_;
                const names = try c.arena.alloc([]const u8, s.fields.len);
                const tys = try c.arena.alloc(Id, s.fields.len);
                for (s.fields, 0..) |f, i| {
                    for (s.fields[0..i]) |g| if (std.mem.eql(u8, g.name, f.name)) c.err("E102", f.span, "remove the duplicate, or rename it", "field `{s}` is declared twice", .{f.name});
                    names[i] = f.name;
                    tys[i] = c.resolveType(f.ty);
                    if (s.public) c.exposes(f.ty, "pub struct", s.name);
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
                    if (s.public) c.exposesFn(m, "pub struct", s.name);
                }
            },
            .enum_ => |e| {
                if (c.dup_type[di]) continue;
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
                        if (e.public) c.exposes(f.ty, "pub enum", e.name);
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
                if (f.public) c.exposesFn(f, "pub fn", f.name);
            },
            else => {},
        };
    }

    /// Phase 3: constants, in order (a constant may use earlier ones, and those of the files
    /// this one uses, which are declared before it).
    fn declareConsts(c: *Checker) !void {
        defer c.consts_done = true;
        for (c.prog.decls) |d| switch (d) {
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
                try c.consts.append(c.arena, .{ .name = k.name, .ty = ty, .value = k.value, .span = k.span, .file = c.file, .public = k.public });
                try c.const_by_name.put(c.arena, k.name, id);
            },
            .allow => |a| {
                c.err("E105", a.span, "remove this line for now", "`allow {s}` isn't enforced yet in v0, so it isn't accepted", .{a.kind});
            },
            else => {},
        };
    }

    /// Phase 4: function bodies, then `main`. Only the entry file needs a `main`; another file
    /// may have one (so it can also run on its own), and it must be a valid `main` too.
    fn checkBodies(c: *Checker) ?u32 {
        for (c.funcs.items) |*f| if (f.file == c.file) c.checkFn(f);
        const main_id = c.func_by_name.get("main");
        if (main_id) |m| {
            const f = c.funcs.items[m];
            if (f.params.len != 0) c.err("E106", f.decl.span, "write `fn main()`, and read the command-line arguments with `env.args()` (after `use env`)", "`main` takes no parameters", .{});
            if (f.ret != T.unit) c.err("E106", f.decl.span, "remove the return type; end with `exit(code)` for an exit code of your own", "`main` returns nothing", .{});
        } else if (c.file == 0 and c.diags.items.items.len == 0) {
            c.err("E107", .{ .start = 0, .end = 0 }, "add `fn main() { ... }`", "the program has no `main` function", .{});
        }
        return main_id;
    }

    /// A `pub` declaration that names a private type of this file would hand other files a type
    /// they can't name (E305); each private type is reported once.
    fn exposes(c: *Checker, te: *ast.TypeExpr, what: []const u8, name: []const u8) void {
        switch (te.kind) {
            .name => |n| {
                const public = c.type_pub.get(n) orelse return;
                if (public) return;
                const seen = c.leaked.getOrPut(c.arena, n) catch return;
                if (seen.found_existing) return;
                const kind = if (c.types.get(c.type_by_name.get(n).?) == .struct_) "struct" else "enum";
                c.err("E305", te.span, c.hint("make the type visible too: `pub {s} {s}` (or remove `pub` from `{s}`)", .{ kind, n, name }), "`{s} {s}` can be used by other files, but it uses `{s}`, which is private to this file", .{ what, name, n });
            },
            .generic => |g| for (g.args) |a| c.exposes(a, what, name),
            .optional => |inner| c.exposes(inner, what, name),
            .qualified => {},
        }
    }

    fn exposesFn(c: *Checker, f: *ast.FnDecl, what: []const u8, name: []const u8) void {
        for (f.params) |p| if (p.ty) |te| c.exposes(te, what, name);
        if (f.ret) |r| c.exposes(r, what, name);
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
        try c.funcs.append(c.arena, .{ .decl = f, .params = params, .ret = ret, .fallible = f.fallible, .owner = owner, .file = c.file });
        return id;
    }

    /// `fn print`, `struct Str`, `enum List`, ...: the name is taken by a built-in function or type,
    /// and one of the two would silently win.
    fn refuseBuiltinName(c: *Checker, name: []const u8, s: Span) void {
        if (!builtinName(name)) return;
        const kind = if (std.ascii.isUpper(name[0])) "type" else "function";
        c.err("E101", s, c.hint("pick another name; `{s}` is built in", .{name}), "`{s}` is already a built-in {s}", .{ name, kind });
    }

    fn declaredAnywhere(c: *Checker, name: []const u8) ?Span {
        if (c.modules.get(name)) |m| return m.span;
        if (c.func_by_name.get(name)) |f| return c.funcs.items[f].decl.span;
        if (c.const_by_name.get(name)) |k| return c.consts.items[k].span;
        if (c.type_span.get(name)) |s| return s;
        return null;
    }

    // ---------- modules ----------

    /// The module `name` names in this file, unless a local of that name hides it (which is an
    /// error of its own, E120).
    fn moduleNamed(c: *Checker, e: *Expr) ?Module {
        if (e.kind != .ident) return null;
        if (c.lookupLocal(e.kind.ident) != null) return null;
        return c.modules.get(e.kind.ident);
    }

    /// The checker of a module's file, or null when its names can't be known (it wasn't loaded,
    /// or it has a syntax error; both were reported).
    fn peerOf(c: *Checker, m: Module) ?*Checker {
        const f = m.file orelse return null;
        const p = c.peers[f];
        return if (p.parsed) p else null;
    }

    const MemberKind = enum { func, const_, type_ };

    /// What `name` is in `p`'s file, without reporting anything.
    fn memberKind(p: *Checker, name: []const u8) ?MemberKind {
        if (p.func_by_name.contains(name)) return .func;
        if (p.const_by_name.contains(name)) return .const_;
        if (p.type_by_name.contains(name)) return .type_;
        return null;
    }

    /// `mod.name`: the declaration `name` in the file `mod` names. A private one is reported
    /// (E304) and still returned, so the rest checks as usual; a missing one is reported (E290).
    fn member(c: *Checker, mod: []const u8, m: Module, name: []const u8, s: Span) Member {
        return c.memberOf(mod, m, name, s, false);
    }

    /// `member`, where a type is expected (`types_only`: suggest only types).
    fn memberOf(c: *Checker, mod: []const u8, m: Module, name: []const u8, s: Span, types_only: bool) Member {
        if (m.builtin) |bm| return c.libMember(mod, bm, name, s, types_only);
        const p = c.peerOf(m) orelse return .none;
        if (p.broken.contains(name)) return .none;
        if (p.func_by_name.get(name)) |fid| {
            const d = c.funcs.items[fid].decl;
            if (!d.public) c.private(p, "fn", name, d.span, s);
            return .{ .func = fid };
        }
        if (p.const_by_name.get(name)) |k| {
            const info = c.consts.items[k];
            if (!info.public) c.private(p, "const", name, info.span, s);
            return .{ .const_ = k };
        }
        if (p.type_by_name.get(name)) |tid| {
            if (!(p.type_pub.get(name) orelse true)) {
                const kind = if (c.types.get(tid) == .struct_) "struct" else "enum";
                c.private(p, kind, name, p.type_span.get(name).?, s);
            }
            return .{ .type_ = tid };
        }
        if (!p.consts_done) {
            // files that use each other in a circle (E302, reported): its constants come later
            for (p.prog.decls) |d| if (d == .const_ and std.mem.eql(u8, d.const_.name, name)) return .none;
        }
        const key = std.fmt.allocPrint(c.arena, "{s}.{s}", .{ mod, name }) catch return .none;
        const seen = c.unknown_seen.getOrPut(c.arena, key) catch return .none;
        if (seen.found_existing) return .none;
        var cands: std.ArrayList([]const u8) = .empty;
        if (!types_only) {
            var it = p.func_by_name.iterator();
            while (it.next()) |e| if (c.funcs.items[e.value_ptr.*].decl.public) cands.append(c.arena, e.key_ptr.*) catch {};
            var it2 = p.const_by_name.iterator();
            while (it2.next()) |e| if (c.consts.items[e.value_ptr.*].public) cands.append(c.arena, e.key_ptr.*) catch {};
        }
        var it3 = p.type_pub.iterator();
        while (it3.next()) |e| if (e.value_ptr.*) cands.append(c.arena, e.key_ptr.*) catch {};
        const fix = if (diag.closest(name, cands.items)) |b|
            c.hint("did you mean `{s}.{s}`?", .{ mod, b })
        else if (cands.items.len == 0)
            c.hint("{s} has no `pub` {s}; mark what other files may use with `pub`", .{ c.paths[p.file], if (types_only) "types" else "names" })
        else
            c.oneOf(if (types_only) "`pub` types" else "`pub` names", cands.items);
        c.err("E290", s, fix, "module `{s}` ({s}) has no `{s}`", .{ mod, c.paths[p.file], name });
        return .none;
    }

    /// `fs.name`: a function or type of a built-in module; a missing one is reported (E290).
    fn libMember(c: *Checker, mod: []const u8, bm: stdlib.Module, name: []const u8, s: Span, types_only: bool) Member {
        if (stdlib.findType(bm, name)) |mt| return .{ .type_ = c.lib.of(mt) };
        if (stdlib.find(bm, name)) |f| return .{ .lib_func = f };
        const key = std.fmt.allocPrint(c.arena, "{s}.{s}", .{ mod, name }) catch return .none;
        const seen = c.unknown_seen.getOrPut(c.arena, key) catch return .none;
        if (seen.found_existing) return .none;
        const cands = stdlib.names(c.arena, bm, types_only);
        const fix = if (libAlias(bm, name)) |h|
            h
        else if (diag.closest(name, cands)) |b|
            c.hint("did you mean `{s}.{s}`?", .{ mod, b })
        else
            c.oneOf(if (types_only) "types" else "names", cands);
        c.err("E290", s, fix, "the built-in module `{s}` has no `{s}`", .{ mod, name });
        return .none;
    }

    /// The type `n` names in this file: one declared here, or the built-in `ErrorKind`.
    fn typeNamed(c: *Checker, n: []const u8) ?Id {
        if (c.type_by_name.get(n)) |t| return t;
        if (std.mem.eql(u8, n, "ErrorKind")) return c.lib.error_kind;
        return null;
    }

    /// `fs.read(...)`: a call of a built-in module's function, typed from `stdlib.fns`.
    fn checkLibCall(c: *Checker, e: *Expr, callee: *Expr, f: *const stdlib.Fn, args: []*Expr) Id {
        callee.res = .{ .lib = @intFromEnum(f.id) };
        const ret = stdlib.typeId(c.types, c.lib.*, f.ret);
        const result = if (f.fallible) c.types.fallible(ret) catch T.invalid else ret;
        if (args.len != f.params.len) {
            c.err("E270", e.span, c.hint("call it as `{s}`", .{stdlib.signature(c.arena, f)}), "`{s}.{s}` takes {d} argument(s), but {d} were given", .{ @tagName(f.module), f.name, f.params.len, args.len });
            for (args) |a| _ = c.checkExpr(a, null);
            return result;
        }
        for (args, f.params) |a, pa| {
            const want = stdlib.typeId(c.types, c.lib.*, pa.ty);
            const t = c.checkExpr(a, want);
            c.expectType(a, t, want, c.hint("`{s}` of `{s}.{s}`", .{ pa.name, @tagName(f.module), f.name }) orelse "this argument");
        }
        return result;
    }

    /// E304: `name` is declared in `p`'s file without `pub`.
    fn private(c: *Checker, p: *Checker, kind: []const u8, name: []const u8, decl: Span, s: Span) void {
        const line = diag.position(p.diags_src, decl.start).line;
        c.err("E304", s, c.hint("add `pub` to it in {s} on line {d}: `pub {s} {s}`", .{ c.paths[p.file], line, kind, name }), "`{s}` is private to {s}", .{ name, c.paths[p.file] });
    }

    /// The type an expression names: `Shape` (a type of this file) or `util.Shape` (one of a
    /// module). `T.invalid` for a module member that can't be known or isn't a type, after
    /// reporting it; null when the expression doesn't name a type (it's a value).
    fn namedType(c: *Checker, e: *Expr) ?Id {
        switch (e.kind) {
            .ident => |n| {
                if (c.lookupLocal(n) != null) return null;
                return c.typeNamed(n);
            },
            .field => |f| {
                const m = c.moduleNamed(f.obj) orelse return null;
                if (m.builtin) |bm| return if (stdlib.findType(bm, f.name)) |mt| c.lib.of(mt) else null;
                const p = c.peerOf(m) orelse return T.invalid;
                if (memberKind(p, f.name) != .type_) return null;
                return switch (c.member(f.obj.kind.ident, m, f.name, e.span)) {
                    .type_ => |t| t,
                    else => T.invalid,
                };
            },
            else => return null,
        }
    }

    fn resolveType(c: *Checker, te: *ast.TypeExpr) Id {
        switch (te.kind) {
            .qualified => |q| {
                const m = c.modules.get(q.module) orelse {
                    c.err("E110", q.module_span, c.moduleFix(q.module), "`{s}` isn't a module", .{q.module});
                    return T.invalid;
                };
                if (m.builtin) |bm| {
                    if (stdlib.find(bm, q.name) != null) {
                        c.err("E110", te.span, c.hint("`{s}.{s}` is a function; a type name starts with a capital letter", .{ q.module, q.name }), "`{s}.{s}` isn't a type", .{ q.module, q.name });
                        return T.invalid;
                    }
                    return switch (c.memberOf(q.module, m, q.name, te.span, true)) {
                        .type_ => |t| t,
                        else => T.invalid,
                    };
                }
                const p = c.peerOf(m) orelse return T.invalid;
                if (memberKind(p, q.name)) |k| if (k != .type_) {
                    c.err("E110", te.span, c.hint("`{s}.{s}` is a {s}; a type name starts with a capital letter", .{ q.module, q.name, if (k == .func) "function" else "constant" }), "`{s}.{s}` isn't a type", .{ q.module, q.name });
                    return T.invalid;
                };
                return switch (c.memberOf(q.module, m, q.name, te.span, true)) {
                    .type_ => |t| t,
                    else => T.invalid,
                };
            },
            .name => |n| {
                if (std.mem.eql(u8, n, "Int")) return T.int;
                if (std.mem.eql(u8, n, "Float")) return T.float;
                if (std.mem.eql(u8, n, "Bool")) return T.bool_;
                if (std.mem.eql(u8, n, "Str")) return T.str;
                if (c.typeNamed(n)) |id| return id;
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
                if (target.res == .global_const) {
                    c.err("E160", target.span, "use a `var` inside the function", "this is a constant of another file and can't be changed", .{});
                    return;
                }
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
                            if (v.qual) |q| if (!c.patternQual(q, st, v.name)) {
                                for (v.binds) |*b| b.slot = c.declare(b.name, b.span, T.invalid, .bind);
                                c.checkBlockNoScope(arm.body);
                                c.popScope();
                                continue;
                            };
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
                            if (v.qual) |q| _ = c.patternQual(q, st, v.name);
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

    /// `Shape.circle(r) =>`: the type written in front of a variant must be the matched value's.
    /// Gives false (after reporting it) when it isn't.
    fn patternQual(c: *Checker, q: *ast.TypeExpr, st: Id, name: []const u8) bool {
        if (c.types.get(st) != .enum_) {
            c.err("E183", q.span, c.hint("write `{s}` without the type in front", .{name}), "`{s}` patterns are written without a type in front", .{c.tname(st)});
            return false;
        }
        const qt = c.resolveType(q);
        if (qt == st or qt == T.invalid) return true; // an unknown type is reported already
        const info = c.types.enums.items[c.types.get(st).enum_];
        c.err("E183", q.span, c.oneOf("variants", variantNames(c, info)), "this pattern is for a `{s}`, but the value is a `{s}`", .{ c.tname(qt), c.tname(st) });
        return false;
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
                if (c.typeNamed(name)) |_| {
                    c.err("E212", e.span, "build a value of it: `Name { field: ... }` for a struct, `Name.variant` for an enum", "`{s}` is a type, not a value", .{name});
                    return T.invalid;
                }
                if (c.modules.get(name)) |_| {
                    c.err("E212", e.span, c.hint("use a name from it: `{s}.name`", .{name}), "`{s}` is a module, not a value", .{name});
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
                if (sl.module) |mod| {
                    const m = c.modules.get(mod) orelse {
                        c.err("E240", sl.module_span, c.moduleFix(mod), "`{s}` isn't a module", .{mod});
                        for (sl.fields) |f| _ = c.checkExpr(f.value, null);
                        return T.invalid;
                    };
                    const tid: Id = switch (c.memberOf(mod, m, sl.name, e.span, true)) {
                        .type_ => |t| t,
                        .none => T.invalid,
                        else => blk: {
                            c.err("E240", e.span, c.hint("`{s}.{s}` isn't a type; build a struct with `{s}.Name {{ ... }}`", .{ mod, sl.name, mod }), "`{s}.{s}` isn't a struct", .{ mod, sl.name });
                            break :blk T.invalid;
                        },
                    };
                    return c.structLit(e, sl.fields, tid, sl.name);
                }
                const sid = c.typeNamed(sl.name) orelse {
                    if (!c.broken.contains(sl.name)) c.err("E240", e.span, c.suggest(sl.name, typeCandidates(c)) orelse c.typeFix(), "unknown struct `{s}`", .{sl.name});
                    for (sl.fields) |f| _ = c.checkExpr(f.value, null);
                    return T.invalid;
                };
                return c.structLit(e, sl.fields, sid, sl.name);
            },
            .closure => {
                c.err("E250", e.span, "a closure is only allowed as the argument of `sort_by_key`, e.g. `xs.sort_by_key(|x| x.size)`", "a closure can't be used here", .{});
                return T.invalid;
            },
            .fail => |fl| {
                const msg = fl.msg;
                const t = c.checkExpr(msg, T.str);
                if (t != T.str and t != T.invalid) c.err("E251", msg.span, "pass a message: `fail(\"...\")`", "`fail` takes a Str, not `{s}`", .{c.tname(t)});
                if (fl.kind) |k| {
                    const kt = c.checkExpr(k, c.lib.error_kind);
                    if (kt != c.lib.error_kind and kt != T.invalid and kt != T.never) c.err("E251", k.span, "pass an `ErrorKind`, e.g. `fail(\"...\", ErrorKind.not_found)` or `e.kind`", "the second argument of `fail` is an `ErrorKind`, not `{s}`", .{c.tname(kt)});
                }
                const f = c.cur;
                if (f == null or !f.?.fallible) {
                    const fname = if (f) |x| x.decl.name else "this";
                    c.err("E252", e.span, c.hint("mark it: `fn {s}(...) -> T!` (or `fn main()!`)", .{fname}), "`fail` is only allowed in a function that can fail, and `{s}` can't", .{fname});
                }
                return T.never;
            },
        }
    }

    /// `Name { ... }` once `Name` is known to be the type `sid` (`T.invalid`: unknown, reported).
    fn structLit(c: *Checker, e: *Expr, fields: []ast.FieldInit, sid: Id, name: []const u8) Id {
        if (sid == T.invalid) {
            for (fields) |f| _ = c.checkExpr(f.value, null);
            return T.invalid;
        }
        if (c.types.get(sid) != .struct_) {
            c.err("E240", e.span, c.hint("build an enum value with `{s}.variant(...)`", .{name}), "`{s}` is an enum, not a struct", .{name});
            return T.invalid;
        }
        const info = c.types.structs.items[c.types.get(sid).struct_];
        const seen = c.arena.alloc(bool, info.field_names.len) catch return T.invalid;
        @memset(seen, false);
        for (fields) |f| {
            const idx = indexOf(info.field_names, f.name) orelse {
                c.err("E241", f.name_span, c.suggest(f.name, info.field_names) orelse c.oneOf("fields", info.field_names), "`{s}` has no field `{s}`", .{ name, f.name });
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
        // `util.MAX`: a constant of another file
        if (c.moduleNamed(obj)) |m| {
            const mod = obj.kind.ident;
            switch (c.member(mod, m, name, e.span)) {
                .const_ => |k| {
                    e.res = .{ .global_const = k };
                    return c.consts.items[k].ty;
                },
                .func => c.err("E212", e.span, c.hint("call it: `{s}.{s}(...)`", .{ mod, name }), "`{s}.{s}` is a function, not a value", .{ mod, name }),
                .type_ => c.err("E212", e.span, c.hint("build a value of it: `{s}.{s} {{ field: ... }}` for a struct, `{s}.{s}.variant` for an enum", .{ mod, name, mod, name }), "`{s}.{s}` is a type, not a value", .{ mod, name }),
                .lib_func => |f| c.err("E212", e.span, c.hint("call it: `{s}`", .{stdlib.signature(c.arena, f)}), "`{s}.{s}` is a function, not a value", .{ mod, name }),
                .none => {},
            }
            return T.invalid;
        }
        // `Shape.empty` or `util.Shape.empty`: a variant with no fields
        if (c.namedType(obj)) |tid| {
            if (tid == T.invalid) return T.invalid;
            const tn = c.tname(tid);
            switch (c.types.get(tid)) {
                .enum_ => |ei| {
                    const info = c.types.enums.items[ei];
                    const vi = variantIndex(info, name) orelse {
                        c.err("E182", name_span, c.suggest(name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ tn, name });
                        return T.invalid;
                    };
                    if (info.variants[vi].field_types.len > 0) {
                        c.err("E243", e.span, c.hint("build it with its fields: `{s}.{s}`", .{ tn, c.variantShape(info.variants[vi]) }), "variant `{s}` needs its fields", .{name});
                    }
                    e.res = .{ .variant = .{ .enum_ty = tid, .index = vi } };
                    return tid;
                },
                else => {
                    c.err("E244", e.span, "build a value first, then read the field from it", "`{s}` is a type; build a value with `{s} {{ ... }}`", .{ tn, tn });
                    return T.invalid;
                },
            }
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
                if (std.mem.eql(u8, name, "kind")) {
                    e.res = .{ .field = 1 };
                    return c.lib.error_kind;
                }
                c.err("E245", name_span, c.suggest(name, &.{ "message", "kind" }) orelse "use `e.message` (the text) or `e.kind` (an `ErrorKind`)", "an error has only `.message` and `.kind`", .{});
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
                if (std.mem.eql(u8, name, "exit")) {
                    callee.res = .{ .builtin = .exit };
                    if (args.len != 1) {
                        c.err("E270", e.span, "pass the exit code, 0 to 255: `exit(1)`", "`exit` takes 1 argument, but {d} were given", .{args.len});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.never;
                    }
                    const t = c.checkExpr(args[0], T.int);
                    c.expectType(args[0], t, T.int, "the exit code");
                    return T.never;
                }
                if (std.mem.eql(u8, name, "print") or std.mem.eql(u8, name, "eprint")) {
                    callee.res = .{ .builtin = if (name[0] == 'p') .print else .eprint };
                    if (args.len != 1) {
                        c.err("E270", e.span, c.hint("{s} one value; join several with interpolation: `{s}(\"{{a}} {{b}}\")`", .{ name, name }), "`{s}` takes 1 argument, but {d} were given", .{ name, args.len });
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
                if (c.modules.get(name)) |_| {
                    c.err("E279", callee.span, c.hint("call a function in it: `{s}.name(...)`", .{name}), "`{s}` is a module, not a function", .{name});
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                }
                if (c.typeNamed(name)) |tid| {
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
                // `util.slug(x)`: a function of another file
                if (c.moduleNamed(f.obj)) |m| {
                    const mod = f.obj.kind.ident;
                    switch (c.member(mod, m, f.name, callee.span)) {
                        .func => |fid| {
                            const fi = c.funcs.items[fid];
                            callee.res = .{ .func = fid };
                            c.checkArgs(e.span, c.hint("{s}.{s}", .{ mod, f.name }) orelse f.name, args, fi.params);
                            return if (fi.fallible) c.types.fallible(fi.ret) catch T.invalid else fi.ret;
                        },
                        .lib_func => |lf| return c.checkLibCall(e, callee, lf, args),
                        .const_ => c.err("E279", callee.span, c.hint("use it without `()`: `{s}.{s}`", .{ mod, f.name }), "`{s}.{s}` is a constant, not a function", .{ mod, f.name }),
                        .type_ => |tid| c.err("E273", callee.span, if (c.types.get(tid) == .struct_) c.hint("build it with `{s}.{s} {{ field: value, ... }}`", .{ mod, f.name }) else c.hint("build it with `{s}.{s}.variant(...)`", .{ mod, f.name }), "`{s}.{s}` is a type, not a function", .{ mod, f.name }),
                        .none => {},
                    }
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                }
                // enum constructor: `Shape.circle(1.0)` or `util.Shape.circle(1.0)`
                if (c.namedType(f.obj)) |tid| {
                    if (tid == T.invalid) {
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    }
                    if (c.types.get(tid) == .enum_) {
                        const info = c.types.enums.items[c.types.get(tid).enum_];
                        const tn = c.tname(tid);
                        const vi = variantIndex(info, f.name) orelse {
                            c.err("E182", f.name_span, c.suggest(f.name, variantNames(c, info)) orelse c.oneOf("variants", variantNames(c, info)), "`{s}` has no variant `{s}`", .{ tn, f.name });
                            for (args) |a| _ = c.checkExpr(a, null);
                            return T.invalid;
                        };
                        callee.res = .{ .variant = .{ .enum_ty = tid, .index = vi } };
                        const v = info.variants[vi];
                        if (v.field_types.len == 0) {
                            c.err("E243", e.span, c.hint("write `{s}.{s}` without `()`", .{ tn, v.name }), "variant `{s}` has no fields", .{v.name});
                            return tid;
                        }
                        c.checkArgs(e.span, f.name, args, v.field_types);
                        return tid;
                    }
                    if (f.obj.kind != .ident) {
                        // `util.Point.make()`: a struct has no functions of its own
                        const tn = c.tname(tid);
                        c.err("E212", f.obj.span, c.hint("build a value first: `{s} {{ ... }}`, then call its methods", .{tn}), "`{s}` is a type, not a value", .{tn});
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    }
                }
                const ot = c.checkExpr(f.obj, null);
                // a method of a library type: `proc.cmd(argv).dir(p).run()`. A builder method may
                // share a field's name: `cmd.dir` reads the field, `cmd.dir(p)` makes a new command.
                if (stdlib.recvOf(c.lib.*, ot)) |r| {
                    const lf = stdlib.findMethod(r, f.name) orelse {
                        c.err("E276", f.name_span, c.oneOf("its methods", stdlib.methodNames(c.arena, r)) orelse "see `rite spec`", "`{s}` has no method `{s}`", .{ c.tname(ot), f.name });
                        for (args) |a| _ = c.checkExpr(a, null);
                        return T.invalid;
                    };
                    return c.checkLibCall(e, callee, lf, args);
                }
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

    /// The fix for `x.Name` in a type when `x` isn't a module of this file.
    fn moduleFix(c: *Checker, name: []const u8) ?[]const u8 {
        if (stdlib.moduleByName(name) != null) return c.hint("bring in the built-in module first: add `use {s}` at the top of the file", .{name});
        var names: std.ArrayList([]const u8) = .empty;
        var it = c.modules.keyIterator();
        while (it.next()) |k| names.append(c.arena, k.*) catch {};
        if (diag.closest(name, names.items)) |b| return c.hint("did you mean `{s}`?", .{b});
        return c.hint("load the file first: `use \"./{s}.rite\"`", .{name});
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
        if (stdlib.moduleByName(name) != null) {
            c.err("E290", s, c.hint("add `use {s}` at the top of the file", .{name}), "`{s}` isn't declared: it's a built-in module, and a file must `use` it", .{name});
            return;
        }
        var cands: std.ArrayList([]const u8) = .empty;
        for (c.locals.items) |l| cands.append(c.arena, l.name) catch {};
        var it = c.func_by_name.keyIterator();
        while (it.next()) |k| cands.append(c.arena, k.*) catch {};
        var it2 = c.const_by_name.keyIterator();
        while (it2.next()) |k| cands.append(c.arena, k.*) catch {};
        var it3 = c.modules.keyIterator();
        while (it3.next()) |k| cands.append(c.arena, k.*) catch {};
        c.err("E290", s, c.suggest(name, cands.items) orelse c.hint("declare it first: `let {s} = ...`", .{name}), "`{s}` isn't declared", .{name});
    }

    /// "did you mean `x`?" using edit distance.
    fn suggest(c: *Checker, name: []const u8, cands: []const []const u8) ?[]const u8 {
        const b = diag.closest(name, cands) orelse return null;
        return c.hint("did you mean `{s}`?", .{b});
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
    if (eq(u8, name, "open")) return "use the `fs` module: `use fs`, then `fs.read(path)?` or `fs.write(path, text)?`";
    if (eq(u8, name, "input")) return "reading standard input isn't available yet; pass values as arguments and read them with `env.args()` (after `use env`)";
    if (eq(u8, name, "sys") or eq(u8, name, "os")) return "use the built-in modules: `use fs` for files, `use env` for arguments and environment variables";
    if (eq(u8, name, "null") or eq(u8, name, "nil") or eq(u8, name, "None")) return "write `none`";
    if (eq(u8, name, "True")) return "write `true`";
    if (eq(u8, name, "False")) return "write `false`";
    return null;
}

fn typeCandidates(c: *Checker) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    list.appendSlice(c.arena, &.{ "Int", "Float", "Bool", "Str", "List", "Map", "ErrorKind" }) catch {};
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
        .ident, .field => e.res == .global_const,
        .unary => |u| isConstExpr(u.operand),
        .binary => |b| isConstExpr(b.lhs) and isConstExpr(b.rhs),
        else => false,
    };
}

/// Does running this statement always leave the enclosing block (return, fail, or both branches)?
fn stmtExits(s: *Stmt) bool {
    return switch (s.kind) {
        .return_, .break_, .continue_ => true,
        .expr => |e| e.kind == .fail or isExitCall(e),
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

/// `exit(code)`: ends the program, so nothing after it runs.
fn isExitCall(e: *Expr) bool {
    if (e.kind != .call) return false;
    const r = e.kind.call.callee.res;
    return r == .builtin and r.builtin == .exit;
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

fn builtinName(name: []const u8) bool {
    const builtins = [_][]const u8{ "print", "eprint", "exit", "fail", "Int", "Float", "Str", "Bool", "List", "Map", "ErrorKind" };
    for (builtins) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

/// `use os`: Python's module names, with the rite way.
fn pythonModule(name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "os") or eq(u8, name, "pathlib") or eq(u8, name, "shutil") or eq(u8, name, "io")) return "use `use fs` for files and paths (and `use env` for arguments and variables)";
    if (eq(u8, name, "sys")) return "use `use env`: `env.args()` gives the arguments; `exit(code)` and `eprint(x)` are built in";
    if (eq(u8, name, "hashlib")) return "use `use hash`: `hash.sha256(text)`";
    if (eq(u8, name, "subprocess")) return "running commands (`proc`) comes in a later version";
    return null;
}

/// `fs.listdir`: other languages' names for a built-in module's functions.
fn libAlias(m: stdlib.Module, name: []const u8) ?[]const u8 {
    const pairs = [_]struct { stdlib.Module, []const u8, []const u8 }{
        .{ .fs, "open", "use `fs.read(path)?` or `fs.write(path, text)?`; there are no file handles" },
        .{ .fs, "read_text", "use `fs.read(path)?`" },
        .{ .fs, "readlines", "use `fs.lines(path)?`" },
        .{ .fs, "write_text", "use `fs.write(path, text)?`" },
        .{ .fs, "listdir", "use `fs.list(dir)?` (sorted, with each entry's kind and size)" },
        .{ .fs, "scandir", "use `fs.list(dir)?`" },
        .{ .fs, "iterdir", "use `fs.list(dir)?`" },
        .{ .fs, "glob", "use `fs.walk(dir)?` and keep the entries you want, e.g. by `fs.ext(x.path)`" },
        .{ .fs, "makedirs", "use `fs.mkdir(path)?` (it makes parents too, and is fine if the folder exists)" },
        .{ .fs, "unlink", "use `fs.remove(path)?`" },
        .{ .fs, "delete", "use `fs.remove(path)?`" },
        .{ .fs, "rmdir", "use `fs.remove(path)?` (an empty folder)" },
        .{ .fs, "stat", "use `fs.info(path)?`" },
        .{ .fs, "basename", "use `fs.base(path)`" },
        .{ .fs, "dirname", "use `fs.dir(path)`" },
        .{ .fs, "getcwd", "use `fs.cwd()`" },
        .{ .fs, "move", "use `fs.rename(from, to)?` (`to` is the new path); across file systems `fs.copy` then `fs.remove`" },
        .{ .fs, "rmtree", "use `fs.remove_tree(path)?`" },
        .{ .fs, "remove_all", "use `fs.remove_tree(path)?`" },
        .{ .fs, "remove_dir_all", "use `fs.remove_tree(path)?`" },
        .{ .fs, "lstat", "use `fs.info(path)?` (it never follows a symlink)" },
        .{ .fs, "readlink", "use `fs.info(path)?.target` (a `Str?`)" },
        .{ .fs, "is_file", "use `fs.info(path)?.kind == fs.Kind.file`" },
        .{ .fs, "is_dir", "use `fs.info(path)?.kind == fs.Kind.dir`" },
        .{ .fs, "isfile", "use `fs.info(path)?.kind == fs.Kind.file`" },
        .{ .fs, "isdir", "use `fs.info(path)?.kind == fs.Kind.dir`" },
        .{ .env, "argv", "use `env.args()` (the arguments after the script)" },
        .{ .env, "getenv", "use `env.get(name)` (a `Str?`)" },
        .{ .env, "environ", "use `env.get(name)` (a `Str?`)" },
        .{ .hash, "md5", "only `hash.sha256(text)` and `hash.sha256_file(path)` exist" },
        .{ .hash, "sha1", "only `hash.sha256(text)` and `hash.sha256_file(path)` exist" },
    };
    for (pairs) |pr| if (pr[0] == m and std.mem.eql(u8, pr[1], name)) return pr[2];
    return null;
}

/// `./lib/log.rite` -> `log`
fn moduleStem(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return if (std.mem.endsWith(u8, base, ".rite")) base[0 .. base.len - ".rite".len] else base;
}

/// A module name is a lowercase name that isn't a keyword: `util`, `log_file`, `v2`.
fn validModuleName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    return !lexer.isKeyword(name) and !std.mem.eql(u8, name, "_");
}

fn isIdentText(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

/// A valid module name close to `name`: `My-Util` -> `my_util`, `match` -> `match_mod`.
fn suggestModuleName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    if (name.len == 0 or std.ascii.isDigit(name[0])) try b.appendSlice(arena, "m_");
    for (name) |ch| try b.append(arena, if (std.ascii.isAlphanumeric(ch)) std.ascii.toLower(ch) else '_');
    if (!validModuleName(b.items)) try b.appendSlice(arena, "_mod");
    return b.items;
}

/// Check a whole loaded program (`loader.load`): every file, all together. `null` when there is
/// any diagnostic (loader and parser ones included), so nothing runs if any file has a problem.
pub fn checkGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List) !?Checked {
    const r = try runGraph(arena, g, diags, true);
    if (diags.items.items.len > 0) return null;
    return .{ .types = r.sh.types, .funcs = r.sh.funcs.items, .consts = r.sh.consts.items, .main = r.main.?, .lib = r.sh.lib };
}

/// The same checking as `checkGraph`, for editors: everything is returned even with errors.
pub fn analyzeGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List) !GraphAnalysis {
    const r = try runGraph(arena, g, diags, false);
    return .{ .types = r.sh.types, .funcs = r.sh.funcs.items, .consts = r.sh.consts.items, .main = r.main, .diags = diags.items.items };
}

const GraphRun = struct { sh: *Shared, main: ?u32 };

fn runGraph(arena: std.mem.Allocator, g: *const loader.Graph, diags: *diag.List, strict: bool) !GraphRun {
    const prev_file = diags.file;
    defer diags.file = prev_file;
    const sh = try arena.create(Shared);
    sh.* = .{ .types = try T.Table.init(arena) };
    sh.lib = try stdlib.register(&sh.types, arena);
    const n = g.files.len;
    const cs = try arena.alloc(*Checker, n);
    const paths = try arena.alloc([]const u8, n);
    for (g.files, 0..) |f, i| paths[i] = f.path;
    for (g.files, 0..) |f, i| {
        cs[i] = try arena.create(Checker);
        cs[i].* = .{
            .arena = arena,
            .diags = diags,
            .types = &sh.types,
            .funcs = &sh.funcs,
            .consts = &sh.consts,
            .lib = &sh.lib,
            .diags_src = f.src,
            .file = @intCast(i),
            .parsed = f.prog != null,
            .prog = f.prog orelse .{ .decls = &.{} },
            .peers = cs,
            .paths = paths,
        };
    }
    for (g.order) |i| try cs[i].declareModules(g.files[i].imports, g.complete, strict);
    for (cs) |c| {
        // `util.Point` in this file's messages, for a file it uses as `util`
        const pre = try arena.alloc([]const u8, n);
        @memset(pre, "");
        var it = c.modules.iterator();
        while (it.next()) |e| if (e.value_ptr.file) |f| {
            if (f != c.file) pre[f] = try std.fmt.allocPrint(arena, "{s}.", .{e.key_ptr.*});
        };
        c.prefixes = pre;
    }
    for (g.order) |i| try cs[i].declareTypes();
    for (g.order) |i| try cs[i].declareMembers();
    for (g.order) |i| try cs[i].declareConsts();
    var main: ?u32 = null;
    for (g.order) |i| {
        const m = cs[i].checkBodies();
        if (i == 0) main = m;
    }
    return .{ .sh = sh, .main = main };
}

/// Check one parsed file on its own. `null` when there is any diagnostic (they are in `diags`).
/// Its `use "..."` lines aren't loaded, which is an error here (E301): use `checkGraph` for a
/// program of several files.
pub fn check(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !?Checked {
    const g = try loader.single(arena, "", src, prog);
    return checkGraph(arena, &g, diags);
}

/// The same checking as `check`, for editors: the types, functions, constants and the typed
/// program are returned even when there are diagnostics. Modules from `use "..."` lines aren't
/// loaded; their names are unknown and give no errors (`analyzeGraph` sees every file).
pub fn analyze(arena: std.mem.Allocator, src: []const u8, prog: ast.Program, diags: *diag.List) !Analysis {
    const g = try loader.single(arena, "", src, prog);
    const r = try analyzeGraph(arena, &g, diags);
    return .{
        .prog = prog,
        .types = r.types,
        .funcs = r.funcs,
        .consts = r.consts,
        .main = r.main,
        .diags = r.diags,
    };
}

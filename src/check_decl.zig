//! Declarations: the phases that read every file's modules, type names, members and
//! constants before any body is checked, and the lookups of names across files.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");
const chk = @import("check.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;
const Checker = chk.Checker;
const MemberKind = Checker.MemberKind;
const Module = chk.Module;
const Member = chk.Member;
const isConstExpr = Checker.isConstExpr;
const suggest = Checker.suggest;
const typeCandidates = Checker.typeCandidates;

/// Phase 0: the modules this file `use`s. `imports` are the loader's results for its `use`
/// lines; `loaded` is false when nothing was loaded (one file on its own), and `strict` then
/// reports each `use` (a check that would run the program must see every file).
pub fn declareModules(c: *Checker, imports: []const loader.Import, loaded: bool, strict: bool) !void {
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
pub fn declareBuiltinModules(c: *Checker, u: ast.Use) !void {
    for (u.names, 0..) |n, ni| {
        const ns = if (ni < u.name_spans.len) u.name_spans[ni] else u.span;
        if (c.modules.get(n)) |prev| {
            // a file named like a built-in module: two different modules, so rename the file's
            const fix = if (prev.file != null)
                c.hint("give the file another name: `use \"{s}\" as my_{s}`", .{ prev.path, n })
            else
                c.hint("remove this `use {s}`; one is enough", .{n});
            c.err("E101", ns, fix, "the module name `{s}` is already used on line {d}", .{ n, diag.position(c.diags_src, prev.span.start).line });
            continue;
        }
        if (stdlib.moduleByName(n)) |bm| {
            try c.modules.put(c.arena, n, .{ .file = null, .builtin = bm, .span = ns, .path = n });
            continue;
        }
        if (stdlib.isLater(n)) {
            c.err("E105", ns, "it comes in a later version; the built-in modules now are `fs`, `env`, `hash`, `proc`, `time`, `json` and `regex`", "module `{s}` isn't available yet", .{n});
        } else {
            const fix = if (pythonModule(n)) |h| h else if (diag.closest(n, &.{ "fs", "env", "hash", "proc", "time", "json", "regex" })) |b| c.hint("did you mean `use {s}`?", .{b}) else c.hint("the built-in modules are `fs`, `env`, `hash`, `proc`, `time`, `json` and `regex`; a file of your own is `use \"./{s}.rite\"`", .{n});
            c.err("E105", ns, fix, "there is no built-in module `{s}`", .{n});
        }
        // the mistake is reported: later uses of the name give no more errors
        if (validModuleName(n)) try c.modules.put(c.arena, n, .{ .file = null, .span = ns, .path = n });
    }
}

/// Phase 1: struct and enum names.
pub fn declareTypes(c: *Checker) !void {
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
pub fn declareMembers(c: *Checker) !void {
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
pub fn declareConsts(c: *Checker) !void {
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
pub fn checkBodies(c: *Checker) ?u32 {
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
pub fn exposes(c: *Checker, te: *ast.TypeExpr, what: []const u8, name: []const u8) void {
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

pub fn exposesFn(c: *Checker, f: *ast.FnDecl, what: []const u8, name: []const u8) void {
    for (f.params) |p| if (p.ty) |te| c.exposes(te, what, name);
    if (f.ret) |r| c.exposes(r, what, name);
}

pub fn addFn(c: *Checker, f: *ast.FnDecl, owner: ?u32) !u32 {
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
pub fn refuseBuiltinName(c: *Checker, name: []const u8, s: Span) void {
    if (!builtinName(name)) return;
    const kind = if (std.ascii.isUpper(name[0])) "type" else "function";
    c.err("E101", s, c.hint("pick another name; `{s}` is built in", .{name}), "`{s}` is already a built-in {s}", .{ name, kind });
}

pub fn declaredAnywhere(c: *Checker, name: []const u8) ?Span {
    if (c.modules.get(name)) |m| return m.span;
    if (c.func_by_name.get(name)) |f| return c.funcs.items[f].decl.span;
    if (c.const_by_name.get(name)) |k| return c.consts.items[k].span;
    if (c.type_span.get(name)) |s| return s;
    return null;
}

/// The module `name` names in this file, unless a local of that name hides it (which is an
/// error of its own, E120).
pub fn moduleNamed(c: *Checker, e: *Expr) ?Module {
    if (e.kind != .ident) return null;
    if (c.lookupLocal(e.kind.ident) != null) return null;
    return c.modules.get(e.kind.ident);
}

/// The checker of a module's file, or null when its names can't be known (it wasn't loaded,
/// or it has a syntax error; both were reported).
pub fn peerOf(c: *Checker, m: Module) ?*Checker {
    const f = m.file orelse return null;
    const p = c.peers[f];
    return if (p.parsed) p else null;
}

/// What `name` is in `p`'s file, without reporting anything.
pub fn memberKind(p: *Checker, name: []const u8) ?MemberKind {
    if (p.func_by_name.contains(name)) return .func;
    if (p.const_by_name.contains(name)) return .const_;
    if (p.type_by_name.contains(name)) return .type_;
    return null;
}

/// `mod.name`: the declaration `name` in the file `mod` names. A private one is reported
/// (E304) and still returned, so the rest checks as usual; a missing one is reported (E290).
pub fn member(c: *Checker, mod: []const u8, m: Module, name: []const u8, s: Span) Member {
    return c.memberOf(mod, m, name, s, false);
}

/// `member`, where a type is expected (`types_only`: suggest only types).
pub fn memberOf(c: *Checker, mod: []const u8, m: Module, name: []const u8, s: Span, types_only: bool) Member {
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
pub fn libMember(c: *Checker, mod: []const u8, bm: stdlib.Module, name: []const u8, s: Span, types_only: bool) Member {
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
pub fn typeNamed(c: *Checker, n: []const u8) ?Id {
    if (c.type_by_name.get(n)) |t| return t;
    if (std.mem.eql(u8, n, "ErrorKind")) return c.lib.error_kind;
    return null;
}

/// E304: `name` is declared in `p`'s file without `pub`.
pub fn private(c: *Checker, p: *Checker, kind: []const u8, name: []const u8, decl: Span, s: Span) void {
    const line = diag.position(p.diags_src, decl.start).line;
    c.err("E304", s, c.hint("add `pub` to it in {s} on line {d}: `pub {s} {s}`", .{ c.paths[p.file], line, kind, name }), "`{s}` is private to {s}", .{ name, c.paths[p.file] });
}

/// The type an expression names: `Shape` (a type of this file) or `util.Shape` (one of a
/// module). `T.invalid` for a module member that can't be known or isn't a type, after
/// reporting it; null when the expression doesn't name a type (it's a value).
pub fn namedType(c: *Checker, e: *Expr) ?Id {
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

pub fn resolveType(c: *Checker, te: *ast.TypeExpr) Id {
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

/// `./lib/log.rite` -> `log`
pub fn moduleStem(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return if (std.mem.endsWith(u8, base, ".rite")) base[0 .. base.len - ".rite".len] else base;
}

/// A module name is a lowercase name that isn't a keyword: `util`, `log_file`, `v2`.
pub fn validModuleName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    return !lexer.isKeyword(name) and !std.mem.eql(u8, name, "_");
}

pub fn isIdentText(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    return true;
}

/// A valid module name close to `name`: `My-Util` -> `my_util`, `match` -> `match_mod`.
pub fn suggestModuleName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    if (name.len == 0 or std.ascii.isDigit(name[0])) try b.appendSlice(arena, "m_");
    for (name) |ch| try b.append(arena, if (std.ascii.isAlphanumeric(ch)) std.ascii.toLower(ch) else '_');
    if (!validModuleName(b.items)) try b.appendSlice(arena, "_mod");
    return b.items;
}

/// `fs.listdir`: other languages' names for a built-in module's functions.
pub fn libAlias(m: stdlib.Module, name: []const u8) ?[]const u8 {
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
        .{ .regex, "search", "compile the pattern once, then search: `let re = regex.compile(p)?` and `re.find(text)?` (a `regex.Match?`)" },
        .{ .regex, "match", "compile it with a `^` in front, then search: `regex.compile(\"^...\")?.find(text)?`" },
        .{ .regex, "fullmatch", "compile `^(?:...)$`, then `re.is_match(text)?`" },
        .{ .regex, "findall", "compile it, then `re.find_all(text)?` (each a `regex.Match`: `m.text`, `m.group(1)`)" },
        .{ .regex, "finditer", "compile it, then `for m in re.find_all(text)? { ... }`" },
        .{ .regex, "sub", "compile it, then `re.replace(text, with)?` (plain text) or `re.replace_expand(text, \"$<1>\")?` (with groups)" },
        .{ .regex, "subn", "compile it, then `re.replace(text, with)?`; count with `re.find_all(text)?.len()`" },
        .{ .regex, "split", "compile it, then `re.split(text)?`" },
        .{ .regex, "is_match", "compile it, then `re.is_match(text)?`: `regex.compile(p)?.is_match(text)?`" },
        .{ .regex, "find", "compile it, then `re.find(text)?`" },
        .{ .regex, "find_all", "compile it, then `re.find_all(text)?`" },
        .{ .regex, "replace", "compile it, then `re.replace(text, with)?`" },
        .{ .regex, "Compile", "use `regex.compile(pattern)?`" },
        .{ .regex, "MustCompile", "use `regex.compile(pattern)?`" },
        .{ .regex, "new", "use `regex.compile(pattern)?`" },
        .{ .regex, "QuoteMeta", "use `regex.escape(text)`" },
        .{ .regex, "quote", "use `regex.escape(text)`" },
    };
    for (pairs) |pr| if (pr[0] == m and std.mem.eql(u8, pr[1], name)) return pr[2];
    return null;
}

/// `use os`: Python's module names, with the rite way.
pub fn pythonModule(name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "os") or eq(u8, name, "pathlib") or eq(u8, name, "shutil") or eq(u8, name, "io")) return "use `use fs` for files and paths (and `use env` for arguments and variables)";
    if (eq(u8, name, "sys")) return "use `use env`: `env.args()` gives the arguments; `exit(code)` and `eprint(x)` are built in";
    if (eq(u8, name, "hashlib")) return "use `use hash`: `hash.sha256(text)`";
    if (eq(u8, name, "subprocess")) return "use `use proc`: `proc.run([\"git\", \"status\"])?` (a list, never a shell string)";
    if (eq(u8, name, "datetime")) return "use `use time`: `time.now()`, `time.iso(t)`, `time.parse_iso(s)?`";
    if (eq(u8, name, "re")) return "use `use regex`: `let re = regex.compile(\"[0-9]+\")?`, then `re.find(text)?`";
    return null;
}

pub fn builtinName(name: []const u8) bool {
    const builtins = [_][]const u8{ "print", "eprint", "exit", "fail", "Int", "Float", "Str", "Bool", "List", "Map", "ErrorKind" };
    for (builtins) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

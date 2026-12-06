//! What is under the cursor: the name at a byte offset in one file of an analyzed program, and
//! what it refers to. Reads only what the checker left behind (`check.analyzeGraph`): the typed
//! programs, the type/function/constant tables and the log of locals. Never runs anything.

const std = @import("std");
const ast = @import("../ast.zig");
const T = @import("../types.zig");
const check = @import("../check.zig");
const loader = @import("../loader.zig");
const stdlib = @import("../stdlib.zig");
const check_decl = @import("../check_decl.zig");

const Span = ast.Span;
const Expr = ast.Expr;
const eql = std.mem.eql;

/// One analyzed program. `an` is mutable only so hover can look up built-in methods, which may
/// add a type (`Int?`) to the table; nothing else changes it.
pub const World = struct {
    g: *const loader.Graph,
    an: *check.GraphAnalysis,
};

pub const Target = union(enum) {
    local: check.LocalDef,
    /// index in `funcs`
    func: u32,
    /// index in `consts`
    const_: u32,
    /// index in `types.structs` / `types.enums`
    struct_: u32,
    enum_: u32,
    field: struct { s: u32, i: u32 },
    variant: struct { e: u32, i: u32 },
    /// a file `use`d under `name`
    file_module: struct { name: []const u8, file: u32 },
    lib_module: stdlib.Module,
    /// a function of a built-in module
    lib_fn: *const stdlib.Fn,
    /// a built-in method (`xs.push`) of a value of type `recv`
    method: struct { recv: T.Id, name: []const u8 },
};

/// The name under the cursor (`span`) and what it means.
pub const Found = struct { span: Span, target: Target };

/// The name at byte `off` of file `file`, if it refers to something.
pub fn at(w: World, file: u32, off: u32) ?Found {
    if (file >= w.g.files.len) return null;
    const prog = w.g.files[file].prog orelse return null;
    var f: Finder = .{ .w = w, .file = file, .off = off, .src = w.g.files[file].src };
    for (prog.decls) |*d| f.decl(d);
    return f.best;
}

const Finder = struct {
    w: World,
    file: u32,
    off: u32,
    src: []const u8,
    /// the function whose body is being walked (`funcs` index)
    func: ?u32 = null,
    /// the innermost name found so far that contains `off`
    best: ?Found = null,

    fn in(f: *const Finder, s: Span) bool {
        return s.start <= f.off and f.off <= s.end;
    }

    fn hit(f: *Finder, s: Span, t: ?Target) void {
        if (!f.in(s)) return;
        if (t) |x| f.best = .{ .span = s, .target = x };
    }

    fn decl(f: *Finder, d: *ast.Decl) void {
        switch (d.*) {
            .func => |fd| f.fnDecl(fd),
            .struct_ => |sd| {
                if (!f.in(sd.decl_span) and !f.in(sd.span)) return;
                // only the declaration the checker registered: a second `struct P` (E101) has
                // no type of its own, and its field indices would point into the first one's
                const si = if (structIn(f.w, f.file, sd.name)) |i| (if (structDecl(f.w, i) == sd) i else null) else null;
                f.hit(sd.span, if (si) |i| .{ .struct_ = i } else null);
                for (sd.fields, 0..) |fl, i| {
                    f.hit(fl.span, if (si) |s| .{ .field = .{ .s = s, .i = @intCast(i) } } else null);
                    f.typeExpr(fl.ty);
                }
                for (sd.methods) |m| f.fnDecl(m);
            },
            .enum_ => |ed| {
                if (!f.in(ed.decl_span) and !f.in(ed.span)) return;
                const ei = if (enumIn(f.w, f.file, ed.name)) |i| (if (enumDecl(f.w, i) == ed) i else null) else null;
                f.hit(ed.span, if (ei) |i| .{ .enum_ = i } else null);
                for (ed.variants, 0..) |v, i| {
                    f.hit(v.span, if (ei) |e| .{ .variant = .{ .e = e, .i = @intCast(i) } } else null);
                    for (v.fields) |fl| f.typeExpr(fl.ty);
                }
            },
            .const_ => |k| {
                if (!f.in(k.decl_span) and !f.in(k.span)) return;
                for (f.w.an.consts, 0..) |c, i| if (c.file == f.file and c.span.start == k.span.start) {
                    f.hit(k.span, .{ .const_ = @intCast(i) });
                };
                f.func = null;
                f.expr(k.value);
            },
            .use => |u| {
                for (u.names, u.name_spans) |n, s| {
                    if (std.meta.stringToEnum(stdlib.Module, n)) |m| f.hit(s, .{ .lib_module = m });
                }
                if (u.path) |p| {
                    const name = u.alias orelse check_decl.moduleStem(p);
                    const t = moduleIn(f.w, f.file, name);
                    f.hit(u.path_span, t);
                    if (u.alias != null) f.hit(u.alias_span, t);
                }
            },
            .allow, .broken => {},
        }
    }

    fn fnDecl(f: *Finder, fd: *ast.FnDecl) void {
        if (!f.in(fd.decl_span) and !f.in(fd.span)) return;
        // a method whose struct didn't check has no entry; its `id` would point elsewhere
        const ok = fd.id < f.w.an.funcs.len and f.w.an.funcs[fd.id].decl == fd;
        if (ok) f.hit(fd.span, .{ .func = fd.id });
        const prev = f.func;
        defer f.func = prev;
        f.func = if (ok) fd.id else null;
        for (fd.params) |p| {
            f.hit(p.span, f.localAt(p.span, p.name));
            if (p.ty) |t| f.typeExpr(t);
        }
        if (fd.ret) |t| f.typeExpr(t);
        f.block(fd.body);
    }

    fn typeExpr(f: *Finder, te: *ast.TypeExpr) void {
        if (!f.in(te.span)) return;
        switch (te.kind) {
            .name => |n| f.hit(te.span, typeIn(f.w, f.file, n)),
            .generic => |g| for (g.args) |a| f.typeExpr(a),
            .optional => |o| f.typeExpr(o),
            .qualified => |q| {
                f.hit(q.module_span, moduleIn(f.w, f.file, q.module));
                f.hit(q.name_span, qualifiedType(f.w, f.file, q.module, q.name));
            },
        }
    }

    fn block(f: *Finder, b: ast.Block) void {
        if (!f.in(b.span)) return;
        for (b.stmts) |s| if (f.in(s.span)) f.stmt(s);
    }

    fn stmt(f: *Finder, s: *ast.Stmt) void {
        switch (s.kind) {
            .let => |l| {
                f.hit(l.name_span, f.localAt(l.name_span, l.name));
                if (l.ty) |t| f.typeExpr(t);
                f.expr(l.value);
            },
            .assign => |a| {
                f.expr(a.target);
                f.expr(a.value);
            },
            .expr => |e| f.expr(e),
            .if_ => |i| {
                f.expr(i.cond);
                f.block(i.then);
                if (i.else_) |b| f.block(b);
            },
            .if_let => |i| {
                f.hit(i.name_span, f.localAt(i.name_span, i.name));
                f.expr(i.value);
                f.block(i.then);
                if (i.else_) |b| f.block(b);
            },
            .for_cond => |l| {
                f.expr(l.cond);
                f.block(l.body);
            },
            .for_range => |l| {
                f.hit(l.name_span, f.localAt(l.name_span, l.name));
                f.expr(l.lo);
                f.expr(l.hi);
                f.block(l.body);
            },
            .for_each => |l| {
                for (l.names) |p| f.hit(p.span, f.localAt(p.span, p.name));
                f.expr(l.iter);
                f.block(l.body);
            },
            .return_ => |r| if (r) |e| f.expr(e),
            .match => |m| {
                f.expr(m.subject);
                for (m.arms) |*arm| {
                    f.pattern(&arm.pattern, m.subject.ty);
                    f.block(arm.body);
                }
            },
            .block => |b| f.block(b),
            .break_, .continue_ => {},
        }
    }

    fn pattern(f: *Finder, p: *const ast.Pattern, subject: T.Id) void {
        if (!f.in(p.span)) return;
        switch (p.kind) {
            .variant => |v| {
                if (v.qual) |q| f.typeExpr(q);
                const start = if (v.qual) |q| q.span.end + 1 else p.span.start;
                const name_span: Span = .{ .start = start, .end = start + @as(u32, @intCast(v.name.len)) };
                const written = name_span.end <= f.src.len and eql(u8, f.src[name_span.start..name_span.end], v.name);
                // by name, not `p.index`: that stays 0 when the name is misspelled (E182)
                if (written and subject != 0) switch (f.w.an.types.get(subject)) {
                    .enum_ => |e| for (f.w.an.types.enums.items[e].variants, 0..) |vi, i| {
                        if (eql(u8, vi.name, v.name)) {
                            f.hit(name_span, .{ .variant = .{ .e = e, .i = @intCast(i) } });
                            break;
                        }
                    },
                    else => {},
                };
                for (v.binds) |b| f.hit(b.span, f.localAt(b.span, b.name));
            },
            else => {},
        }
    }

    fn expr(f: *Finder, e: *Expr) void {
        if (!f.in(e.span)) return;
        switch (e.kind) {
            .int, .float, .bool_, .none_ => {},
            .ident => |name| f.hit(e.span, f.identTarget(e, name)),
            .self_ => f.hit(e.span, f.resTarget(e)),
            .string => |parts| for (parts) |p| switch (p) {
                .expr => |x| f.expr(x),
                .lit => {},
            },
            .list => |xs| for (xs) |x| f.expr(x),
            .map => |es| for (es) |me| {
                f.expr(me.key);
                f.expr(me.value);
            },
            .unary => |u| f.expr(u.operand),
            .binary => |b| {
                f.expr(b.lhs);
                f.expr(b.rhs);
            },
            .call => |c| {
                f.expr(c.callee);
                for (c.args) |a| f.expr(a);
            },
            .field => |fl| {
                f.expr(fl.obj);
                f.hit(fl.name_span, f.fieldTarget(e, fl.obj, fl.name));
            },
            .index => |x| {
                f.expr(x.obj);
                f.expr(x.index);
            },
            .slice => |x| {
                f.expr(x.obj);
                if (x.lo) |lo| f.expr(lo);
                if (x.hi) |hi| f.expr(hi);
            },
            .try_ => |x| f.expr(x),
            .default => |d| {
                f.expr(d.lhs);
                f.expr(d.rhs);
            },
            .struct_lit => |sl| f.structLit(e, sl.name, sl.fields, sl.module, sl.module_span),
            .closure => |cl| {
                for (cl.params) |p| {
                    f.hit(p.span, f.localAt(p.span, p.name));
                    if (p.ty) |t| f.typeExpr(t);
                }
                f.expr(cl.body);
            },
            .fail => |x| {
                f.expr(x.msg);
                if (x.kind) |k| f.expr(k);
            },
        }
    }

    fn structLit(f: *Finder, e: *Expr, name: []const u8, fields: []ast.FieldInit, module: ?[]const u8, module_span: Span) void {
        const start = if (module != null) module_span.end + 1 else e.span.start;
        const name_span: Span = .{ .start = start, .end = start + @as(u32, @intCast(name.len)) };
        if (module) |m| f.hit(module_span, moduleIn(f.w, f.file, m));
        const si: ?u32 = if (e.ty != 0) switch (f.w.an.types.get(e.ty)) {
            .struct_ => |s| s,
            else => null,
        } else null;
        if (name_span.end <= f.src.len and eql(u8, f.src[name_span.start..name_span.end], name)) {
            f.hit(name_span, if (si) |s| .{ .struct_ = s } else null);
        }
        for (fields) |fi| {
            const idx: ?u32 = if (si) |s| indexOf(f.w.an.types.structs.items[s].field_names, fi.name) else null;
            f.hit(fi.name_span, if (idx) |i| .{ .field = .{ .s = si.?, .i = i } } else null);
            f.expr(fi.value);
        }
    }

    /// A local declared at `s` (its name), from the checker's log.
    fn localAt(f: *const Finder, s: Span, name: []const u8) ?Target {
        for (f.w.an.locals) |l| {
            if (l.file == f.file and l.local.span.start == s.start and eql(u8, l.local.name, name)) return .{ .local = l };
        }
        return null;
    }

    fn resTarget(f: *const Finder, e: *const Expr) ?Target {
        return switch (e.res) {
            .local => |slot| for (f.w.an.locals) |l| {
                if (l.file == f.file and l.local.slot == slot and std.meta.eql(l.func, f.func)) break .{ .local = l };
            } else null,
            .global_const => |k| .{ .const_ = k },
            .func => |i| .{ .func = i },
            .method => |m| .{ .func = m.func },
            else => null,
        };
    }

    fn identTarget(f: *const Finder, e: *const Expr, name: []const u8) ?Target {
        if (f.resTarget(e)) |t| return t;
        // names the checker doesn't resolve as values: `Shape` in `Shape.circle`, `util` in
        // `util.f()`, and a function named without being called (E212)
        return typeIn(f.w, f.file, name) orelse moduleIn(f.w, f.file, name) orelse funcIn(f.w, f.file, name);
    }

    fn fieldTarget(f: *const Finder, e: *const Expr, obj: *const Expr, name: []const u8) ?Target {
        const types = &f.w.an.types;
        switch (e.res) {
            .field => |idx| if (obj.ty != 0) switch (types.get(obj.ty)) {
                .struct_ => |s| if (idx < types.structs.items[s].field_names.len) return .{ .field = .{ .s = s, .i = idx } },
                else => {},
            },
            .variant => |v| switch (types.get(v.enum_ty)) {
                .enum_ => |ei| return .{ .variant = .{ .e = ei, .i = v.index } },
                else => {},
            },
            .lib => |n| for (&stdlib.fns) |*lf| {
                if (@backingInt(lf.id) == n) return .{ .lib_fn = lf };
            },
            .builtin => return .{ .method = .{ .recv = obj.ty, .name = name } },
            .none => {},
            else => return f.resTarget(e),
        }
        // `util.Point`, `fs.Kind`: a type inside a module
        if (obj.kind == .ident) return qualifiedType(f.w, f.file, obj.kind.ident, name);
        return null;
    }
};

fn indexOf(names: []const []const u8, name: []const u8) ?u32 {
    for (names, 0..) |n, i| if (eql(u8, n, name)) return @intCast(i);
    return null;
}

/// The declaration of struct `i`: the first struct of that name in its file (the checker
/// registers the first and reports any later one as E101).
pub fn structDecl(w: World, i: u32) ?*ast.StructDecl {
    const info = w.an.types.structs.items[i];
    if (info.file >= w.g.files.len) return null;
    const prog = w.g.files[info.file].prog orelse return null;
    for (prog.decls) |d| if (d == .struct_ and eql(u8, d.struct_.name, info.name)) return d.struct_;
    return null;
}

/// The declaration of enum `i` (the first enum of that name in its file).
pub fn enumDecl(w: World, i: u32) ?*ast.EnumDecl {
    const info = w.an.types.enums.items[i];
    if (info.file >= w.g.files.len) return null;
    const prog = w.g.files[info.file].prog orelse return null;
    for (prog.decls) |d| if (d == .enum_ and eql(u8, d.enum_.name, info.name)) return d.enum_;
    return null;
}

pub fn structIn(w: World, file: u32, name: []const u8) ?u32 {
    for (w.an.types.structs.items, 0..) |s, i| if (s.file == file and eql(u8, s.name, name)) return @intCast(i);
    return null;
}

pub fn enumIn(w: World, file: u32, name: []const u8) ?u32 {
    for (w.an.types.enums.items, 0..) |e, i| if (e.file == file and eql(u8, e.name, name)) return @intCast(i);
    return null;
}

/// The struct or enum `name` as file `file` sees it: its own, or a built-in one (`ErrorKind`).
pub fn typeIn(w: World, file: u32, name: []const u8) ?Target {
    if (structIn(w, file, name) orelse structIn(w, T.builtin_file, name)) |i| return .{ .struct_ = i };
    if (enumIn(w, file, name) orelse enumIn(w, T.builtin_file, name)) |i| return .{ .enum_ = i };
    return null;
}

/// `module.name` written in `file`: a type of a used file, or of a built-in module (`fs.Kind`).
fn qualifiedType(w: World, file: u32, module: []const u8, name: []const u8) ?Target {
    const m = moduleIn(w, file, module) orelse return null;
    switch (m) {
        .file_module => |fm| return typeIn(w, fm.file, name),
        .lib_module => |lm| {
            var buf: [64]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}.{s}", .{ @tagName(lm), name }) catch return null;
            return typeIn(w, T.builtin_file, full);
        },
        else => return null,
    }
}

/// The module `name` in file `file`: a `use "./x.rite"` (by its stem or `as` name) or `use fs`.
pub fn moduleIn(w: World, file: u32, name: []const u8) ?Target {
    const fl = w.g.files[file];
    const prog = fl.prog orelse return null;
    for (fl.imports) |imp| {
        const u = prog.decls[imp.decl].use;
        const n = u.alias orelse check_decl.moduleStem(u.path orelse continue);
        if (eql(u8, n, name)) return if (imp.file) |x| .{ .file_module = .{ .name = n, .file = x } } else null;
    }
    for (prog.decls) |d| if (d == .use and d.use.path == null) for (d.use.names) |n| {
        if (eql(u8, n, name)) if (std.meta.stringToEnum(stdlib.Module, n)) |m| return .{ .lib_module = m };
    };
    return null;
}

/// The top-level function `name` of file `file`.
pub fn funcIn(w: World, file: u32, name: []const u8) ?Target {
    for (w.an.funcs, 0..) |fi, i| if (fi.file == file and fi.owner == null and eql(u8, fi.decl.name, name)) return .{ .func = @intCast(i) };
    return null;
}

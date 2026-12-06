//! What an editor asks about one file of an analyzed program: where a name is declared
//! (definition), what it is (hover) and the file's outline (document symbols). Pure functions
//! over `check.analyzeGraph`'s result; `find.zig` says what is under the cursor.

const std = @import("std");
const ast = @import("../ast.zig");
const T = @import("../types.zig");
const check = @import("../check.zig");
const stdlib = @import("../stdlib.zig");
const check_call = @import("../check_call.zig");
pub const find = @import("find.zig");

const Span = ast.Span;
const World = find.World;
const Target = find.Target;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A place in a file of the program.
pub const Loc = struct { file: u32, span: Span };

/// Where the name at `off` is declared. Null for built-in names (they have no source).
pub fn definition(w: World, file: u32, off: u32) ?Loc {
    const hit = find.at(w, file, off) orelse return null;
    return declaredAt(w, hit.target);
}

pub fn declaredAt(w: World, t: Target) ?Loc {
    const types = &w.an.types;
    return switch (t) {
        .local => |l| .{ .file = l.file, .span = l.local.span },
        .func => |i| .{ .file = w.an.funcs[i].file, .span = w.an.funcs[i].decl.span },
        .const_ => |i| .{ .file = w.an.consts[i].file, .span = w.an.consts[i].span },
        .struct_ => |i| if (structDecl(w, i)) |d| .{ .file = types.structs.items[i].file, .span = d.span } else null,
        .enum_ => |i| if (enumDecl(w, i)) |d| .{ .file = types.enums.items[i].file, .span = d.span } else null,
        .field => |x| if (structDecl(w, x.s)) |d| (if (x.i < d.fields.len) Loc{ .file = types.structs.items[x.s].file, .span = d.fields[x.i].span } else null) else null,
        .variant => |x| if (enumDecl(w, x.e)) |d| (if (x.i < d.variants.len) Loc{ .file = types.enums.items[x.e].file, .span = d.variants[x.i].span } else null) else null,
        .file_module => |m| .{ .file = m.file, .span = .{ .start = 0, .end = 0 } },
        .lib_module, .lib_fn, .method => null,
    };
}

fn structDecl(w: World, i: u32) ?*ast.StructDecl {
    const info = w.an.types.structs.items[i];
    if (info.file >= w.g.files.len) return null;
    const prog = w.g.files[info.file].prog orelse return null;
    for (prog.decls) |d| if (d == .struct_ and std.mem.eql(u8, d.struct_.name, info.name)) return d.struct_;
    return null;
}

fn enumDecl(w: World, i: u32) ?*ast.EnumDecl {
    const info = w.an.types.enums.items[i];
    if (info.file >= w.g.files.len) return null;
    const prog = w.g.files[info.file].prog orelse return null;
    for (prog.decls) |d| if (d == .enum_ and std.mem.eql(u8, d.enum_.name, info.name)) return d.enum_;
    return null;
}

pub const Hover = struct {
    /// the name the text is about
    span: Span,
    /// rite code (a declaration or signature), for a fenced block
    code: []const u8,
};

/// What the name at `off` is, written as rite: `let total: Int`, `fn area(self) -> Float`.
pub fn hover(arena: Allocator, w: World, file: u32, off: u32) Allocator.Error!?Hover {
    const hit = find.at(w, file, off) orelse return null;
    var aw: Writer.Allocating = .init(arena);
    describe(&aw.writer, arena, w, hit.target) catch return error.OutOfMemory;
    if (aw.written().len == 0) return null;
    return .{ .span = hit.span, .code = aw.written() };
}

fn describe(o: *Writer, arena: Allocator, w: World, t: Target) Writer.Error!void {
    const types = &w.an.types;
    switch (t) {
        .local => |l| {
            if (!known(l.local.ty)) return;
            const kind = switch (l.local.kind) {
                .let_ => "let ",
                .var_ => "var ",
                .param => "(parameter) ",
                .self_ => "",
                .self_mut => "var ",
                .loop => "(loop variable) ",
                .bind => "(binding) ",
            };
            try o.print("{s}{s}: {s}", .{ kind, l.local.name, types.name(arena, l.local.ty) });
        },
        .func => |i| try fnSignature(o, arena, w, i),
        .const_ => |i| {
            const k = w.an.consts[i];
            if (!known(k.ty)) return;
            try o.print("{s}const {s}: {s}", .{ if (k.public) "pub " else "", k.name, types.name(arena, k.ty) });
        },
        .struct_ => |i| {
            const s = types.structs.items[i];
            try o.print("struct {s} {{", .{s.name});
            for (s.field_names, s.field_types, 0..) |n, ft, j| {
                if (j == 40) {
                    try o.writeAll("\n    ...");
                    break;
                }
                try o.print("\n    {s}: {s}", .{ n, types.name(arena, ft) });
            }
            try o.writeAll(if (s.field_names.len > 0) "\n}" else "}");
        },
        .enum_ => |i| {
            const e = types.enums.items[i];
            try o.print("enum {s} {{", .{e.name});
            for (e.variants, 0..) |v, j| {
                if (j == 40) {
                    try o.writeAll("\n    ...");
                    break;
                }
                try o.writeAll("\n    ");
                try variant(o, arena, w, v);
            }
            try o.writeAll(if (e.variants.len > 0) "\n}" else "}");
        },
        .field => |x| {
            const s = types.structs.items[x.s];
            try o.print("{s}.{s}: {s}", .{ s.name, s.field_names[x.i], types.name(arena, s.field_types[x.i]) });
        },
        .variant => |x| {
            const e = types.enums.items[x.e];
            try o.print("{s}.", .{e.name});
            try variant(o, arena, w, e.variants[x.i]);
        },
        .file_module => |m| try o.print("use \"{s}\" as {s}", .{ w.g.files[m.file].path, m.name }),
        .lib_module => |m| try o.print("use {s}", .{@tagName(m)}),
        .lib_fn => |f| try o.writeAll(stdlib.signature(arena, f)),
        .method => |m| {
            if (!known(m.recv)) return;
            const sig = check_call.methodSigIn(&w.an.types, arena, m.recv, m.name) orelse return;
            try o.print("{s}.{s}(", .{ types.name(arena, m.recv), m.name });
            for (sig.params, 0..) |p, j| {
                if (j > 0) try o.writeAll(", ");
                if (sig.closure) try o.print("|x: {s}| key", .{types.name(arena, p)}) else try o.writeAll(types.name(arena, p));
            }
            try o.writeByte(')');
            if (sig.ret != T.unit) try o.print(" -> {s}", .{types.name(arena, sig.ret)});
        },
    }
}

/// A type the checker worked out (not "never checked" or broken).
fn known(ty: T.Id) bool {
    return ty != 0 and ty != T.invalid;
}

fn variant(o: *Writer, arena: Allocator, w: World, v: T.VariantInfo) Writer.Error!void {
    try o.writeAll(v.name);
    if (v.field_names.len == 0) return;
    try o.writeByte('(');
    for (v.field_names, v.field_types, 0..) |n, ft, j| {
        if (j > 0) try o.writeAll(", ");
        try o.print("{s}: {s}", .{ n, w.an.types.name(arena, ft) });
    }
    try o.writeByte(')');
}

/// `fn name(a: Int) -> Str!`; a method as `fn Point.name(self, ...)`.
pub fn fnSignature(o: *Writer, arena: Allocator, w: World, i: u32) Writer.Error!void {
    const f = w.an.funcs[i];
    const types = &w.an.types;
    try o.writeAll(if (f.decl.public) "pub fn " else "fn ");
    if (f.owner) |s| try o.print("{s}.", .{types.structs.items[s].name});
    try o.print("{s}(", .{f.decl.name});
    if (f.decl.has_self) {
        try o.writeAll(if (f.decl.self_mutable) "var self" else "self");
        if (f.decl.params.len > 0) try o.writeAll(", ");
    }
    for (f.decl.params, 0..) |p, j| {
        if (j > 0) try o.writeAll(", ");
        const ty = if (j < f.params.len) f.params[j] else T.invalid;
        try o.print("{s}: {s}", .{ p.name, if (known(ty)) types.name(arena, ty) else "?" });
    }
    try o.writeByte(')');
    if (f.ret != T.unit) try o.print(" -> {s}", .{if (known(f.ret)) types.name(arena, f.ret) else "?"});
    if (f.fallible) try o.writeByte('!');
}

pub const SymbolKind = enum { function, method, struct_, field, enum_, variant, constant };

/// One entry of a file's outline. `range` is the whole declaration, `selection` its name.
pub const Symbol = struct {
    name: []const u8,
    /// a short description: a function's parameters and result, a field's type
    detail: []const u8,
    kind: SymbolKind,
    range: Span,
    selection: Span,
    children: []Symbol = &.{},
};

/// The outline of one parsed file: functions, structs (fields, methods), enums (variants) and
/// constants, in source order. Needs no type information, so it works on any parse.
pub fn symbols(arena: Allocator, src: []const u8, prog: ast.Program) Allocator.Error![]Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    for (prog.decls) |d| switch (d) {
        .func => |f| try out.append(arena, fnSymbol(src, f, .function)),
        .struct_ => |s| {
            const kids = try arena.alloc(Symbol, s.fields.len + s.methods.len);
            for (s.fields, 0..) |f, i| kids[i] = .{ .name = f.name, .detail = text(src, f.ty.span), .kind = .field, .range = f.decl_span, .selection = f.span };
            for (s.methods, 0..) |m, i| kids[s.fields.len + i] = fnSymbol(src, m, .method);
            try out.append(arena, .{ .name = s.name, .detail = "", .kind = .struct_, .range = s.decl_span, .selection = s.span, .children = kids });
        },
        .enum_ => |e| {
            const kids = try arena.alloc(Symbol, e.variants.len);
            for (e.variants, 0..) |v, i| {
                const detail = if (v.decl_span.end > v.span.end) text(src, .{ .start = v.span.end, .end = v.decl_span.end }) else "";
                kids[i] = .{ .name = v.name, .detail = detail, .kind = .variant, .range = v.decl_span, .selection = v.span };
            }
            try out.append(arena, .{ .name = e.name, .detail = "", .kind = .enum_, .range = e.decl_span, .selection = e.span, .children = kids });
        },
        .const_ => |k| try out.append(arena, .{ .name = k.name, .detail = "", .kind = .constant, .range = k.decl_span, .selection = k.span }),
        .broken => |b| {
            const name = b.name orelse continue;
            const kind: SymbolKind = switch (b.kind) {
                .func, .other => .function,
                .struct_ => .struct_,
                .enum_ => .enum_,
                .const_ => .constant,
            };
            try out.append(arena, .{ .name = name, .detail = "", .kind = kind, .range = b.decl_span, .selection = b.span });
        },
        .use, .allow => {},
    };
    return out.items;
}

fn fnSymbol(src: []const u8, f: *ast.FnDecl, kind: SymbolKind) Symbol {
    // the text between the name and the body: `(a: Int) -> Str!`
    const head_end = if (f.broken or f.body.span.start <= f.span.end) f.span.end else f.body.span.start;
    const detail = text(src, .{ .start = f.span.end, .end = head_end });
    return .{ .name = f.name, .detail = detail, .kind = kind, .range = f.decl_span, .selection = f.span };
}

/// `src[s]` trimmed, or "" when the span is outside the text; newlines folded to spaces would
/// need a copy, so a multi-line detail is cut at its first line.
fn text(src: []const u8, s: Span) []const u8 {
    if (s.start > s.end or s.end > src.len) return "";
    const t = std.mem.trim(u8, src[s.start..s.end], " \t\r\n");
    const nl = std.mem.findScalar(u8, t, '\n') orelse return t;
    return std.mem.trimEnd(u8, t[0..nl], " \t\r");
}

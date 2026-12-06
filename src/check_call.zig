//! Calls: functions, methods (user, built-in and library), variant constructors, arguments.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");
const json = @import("lib/json_types.zig");
const check_regex = @import("check_regex.zig");
const chk = @import("check.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;
const Checker = chk.Checker;
const MethodSig = chk.MethodSig;
const variantNames = Checker.variantNames;
const variantIndex = Checker.variantIndex;
const builtinFreeHint = Checker.builtinFreeHint;
const indexOf = Checker.indexOf;

/// `fs.read(...)`: a call of a built-in module's function, typed from `stdlib.fns`.
pub fn checkLibCall(c: *Checker, e: *Expr, callee: *Expr, f: *const stdlib.Fn, args: []*Expr, want: ?Id) Id {
    callee.res = .{ .lib = @backingInt(f.id) };
    const ret = if (f.ret == .decoded) jsonTarget(c, e, want) else stdlib.typeId(c.types, c.lib.*, f.ret);
    // an unknown `json.decode` target (E280) makes the call invalid, so nothing else complains
    const result = if (ret == T.invalid and f.ret == .decoded) T.invalid else if (f.fallible) c.types.fallible(ret) catch T.invalid else ret;
    if (args.len != f.params.len) {
        c.err("E270", e.span, c.hint("call it as `{s}`", .{stdlib.signature(c.arena, f)}), "`{s}.{s}` takes {d} argument(s), but {d} were given", .{ @tagName(f.module), f.name, f.params.len, args.len });
        for (args) |a| _ = c.checkExpr(a, null);
        return result;
    }
    for (args, f.params) |a, pa| {
        if (pa.ty == .any) {
            const t = c.checkExpr(a, null);
            if (c.isFallible(t)) {
                c.err("E142", a.span, "add `?` or `?? default`", "this call can fail and the error isn't handled", .{});
            } else jsonSupported(c, a.span, t, "write");
            continue;
        }
        const pw = stdlib.typeId(c.types, c.lib.*, pa.ty);
        const t = c.checkExpr(a, pw);
        c.expectType(a, t, pw, c.hint("`{s}` of `{s}.{s}`", .{ pa.name, @tagName(f.module), f.name }) orelse "this argument");
        if (f.id == .regex_compile and t == T.str) check_regex.checkPattern(c, a);
    }
    return result;
}

/// The type `json.decode(...)` reads: the one its place asks for (`let c: Config =
/// json.decode(s)?`, a parameter, a return value). Without one it's E280.
fn jsonTarget(c: *Checker, e: *Expr, want: ?Id) Id {
    const w = want orelse {
        c.err("E280", e.span, "say which type to read where the value goes: `let c: Config = json.decode(text)?`, or `return json.decode(text)?` in a function `-> Config!`", "`json.decode` needs to know which type to read", .{});
        return T.invalid;
    };
    const t = switch (c.types.get(w)) {
        .fallible => |x| x,
        else => w,
    };
    if (t == T.invalid) return T.invalid;
    jsonSupported(c, e.span, t, "read");
    return if (c.types.get(t) == .unit or c.types.get(t) == .never) T.invalid else t;
}

/// E281 when JSON can't hold some part of type `t` (`verb`: "read" or "write").
fn jsonSupported(c: *Checker, span: Span, t: Id, verb: []const u8) void {
    var seen: std.ArrayList(u32) = .empty;
    const bad = json.unsupported(c.types, t, &seen, c.arena) orelse return;
    const what = switch (c.types.get(bad)) {
        .enum_ => "an enum with fields has no one JSON form",
        .closure => "a closure isn't data",
        .struct_ => "it is made by the library; copy the fields you need into a struct of your own",
        .err => "an error isn't data; use `e.message`",
        .unit, .never => "it gives nothing",
        else => "JSON has no such value",
    };
    const fix = if (bad == t)
        c.hint("{s} a type made of Int, Float, Bool, Str, List, Map, structs and enums without fields", .{if (verb[0] == 'r') "read into" else "write"})
    else
        c.hint("`{s}` is inside `{s}`; use a type made of Int, Float, Bool, Str, List, Map, structs and enums without fields", .{ c.tname(bad), c.tname(t) });
    c.err("E281", span, fix orelse "", "JSON can't {s} `{s}`: {s}", .{ if (verb[0] == 'r') "be read into" else "hold", c.tname(bad), what });
}

pub fn checkArgs(c: *Checker, call_span: Span, what: []const u8, args: []*Expr, params: []const Id) void {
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

pub fn checkCall(c: *Checker, e: *Expr, callee: *Expr, args: []*Expr, want: ?Id) Id {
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
                // `Int(fail("..."))`: the argument never gives a value, so any conversion fits
                if (t == T.never) {
                    callee.res = .{ .conversion = if (name[0] == 'I') .to_int else if (name[0] == 'F') .to_float else .to_str };
                    return if (name[0] == 'I') T.int else if (name[0] == 'F') T.float else T.str;
                }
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
                    .lib_func => |lf| return c.checkLibCall(e, callee, lf, args, want),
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
                    const fix = check_regex.methodAlias(r, f.name) orelse c.suggest(f.name, stdlib.methodNames(c.arena, r)) orelse c.oneOf("its methods", stdlib.methodNames(c.arena, r)) orelse "see `rite spec`";
                    c.err("E276", f.name_span, fix, "`{s}` has no method `{s}`", .{ c.tname(ot), f.name });
                    for (args) |a| _ = c.checkExpr(a, null);
                    return T.invalid;
                };
                return c.checkLibCall(e, callee, lf, args, want);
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

pub fn methodSig(c: *Checker, recv: Id, name: []const u8) ?MethodSig {
    return methodSigIn(c.types, c.arena, recv, name);
}

/// Every built-in method name of `Str`, `List` and `Map` (`methodSigIn` says which type has which).
pub const builtin_methods = [_][]const u8{ "len", "upper_ascii", "lower_ascii", "trim", "starts_with", "ends_with", "contains", "find", "split", "lines", "replace", "to_int", "to_float", "push", "pop", "first", "last", "sort", "sort_by_key", "reverse", "join", "get", "has", "remove", "keys", "values" };

/// The built-in method `name` of a value of type `recv`, if there is one. May add types to
/// `types` (`Int?`, `List[Str]`); `arena` holds the parameter lists. Editors call it too.
pub fn methodSigIn(types: *T.Table, arena: std.mem.Allocator, recv: Id, name: []const u8) ?MethodSig {
    const eq = std.mem.eql;
    const ty = types.get(recv);
    const opt_int = types.optional(T.int) catch return null;
    switch (ty) {
        .str => {
            const strs = types.list(T.str) catch return null;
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
            if (eq(u8, name, "to_float")) return .{ .builtin = .str_to_float, .params = &.{}, .ret = types.optional(T.float) catch return null };
        },
        .list => |el| {
            const opt_el = types.optional(el) catch return null;
            const p1 = arena.alloc(Id, 1) catch return null;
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
            const pk = arena.alloc(Id, 1) catch return null;
            pk[0] = m.k;
            if (eq(u8, name, "len")) return .{ .builtin = .map_len, .params = &.{}, .ret = T.int };
            if (eq(u8, name, "get")) return .{ .builtin = .map_get, .params = pk, .ret = types.optional(m.v) catch return null };
            if (eq(u8, name, "has")) return .{ .builtin = .map_has, .params = pk, .ret = T.bool_ };
            if (eq(u8, name, "remove")) return .{ .builtin = .map_remove, .params = pk, .ret = T.unit };
            if (eq(u8, name, "keys")) return .{ .builtin = .map_keys, .params = &.{}, .ret = types.list(m.k) catch return null };
            if (eq(u8, name, "values")) return .{ .builtin = .map_values, .params = &.{}, .ret = types.list(m.v) catch return null };
        },
        else => {},
    }
    return null;
}

/// A fix for a method name that doesn't exist: other languages' spellings first, then the
/// closest real method.
pub fn methodHint(c: *Checker, recv: Id, name: []const u8) ?[]const u8 {
    const ty = c.types.get(recv);
    const pairs = [_][2][]const u8{
        .{ "append", "push" },                  .{ "add", "push" },             .{ "startswith", "starts_with" },
        .{ "startsWith", "starts_with" },       .{ "endswith", "ends_with" },   .{ "endsWith", "ends_with" },
        .{ "strip", "trim" },                   .{ "lstrip", "trim" },          .{ "rstrip", "trim" },
        .{ "trim_start", "trim" },              .{ "trim_end", "trim" },        .{ "toUpperCase", "upper_ascii" },
        .{ "toLowerCase", "lower_ascii" },      .{ "to_upper", "upper_ascii" }, .{ "to_lower", "lower_ascii" },
        .{ "upper", "upper_ascii" },            .{ "lower", "lower_ascii" },    .{ "sort_by", "sort_by_key" },
        .{ "sort_by_key_desc", "sort_by_key" }, .{ "at", "get" },               .{ "includes", "contains" },
        .{ "index", "find" },                   .{ "indexOf", "find" },         .{ "splitlines", "lines" },
        .{ "length", "len" },                   .{ "size", "len" },             .{ "count", "len" },
        .{ "has_key", "has" },                  .{ "contains_key", "has" },     .{ "delete", "remove" },
        .{ "parse", "to_int" },                 .{ "isdigit", "to_int" },
    };
    for (pairs) |pr| if (std.mem.eql(u8, pr[0], name) and c.methodSig(recv, pr[1]) != null) {
        return c.hint("use `.{s}(...)`", .{pr[1]});
    };
    if (std.mem.eql(u8, name, "items") and ty == .map) return "loop with `for (k, v) in m`";
    if (std.mem.eql(u8, name, "extend") and ty == .list) return "join lists with `a + b`, or push in a loop";
    if (std.mem.eql(u8, name, "format")) return "use interpolation: `\"{x}\"`";
    var names: std.ArrayList([]const u8) = .empty;
    for (builtin_methods) |m| if (c.methodSig(recv, m) != null) names.append(c.arena, m) catch {};
    return c.suggest(name, names.items);
}

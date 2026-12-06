//! Expressions: literals, operators, names, fields, indexing, struct literals.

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
const variantNames = Checker.variantNames;
const variantIndex = Checker.variantIndex;
const typeCandidates = Checker.typeCandidates;
const indexOf = Checker.indexOf;

pub fn isFallible(c: *Checker, t: Id) bool {
    return c.types.get(t) == .fallible;
}

pub fn expectBool(c: *Checker, e: *Expr, what: []const u8) void {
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
pub fn expectType(c: *Checker, e: *Expr, got: Id, want: Id, what: []const u8) void {
    if (got == want or got == T.invalid or want == T.invalid or got == T.never) return;
    if (c.types.get(want) == .optional) {
        const inner = c.types.get(want).optional;
        if (got == inner or got == T.none_lit) return;
    }
    var h: ?[]const u8 = null;
    if (got == T.int and want == T.float) h = c.hint("convert it: `Float(...)`", .{}) else if (got == T.float and want == T.int) h = "convert it: `Int(...)` (cuts off the fraction)" else if (want == T.str and (got == T.int or got == T.float or got == T.bool_)) h = "convert it: `Str(...)`, or use `\"{...}\"`" else if (got == T.str and want == T.int) h = "parse it: `s.to_int() ?? 0`" else if (c.types.get(got) == .optional and c.types.get(got).optional == want) h = "unwrap it: `x ?? default` or `if let v = x { ... }`" else if (c.types.get(got) == .fallible) h = "handle the error: add `?`, `?? default`, or `match`";
    c.err("E201", e.span, h orelse c.hint("give a `{s}` here", .{c.tname(want)}), "{s} should be `{s}`, but this is `{s}`", .{ what, c.tname(want), c.tname(got) });
}

/// An item of a list literal, or a key or value of a map literal, must be a value: a call
/// that can fail must be handled first (E142) and a call that returns nothing has no value
/// (E141). Gives the type the item counts as from here on, so one mistake gives one error.
pub fn itemValue(c: *Checker, e: *Expr, t: Id, what: []const u8) Id {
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

/// `x.decode(...)` (`json.decode`, written with a module name): its type comes from its place.
fn isDecodeCall(e: *const Expr) bool {
    if (e.kind != .call) return false;
    const callee = e.kind.call.callee;
    return callee.kind == .field and callee.kind.field.obj.kind == .ident and std.mem.eql(u8, callee.kind.field.name, "decode");
}

pub fn checkExpr(c: *Checker, e: *Expr, want: ?Id) Id {
    const t = c.checkExprInner(e, want);
    e.ty = t;
    return t;
}

pub fn checkExprInner(c: *Checker, e: *Expr, want: ?Id) Id {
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
                        const h: ?[]const u8 = if (it == T.float) "convert it: `Int(x)` (cuts off the fraction); `/` on two Ints gives an Int" else null;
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
            // `let c: Config = json.decode(s)?`: the call learns which type to give
            const t = c.checkExpr(inner, if (want) |w| c.types.fallible(w) catch null else null);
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
            // `json.decode(s) ?? Config { ... }`: with no type from outside, the fallback's type
            // says what to read, so the right side is checked first
            var lw: ?Id = if (want) |w| c.types.fallible(w) catch null else null;
            var rt_first: ?Id = null;
            if (lw == null and isDecodeCall(d.lhs)) {
                const rt0 = c.checkExpr(d.rhs, null);
                rt_first = rt0;
                if (rt0 != T.invalid and rt0 != T.never) lw = c.types.fallible(rt0) catch null;
            }
            const lt = c.checkExpr(d.lhs, lw);
            const inner: Id = switch (c.types.get(lt)) {
                .optional => |o| o,
                .fallible => |o| o,
                .invalid => {
                    if (rt_first == null) _ = c.checkExpr(d.rhs, null);
                    return T.invalid;
                },
                .none_lit => {
                    c.err("E232", d.lhs.span, "write the right side directly", "`none ?? x` is just `x`", .{});
                    return rt_first orelse c.checkExpr(d.rhs, want);
                },
                else => {
                    if (rt_first == null) _ = c.checkExpr(d.rhs, null);
                    c.err("E232", e.span, "remove `?? ...`: the left side is never empty", "`??` needs an optional or a call that can fail on the left, but this is `{s}`", .{c.tname(lt)});
                    return lt;
                },
            };
            const rt = rt_first orelse c.checkExpr(d.rhs, inner);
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
pub fn structLit(c: *Checker, e: *Expr, fields: []ast.FieldInit, sid: Id, name: []const u8) Id {
    if (sid == T.invalid) {
        for (fields) |f| _ = c.checkExpr(f.value, null);
        return T.invalid;
    }
    if (c.types.get(sid) != .struct_) {
        c.err("E240", e.span, c.hint("build an enum value with `{s}.variant(...)`", .{name}), "`{s}` is an enum, not a struct", .{name});
        return T.invalid;
    }
    const info = c.types.structs.items[c.types.get(sid).struct_];
    if (@import("check_regex.zig").sealedLit(c, e.span, info)) {
        for (fields) |f| _ = c.checkExpr(f.value, null);
        return sid;
    }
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

pub fn compareHint(c: *Checker, a: Id, b: Id) ?[]const u8 {
    if ((a == T.int and b == T.float) or (a == T.float and b == T.int)) return "convert one side: `Float(n)`";
    if ((a == T.int and b == T.str) or (a == T.str and b == T.int)) return "parse the string first: `s.to_int() ?? 0`, or compare with a number literal";
    if (c.types.get(a) == .optional or c.types.get(b) == .optional) return "unwrap the optional first: `x ?? default` or `if let v = x`";
    return null;
}

pub fn arith(c: *Checker, op: ast.BinOp, lt: Id, rt: Id, s: Span, lhs: *Expr, rhs: *Expr) Id {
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

pub fn checkField(c: *Checker, e: *Expr, obj: *Expr, name: []const u8, name_span: Span) Id {
    // editor mode: `re.` still being typed (the parser reported it): check only what is before it
    if (name.len == 0) {
        if (c.moduleNamed(obj) == null and c.namedType(obj) == null) _ = c.checkExpr(obj, null);
        return T.invalid;
    }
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

pub fn isCompare(op: ast.BinOp) bool {
    return switch (op) {
        .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };
}

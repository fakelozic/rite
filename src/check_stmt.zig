//! Statements: function bodies, blocks, local scopes, assignment and mutability, and the flow
//! facts the checker needs (does a block always exit, does a loop break).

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
const FnInfo = chk.FnInfo;
const LocalKind = chk.LocalKind;
const Local = chk.Local;

pub fn resetFn(c: *Checker, f: ?*const FnInfo) void {
    c.locals.clearRetainingCapacity();
    c.scope_marks.clearRetainingCapacity();
    c.next_slot = 0;
    c.loop_depth = 0;
    c.cur = f;
}

pub fn pushScope(c: *Checker) void {
    c.scope_marks.append(c.arena, c.locals.items.len) catch {};
}

pub fn popScope(c: *Checker) void {
    const m = c.scope_marks.pop() orelse return;
    c.locals.shrinkRetainingCapacity(m);
}

/// Declare a local; returns its slot. Refuses shadowing anything visible.
pub fn declare(c: *Checker, name: []const u8, s: Span, ty: Id, kind: LocalKind) u32 {
    const slot = c.next_slot;
    c.next_slot += 1;
    if (std.mem.eql(u8, name, "_")) return slot;
    if (c.lookupLocal(name)) |prev| {
        const p = diag.position(c.diags_src, prev.span.start);
        c.err("E120", s, c.hint("give it a new name, e.g. `{s}2`, or assign to the existing one with `{s} = ...`", .{ name, name }), "`{s}` is already declared on line {d}; rite doesn't allow shadowing", .{ name, p.line });
    } else if (c.declaredAnywhere(name) != null) {
        c.err("E120", s, "choose another name", "`{s}` is already a top-level name", .{name});
    }
    const l: Local = .{ .name = name, .ty = ty, .kind = kind, .span = s, .slot = slot };
    c.locals.append(c.arena, l) catch {};
    if (c.local_log) |log| log.append(c.arena, .{ .local = l, .func = if (c.cur) |f| f.decl.id else null, .file = c.file }) catch {};
    return slot;
}

pub fn lookupLocal(c: *Checker, name: []const u8) ?*Local {
    var i = c.locals.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, c.locals.items[i].name, name)) return &c.locals.items[i];
    }
    return null;
}

pub fn checkFn(c: *Checker, f: *FnInfo) void {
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

pub fn checkBlock(c: *Checker, b: ast.Block) void {
    c.pushScope();
    c.checkBlockNoScope(b);
    c.popScope();
}

pub fn checkBlockNoScope(c: *Checker, b: ast.Block) void {
    for (b.stmts, 0..) |s, i| {
        c.checkStmt(s);
        if (i + 1 < b.stmts.len and stmtExits(s)) {
            c.err("E131", b.stmts[i + 1].span, "remove it, or move it before the line that leaves", "this code can never run", .{});
            break;
        }
    }
}

pub fn checkStmt(c: *Checker, s: *Stmt) void {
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
                // `re.` being typed in the editor: the parser reported it
                .field => |f| if (f.name.len > 0) c.err("E143", e.span, "store it with `let x = ...`, or remove the line", "this value is computed and thrown away", .{}),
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

pub fn rangeHint(c: *Checker, t: Id) ?[]const u8 {
    if (t == T.float) return "convert with `Int(x)`";
    if (c.types.get(t) == .list) return "loop over the list directly: `for x in xs`, or `for i in 0..xs.len()`";
    return null;
}

pub fn checkAssign(c: *Checker, s: *Stmt, target: *Expr, op: ast.AssignOp, value: *Expr) void {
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
            } else {
                // a sealed library value can't change even in a `var`: say only that
                if (!@import("check_regex.zig").sealedAssign(c, target.span, target.kind.field.obj.ty)) c.requireMutable(target, "assigning");
            }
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
pub fn requireMutable(c: *Checker, place: *Expr, action: []const u8) void {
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

pub fn assignOpText(op: ast.AssignOp) []const u8 {
    return switch (op) {
        .set => "=",
        .add => "+=",
        .sub => "-=",
        .mul => "*=",
        .div => "/=",
        .mod => "%=",
    };
}

pub fn isConstExpr(e: *Expr) bool {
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
pub fn stmtExits(s: *Stmt) bool {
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
pub fn isExitCall(e: *Expr) bool {
    if (e.kind != .call) return false;
    const r = e.kind.call.callee.res;
    return r == .builtin and r.builtin == .exit;
}

pub fn blockExits(b: ast.Block) bool {
    if (b.stmts.len == 0) return false;
    return stmtExits(b.stmts[b.stmts.len - 1]);
}

pub fn containsBreak(b: ast.Block) bool {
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

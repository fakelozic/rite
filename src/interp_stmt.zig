//! Statements of the reference interpreter (see interp.zig for the rules on errors and memory).

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const rc = @import("rc.zig");
const I = @import("interp.zig");
const expr = @import("interp_expr.zig");

const Interp = I.Interp;
const EvalError = I.EvalError;
const Flow = I.Flow;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Value = V.Value;

pub fn execBlock(it: *Interp, b: ast.Block) EvalError!Flow {
    for (b.stmts) |s| {
        const fl = try exec(it, s);
        if (fl != .normal) return fl;
    }
    return .normal;
}

fn exec(it: *Interp, s: *Stmt) EvalError!Flow {
    switch (s.kind) {
        .let => |l| it.setSlot(l.slot, try it.eval(l.value)),
        .assign => |a| try assign(it, a.target, a.op, a.value),
        .expr => |e| it.release(try it.eval(e)),
        .if_ => |i| {
            if ((try it.eval(i.cond)).bool_) return it.execBlock(i.then);
            if (i.else_) |e| return it.execBlock(e);
        },
        .if_let => |il| {
            const v = try it.eval(il.value);
            if (v != .none) {
                it.setSlot(il.slot, v);
                return it.execBlock(il.then);
            }
            if (il.else_) |e| return it.execBlock(e);
        },
        .for_cond => |w| while ((try it.eval(w.cond)).bool_) {
            switch (try it.execBlock(w.body)) {
                .brk => break,
                .ret => return .ret,
                else => {},
            }
        },
        .for_range => |fr| {
            const lo = (try it.eval(fr.lo)).int;
            const hi = (try it.eval(fr.hi)).int;
            var i = lo;
            while (if (fr.inclusive) i <= hi else i < hi) {
                it.setSlot(fr.slot, .{ .int = i });
                switch (try it.execBlock(fr.body)) {
                    .brk => break,
                    .ret => return .ret,
                    else => {},
                }
                if (i == std.math.maxInt(i64)) break;
                i += 1;
            }
        },
        .for_each => |fe| {
            // the loop holds the collection as it was: changing the variable inside the loop
            // copies it (rc.zig), so the loop walks a snapshot
            const snap = try it.eval(fe.iter);
            defer it.release(snap);
            switch (snap) {
                .list => |l| for (l.items) |item| {
                    it.setSlot(fe.names[0].slot, rc.retain(item));
                    switch (try it.execBlock(fe.body)) {
                        .brk => break,
                        .ret => return .ret,
                        else => {},
                    }
                },
                .map => |m| for (m.keys(), m.values()) |k, v| {
                    it.setSlot(fe.names[0].slot, rc.retain(Value.fromKey(k)));
                    it.setSlot(fe.names[1].slot, rc.retain(v));
                    switch (try it.execBlock(fe.body)) {
                        .brk => break,
                        .ret => return .ret,
                        else => {},
                    }
                },
                else => unreachable,
            }
        },
        .break_ => return .brk,
        .continue_ => return .cont,
        .return_ => |v| {
            const r = if (v) |e| try it.eval(e) else .unit;
            it.release(it.ret_val);
            it.ret_val = r;
            return .ret;
        },
        .match => |m| return execMatch(it, m.subject, m.arms),
        .block => |b| return it.execBlock(b),
    }
    return .normal;
}

fn execMatch(it: *Interp, subject: *Expr, arms: []ast.Arm) EvalError!Flow {
    const sty = it.prog.types.get(subject.ty);
    if (sty == .fallible) {
        const v = it.eval(subject) catch |e| switch (e) {
            error.Fail => {
                for (arms) |arm| switch (arm.pattern.kind) {
                    .wildcard => return it.execBlock(arm.body),
                    .variant => |pv| if (arm.pattern.index == 1) {
                        if (pv.binds.len == 1) {
                            const msg = rc.retain(.{ .str = it.fail_msg }).str;
                            it.setSlot(pv.binds[0].slot, try rc.newErr(it.heap, msg, @backingInt(it.fail_kind)));
                        }
                        return it.execBlock(arm.body);
                    },
                    else => {},
                };
                unreachable;
            },
            else => return e,
        };
        return matchSome(it, arms, v);
    }
    const v = try it.eval(subject);
    switch (sty) {
        .optional => {
            if (v == .none) {
                for (arms) |arm| switch (arm.pattern.kind) {
                    .wildcard, .none_ => return it.execBlock(arm.body),
                    else => {},
                };
                unreachable;
            }
            return matchSome(it, arms, v);
        },
        .enum_ => {
            const ev = v.enum_;
            for (arms) |arm| switch (arm.pattern.kind) {
                .wildcard => {
                    it.release(v);
                    return it.execBlock(arm.body);
                },
                .variant => |pv| if (arm.pattern.index == ev.tag) {
                    for (pv.binds, 0..) |b, j| it.setSlot(b.slot, rc.retain(ev.fields[j]));
                    it.release(v);
                    return it.execBlock(arm.body);
                },
                else => {},
            };
            unreachable;
        },
        else => {
            defer it.release(v);
            for (arms) |arm| switch (arm.pattern.kind) {
                .wildcard => return it.execBlock(arm.body),
                .int => |n| if (v.int == n) return it.execBlock(arm.body),
                .string => |str| if (std.mem.eql(u8, v.str, str)) return it.execBlock(arm.body),
                else => {},
            };
            unreachable;
        },
    }
}

/// the `some(v)` / `ok(v)` arm; takes over `v`
fn matchSome(it: *Interp, arms: []ast.Arm, v: Value) EvalError!Flow {
    for (arms) |arm| switch (arm.pattern.kind) {
        .wildcard => {
            it.release(v);
            return it.execBlock(arm.body);
        },
        .variant => |pv| if (arm.pattern.index == 0) {
            if (pv.binds.len == 1) it.setSlot(pv.binds[0].slot, v) else it.release(v);
            return it.execBlock(arm.body);
        },
        else => {},
    };
    unreachable;
}

fn assign(it: *Interp, target: *Expr, op: ast.AssignOp, value: *Expr) EvalError!void {
    // `s = s + t` is `s += t`, so it can grow `s` in place instead of copying it each time
    var o = op;
    var rhs = value;
    if (op == .set and target.kind == .ident and target.res == .local and value.kind == .binary) {
        const b = value.kind.binary;
        // only when `t` can't change `s` while it is computed (no calls)
        if (b.op == .add and b.lhs.kind == .ident and b.lhs.res == .local and b.lhs.res.local == target.res.local and expr.isPure(b.rhs)) {
            o = .add;
            rhs = b.rhs;
        }
    }
    const v = try it.eval(rhs);
    const p = it.placePtr(target, o == .set) catch |e| {
        it.release(v);
        return e;
    };
    if (o == .set) {
        const old = p.*;
        p.* = v;
        it.release(old);
        return;
    }
    const bop: ast.BinOp = switch (o) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .set => unreachable,
    };
    // the old value is taken out of the place, so `arith` may grow it in place when nothing
    // else holds it
    const old = p.*;
    p.* = .unit;
    p.* = try it.arith(bop, old, v, target.span.to(rhs.span));
}

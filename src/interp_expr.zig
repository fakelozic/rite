//! Expressions and calls of the reference interpreter (see interp.zig for the rules on errors
//! and memory: `eval` gives its caller one count of the value).

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const rc = @import("rc.zig");
const I = @import("interp.zig");
const builtins = @import("builtins.zig");
const stdlib = @import("stdlib.zig");
const stdlib_run = @import("stdlib_run.zig");

const Interp = I.Interp;
const EvalError = I.EvalError;
const Expr = ast.Expr;
const Span = ast.Span;
const Value = V.Value;

/// True when evaluating `e` can't change any variable: it has no calls (only a call to a
/// method that changes its receiver can change a variable in the middle of an expression).
/// Conservative: any call counts.
pub fn isPure(e: *Expr) bool {
    return switch (e.kind) {
        .int, .float, .bool_, .none_, .ident, .self_ => true,
        .string => |parts| for (parts) |p| switch (p) {
            .lit => {},
            .expr => |x| if (!isPure(x)) break false,
        } else true,
        .list => |items| for (items) |x| {
            if (!isPure(x)) break false;
        } else true,
        .map => |entries| for (entries) |en| {
            if (!isPure(en.key) or !isPure(en.value)) break false;
        } else true,
        .struct_lit => |sl| for (sl.fields) |f| {
            if (!isPure(f.value)) break false;
        } else true,
        .unary => |u| isPure(u.operand),
        .binary => |b| isPure(b.lhs) and isPure(b.rhs),
        .field => |f| isPure(f.obj),
        .index => |ix| isPure(ix.obj) and isPure(ix.index),
        .slice => |sl| isPure(sl.obj) and (if (sl.lo) |x| isPure(x) else true) and (if (sl.hi) |x| isPure(x) else true),
        .default => |d| isPure(d.lhs) and isPure(d.rhs),
        .call, .try_, .fail, .closure => false,
    };
}

pub fn eval(it: *Interp, e: *Expr) EvalError!Value {
    switch (e.kind) {
        .int => |n| return .{ .int = n },
        .float => |x| return .{ .float = x },
        .bool_ => |b| return .{ .bool_ = b },
        .none_ => return .none,
        .string => |parts| return interpolate(it, e, parts),
        .ident, .self_ => return switch (e.res) {
            .local => |slot| rc.retain(it.slots[slot]),
            .global_const => |k| rc.retain(it.consts[k]),
            else => unreachable,
        },
        .list => |items| {
            const out = try rc.newListCap(it.heap, items.len);
            errdefer it.release(out);
            for (items) |x| out.list.appendAssumeCapacity(try eval(it, x));
            return out;
        },
        .map => |entries| {
            const out = try rc.newMap(it.heap);
            errdefer it.release(out);
            for (entries) |en| {
                const k = try eval(it, en.key);
                const v = eval(it, en.value) catch |err| {
                    it.release(k);
                    return err;
                };
                const gop = try out.map.getOrPut(it.heap, k.toKey());
                if (gop.found_existing) {
                    it.release(k);
                    it.release(gop.value_ptr.*);
                }
                gop.value_ptr.* = v;
            }
            return out;
        },
        .unary => |u| {
            const v = try eval(it, u.operand);
            switch (u.op) {
                .not => return .{ .bool_ = !v.bool_ },
                .neg => switch (v) {
                    .int => |n| {
                        if (n == std.math.minInt(i64)) return it.panicAt(e.span, "integer overflow: -({d}) doesn't fit in an Int", .{n});
                        return .{ .int = -n };
                    },
                    .float => |x| return .{ .float = -x },
                    else => unreachable,
                },
            }
        },
        .binary => |b| {
            if (b.op == .@"and") return if (!(try eval(it, b.lhs)).bool_) .{ .bool_ = false } else eval(it, b.rhs);
            if (b.op == .@"or") return if ((try eval(it, b.lhs)).bool_) .{ .bool_ = true } else eval(it, b.rhs);
            // the left side is held while the right one runs: a right side that changes the
            // variable (`xs == [xs.pop() ?? 0]`) copies it first (rc.zig), so `l` stays as read
            const l = try eval(it, b.lhs);
            const r = eval(it, b.rhs) catch |err| {
                it.release(l);
                return err;
            };
            switch (b.op) {
                .eq, .ne => {
                    defer it.release(l);
                    defer it.release(r);
                    const same = V.eql(l, r) catch return it.tooDeep(e.span, "compare");
                    return .{ .bool_ = if (b.op == .eq) same else !same };
                },
                .lt, .le, .gt, .ge => {
                    defer it.release(l);
                    defer it.release(r);
                    const ord = I.order(l, r) orelse return .{ .bool_ = false }; // NaN
                    return .{ .bool_ = switch (b.op) {
                        .lt => ord == .lt,
                        .le => ord != .gt,
                        .gt => ord == .gt,
                        .ge => ord != .lt,
                        else => unreachable,
                    } };
                },
                else => return arith(it, b.op, l, r, e.span),
            }
        },
        .call => |c| return evalCall(it, e, c.callee, c.args),
        .field => |f| {
            if (e.res == .variant) return makeVariant(it, e.res.variant.enum_ty, e.res.variant.index, &.{});
            if (e.res == .global_const) return rc.retain(it.consts[e.res.global_const]); // `util.MAX`
            const o = try eval(it, f.obj);
            defer it.release(o);
            return switch (o) {
                .struct_ => |obj| rc.retain(obj.fields[e.res.field]),
                .err => |x| if (e.res.field == 0) rc.retain(.{ .str = x.message }) else try makeVariant(it, it.prog.lib.error_kind, x.kind, &.{}),
                else => unreachable,
            };
        },
        .index => |ix| {
            const o = try eval(it, ix.obj);
            defer it.release(o);
            const k = try eval(it, ix.index);
            defer it.release(k);
            switch (o) {
                .list => |l| return rc.retain(l.items[try it.checkIndex(ix.index.span, k.int, l.items.len)]),
                .map => |m| return rc.retain(m.get(k.toKey()) orelse return @import("interp_place.zig").missingKey(it, ix.index.span, k)),
                else => unreachable,
            }
        },
        .slice => |sl| return builtins.slice(it, e, sl.obj, sl.lo, sl.hi),
        // the error a `?` hands up must pass every `??` and `match` until its function returns
        .try_ => |inner| return eval(it, inner) catch |err| switch (err) {
            error.Fail => error.HandUp,
            else => err,
        },
        .default => |d| {
            if (it.prog.types.get(d.lhs.ty) == .fallible) {
                return eval(it, d.lhs) catch |err| switch (err) {
                    error.Fail => eval(it, d.rhs),
                    else => err,
                };
            }
            const v = try eval(it, d.lhs);
            return if (v == .none) eval(it, d.rhs) else v;
        },
        .struct_lit => |sl| {
            const sid = it.prog.types.get(e.ty).struct_;
            const info = it.prog.types.structs.items[sid];
            const obj = try rc.newObj(it.heap, sid, info.field_names.len);
            const out: Value = .{ .struct_ = obj };
            errdefer it.release(out);
            for (sl.fields) |f| {
                const idx = for (info.field_names, 0..) |n, i| {
                    if (std.mem.eql(u8, n, f.name)) break i;
                } else unreachable;
                obj.fields[idx] = try eval(it, f.value);
            }
            return out;
        },
        .closure => unreachable, // only inside sort_by_key, which evaluates the body itself
        .fail => |fl| {
            const msg = try eval(it, fl.msg);
            var kind: stdlib.ErrorKind = .other;
            if (fl.kind) |k| {
                const kv = eval(it, k) catch |err| {
                    it.release(msg);
                    return err;
                };
                kind = @fromBackingInt(@intCast(kv.enum_.tag));
                it.release(kv);
            }
            it.setFail(e.span, kind, msg.str);
            return error.HandUp;
        },
    }
}

/// A string literal (made once, never freed) or `"text {value}"` (a new Str each time).
fn interpolate(it: *Interp, e: *Expr, parts: []const ast.StrPart) EvalError!Value {
    const plain = for (parts) |p| {
        if (p == .expr) break false;
    } else true;
    if (plain) {
        if (it.lits.get(e)) |s| return .{ .str = s };
        var len: usize = 0;
        for (parts) |p| len += p.lit.len;
        const buf = try it.a.alloc(u8, len);
        len = 0;
        for (parts) |p| {
            @memcpy(buf[len..][0..p.lit.len], p.lit);
            len += p.lit.len;
        }
        const s = try rc.immortalStr(it.heap, buf);
        try it.lits.put(it.a, e, s);
        return .{ .str = s };
    }
    var aw: std.Io.Writer.Allocating = .init(it.heap);
    defer aw.deinit();
    for (parts) |p| switch (p) {
        .lit => |s| try aw.writer.writeAll(s),
        .expr => |x| {
            const v = try eval(it, x);
            defer it.release(v);
            V.write(&aw.writer, &it.prog.types, v, true) catch |err| switch (err) {
                error.TooDeep => return it.tooDeep(x.span, "print"),
                // an allocating writer fails only when memory runs out
                error.WriteFailed => return error.OutOfMemory,
            };
        },
    };
    return rc.newStr(it.heap, aw.written());
}

/// An enum value; takes over `fields` (from `it.heap`). A variant without fields is made once.
pub fn makeVariant(it: *Interp, enum_ty: u32, tag: u32, fields: []Value) EvalError!Value {
    const ty = it.prog.types.get(enum_ty).enum_;
    if (fields.len == 0) {
        const key = @as(u64, ty) << 32 | tag;
        if (it.plain_variants.get(key)) |v| return v;
        const v = try rc.newEnum(it.heap, ty, tag, &.{});
        rc.makeImmortal(v);
        try it.plain_variants.put(it.a, key, v);
        return v;
    }
    return rc.newEnum(it.heap, ty, tag, fields);
}

/// Evaluate the arguments into a new array from `it.heap` (owned values); on an error the ones
/// already made are released.
fn evalArgs(it: *Interp, extra: usize, args: []*Expr) EvalError![]Value {
    const vals = try it.heap.alloc(Value, extra + args.len);
    @memset(vals, .unit);
    for (args, vals[extra..]) |a, *v| v.* = eval(it, a) catch |err| {
        for (vals) |x| it.release(x);
        it.heap.free(vals);
        return err;
    };
    return vals;
}

fn evalCall(it: *Interp, e: *Expr, callee: *Expr, args: []*Expr) EvalError!Value {
    switch (callee.res) {
        .func => |fid| {
            const vals = try evalArgs(it, 0, args);
            defer it.heap.free(vals);
            return it.callFn(fid, vals, null, e.span);
        },
        .method => |m| {
            const vals = try evalArgs(it, 0, args);
            defer it.heap.free(vals);
            const recv = callee.kind.field.obj;
            if (it.prog.funcs[m.func].decl.self_mutable) {
                const p = it.placePtr(recv, false) catch |err| {
                    for (vals) |x| it.release(x);
                    return err;
                };
                return it.callFn(m.func, vals, p, e.span);
            }
            var self_val = eval(it, recv) catch |err| {
                for (vals) |x| it.release(x);
                return err;
            };
            return it.callFn(m.func, vals, &self_val, e.span);
        },
        .variant => |vr| return makeVariant(it, vr.enum_ty, vr.index, try evalArgs(it, 0, args)),
        .conversion => |cv| {
            const v = try eval(it, args[0]);
            switch (cv) {
                .to_int => return switch (v) {
                    .int => v,
                    .bool_ => |b| .{ .int = @intFromBool(b) },
                    .float => |x| {
                        if (std.math.isNan(x) or x >= 9.223372036854775807e18 or x < -9.223372036854775808e18) {
                            var fb: [64]u8 = undefined;
                            var fw = std.Io.Writer.fixed(&fb);
                            V.writeFloat(&fw, x) catch {};
                            return it.panicAt(e.span, "Int(...) got {s}, which doesn't fit in an Int", .{fw.buffered()});
                        }
                        return .{ .int = @intFromFloat(@trunc(x)) };
                    },
                    else => unreachable,
                },
                .to_float => return switch (v) {
                    .int => |n| .{ .float = @floatFromInt(n) },
                    .float => v,
                    else => unreachable,
                },
                .to_str => {
                    defer it.release(v);
                    var aw: std.Io.Writer.Allocating = .init(it.heap);
                    defer aw.deinit();
                    V.write(&aw.writer, &it.prog.types, v, true) catch |err| switch (err) {
                        error.TooDeep => return it.tooDeep(args[0].span, "print"),
                        // an allocating writer fails only when memory runs out
                        error.WriteFailed => return error.OutOfMemory,
                    };
                    return rc.newStr(it.heap, aw.written());
                },
            }
        },
        .builtin => |b| return builtins.call(it, e, b, callee, args),
        .lib => |id| {
            // a method of a library type (`cmd.dir(p)`) gets its receiver first
            const recv: ?Value = if (stdlib.fns[id].recv != null) try eval(it, callee.kind.field.obj) else null;
            const vals = evalArgs(it, @intFromBool(recv != null), args) catch |err| {
                if (recv) |r| it.release(r);
                return err;
            };
            if (recv) |r| vals[0] = r;
            defer {
                for (vals) |x| it.release(x);
                it.heap.free(vals);
            }
            return stdlib_run.call(it, e, @fromBackingInt(@intCast(id)), vals);
        },
        else => unreachable,
    }
}

/// `l op r` for arithmetic and `+` on Str and List. Takes over `l` and `r`; when nothing else
/// holds `l` it is grown in place (`s += t`, `xs += ys`).
pub fn arith(it: *Interp, op: ast.BinOp, l: Value, r: Value, s: Span) EvalError!Value {
    switch (l) {
        .int => |a| {
            const b = r.int;
            const res = switch (op) {
                .add => @addWithOverflow(a, b),
                .sub => @subWithOverflow(a, b),
                .mul => @mulWithOverflow(a, b),
                .div, .mod => {
                    if (b == 0) return it.panicAt(s, "division by zero ({d} {s} 0)", .{ a, op.text() });
                    if (b == -1) {
                        if (op == .mod) return .{ .int = 0 };
                        if (a == std.math.minInt(i64)) return it.panicAt(s, "integer overflow: {d} / -1 doesn't fit in an Int", .{a});
                        return .{ .int = -a };
                    }
                    // truncate toward zero, like Go and Rust: -7 / 2 == -3, -7 % 2 == -1
                    return .{ .int = if (op == .div) @divTrunc(a, b) else @rem(a, b) };
                },
                else => unreachable,
            };
            if (res[1] != 0) return it.panicAt(s, "integer overflow: {d} {s} {d} doesn't fit in an Int", .{ a, op.text(), b });
            return .{ .int = res[0] };
        },
        .float => |a| {
            const b = r.float;
            return .{ .float = switch (op) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div, .mod => blk: {
                    if (b == 0) {
                        var fb: [64]u8 = undefined;
                        var fw = std.Io.Writer.fixed(&fb);
                        V.writeFloat(&fw, a) catch {};
                        return it.panicAt(s, "division by zero ({s} {s} 0.0)", .{ fw.buffered(), op.text() });
                    }
                    break :blk if (op == .div) a / b else @rem(a, b);
                },
                else => unreachable,
            } };
        },
        .str => |a| {
            defer it.release(r);
            return .{ .str = try rc.concat(it.heap, a, r.str) };
        },
        .list => {
            defer it.release(r);
            var out = l;
            const list = if (rc.unique(l)) l.list else blk: {
                const n = try rc.newListCap(it.heap, l.list.items.len + r.list.items.len);
                for (l.list.items) |x| n.list.appendAssumeCapacity(rc.retain(x));
                it.release(l);
                out = n;
                break :blk n.list;
            };
            try list.ensureUnusedCapacity(it.heap, r.list.items.len);
            for (r.list.items) |x| list.appendAssumeCapacity(rc.retain(x));
            return out;
        },
        else => unreachable,
    }
}

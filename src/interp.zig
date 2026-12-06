//! The reference interpreter: walks the checked tree directly. It is the correctness oracle for the
//! fast VM, so it is written to be obviously right, not fast.
//!
//! - Errors: `fail(...)` and `?` raise the Zig error `HandUp`, which leaves the running function
//!   untouched by any `??` or `match` on the way; `callFn` turns it into `Fail` when the function
//!   returns. `??` and `match` catch only `Fail`, so they only ever catch the call they handle,
//!   never an error that a `?` inside their operand is handing up.
//! - Bugs (bad index, missing key, overflow, ...) are the Zig error `Panic` and are never caught.
//! - `exit(code)` is the Zig error `Exit`, also never caught: it ends the program with `exit_code`.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const check = @import("check.zig");
const V = @import("value.zig");
const builtins = @import("builtins.zig");
const stdlib = @import("stdlib.zig");
const stdlib_run = @import("stdlib_run.zig");

const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;
const Value = V.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{ Fail, Panic, Exit, OutOfMemory, WriteFailed };
/// Inside the interpreter: `HandUp` is an error on its way out of the running function.
pub const EvalError = Error || error{HandUp};
const Flow = enum { normal, brk, cont, ret };

/// A running call: the function's name, and where it was called (`call` is in file `file`, the
/// caller's file; `loader.Graph.files` index).
pub const Frame = struct { name: []const u8, call: Span, file: u32 = 0 };

pub const Interp = struct {
    /// long-lived small things: strings, enum payloads
    a: Allocator,
    /// lists, maps, structs and call frames (freed when they shrink or return)
    heap: Allocator,
    prog: *const check.Checked,
    out: *std.Io.Writer,
    /// where `eprint` writes; null: into `out`
    err_out: ?*std.Io.Writer = null,
    /// what `env.args()` gives: the command-line arguments after the script
    args: []const []const u8 = &.{},
    /// what `env.get` reads; null: no variables
    environ: ?*const std.process.Environ.Map = null,
    /// the local time zone, loaded by the first `time.local`
    zone: ?@import("lib/zone.zig").Zone = null,
    consts: []Value = &.{},
    slots: []Value = &.{},
    ret_val: Value = .unit,
    stack: std.ArrayList(Frame) = .empty,
    max_depth: u32 = 2000,
    /// the file of the code running now (of the function, or of the constant being computed)
    file: u32 = 0,

    // what went wrong, for the driver to report
    fail_msg: []const u8 = "",
    fail_span: Span = .{ .start = 0, .end = 0 },
    fail_file: u32 = 0,
    fail_fn: []const u8 = "",
    fail_kind: stdlib.ErrorKind = .other,
    /// set with `error.Exit`: the code `exit(code)` asked for
    exit_code: u8 = 0,
    panic_msg: []const u8 = "",
    panic_span: Span = .{ .start = 0, .end = 0 },
    panic_file: u32 = 0,
    panic_trace: []Frame = &.{},

    pub fn panicAt(it: *Interp, s: Span, comptime fmt: []const u8, args: anytype) Error {
        it.panic_msg = std.fmt.allocPrint(it.a, fmt, args) catch "out of memory";
        it.panic_span = s;
        it.panic_file = it.file;
        it.panic_trace = it.a.dupe(Frame, it.stack.items) catch &.{};
        return error.Panic;
    }

    /// A failure of a built-in module's function (`fs.read`), at the call `s`: like `fail(...)`
    /// in a function the program called. The caller sees an ordinary `Fail`.
    pub fn failAt(it: *Interp, s: Span, kind: stdlib.ErrorKind, msg: []const u8) Error {
        it.fail_msg = msg;
        it.fail_kind = kind;
        it.fail_span = s;
        it.fail_file = it.file;
        it.fail_fn = if (it.stack.items.len > 0) it.stack.items[it.stack.items.len - 1].name else "";
        return error.Fail;
    }

    pub fn run(it: *Interp) Error!void {
        it.consts = try it.a.alloc(Value, it.prog.consts.len);
        // every file's constants, once each, those of a used file first (the checker's order)
        for (it.prog.consts, 0..) |k, i| {
            it.file = k.file;
            it.consts[i] = it.eval(k.value) catch |e| return handedUp(e);
        }
        it.file = 0;
        _ = try it.callFn(it.prog.main, &.{}, null, .{ .start = 0, .end = 0 });
    }

    pub fn callFn(it: *Interp, fid: u32, args: []const Value, self_ptr: ?*Value, call: Span) Error!Value {
        const f = &it.prog.funcs[fid];
        if (it.stack.items.len >= it.max_depth) {
            return it.panicAt(call, "more than {d} calls deep; does the recursion in `{s}` reach its base case?", .{ it.max_depth, f.decl.name });
        }
        const slots = try it.heap.alloc(Value, f.decl.locals);
        defer it.heap.free(slots);
        @memset(slots, .unit);
        if (f.decl.has_self) slots[0] = self_ptr.?.*;
        for (f.decl.params, args) |p, v| slots[p.slot] = v;
        const saved = it.slots;
        it.slots = slots;
        try it.stack.append(it.a, .{ .name = f.decl.name, .call = call, .file = it.file });
        const saved_file = it.file;
        it.file = f.file;
        defer {
            it.file = saved_file;
            it.slots = saved;
            _ = it.stack.pop();
            // `var self`: copy-in, copy-out (also when the method fails)
            if (f.decl.self_mutable) self_ptr.?.* = slots[0];
        }
        const fl = it.execBlock(f.decl.body) catch |e| return handedUp(e);
        // falling off the end gives nothing, not whatever a nested call left in `ret_val`
        return if (fl == .ret) it.ret_val else .unit;
    }

    /// An error handed up out of a function becomes an ordinary `Fail` for its caller.
    fn handedUp(e: EvalError) Error {
        return switch (e) {
            error.HandUp => error.Fail,
            else => |x| x,
        };
    }

    // ---------- statements ----------

    fn execBlock(it: *Interp, b: ast.Block) EvalError!Flow {
        for (b.stmts) |s| {
            const fl = try it.exec(s);
            if (fl != .normal) return fl;
        }
        return .normal;
    }

    fn exec(it: *Interp, s: *Stmt) EvalError!Flow {
        switch (s.kind) {
            .let => |l| it.slots[l.slot] = try it.evalStore(l.value),
            .assign => |a| try it.assign(a.target, a.op, a.value),
            .expr => |e| _ = try it.eval(e),
            .if_ => |i| {
                if ((try it.eval(i.cond)).bool_) return it.execBlock(i.then);
                if (i.else_) |e| return it.execBlock(e);
            },
            .if_let => |il| {
                const v = try it.evalStore(il.value);
                if (v != .none) {
                    it.slots[il.slot] = v;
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
                    it.slots[fr.slot] = .{ .int = i };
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
                // the loop walks a private snapshot: changing the collection inside is safe
                const snap = try it.evalStore(fe.iter);
                switch (snap) {
                    .list => |l| for (l.items) |item| {
                        it.slots[fe.names[0].slot] = item;
                        switch (try it.execBlock(fe.body)) {
                            .brk => break,
                            .ret => return .ret,
                            else => {},
                        }
                    },
                    .map => |m| for (m.keys(), m.values()) |k, v| {
                        it.slots[fe.names[0].slot] = Value.fromKey(k);
                        it.slots[fe.names[1].slot] = v;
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
                it.ret_val = if (v) |e| try it.evalStore(e) else .unit;
                return .ret;
            },
            .match => |m| return it.execMatch(m.subject, m.arms),
            .block => |b| return it.execBlock(b),
        }
        return .normal;
    }

    fn execMatch(it: *Interp, subject: *Expr, arms: []ast.Arm) EvalError!Flow {
        const sty = it.prog.types.get(subject.ty);
        if (sty == .fallible) {
            const v = it.eval(subject) catch |e| switch (e) {
                error.Fail => {
                    const ev = try it.a.create(V.Err);
                    ev.* = .{ .message = it.fail_msg, .kind = @backingInt(it.fail_kind) };
                    const msg: Value = .{ .err = ev };
                    for (arms) |arm| switch (arm.pattern.kind) {
                        .wildcard => return it.execBlock(arm.body),
                        .variant => |pv| if (arm.pattern.index == 1) {
                            if (pv.binds.len == 1) it.slots[pv.binds[0].slot] = msg;
                            return it.execBlock(arm.body);
                        },
                        else => {},
                    };
                    unreachable;
                },
                else => return e,
            };
            return it.matchSome(arms, v);
        }
        const v = try it.evalStore(subject);
        switch (sty) {
            .optional => {
                if (v == .none) {
                    for (arms) |arm| switch (arm.pattern.kind) {
                        .wildcard, .none_ => return it.execBlock(arm.body),
                        else => {},
                    };
                    unreachable;
                }
                return it.matchSome(arms, v);
            },
            .enum_ => {
                const ev = v.enum_;
                for (arms) |arm| switch (arm.pattern.kind) {
                    .wildcard => return it.execBlock(arm.body),
                    .variant => |pv| if (arm.pattern.index == ev.tag) {
                        for (pv.binds, 0..) |b, j| it.slots[b.slot] = ev.fields[j];
                        return it.execBlock(arm.body);
                    },
                    else => {},
                };
                unreachable;
            },
            else => {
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

    /// the `some(v)` / `ok(v)` arm
    fn matchSome(it: *Interp, arms: []ast.Arm, v: Value) EvalError!Flow {
        for (arms) |arm| switch (arm.pattern.kind) {
            .wildcard => return it.execBlock(arm.body),
            .variant => |pv| if (arm.pattern.index == 0) {
                if (pv.binds.len == 1) it.slots[pv.binds[0].slot] = v;
                return it.execBlock(arm.body);
            },
            else => {},
        };
        unreachable;
    }

    fn assign(it: *Interp, target: *Expr, op: ast.AssignOp, value: *Expr) EvalError!void {
        const v = try it.evalStore(value);
        const p = try it.placePtr(target, op == .set);
        if (op == .set) {
            p.* = v;
            return;
        }
        const bop: ast.BinOp = switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .set => unreachable,
        };
        p.* = try it.arith(bop, p.*, v, target.span.to(value.span));
    }

    /// Where a place lives, so it can be changed in place. Index and key are evaluated before
    /// the container is reached, so nothing can move it in between.
    pub fn placePtr(it: *Interp, e: *Expr, insert: bool) EvalError!*Value {
        switch (e.kind) {
            .ident, .self_ => return &it.slots[e.res.local],
            .field => |f| {
                const p = try it.placePtr(f.obj, false);
                return &p.struct_.fields[e.res.field];
            },
            .index => |ix| {
                const key = try it.eval(ix.index);
                const p = try it.placePtr(ix.obj, false);
                switch (p.*) {
                    .list => |l| {
                        const i = try it.checkIndex(ix.index.span, key.int, l.items.len);
                        return &l.items[i];
                    },
                    .map => |m| {
                        if (insert) {
                            const gop = try m.getOrPut(it.heap, key.toKey());
                            if (!gop.found_existing) gop.value_ptr.* = .unit;
                            return gop.value_ptr;
                        }
                        return m.getPtr(key.toKey()) orelse it.missingKey(ix.index.span, key);
                    },
                    else => unreachable,
                }
            },
            else => unreachable, // the checker only allows places here
        }
    }

    pub fn checkIndex(it: *Interp, s: Span, i: i64, len: usize) EvalError!usize {
        if (i < 0 or i >= @as(i64, @intCast(len))) {
            if (len == 0) return it.panicAt(s, "index {d} is out of range: the list is empty", .{i});
            return it.panicAt(s, "index {d} is out of range for a list of length {d} (valid: 0 to {d})", .{ i, len, len - 1 });
        }
        return @intCast(i);
    }

    fn missingKey(it: *Interp, s: Span, key: Value) EvalError {
        var aw: std.Io.Writer.Allocating = .init(it.a);
        V.write(&aw.writer, &it.prog.types, key, false) catch {};
        return it.panicAt(s, "key {s} is not in the map (use `m.get(k) ?? default`, or check `m.has(k)` first)", .{aw.written()});
    }

    // ---------- expressions ----------

    fn isPlace(e: *Expr) bool {
        return switch (e.kind) {
            .ident, .self_, .field, .index => true,
            .default => |d| isPlace(d.lhs) or isPlace(d.rhs),
            else => false,
        };
    }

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

    /// Evaluate for storing somewhere new: values read from a place are copied.
    pub fn evalStore(it: *Interp, e: *Expr) EvalError!Value {
        const v = try it.eval(e);
        return if (isPlace(e)) try V.deepCopy(it.heap, v) else v;
    }

    pub fn eval(it: *Interp, e: *Expr) EvalError!Value {
        switch (e.kind) {
            .int => |n| return .{ .int = n },
            .float => |x| return .{ .float = x },
            .bool_ => |b| return .{ .bool_ = b },
            .none_ => return .none,
            .string => |parts| {
                var aw: std.Io.Writer.Allocating = .init(it.a);
                for (parts) |p| switch (p) {
                    .lit => |s| try aw.writer.writeAll(s),
                    .expr => |x| try V.write(&aw.writer, &it.prog.types, try it.eval(x), true),
                };
                return .{ .str = aw.written() };
            },
            .ident, .self_ => return switch (e.res) {
                .local => |slot| it.slots[slot],
                .global_const => |k| it.consts[k],
                else => unreachable,
            },
            .list => |items| {
                const out = try V.newList(it.heap);
                try out.list.ensureTotalCapacityPrecise(it.heap, items.len);
                for (items) |x| out.list.appendAssumeCapacity(try it.evalStore(x));
                return out;
            },
            .map => |entries| {
                const out = try V.newMap(it.heap);
                for (entries) |en| {
                    const k = try it.eval(en.key);
                    const v = try it.evalStore(en.value);
                    try out.map.put(it.heap, k.toKey(), v);
                }
                return out;
            },
            .unary => |u| {
                const v = try it.eval(u.operand);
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
                if (b.op == .@"and") return if (!(try it.eval(b.lhs)).bool_) .{ .bool_ = false } else it.eval(b.rhs);
                if (b.op == .@"or") return if ((try it.eval(b.lhs)).bool_) .{ .bool_ = true } else it.eval(b.rhs);
                // values are copies: a right side that changes the left (`xs == [xs.pop() ?? 0]`)
                // must not change what the left side already read
                const l = if (isPure(b.rhs)) try it.eval(b.lhs) else try it.evalStore(b.lhs);
                const r = try it.eval(b.rhs);
                switch (b.op) {
                    .eq => return .{ .bool_ = V.eql(l, r) },
                    .ne => return .{ .bool_ = !V.eql(l, r) },
                    .lt, .le, .gt, .ge => {
                        const ord = order(l, r) orelse return .{ .bool_ = false }; // NaN
                        return .{ .bool_ = switch (b.op) {
                            .lt => ord == .lt,
                            .le => ord != .gt,
                            .gt => ord == .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    },
                    else => return it.arith(b.op, l, r, e.span),
                }
            },
            .call => |c| return it.evalCall(e, c.callee, c.args),
            .field => |f| {
                if (e.res == .variant) return it.makeVariant(e.res.variant.enum_ty, e.res.variant.index, &.{});
                if (e.res == .global_const) return it.consts[e.res.global_const]; // `util.MAX`
                const o = try it.eval(f.obj);
                return switch (o) {
                    .struct_ => |obj| obj.fields[e.res.field],
                    .err => |x| if (e.res.field == 0) .{ .str = x.message } else try it.makeVariant(it.prog.lib.error_kind, x.kind, &.{}),
                    else => unreachable,
                };
            },
            .index => |ix| {
                // an index that changes the list (`xs[xs.pop() ?? 0]`) reads the list as it was
                const o = if (isPure(ix.index)) try it.eval(ix.obj) else try it.evalStore(ix.obj);
                const k = try it.eval(ix.index);
                switch (o) {
                    .list => |l| return l.items[try it.checkIndex(ix.index.span, k.int, l.items.len)],
                    .map => |m| return m.get(k.toKey()) orelse it.missingKey(ix.index.span, k),
                    else => unreachable,
                }
            },
            .slice => |sl| return builtins.slice(it, e, sl.obj, sl.lo, sl.hi),
            // the error a `?` hands up must pass every `??` and `match` until its function returns
            .try_ => |inner| return it.eval(inner) catch |err| switch (err) {
                error.Fail => error.HandUp,
                else => err,
            },
            .default => |d| {
                if (it.prog.types.get(d.lhs.ty) == .fallible) {
                    return it.eval(d.lhs) catch |err| switch (err) {
                        error.Fail => it.eval(d.rhs),
                        else => err,
                    };
                }
                const v = try it.eval(d.lhs);
                return if (v == .none) it.eval(d.rhs) else v;
            },
            .struct_lit => |sl| {
                const info = it.prog.types.structs.items[it.prog.types.get(e.ty).struct_];
                const obj = try it.heap.create(V.Obj);
                obj.* = .{ .ty = it.prog.types.get(e.ty).struct_, .fields = try it.heap.alloc(Value, info.field_names.len) };
                for (sl.fields) |f| {
                    const idx = for (info.field_names, 0..) |n, i| {
                        if (std.mem.eql(u8, n, f.name)) break i;
                    } else unreachable;
                    obj.fields[idx] = try it.evalStore(f.value);
                }
                return .{ .struct_ = obj };
            },
            .closure => unreachable, // only inside sort_by_key, which evaluates the body itself
            .fail => |fl| {
                const msg = (try it.eval(fl.msg)).str;
                const kind: stdlib.ErrorKind = if (fl.kind) |k| @fromBackingInt(@intCast((try it.eval(k)).enum_.tag)) else .other;
                it.fail_msg = msg;
                it.fail_kind = kind;
                it.fail_span = e.span;
                it.fail_file = it.file;
                it.fail_fn = if (it.stack.items.len > 0) it.stack.items[it.stack.items.len - 1].name else "";
                return error.HandUp;
            },
        }
    }

    fn makeVariant(it: *Interp, enum_ty: u32, tag: u32, fields: []Value) EvalError!Value {
        const ev = try it.a.create(V.EnumVal);
        ev.* = .{ .ty = it.prog.types.get(enum_ty).enum_, .tag = tag, .fields = fields };
        return .{ .enum_ = ev };
    }

    fn evalCall(it: *Interp, e: *Expr, callee: *Expr, args: []*Expr) EvalError!Value {
        switch (callee.res) {
            .func => |fid| {
                const vals = try it.a.alloc(Value, args.len);
                for (args, vals) |a, *v| v.* = try it.evalStore(a);
                return it.callFn(fid, vals, null, e.span);
            },
            .method => |m| {
                const vals = try it.a.alloc(Value, args.len);
                for (args, vals) |a, *v| v.* = try it.evalStore(a);
                const recv = callee.kind.field.obj;
                if (it.prog.funcs[m.func].decl.self_mutable) {
                    return it.callFn(m.func, vals, try it.placePtr(recv, false), e.span);
                }
                var self_val = try it.eval(recv);
                return it.callFn(m.func, vals, &self_val, e.span);
            },
            .variant => |vr| {
                const vals = try it.a.alloc(Value, args.len);
                for (args, vals) |a, *v| v.* = try it.evalStore(a);
                return it.makeVariant(vr.enum_ty, vr.index, vals);
            },
            .conversion => |cv| {
                const v = try it.eval(args[0]);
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
                        var aw: std.Io.Writer.Allocating = .init(it.a);
                        try V.write(&aw.writer, &it.prog.types, v, true);
                        return .{ .str = aw.written() };
                    },
                }
            },
            .builtin => |b| return builtins.call(it, e, b, callee, args),
            .lib => |id| {
                // a method of a library type (`cmd.dir(p)`) gets its receiver first
                const recv = stdlib.fns[id].recv != null;
                const vals = try it.a.alloc(Value, args.len + @intFromBool(recv));
                if (recv) vals[0] = try it.evalStore(callee.kind.field.obj);
                for (args, vals[@intFromBool(recv)..]) |a, *v| v.* = try it.evalStore(a);
                return stdlib_run.call(it, e, @fromBackingInt(@intCast(id)), vals);
            },
            else => unreachable,
        }
    }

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
            .str => |a| return .{ .str = try std.mem.concat(it.a, u8, &.{ a, r.str }) },
            .list => |a| {
                const out = try V.newList(it.heap);
                try out.list.ensureTotalCapacityPrecise(it.heap, a.items.len + r.list.items.len);
                for (a.items) |x| out.list.appendAssumeCapacity(try V.deepCopy(it.heap, x));
                for (r.list.items) |x| out.list.appendAssumeCapacity(try V.deepCopy(it.heap, x));
                return out;
            },
            else => unreachable,
        }
    }
};

/// Order of two Ints, Floats or Strs; null when a NaN is involved.
pub fn order(l: Value, r: Value) ?std.math.Order {
    return switch (l) {
        .int => |a| std.math.order(a, r.int),
        .float => |a| if (std.math.isNan(a) or std.math.isNan(r.float)) null else std.math.order(a, r.float),
        .str => |a| std.mem.order(u8, a, r.str),
        else => unreachable,
    };
}

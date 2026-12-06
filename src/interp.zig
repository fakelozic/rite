//! The reference interpreter: walks the checked tree directly. It is the correctness oracle for the
//! fast VM, so it is written to be obviously right, not fast.
//!
//! - Errors: `fail(...)` and `?` raise the Zig error `HandUp`, which leaves the running function
//!   untouched by any `??` or `match` on the way; `callFn` turns it into `Fail` when the function
//!   returns. `??` and `match` catch only `Fail`, so they only ever catch the call they handle,
//!   never an error that a `?` inside their operand is handing up.
//! - Bugs (bad index, missing key, overflow, ...) are the Zig error `Panic` and are never caught.
//! - `exit(code)` is the Zig error `Exit`, also never caught: it ends the program with `exit_code`.
//! - Memory (rc.zig): `eval` gives a value its caller owns (one count); the caller stores it
//!   somewhere (a slot, a container, the return value) or releases it. Slots own their values:
//!   `setSlot` releases what was there. `placePtr` gives a place inside boxes the place owns
//!   alone, so it can be changed in place. Arguments of a built-in or library call belong to
//!   the caller; what the call gives back is new (owned).
//!
//! The work is split by what it does: statements in interp_stmt.zig, expressions and calls in
//! interp_expr.zig, places (`a.b[i] = v`) in interp_place.zig; each is a set of functions taking
//! `it: *Interp`, made methods here.

const std = @import("std");
const ast = @import("ast.zig");
const check = @import("check.zig");
const V = @import("value.zig");
const rc = @import("rc.zig");
const stdlib = @import("stdlib.zig");

const Span = ast.Span;
const Value = V.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{ Fail, Panic, Exit, OutOfMemory, WriteFailed };
/// Inside the interpreter: `HandUp` is an error on its way out of the running function.
pub const EvalError = Error || error{HandUp};
pub const Flow = enum { normal, brk, cont, ret };

/// A running call: the function's name, and where it was called (`call` is in file `file`, the
/// caller's file; `loader.Graph.files` index).
pub const Frame = struct { name: []const u8, call: Span, file: u32 = 0 };

const stmt = @import("interp_stmt.zig");
const expr = @import("interp_expr.zig");
const place = @import("interp_place.zig");

pub const Interp = struct {
    /// long-lived small things that are never freed: panic text, the call stack, caches
    a: Allocator,
    /// values (rc.zig boxes) and call frames
    heap: Allocator,
    /// scratch for one library call (paths, messages), emptied after each (see `tmp_arena`)
    tmp: Allocator,
    tmp_arena: ?*std.heap.ArenaAllocator = null,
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
    /// compiled `regex` patterns, by their text (made by the first `regex.compile`)
    regex_cache: ?*@import("lib/regex_cache.zig").Cache = null,
    consts: []Value = &.{},
    slots: []Value = &.{},
    ret_val: Value = .unit,
    stack: std.ArrayList(Frame) = .empty,
    max_depth: u32 = 2000,
    /// the file of the code running now (of the function, or of the constant being computed)
    file: u32 = 0,
    /// string literals and variants without fields, made once each (never freed)
    lits: std.AutoHashMapUnmanaged(*const ast.Expr, []const u8) = .empty,
    plain_variants: std.AutoHashMapUnmanaged(u64, Value) = .empty,
    /// set by `sort_by_key` while it finds its list: `placePtr` watches each box on the way
    /// (rc.watch), so a key that changes any of them is caught
    watching: bool = false,

    // what went wrong, for the driver to report
    /// a Str this interpreter owns (released when the next failure replaces it)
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

    pub const execBlock = stmt.execBlock;
    pub const eval = expr.eval;
    pub const arith = expr.arith;
    pub const makeVariant = expr.makeVariant;
    pub const placePtr = place.placePtr;
    pub const checkIndex = place.checkIndex;

    pub fn panicAt(it: *Interp, s: Span, comptime fmt: []const u8, args: anytype) Error {
        it.panic_msg = std.fmt.allocPrint(it.a, fmt, args) catch "out of memory";
        it.panic_span = s;
        it.panic_file = it.file;
        it.panic_trace = it.a.dupe(Frame, it.stack.items) catch &.{};
        return error.Panic;
    }

    /// The program is about to fail with `msg` (a Str it owns), raised at `s`.
    pub fn setFail(it: *Interp, s: Span, kind: stdlib.ErrorKind, msg: []const u8) void {
        if (it.fail_msg.len > 0) rc.release(it.heap, .{ .str = it.fail_msg });
        it.fail_msg = msg;
        it.fail_kind = kind;
        it.fail_span = s;
        it.fail_file = it.file;
        it.fail_fn = if (it.stack.items.len > 0) it.stack.items[it.stack.items.len - 1].name else "";
    }

    /// A failure of a built-in module's function (`fs.read`), at the call `s`: like `fail(...)`
    /// in a function the program called. The caller sees an ordinary `Fail`.
    pub fn failAt(it: *Interp, s: Span, kind: stdlib.ErrorKind, msg: []const u8) Error {
        it.setFail(s, kind, try rc.dupeStr(it.heap, msg));
        return error.Fail;
    }

    /// A value nested too deeply to compare or print (rc.stackLow).
    pub fn tooDeep(it: *Interp, s: Span, what: []const u8) Error {
        return it.panicAt(s, "this value is nested too deeply to {s} (its levels go deeper than the stack allows)", .{what});
    }

    /// `sort_by_key` is finding its list: watch box `v` on the way to it.
    pub fn watchPath(it: *Interp, v: Value) Error!void {
        if (!it.watching) return;
        if (!rc.watch(v, false)) return it.panicAt(.{ .start = 0, .end = 0 }, "sort_by_key() calls inside its keys go too deep ({d} boxes watched)", .{rc.max_watched});
    }

    pub fn release(it: *Interp, v: Value) void {
        rc.release(it.heap, v);
    }

    /// Put `v` (owned) in slot `i`, releasing what was there.
    pub fn setSlot(it: *Interp, i: u32, v: Value) void {
        const old = it.slots[i];
        it.slots[i] = v;
        rc.release(it.heap, old);
    }

    pub fn run(it: *Interp) Error!void {
        it.consts = try it.a.alloc(Value, it.prog.consts.len);
        @memset(it.consts, .unit);
        // every file's constants, once each, those of a used file first (the checker's order)
        for (it.prog.consts, 0..) |k, i| {
            it.file = k.file;
            it.consts[i] = it.eval(k.value) catch |e| return handedUp(e);
        }
        it.file = 0;
        it.release(try it.callFn(it.prog.main, &.{}, null, .{ .start = 0, .end = 0 }));
    }

    /// Release everything still held, for a leak check at the end: the constants and the last
    /// failure's message.
    pub fn releaseAll(it: *Interp) void {
        for (it.consts) |*k| {
            it.release(k.*);
            k.* = .unit;
        }
        if (it.fail_msg.len > 0) it.release(.{ .str = it.fail_msg });
        it.fail_msg = "";
    }

    /// Call function `fid`. It takes over `args` and, for a method, the value in `self_ptr`
    /// (a `var self` method puts its changed `self` back there, also when it fails).
    pub fn callFn(it: *Interp, fid: u32, args: []const Value, self_ptr: ?*Value, call: Span) Error!Value {
        const f = &it.prog.funcs[fid];
        // everything that can fail comes before the slots take over `args` and `self`; on a
        // failure here they are dropped, since the caller has handed them over
        const slots = it.enterFn(f, call) catch |e| {
            for (args) |v| it.release(v);
            if (f.decl.has_self and !f.decl.self_mutable) {
                it.release(self_ptr.?.*);
                self_ptr.?.* = .unit;
            }
            return e;
        };
        if (f.decl.has_self) {
            slots[0] = self_ptr.?.*;
            self_ptr.?.* = .unit;
        }
        for (f.decl.params, args) |p, v| slots[p.slot] = v;
        const saved = it.slots;
        it.slots = slots;
        it.stack.appendAssumeCapacity(.{ .name = f.decl.name, .call = call, .file = it.file });
        const saved_file = it.file;
        it.file = f.file;
        defer {
            it.file = saved_file;
            it.slots = saved;
            _ = it.stack.pop();
            // `var self`: copy-in, copy-out (also when the method fails)
            if (f.decl.self_mutable) {
                self_ptr.?.* = slots[0];
                slots[0] = .unit;
            }
            for (slots) |v| it.release(v);
            it.heap.free(slots);
        }
        const fl = it.execBlock(f.decl.body) catch |e| return handedUp(e);
        // falling off the end gives nothing, not whatever a nested call left in `ret_val`
        if (fl != .ret) return .unit;
        const r = it.ret_val;
        it.ret_val = .unit;
        return r;
    }

    /// The checks and allocations before a call: the depth limits, room for its frame on
    /// `stack`, and its slots (all `.unit`).
    fn enterFn(it: *Interp, f: *const check.FnInfo, call: Span) Error![]Value {
        if (it.stack.items.len >= it.max_depth) {
            return it.panicAt(call, "more than {d} calls deep; does the recursion in `{s}` reach its base case?", .{ it.max_depth, f.decl.name });
        }
        if (rc.stackLow()) {
            return it.panicAt(call, "the calls go too deep for the stack ({d} deep); does the recursion in `{s}` reach its base case?", .{ it.stack.items.len, f.decl.name });
        }
        try it.stack.ensureUnusedCapacity(it.a, 1);
        const slots = try it.heap.alloc(Value, f.decl.locals);
        @memset(slots, .unit);
        return slots;
    }

    /// An error handed up out of a function becomes an ordinary `Fail` for its caller.
    pub fn handedUp(e: EvalError) Error {
        return switch (e) {
            error.HandUp => error.Fail,
            else => |x| x,
        };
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

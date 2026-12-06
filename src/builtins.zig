//! Built-in functions and methods for the reference interpreter. They follow interp.zig's rules
//! on memory: what they give back is the caller's (a new value, or one more count of a stored
//! one), and a method that changes its receiver makes it its own first (rc.zig).

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const rc = @import("rc.zig");
const I = @import("interp.zig");

const Interp = I.Interp;
const Error = I.EvalError;
const Value = V.Value;
const Expr = ast.Expr;
const Allocator = std.mem.Allocator;

const ws = " \t\r\n\x0b\x0c";

fn printTo(it: *Interp, w: *std.Io.Writer, x: *Expr) Error!void {
    const v = try it.eval(x);
    defer it.release(v);
    V.write(w, &it.prog.types, v, true) catch |err| {
        if (V.too_deep) return it.tooDeep(x.span, "print");
        return err;
    };
    try w.writeByte('\n');
}

pub fn call(it: *Interp, e: *Expr, b: ast.Builtin, callee: *Expr, args: []*Expr) Error!Value {
    switch (b) {
        .print => {
            try printTo(it, it.out, args[0]);
            return .unit;
        },
        .eprint => {
            const w = it.err_out orelse it.out;
            // what was printed before comes first, also when both go to one terminal or file
            if (w != it.out) try it.out.flush();
            try printTo(it, w, args[0]);
            if (w != it.out) try w.flush();
            return .unit;
        },
        .exit => {
            const code = (try it.eval(args[0])).int;
            if (code < 0 or code > 255) {
                return it.panicAt(e.span, "exit code {d} is out of range: an exit code is 0 to 255", .{code});
            }
            it.exit_code = @intCast(code);
            return error.Exit;
        },
        else => {},
    }
    const recv_expr = callee.kind.field.obj;
    // methods that change their receiver work on the place itself
    switch (b) {
        .list_push => {
            const v = try it.eval(args[0]);
            const p = it.placePtr(recv_expr, false) catch |err| {
                it.release(v);
                return err;
            };
            try (try rc.uniqueList(it.heap, p)).append(it.heap, v);
            return .unit;
        },
        .list_pop => {
            const p = try it.placePtr(recv_expr, false);
            return (try rc.uniqueList(it.heap, p)).pop() orelse .none;
        },
        .list_reverse => {
            const p = try it.placePtr(recv_expr, false);
            std.mem.reverse(Value, (try rc.uniqueList(it.heap, p)).items);
            return .unit;
        },
        .list_sort => {
            const l = try rc.uniqueList(it.heap, try it.placePtr(recv_expr, false));
            for (l.items) |x| if (x == .float and std.math.isNan(x.float)) {
                return it.panicAt(e.span, "sort() met a NaN, which has no order", .{});
            };
            std.mem.sort(Value, l.items, {}, valueLess); // stable
            return .unit;
        },
        .list_sort_by_key => return sortByKey(it, e, recv_expr, args[0]),
        .map_remove => {
            const k = try it.eval(args[0]);
            defer it.release(k);
            const p = try it.placePtr(recv_expr, false);
            if ((try rc.uniqueMap(it.heap, p)).fetchOrderedRemove(k.toKey())) |kv| {
                if (kv.key == .str) it.release(.{ .str = kv.key.str });
                it.release(kv.value);
            }
            return .unit;
        },
        else => {},
    }
    // an argument that changes the receiver (`xs.contains(xs.pop() ?? 0)`) copies it first
    // (rc.zig), so `recv` stays as it was read
    const recv = try it.eval(recv_expr);
    defer it.release(recv);
    const heap = it.heap;
    switch (b) {
        .str_len => return .{ .int = @intCast(recv.str.len) },
        .str_upper, .str_lower => {
            const out = try rc.allocStr(heap, recv.str.len, recv.str.len);
            for (out, recv.str) |*c, x| c.* = if (b == .str_upper) std.ascii.toUpper(x) else std.ascii.toLower(x);
            return .{ .str = out };
        },
        .str_trim => return sub(heap, recv.str, std.mem.trim(u8, recv.str, ws)),
        .str_starts_with, .str_ends_with, .str_contains => {
            const x = try it.eval(args[0]);
            defer it.release(x);
            return .{ .bool_ = switch (b) {
                .str_starts_with => std.mem.startsWith(u8, recv.str, x.str),
                .str_ends_with => std.mem.endsWith(u8, recv.str, x.str),
                else => std.mem.indexOf(u8, recv.str, x.str) != null,
            } };
        },
        .str_find => {
            const x = try it.eval(args[0]);
            defer it.release(x);
            const i = std.mem.indexOf(u8, recv.str, x.str) orelse return .none;
            return .{ .int = @intCast(i) };
        },
        .str_split => {
            const sep = try it.eval(args[0]);
            defer it.release(sep);
            const out = try rc.newList(heap);
            errdefer it.release(out);
            const s = recv.str;
            if (sep.str.len == 0) {
                // one item per character (UTF-8 code point)
                var i: usize = 0;
                while (i < s.len) {
                    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                    const end = @min(i + n, s.len);
                    try out.list.append(heap, try rc.newStr(heap, s[i..end]));
                    i = end;
                }
                return out;
            }
            var parts = std.mem.splitSequence(u8, s, sep.str);
            while (parts.next()) |part| try out.list.append(heap, try rc.newStr(heap, part));
            return out;
        },
        .str_lines => return splitLines(heap, recv.str),
        .str_replace => {
            const from = try it.eval(args[0]);
            defer it.release(from);
            const to = try it.eval(args[1]);
            defer it.release(to);
            if (from.str.len == 0) return it.panicAt(args[0].span, "replace() needs a non-empty string to look for", .{});
            const n = std.mem.count(u8, recv.str, from.str);
            if (n == 0) return rc.retain(recv);
            const out = try rc.allocStr(heap, recv.str.len - n * from.str.len + n * to.str.len, recv.str.len - n * from.str.len + n * to.str.len);
            _ = std.mem.replace(u8, recv.str, from.str, to.str, out);
            return .{ .str = out };
        },
        .str_to_int => return parseInt(std.mem.trim(u8, recv.str, ws)),
        .str_to_float => {
            const s = std.mem.trim(u8, recv.str, ws);
            if (s.len == 0 or std.mem.indexOfScalar(u8, s, '_') != null) return .none;
            const x = std.fmt.parseFloat(f64, s) catch return .none;
            return .{ .float = x };
        },
        .list_len => return .{ .int = @intCast(recv.list.items.len) },
        .list_get => {
            const i = (try it.eval(args[0])).int;
            if (i < 0 or i >= recv.list.items.len) return .none;
            return rc.retain(recv.list.items[@intCast(i)]);
        },
        .list_first => return if (recv.list.items.len == 0) .none else rc.retain(recv.list.items[0]),
        .list_last => return if (recv.list.items.len == 0) .none else rc.retain(recv.list.items[recv.list.items.len - 1]),
        .list_contains => {
            const x = try it.eval(args[0]);
            defer it.release(x);
            for (recv.list.items) |item| {
                if (V.eql(item, x) catch return it.tooDeep(e.span, "compare")) return .{ .bool_ = true };
            }
            return .{ .bool_ = false };
        },
        .list_join => {
            const sep = try it.eval(args[0]);
            defer it.release(sep);
            var len: usize = 0;
            for (recv.list.items, 0..) |item, i| len += item.str.len + if (i > 0) sep.str.len else 0;
            const out = try rc.allocStr(heap, len, len);
            len = 0;
            for (recv.list.items, 0..) |item, i| {
                if (i > 0) {
                    @memcpy(out[len..][0..sep.str.len], sep.str);
                    len += sep.str.len;
                }
                @memcpy(out[len..][0..item.str.len], item.str);
                len += item.str.len;
            }
            return .{ .str = out };
        },
        .map_len => return .{ .int = @intCast(recv.map.count()) },
        .map_get => {
            const k = try it.eval(args[0]);
            defer it.release(k);
            return rc.retain(recv.map.get(k.toKey()) orelse return .none);
        },
        .map_has => {
            const k = try it.eval(args[0]);
            defer it.release(k);
            return .{ .bool_ = recv.map.contains(k.toKey()) };
        },
        .map_keys, .map_values => {
            const out = try rc.newListCap(heap, recv.map.count());
            if (b == .map_keys) {
                for (recv.map.keys()) |k| out.list.appendAssumeCapacity(rc.retain(Value.fromKey(k)));
            } else {
                for (recv.map.values()) |v| out.list.appendAssumeCapacity(rc.retain(v));
            }
            return out;
        },
        else => unreachable,
    }
}

/// `part` of Str `whole` as a Str: `whole` itself (one more count) when it is all of it.
fn sub(heap: Allocator, whole: []const u8, part: []const u8) Allocator.Error!Value {
    if (part.len == whole.len) return rc.retain(.{ .str = whole });
    return rc.newStr(heap, part);
}

fn sortByKey(it: *Interp, e: *Expr, recv_expr: *Expr, closure: *Expr) Error!Value {
    const cl = &closure.kind.closure;
    // Find the list once (`rows[next()].sort_by_key(...)` calls `next()` once). Keep the list
    // itself, not the place holding it: a key that grows the outer list moves the place, but
    // never the list. Each key is computed once, then a stable sort on the keys.
    const list = try rc.uniqueList(it.heap, try it.placePtr(recv_expr, false));
    const pairs = try it.heap.alloc(Keyed, list.items.len);
    defer {
        for (pairs) |pr| it.release(pr.key);
        it.heap.free(pairs);
    }
    for (list.items, pairs) |v, *pr| pr.* = .{ .key = .unit, .val = v };
    for (pairs) |*pr| {
        it.setSlot(cl.params[0].slot, rc.retain(pr.val));
        pr.key = try it.eval(cl.body);
        if (pr.key == .float and std.math.isNan(pr.key.float)) {
            return it.panicAt(closure.span, "sort_by_key() got a NaN key, which has no order", .{});
        }
    }
    if (list.items.len != pairs.len) {
        return it.panicAt(e.span, "the list changed length (from {d} to {d}) while sort_by_key() computed its keys; compute the keys without changing the list", .{ pairs.len, list.items.len });
    }
    std.mem.sort(Keyed, pairs, {}, keyedLess);
    for (list.items, pairs) |*d, pr| d.* = pr.val;
    return .unit;
}

/// `s.lines()` (and `fs.lines`): no final empty line; a `\r` before each `\n` is dropped.
pub fn splitLines(heap: Allocator, text: []const u8) Allocator.Error!Value {
    const out = try rc.newList(heap);
    errdefer rc.release(heap, out);
    var s = text;
    if (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
    if (text.len == 0) return out;
    var parts = std.mem.splitScalar(u8, s, '\n');
    while (parts.next()) |line| {
        const l = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        try out.list.append(heap, try rc.newStr(heap, l));
    }
    return out;
}

/// `[+-]digits` only (after trimming spaces); anything else, or an overflow, is `none`.
fn parseInt(s: []const u8) Value {
    if (s.len == 0) return .none;
    const digits = if (s[0] == '+' or s[0] == '-') s[1..] else s;
    if (digits.len == 0) return .none;
    for (digits) |c| if (!std.ascii.isDigit(c)) return .none;
    const n = std.fmt.parseInt(i64, s, 10) catch return .none;
    return .{ .int = n };
}

pub fn slice(it: *Interp, e: *Expr, obj: *Expr, lo_e: ?*Expr, hi_e: ?*Expr) Error!Value {
    // a bound that changes the list (`xs[0..xs.pop() ?? 0]`) copies it first (rc.zig), so the
    // list is sliced as it was read
    const o = try it.eval(obj);
    defer it.release(o);
    const len: i64 = switch (o) {
        .str => |s| @intCast(s.len),
        .list => |l| @intCast(l.items.len),
        else => unreachable,
    };
    const lo = if (lo_e) |x| (try it.eval(x)).int else 0;
    const hi = if (hi_e) |x| (try it.eval(x)).int else len;
    if (lo < 0 or hi > len or lo > hi) {
        return it.panicAt(e.span, "slice [{d}..{d}] is out of range for length {d}", .{ lo, hi, len });
    }
    const a: usize = @intCast(lo);
    const b: usize = @intCast(hi);
    switch (o) {
        .str => |s| {
            const boundary = struct {
                fn ok(str: []const u8, i: usize) bool {
                    return i == str.len or (str[i] & 0xC0) != 0x80;
                }
            }.ok;
            if (!boundary(s, a) or !boundary(s, b)) {
                return it.panicAt(e.span, "slice [{d}..{d}] cuts a UTF-8 character in half", .{ lo, hi });
            }
            return sub(it.heap, s, s[a..b]);
        },
        .list => |l| {
            const out = try rc.newListCap(it.heap, b - a);
            for (l.items[a..b]) |x| out.list.appendAssumeCapacity(rc.retain(x));
            return out;
        },
        else => unreachable,
    }
}

/// Stable merge sort whose comparison may run rite code (and so may fail or panic).
fn valueLess(_: void, a: Value, b: Value) bool {
    return I.order(a, b).? == .lt;
}

const Keyed = struct { key: Value, val: Value };

fn keyedLess(_: void, a: Keyed, b: Keyed) bool {
    return I.order(a.key, b.key).? == .lt;
}

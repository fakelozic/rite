//! Built-in functions and methods for the reference interpreter. Anything that hands out a value
//! stored in a container (`get`, `first`, `values`, slices, ...) hands out a copy.

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const I = @import("interp.zig");

const Interp = I.Interp;
const Error = I.EvalError;
const Value = V.Value;
const Expr = ast.Expr;

const ws = " \t\r\n\x0b\x0c";

pub fn call(it: *Interp, e: *Expr, b: ast.Builtin, callee: *Expr, args: []*Expr) Error!Value {
    switch (b) {
        .print => {
            try V.write(it.out, &it.prog.types, try it.eval(args[0]), true);
            try it.out.writeByte('\n');
            return .unit;
        },
        .eprint => {
            const v = try it.eval(args[0]);
            const w = it.err_out orelse it.out;
            // what was printed before comes first, also when both go to one terminal or file
            if (w != it.out) try it.out.flush();
            try V.write(w, &it.prog.types, v, true);
            try w.writeByte('\n');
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
            const v = try it.evalStore(args[0]);
            const p = try it.placePtr(recv_expr, false);
            try p.list.append(it.heap, v);
            return .unit;
        },
        .list_pop => {
            const p = try it.placePtr(recv_expr, false);
            return p.list.pop() orelse .none;
        },
        .list_reverse => {
            const p = try it.placePtr(recv_expr, false);
            std.mem.reverse(Value, p.list.items);
            return .unit;
        },
        .list_sort => {
            const p = try it.placePtr(recv_expr, false);
            for (p.list.items) |x| if (x == .float and std.math.isNan(x.float)) {
                return it.panicAt(e.span, "sort() met a NaN, which has no order", .{});
            };
            std.mem.sort(Value, p.list.items, {}, valueLess); // stable
            return .unit;
        },
        .list_sort_by_key => {
            // each key is computed once, then a stable sort on the keys
            const cl = &args[0].kind.closure;
            // Find the list once (`rows[next()].sort_by_key(...)` calls `next()` once). Keep the
            // list itself, not the place holding it: a key that grows the outer list moves the
            // place, but never the list.
            const list = (try it.placePtr(recv_expr, false)).list;
            const pairs = try it.heap.alloc(Keyed, list.items.len);
            defer it.heap.free(pairs);
            for (list.items, pairs) |v, *pr| pr.* = .{ .key = .unit, .val = v };
            for (pairs) |*pr| {
                it.slots[cl.params[0].slot] = pr.val;
                pr.key = try it.eval(cl.body);
                if (pr.key == .float and std.math.isNan(pr.key.float)) {
                    return it.panicAt(args[0].span, "sort_by_key() got a NaN key, which has no order", .{});
                }
            }
            if (list.items.len != pairs.len) {
                return it.panicAt(e.span, "the list changed length (from {d} to {d}) while sort_by_key() computed its keys; compute the keys without changing the list", .{ pairs.len, list.items.len });
            }
            std.mem.sort(Keyed, pairs, {}, keyedLess);
            for (list.items, pairs) |*d, pr| d.* = pr.val;
            return .unit;
        },
        .map_remove => {
            const k = try it.eval(args[0]);
            const p = try it.placePtr(recv_expr, false);
            _ = p.map.orderedRemove(k.toKey());
            return .unit;
        },
        else => {},
    }
    // values are copies: an argument that changes the receiver (`xs.contains(xs.pop() ?? 0)`)
    // must not change what the receiver already read
    const recv = if (allPure(args)) try it.eval(recv_expr) else try it.evalStore(recv_expr);
    const a = it.a;
    switch (b) {
        .str_len => return .{ .int = @intCast(recv.str.len) },
        .str_upper, .str_lower => {
            const out = try a.dupe(u8, recv.str);
            for (out) |*c| c.* = if (b == .str_upper) std.ascii.toUpper(c.*) else std.ascii.toLower(c.*);
            return .{ .str = out };
        },
        .str_trim => return .{ .str = std.mem.trim(u8, recv.str, ws) },
        .str_starts_with => return .{ .bool_ = std.mem.startsWith(u8, recv.str, (try it.eval(args[0])).str) },
        .str_ends_with => return .{ .bool_ = std.mem.endsWith(u8, recv.str, (try it.eval(args[0])).str) },
        .str_contains => return .{ .bool_ = std.mem.indexOf(u8, recv.str, (try it.eval(args[0])).str) != null },
        .str_find => {
            const i = std.mem.indexOf(u8, recv.str, (try it.eval(args[0])).str) orelse return .none;
            return .{ .int = @intCast(i) };
        },
        .str_split => {
            const sep = (try it.eval(args[0])).str;
            const out = try V.newList(it.heap);
            if (sep.len == 0) {
                // one item per character (UTF-8 code point)
                var i: usize = 0;
                while (i < recv.str.len) {
                    const n = std.unicode.utf8ByteSequenceLength(recv.str[i]) catch 1;
                    const end = @min(i + n, recv.str.len);
                    try out.list.append(it.heap, .{ .str = recv.str[i..end] });
                    i = end;
                }
                return out;
            }
            var parts = std.mem.splitSequence(u8, recv.str, sep);
            while (parts.next()) |part| try out.list.append(it.heap, .{ .str = part });
            return out;
        },
        .str_lines => return splitLines(it.heap, recv.str),
        .str_replace => {
            const from = (try it.eval(args[0])).str;
            const to = (try it.eval(args[1])).str;
            if (from.len == 0) return it.panicAt(args[0].span, "replace() needs a non-empty string to look for", .{});
            return .{ .str = try std.mem.replaceOwned(u8, a, recv.str, from, to) };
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
            return try V.deepCopy(it.heap, recv.list.items[@intCast(i)]);
        },
        .list_first => return if (recv.list.items.len == 0) .none else try V.deepCopy(it.heap, recv.list.items[0]),
        .list_last => return if (recv.list.items.len == 0) .none else try V.deepCopy(it.heap, recv.list.items[recv.list.items.len - 1]),
        .list_contains => {
            const x = try it.eval(args[0]);
            for (recv.list.items) |item| if (V.eql(item, x)) return .{ .bool_ = true };
            return .{ .bool_ = false };
        },
        .list_join => {
            const sep = (try it.eval(args[0])).str;
            var aw: std.Io.Writer.Allocating = .init(a);
            for (recv.list.items, 0..) |item, i| {
                if (i > 0) try aw.writer.writeAll(sep);
                try aw.writer.writeAll(item.str);
            }
            return .{ .str = aw.written() };
        },
        .map_len => return .{ .int = @intCast(recv.map.count()) },
        .map_get => {
            const k = try it.eval(args[0]);
            const v = recv.map.get(k.toKey()) orelse return .none;
            return V.deepCopy(it.heap, v);
        },
        .map_has => return .{ .bool_ = recv.map.contains((try it.eval(args[0])).toKey()) },
        .map_keys => {
            const out = try V.newList(it.heap);
            for (recv.map.keys()) |k| try out.list.append(it.heap, Value.fromKey(k));
            return out;
        },
        .map_values => {
            const out = try V.newList(it.heap);
            for (recv.map.values()) |v| try out.list.append(it.heap, try V.deepCopy(it.heap, v));
            return out;
        },
        else => unreachable,
    }
}

/// `s.lines()` (and `fs.lines`): no final empty line; a `\r` before each `\n` is dropped.
pub fn splitLines(heap: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Value {
    const out = try V.newList(heap);
    var s = text;
    if (s.len > 0 and s[s.len - 1] == '\n') s = s[0 .. s.len - 1];
    if (text.len == 0) return out;
    var parts = std.mem.splitScalar(u8, s, '\n');
    while (parts.next()) |line| {
        const l = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        try out.list.append(heap, .{ .str = l });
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

fn allPure(args: []*Expr) bool {
    for (args) |x| if (!Interp.isPure(x)) return false;
    return true;
}

pub fn slice(it: *Interp, e: *Expr, obj: *Expr, lo_e: ?*Expr, hi_e: ?*Expr) Error!Value {
    // a bound that changes the list (`xs[0..xs.pop() ?? 0]`) slices the list as it was read
    const pure = (if (lo_e) |x| Interp.isPure(x) else true) and (if (hi_e) |x| Interp.isPure(x) else true);
    const o = if (pure) try it.eval(obj) else try it.evalStore(obj);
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
            return .{ .str = s[a..b] };
        },
        .list => |l| {
            const out = try V.newList(it.heap);
            for (l.items[a..b]) |x| try out.list.append(it.heap, try V.deepCopy(it.heap, x));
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

//! Places of the reference interpreter: where `a.b[i] = v`, `xs.push(x)` and `var self` methods
//! change a value. Every box on the way down is made the place's own first (copied if anything
//! else holds it, rc.zig), so a change never shows through a copy made earlier.

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const rc = @import("rc.zig");
const I = @import("interp.zig");

const Interp = I.Interp;
const EvalError = I.EvalError;
const Expr = ast.Expr;
const Span = ast.Span;
const Value = V.Value;

/// Where a place lives, so it can be changed in place. Index and key are evaluated before
/// the container is reached, so nothing can move it in between. With `insert`, a missing map
/// key is added (its value `.unit` until the caller stores one).
pub fn placePtr(it: *Interp, e: *Expr, insert: bool) EvalError!*Value {
    switch (e.kind) {
        .ident, .self_ => return &it.slots[e.res.local],
        .field => |f| {
            const p = try placePtr(it, f.obj, false);
            const o = try rc.uniqueObj(it.heap, p);
            try it.watchPath(p.*);
            return &o.fields[e.res.field];
        },
        .index => |ix| {
            const key = try it.eval(ix.index);
            const p = placePtr(it, ix.obj, false) catch |err| {
                it.release(key);
                return err;
            };
            switch (p.*) {
                .list => {
                    const l = try rc.uniqueList(it.heap, p);
                    try it.watchPath(p.*);
                    const i = try checkIndex(it, ix.index.span, key.int, l.items.len);
                    return &l.items[i];
                },
                .map => {
                    const m = try rc.uniqueMap(it.heap, p);
                    it.watchPath(p.*) catch |err| {
                        it.release(key);
                        return err;
                    };
                    if (insert) {
                        const gop = m.getOrPut(it.heap, key.toKey()) catch |err| {
                            it.release(key);
                            return err;
                        };
                        // a new entry keeps the key; an old one has its own already
                        if (gop.found_existing) it.release(key) else gop.value_ptr.* = .unit;
                        return gop.value_ptr;
                    }
                    defer it.release(key);
                    return m.getPtr(key.toKey()) orelse missingKey(it, ix.index.span, key);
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

pub fn missingKey(it: *Interp, s: Span, key: Value) EvalError {
    var aw: std.Io.Writer.Allocating = .init(it.a);
    V.write(&aw.writer, &it.prog.types, key, false) catch {};
    return it.panicAt(s, "key {s} is not in the map (use `m.get(k) ?? default`, or check `m.has(k)` first)", .{aw.written()});
}

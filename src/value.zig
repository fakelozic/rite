//! Runtime values for the reference interpreter. Values are values: storing one from a place
//! (variable, field, index) makes a deep copy, so nothing is ever shared by accident.
//! Strings and enum values are never changed in place, so they are shared freely.

const std = @import("std");
const T = @import("types.zig");
const Allocator = std.mem.Allocator;

pub const Key = union(enum) { int: i64, str: []const u8, bool_: bool };

pub const KeyCtx = struct {
    pub fn hash(_: KeyCtx, k: Key) u32 {
        var h = std.hash.Wyhash.init(0);
        switch (k) {
            .int => |i| {
                h.update("i");
                h.update(std.mem.asBytes(&i));
            },
            .str => |s| {
                h.update("s");
                h.update(s);
            },
            .bool_ => |b| h.update(if (b) "T" else "F"),
        }
        return @truncate(h.final());
    }
    pub fn eql(_: KeyCtx, a: Key, b: Key, _: usize) bool {
        return switch (a) {
            .int => |x| b == .int and b.int == x,
            .str => |x| b == .str and std.mem.eql(u8, x, b.str),
            .bool_ => |x| b == .bool_ and b.bool_ == x,
        };
    }
};

pub const MapData = std.array_hash_map.Custom(Key, Value, KeyCtx, true);
pub const ListData = std.ArrayList(Value);

pub const Obj = struct { ty: u32, fields: []Value };
/// An error: its text and what it is about (`e.message`, `e.kind`; `kind` is an
/// `stdlib.ErrorKind` value).
pub const Err = struct { message: []const u8, kind: u8 };
pub const EnumVal = struct { ty: u32, tag: u32, fields: []Value };

pub const Value = union(enum) {
    unit,
    none,
    int: i64,
    float: f64,
    bool_: bool,
    str: []const u8,
    list: *ListData,
    map: *MapData,
    struct_: *Obj,
    enum_: *EnumVal,
    /// the `e` in `err(e)`
    err: *const Err,

    pub fn toKey(v: Value) Key {
        return switch (v) {
            .int => |i| .{ .int = i },
            .str => |s| .{ .str = s },
            .bool_ => |b| .{ .bool_ = b },
            else => unreachable, // the checker allows only Int, Str and Bool keys
        };
    }

    pub fn fromKey(k: Key) Value {
        return switch (k) {
            .int => |i| .{ .int = i },
            .str => |s| .{ .str = s },
            .bool_ => |b| .{ .bool_ = b },
        };
    }
};

pub fn newList(heap: Allocator) !Value {
    const l = try heap.create(ListData);
    l.* = .empty;
    return .{ .list = l };
}

pub fn newMap(heap: Allocator) !Value {
    const m = try heap.create(MapData);
    m.* = .empty;
    return .{ .map = m };
}

/// A copy that shares nothing changeable with the original.
pub fn deepCopy(heap: Allocator, v: Value) Allocator.Error!Value {
    switch (v) {
        .list => |l| {
            const out = try newList(heap);
            try out.list.ensureTotalCapacityPrecise(heap, l.items.len);
            for (l.items) |item| out.list.appendAssumeCapacity(try deepCopy(heap, item));
            return out;
        },
        .map => |m| {
            const out = try newMap(heap);
            try out.map.ensureTotalCapacity(heap, m.count());
            for (m.keys(), m.values()) |k, val| out.map.putAssumeCapacity(k, try deepCopy(heap, val));
            return out;
        },
        .struct_ => |o| {
            const obj = try heap.create(Obj);
            obj.* = .{ .ty = o.ty, .fields = try heap.alloc(Value, o.fields.len) };
            for (o.fields, obj.fields) |f, *dst| dst.* = try deepCopy(heap, f);
            return .{ .struct_ = obj };
        },
        else => return v,
    }
}

pub fn eql(a: Value, b: Value) bool {
    switch (a) {
        .unit => return b == .unit,
        .none => return b == .none,
        .int => |x| return b == .int and b.int == x,
        .float => |x| return b == .float and b.float == x,
        .bool_ => |x| return b == .bool_ and b.bool_ == x,
        .str => |x| return b == .str and std.mem.eql(u8, x, b.str),
        .err => |x| return b == .err and x.kind == b.err.kind and std.mem.eql(u8, x.message, b.err.message),
        .list => |x| {
            if (b != .list or b.list.items.len != x.items.len) return false;
            for (x.items, b.list.items) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        .map => |x| {
            // order doesn't matter for equality
            if (b != .map or b.map.count() != x.count()) return false;
            for (x.keys(), x.values()) |k, v| {
                const other = b.map.get(k) orelse return false;
                if (!eql(v, other)) return false;
            }
            return true;
        },
        .struct_ => |x| {
            if (b != .struct_ or b.struct_.ty != x.ty) return false;
            for (x.fields, b.struct_.fields) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        .enum_ => |x| {
            if (b != .enum_ or b.enum_.ty != x.ty or b.enum_.tag != x.tag) return false;
            for (x.fields, b.enum_.fields) |p, q| if (!eql(p, q)) return false;
            return true;
        },
    }
}

/// Floats print like Python's repr: always with a `.0` or an exponent, so they never look like Ints.
pub fn writeFloat(w: *std.Io.Writer, x: f64) !void {
    if (std.math.isNan(x)) return w.writeAll("nan");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "inf" else "-inf");
    const ax = @abs(x);
    if (ax != 0 and (ax >= 1e16 or ax < 1e-4)) {
        // Zig gives `1.5e-7`; Python writes `1.5e-07` and `1e+16`
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{e}", .{x}) catch unreachable;
        const e = std.mem.indexOfScalar(u8, s, 'e').?;
        try w.writeAll(s[0 .. e + 1]);
        var exp = s[e + 1 ..];
        if (exp[0] == '-') {
            try w.writeByte('-');
            exp = exp[1..];
        } else try w.writeByte('+');
        if (exp.len < 2) try w.writeByte('0');
        return w.writeAll(exp);
    }
    var buf: [400]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable;
    try w.writeAll(s);
    if (std.mem.indexOfScalar(u8, s, '.') == null) try w.writeAll(".0");
}

pub fn writeQuoted(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0 => try w.writeAll("\\0"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// Write a value the way `print` shows it. At the top level a Str is written as is; inside a
/// container it is quoted, so `["a b"]` and `["a", "b"]` never look alike.
pub fn write(w: *std.Io.Writer, types: *const T.Table, v: Value, top: bool) std.Io.Writer.Error!void {
    switch (v) {
        .unit => try w.writeAll("nothing"),
        .none => try w.writeAll("none"),
        .int => |i| try w.print("{d}", .{i}),
        .float => |x| try writeFloat(w, x),
        .bool_ => |b| try w.writeAll(if (b) "true" else "false"),
        .str => |s| if (top) try w.writeAll(s) else try writeQuoted(w, s),
        .err => |x| if (top) try w.writeAll(x.message) else try writeQuoted(w, x.message),
        .list => |l| {
            try w.writeByte('[');
            for (l.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try write(w, types, item, false);
            }
            try w.writeByte(']');
        },
        .map => |m| {
            try w.writeByte('{');
            for (m.keys(), m.values(), 0..) |k, val, i| {
                if (i > 0) try w.writeAll(", ");
                try write(w, types, Value.fromKey(k), false);
                try w.writeAll(": ");
                try write(w, types, val, false);
            }
            try w.writeByte('}');
        },
        .struct_ => |o| {
            const info = types.structs.items[o.ty];
            try w.print("{s} {{ ", .{info.name});
            for (o.fields, info.field_names, 0..) |f, n, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{s}: ", .{n});
                try write(w, types, f, false);
            }
            try w.writeAll(" }");
        },
        .enum_ => |e| {
            const info = types.enums.items[e.ty];
            try w.print("{s}.{s}", .{ info.name, info.variants[e.tag].name });
            if (e.fields.len > 0) {
                try w.writeByte('(');
                for (e.fields, 0..) |f, i| {
                    if (i > 0) try w.writeAll(", ");
                    try write(w, types, f, false);
                }
                try w.writeByte(')');
            }
        },
    }
}

test "floats print like Python" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 3.0, "3.0" },     .{ 0.1, "0.1" },         .{ 1e16, "1e+16" }, .{ 1.5e-7, "1.5e-07" },
        .{ 2.5e-5, "2.5e-05" }, .{ 100.0, "100.0" }, .{ -0.0, "-0.0" },  .{ 123456789.125, "123456789.125" },
        .{ 0.0001, "0.0001" },
    };
    for (cases) |c| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeFloat(&w, c[0]);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}

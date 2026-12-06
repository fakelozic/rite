//! Interned types. A type is a small integer id; composite types are created once and reused, so
//! two ids are equal exactly when the types are equal.

const std = @import("std");

pub const Id = u32;

pub const Type = union(enum) {
    invalid,
    unit,
    never,
    int,
    float,
    bool_,
    str,
    /// the type of a bare `none` before context gives it an optional type
    none_lit,
    /// the `e` in `err(e)`: has `.message` and `.kind`
    err,
    list: Id,
    map: struct { k: Id, v: Id },
    optional: Id,
    /// what calling a `!` function produces: must be handled
    fallible: Id,
    struct_: u32,
    enum_: u32,
    closure: struct { params: []const Id, ret: Id },
};

// fixed ids
pub const invalid: Id = 1;
pub const unit: Id = 2;
pub const never: Id = 3;
pub const int: Id = 4;
pub const float: Id = 5;
pub const bool_: Id = 6;
pub const str: Id = 7;
pub const none_lit: Id = 8;
pub const err: Id = 9;

/// The `file` of a type that no file declares: the built-in module types (`fs.Info`,
/// `ErrorKind`). Their names already say where they come from, so they get no prefix.
pub const builtin_file: u32 = std.math.maxInt(u32);

pub const StructInfo = struct {
    name: []const u8,
    field_names: []const []const u8,
    field_types: []Id,
    /// method name -> function id
    methods: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// the file that declares it (`loader.Graph.files` index)
    file: u32 = 0,
    /// a library type only the library makes (`regex.Pattern`): a program can read its fields
    /// but can't build one with `Name { ... }` or set a field (E283)
    sealed: bool = false,
};

pub const VariantInfo = struct { name: []const u8, field_names: []const []const u8, field_types: []Id };

pub const EnumInfo = struct { name: []const u8, variants: []VariantInfo, file: u32 = 0 };

pub const Table = struct {
    gpa: std.mem.Allocator,
    types: std.ArrayList(Type) = .empty,
    structs: std.ArrayList(StructInfo) = .empty,
    enums: std.ArrayList(EnumInfo) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Table {
        var t: Table = .{ .gpa = gpa };
        // index 0 is "unchecked"; ids 1.. match the constants above
        try t.types.appendSlice(gpa, &.{ .invalid, .invalid, .unit, .never, .int, .float, .bool_, .str, .none_lit, .err });
        return t;
    }

    pub fn get(t: *const Table, id: Id) Type {
        return t.types.items[id];
    }

    fn intern(t: *Table, ty: Type) !Id {
        for (t.types.items, 0..) |existing, i| {
            if (i < 10) continue;
            if (eqlType(existing, ty)) return @intCast(i);
        }
        try t.types.append(t.gpa, ty);
        return @intCast(t.types.items.len - 1);
    }

    pub fn list(t: *Table, elem: Id) !Id {
        return t.intern(.{ .list = elem });
    }
    pub fn map(t: *Table, k: Id, v: Id) !Id {
        return t.intern(.{ .map = .{ .k = k, .v = v } });
    }
    pub fn optional(t: *Table, inner: Id) !Id {
        return t.intern(.{ .optional = inner });
    }
    pub fn fallible(t: *Table, inner: Id) !Id {
        return t.intern(.{ .fallible = inner });
    }
    pub fn structType(t: *Table, index: u32) !Id {
        return t.intern(.{ .struct_ = index });
    }
    pub fn enumType(t: *Table, index: u32) !Id {
        return t.intern(.{ .enum_ = index });
    }
    pub fn closure(t: *Table, params: []const Id, ret: Id) !Id {
        return t.intern(.{ .closure = .{ .params = try t.gpa.dupe(Id, params), .ret = ret } });
    }

    /// The type as a rite programmer writes it.
    pub fn name(t: *const Table, gpa: std.mem.Allocator, id: Id) []const u8 {
        return t.nameIn(gpa, id, &.{});
    }

    /// The type as it is written in one file: a struct or enum from file `f` gets `prefixes[f]`
    /// in front (`util.` for a file that file `use`s as `util`; files past the end get none).
    pub fn nameIn(t: *const Table, gpa: std.mem.Allocator, id: Id, prefixes: []const []const u8) []const u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        t.write(&aw.writer, id, prefixes) catch return "?";
        return aw.written();
    }

    fn write(t: *const Table, w: *std.Io.Writer, id: Id, prefixes: []const []const u8) !void {
        switch (t.get(id)) {
            .invalid => try w.writeAll("<error>"),
            .unit => try w.writeAll("nothing"),
            .never => try w.writeAll("Never"),
            .int => try w.writeAll("Int"),
            .float => try w.writeAll("Float"),
            .bool_ => try w.writeAll("Bool"),
            .str => try w.writeAll("Str"),
            .none_lit => try w.writeAll("none"),
            .err => try w.writeAll("Error"),
            .list => |e| {
                try w.writeAll("List[");
                try t.write(w, e, prefixes);
                try w.writeAll("]");
            },
            .map => |m| {
                try w.writeAll("Map[");
                try t.write(w, m.k, prefixes);
                try w.writeAll(", ");
                try t.write(w, m.v, prefixes);
                try w.writeAll("]");
            },
            .optional => |e| {
                try t.write(w, e, prefixes);
                try w.writeAll("?");
            },
            .fallible => |e| {
                try t.write(w, e, prefixes);
                try w.writeAll("!");
            },
            .struct_ => |i| {
                const f = t.structs.items[i].file;
                if (f < prefixes.len) try w.writeAll(prefixes[f]);
                try w.writeAll(t.structs.items[i].name);
            },
            .enum_ => |i| {
                const f = t.enums.items[i].file;
                if (f < prefixes.len) try w.writeAll(prefixes[f]);
                try w.writeAll(t.enums.items[i].name);
            },
            .closure => |c| {
                try w.writeAll("|");
                for (c.params, 0..) |p, i| {
                    if (i > 0) try w.writeAll(", ");
                    try t.write(w, p, prefixes);
                }
                try w.writeAll("| -> ");
                try t.write(w, c.ret, prefixes);
            },
        }
    }

    /// Can values of this type be compared with `==`?
    pub fn isEquatable(t: *const Table, id: Id) bool {
        return t.equatableOn(id, null);
    }

    /// A struct or enum whose fields are being checked, and the one that led to it. A recursive
    /// type (`struct Node { next: Node? }`) reaches itself again: that repeat adds nothing new, so
    /// it counts as equatable and the answer comes from the other fields.
    const Path = struct { id: Id, up: ?*const Path };

    fn equatableOn(t: *const Table, id: Id, path: ?*const Path) bool {
        switch (t.get(id)) {
            .int, .float, .bool_, .str => return true,
            .list => |e| return t.equatableOn(e, path),
            .map => |m| return t.equatableOn(m.k, path) and t.equatableOn(m.v, path),
            .optional => |e| return t.equatableOn(e, path),
            .struct_, .enum_ => {
                var p = path;
                while (p) |q| : (p = q.up) if (q.id == id) return true;
                const here: Path = .{ .id = id, .up = path };
                switch (t.get(id)) {
                    .struct_ => |i| for (t.structs.items[i].field_types) |f| if (!t.equatableOn(f, &here)) return false,
                    .enum_ => |i| for (t.enums.items[i].variants) |v| for (v.field_types) |f| if (!t.equatableOn(f, &here)) return false,
                    else => unreachable,
                }
                return true;
            },
            else => return false,
        }
    }

    pub fn isOrdered(t: *const Table, id: Id) bool {
        return switch (t.get(id)) {
            .int, .float, .str => true,
            else => false,
        };
    }

    pub fn isMapKey(t: *const Table, id: Id) bool {
        return switch (t.get(id)) {
            .int, .str, .bool_ => true,
            else => false,
        };
    }
};

fn eqlType(a: Type, b: Type) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .list => |x| x == b.list,
        .map => |x| x.k == b.map.k and x.v == b.map.v,
        .optional => |x| x == b.optional,
        .fallible => |x| x == b.fallible,
        .struct_ => |x| x == b.struct_,
        .enum_ => |x| x == b.enum_,
        .closure => |x| x.ret == b.closure.ret and std.mem.eql(Id, x.params, b.closure.params),
        else => true,
    };
}

test "interning gives equal ids for equal types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t = try Table.init(arena.allocator());
    const a = try t.list(int);
    const b = try t.list(int);
    try std.testing.expectEqual(a, b);
    const m = try t.map(str, a);
    try std.testing.expectEqualStrings("Map[Str, List[Int]]", t.name(arena.allocator(), m));
    try std.testing.expectEqualStrings("Int?", t.name(arena.allocator(), try t.optional(int)));
}

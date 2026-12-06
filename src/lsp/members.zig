//! Member completion: what can follow `x.` when `x` is a name. A built-in module (`regex.`) gives
//! its functions and types; a value gives its fields, then its methods (a struct's own, a library
//! type's, or the built-in ones of `Str`, `List` and `Map`); an enum gives its variants. Each item
//! carries its type or signature. Anything else before the dot (a call, an index) gives nothing yet.

const std = @import("std");
const T = @import("../types.zig");
const stdlib = @import("../stdlib.zig");
const check_call = @import("../check_call.zig");
const index = @import("index.zig");
const complete = @import("complete.zig");

const Allocator = std.mem.Allocator;
const Item = complete.Item;
const World = index.find.World;
const eql = std.mem.eql;

/// The members of what `name` means at the cursor (`known`: the names in scope there).
pub fn of(arena: Allocator, w: World, name: []const u8, known: []const Item) Allocator.Error![]Item {
    var out: std.ArrayList(Item) = .empty;
    const hit: ?Item = for (known) |it| {
        if (eql(u8, it.label, name)) break it;
    } else null;
    if (hit) |it| switch (it.kind) {
        .variable, .constant => try value(arena, w, it.ty, &out),
        .module => if (eql(u8, it.detail, "built-in module")) if (std.meta.stringToEnum(stdlib.Module, name)) |m| try module(arena, m, &out),
        .enum_ => try enumVariants(arena, w, name, &out),
        else => {},
    } else if (std.meta.stringToEnum(stdlib.Module, name)) |m| {
        // a built-in module not `use`d yet: still show what it has (the checker then offers the
        // `use` line)
        try module(arena, m, &out);
    }
    return out.items;
}

fn module(arena: Allocator, m: stdlib.Module, out: *std.ArrayList(Item)) Allocator.Error!void {
    for (&stdlib.fns) |*f| if (f.module == m and f.recv == null) {
        try out.append(arena, .{ .label = f.name, .kind = .function, .detail = stdlib.signature(arena, f) });
    };
    for (stdlib.types) |t| if (t.module == m) {
        try out.append(arena, .{ .label = t.name, .kind = if (t.which == .fs_kind) .enum_ else .struct_, .detail = try std.fmt.allocPrint(arena, "{s}.{s}", .{ @tagName(m), t.name }) });
    };
}

fn value(arena: Allocator, w: World, ty_in: T.Id, out: *std.ArrayList(Item)) Allocator.Error!void {
    if (ty_in == 0 or ty_in == T.invalid) return;
    const types = &w.an.types;
    switch (types.get(ty_in)) {
        .struct_ => |si| {
            const s = types.structs.items[si];
            for (s.field_names, s.field_types) |n, ft| try out.append(arena, .{ .label = n, .kind = .variable, .detail = types.name(arena, ft) });
            for (w.an.funcs, 0..) |f, i| if (f.owner == si and f.decl.has_self) {
                var aw: std.Io.Writer.Allocating = .init(arena);
                index.fnSignature(&aw.writer, arena, w, @intCast(i)) catch return error.OutOfMemory;
                try out.append(arena, .{ .label = f.decl.name, .kind = .function, .detail = aw.written() });
            };
            if (stdlib.recvNamed(s.name)) |r| for (&stdlib.fns) |*f| if (f.recv == r) {
                try out.append(arena, .{ .label = f.name, .kind = .function, .detail = stdlib.signature(arena, f) });
            };
        },
        .str, .list, .map => for (check_call.builtin_methods) |m| {
            const sig = check_call.methodSigIn(types, arena, ty_in, m) orelse continue;
            var aw: std.Io.Writer.Allocating = .init(arena);
            const o = &aw.writer;
            o.print("{s}.{s}(", .{ types.name(arena, ty_in), m }) catch return error.OutOfMemory;
            for (sig.params, 0..) |p, j| {
                if (j > 0) o.writeAll(", ") catch return error.OutOfMemory;
                o.writeAll(types.name(arena, p)) catch return error.OutOfMemory;
            }
            o.writeByte(')') catch return error.OutOfMemory;
            if (sig.ret != T.unit) o.print(" -> {s}", .{types.name(arena, sig.ret)}) catch return error.OutOfMemory;
            try out.append(arena, .{ .label = m, .kind = .function, .detail = aw.written() });
        },
        else => {},
    }
}

fn enumVariants(arena: Allocator, w: World, name: []const u8, out: *std.ArrayList(Item)) Allocator.Error!void {
    for (w.an.types.enums.items) |e| if (eql(u8, e.name, name)) {
        for (e.variants) |v| try out.append(arena, .{ .label = v.name, .kind = .enum_, .detail = name });
        return;
    };
}

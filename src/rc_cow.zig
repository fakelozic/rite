//! Copy-on-write (rc.zig): before anything changes a box through a place (`xs.push(1)`,
//! `p.x = 2`, `m[k] = v`), the place makes its box its own: a box held anywhere else is copied
//! first, one level deep, its parts shared. A change also tells `sort_by_key` when it touches a
//! box that sort is watching (rc.zig `watch`).

const std = @import("std");
const rc = @import("rc.zig");
const V = @import("value.zig");
const Allocator = std.mem.Allocator;
const Value = V.Value;

fn noteChange(box: *const anyopaque) void {
    for (rc.watched[0..rc.watched_len], rc.watched_hit[0..rc.watched_len]) |w, *hit| {
        const b: ?*const anyopaque = switch (w) {
            .list => |x| x,
            .map => |x| x,
            .struct_ => |x| x,
            else => null,
        };
        if (b == box) hit.* = true;
    }
}

/// The list in place `p`, made its own first (copied if anything else holds it).
pub fn uniqueList(heap: Allocator, p: *Value) Allocator.Error!*V.ListData {
    if (rc.watched_len > 0) noteChange(p.list);
    if (rc.unique(p.*)) return p.list;
    const old = p.list;
    const n = try rc.newListCap(heap, old.items.len);
    for (old.items) |x| n.list.appendAssumeCapacity(rc.retain(x));
    rc.release(heap, p.*);
    p.* = n;
    return n.list;
}

pub fn uniqueMap(heap: Allocator, p: *Value) Allocator.Error!*V.MapData {
    if (rc.watched_len > 0) noteChange(p.map);
    if (rc.unique(p.*)) return p.map;
    const old = p.map;
    const n = try rc.newMap(heap);
    errdefer rc.release(heap, n);
    try n.map.ensureTotalCapacity(heap, old.count());
    for (old.keys(), old.values()) |k, x| {
        if (k == .str) _ = rc.retain(.{ .str = k.str });
        n.map.putAssumeCapacity(k, rc.retain(x));
    }
    rc.release(heap, p.*);
    p.* = n;
    return n.map;
}

pub fn uniqueObj(heap: Allocator, p: *Value) Allocator.Error!*V.Obj {
    if (rc.watched_len > 0) noteChange(p.struct_);
    if (rc.unique(p.*)) return p.struct_;
    const old = p.struct_;
    const o = try rc.newObj(heap, old.ty, old.fields.len);
    o.visible = old.visible;
    for (old.fields, o.fields) |x, *d| d.* = rc.retain(x);
    rc.release(heap, p.*);
    p.* = .{ .struct_ = o };
    return o;
}

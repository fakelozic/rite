//! rc.zig when memory runs out: every constructor and copy frees what it made so far (and what it
//! took over), so no box or buffer is left behind. `checkAllAllocationFailures` fails each
//! allocation in turn and checks that every byte allocated was freed.

const std = @import("std");
const rc = @import("rc.zig");
const V = @import("value.zig");
const Allocator = std.mem.Allocator;
const Value = V.Value;

/// Runs `f` and checks it leaves no box alive (`rc.live`), whether it succeeds or not.
fn noLiveBoxes(comptime f: fn (Allocator) Allocator.Error!void) fn (Allocator) anyerror!void {
    return struct {
        fn run(heap: Allocator) anyerror!void {
            const before = rc.live;
            defer std.testing.expectEqual(before, rc.live) catch @panic("a box was left alive");
            try f(heap);
        }
    }.run;
}

fn listCap(heap: Allocator) Allocator.Error!void {
    rc.release(heap, try rc.newListCap(heap, 100));
}

fn obj(heap: Allocator) Allocator.Error!void {
    const o = try rc.newObj(heap, 0, 3);
    rc.release(heap, .{ .struct_ = o });
}

fn enumVal(heap: Allocator) Allocator.Error!void {
    const fields = try heap.alloc(Value, 2);
    @memset(fields, .unit);
    // two Strs: freed at once by `release`, no work list needed when memory is short
    fields[0] = rc.newStr(heap, "a") catch |e| {
        heap.free(fields);
        return e;
    };
    fields[1] = rc.newStr(heap, "b") catch |e| {
        rc.release(heap, fields[0]);
        heap.free(fields);
        return e;
    };
    rc.release(heap, try rc.newEnum(heap, 0, 1, fields));
}

fn errVal(heap: Allocator) Allocator.Error!void {
    const msg = try rc.dupeStr(heap, "boom");
    rc.release(heap, try rc.newErr(heap, msg, 0));
}

/// A shared map, list and struct made their place's own: the copy is freed when it fails.
fn uniques(heap: Allocator) Allocator.Error!void {
    var m = try rc.newMap(heap);
    defer rc.release(heap, m);
    try m.map.put(heap, .{ .int = 1 }, .{ .int = 2 });
    const held_m = rc.retain(m);
    defer rc.release(heap, held_m);
    _ = try rc.uniqueMap(heap, &m);

    var l = try rc.newListCap(heap, 4);
    defer rc.release(heap, l);
    l.list.appendAssumeCapacity(.{ .int = 7 });
    const held_l = rc.retain(l);
    defer rc.release(heap, held_l);
    _ = try rc.uniqueList(heap, &l);

    var o: Value = .{ .struct_ = try rc.newObj(heap, 0, 2) };
    defer rc.release(heap, o);
    const held_o = rc.retain(o);
    defer rc.release(heap, held_o);
    _ = try rc.uniqueObj(heap, &o);
}

test "rc: no leak when an allocation fails" {
    const gpa = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(gpa, noLiveBoxes(listCap), .{});
    try std.testing.checkAllAllocationFailures(gpa, noLiveBoxes(obj), .{});
    try std.testing.checkAllAllocationFailures(gpa, noLiveBoxes(enumVal), .{});
    try std.testing.checkAllAllocationFailures(gpa, noLiveBoxes(errVal), .{});
    try std.testing.checkAllAllocationFailures(gpa, noLiveBoxes(uniques), .{});
}

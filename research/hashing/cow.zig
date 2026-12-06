const std = @import("std");
const rc = @import("rite_rc");
const now = @import("common.zig").now;

pub fn main(init: std.process.Init) !void {
    const a = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    const n = try std.fmt.parseInt(usize, args[2], 10);
    const strings = std.mem.eql(u8, args[1], "str");
    const original = try rc.newMap(a);
    defer rc.release(a, original);
    try original.map.ensureTotalCapacity(a, n);
    for (0..n) |i| {
        var buf: [32]u8 = undefined;
        const k = if (strings)
            try rc.newStr(a, try std.fmt.bufPrint(&buf, "key/{x:0>8}", .{i}))
        else
            @as(@TypeOf(original), .{ .int = @intCast(i * 4096 + 1) });
        const v = try rc.newStr(a, "value");
        original.map.putAssumeCapacity(k.toKey(), v);
    }
    const BoxValue = @TypeOf(original);
    const Key = @TypeOf(original.map.keys()[0]);
    const start = now();
    var by_reinsert = rc.retain(original);
    defer rc.release(a, by_reinsert);
    const copy = try rc.uniqueMap(a, &by_reinsert);
    const reinsert_ns = now() - start;
    if (copy == original.map or copy.values()[0].str.ptr != original.map.values()[0].str.ptr)
        return error.BadCopy;

    const next = now();
    const detached = try rc.newMap(a);
    defer rc.release(a, detached);
    detached.map.* = try original.map.clone(a);
    for (detached.map.keys(), detached.map.values()) |k, v| {
        if (k == .str) _ = rc.retain(.{ .str = k.str });
        _ = rc.retain(v);
    }
    const clone_ns = now() - next;
    if (detached.map.values()[0].str.ptr != copy.values()[0].str.ptr)
        return error.BadCopy;

    const first_key = original.map.keys()[0];
    const changed_value = try rc.newStr(a, "changed");
    const replaced = copy.getPtr(first_key) orelse return error.BadCopy;
    rc.release(a, replaced.*);
    replaced.* = changed_value;
    if (!std.mem.eql(u8, original.map.values()[0].str, "value") or
        !std.mem.eql(u8, detached.map.values()[0].str, "value")) return error.BadCopy;

    var buf: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try writer.interface.print(
        "actual_cow={d} array_clone_with_rc={d} key_bytes={d} value_bytes={d} str_header_bytes={d}\n",
        .{ reinsert_ns, clone_ns, @sizeOf(Key), @sizeOf(BoxValue), @sizeOf(rc.StrHdr) },
    );
    try writer.interface.flush();
}

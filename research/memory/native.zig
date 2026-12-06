//! A native layout comparison using the same schemas and Zig's direct typed parser.
const std = @import("std");
const Row = struct { id: i64, name: []const u8, ok: bool, values: []f64 };
const Reply = struct { items: []Row };
const Rec = struct {
    id: i64,
    name: []const u8,
    score: f64,
    ok: bool,
    tags: [][]const u8,
    meta: std.json.ArrayHashMap(f64),
    opt: ?i64,
    kids: []Rec,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const heap = std.heap.smp_allocator;
    const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], heap, .limited(100_000_000));
    defer heap.free(input);
    var arena: std.heap.ArenaAllocator = .init(heap);
    defer arena.deinit();
    const a = arena.allocator();
    const options: std.json.ParseOptions = .{ .allocate = if (std.mem.eql(u8, args[3], "owned")) .alloc_always else .alloc_if_needed };
    var buffer: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    if (std.mem.eql(u8, args[1], "api")) {
        const result = try std.json.parseFromSliceLeaky(Reply, a, input, options);
        const n = result.items.len;
        if (n > 1 and (result.items[0].id != 0 or result.items[n - 1].id != n - 1)) return error.BadContent;
        try out.interface.print("{d}\n", .{n});
    } else {
        const result = try std.json.parseFromSliceLeaky([]Rec, a, input, options);
        if (!std.mem.eql(u8, result[0].tags[1], "bé") or result[0].kids.len != 0) return error.BadContent;
        // The writer and output allocation use a reallocating allocator in both layout rows.
        const encoded = try std.json.Stringify.valueAlloc(heap, result, .{});
        defer heap.free(encoded);
        try out.interface.print("{d}\n{d}\n", .{ result.len, encoded.len });
    }
    try out.interface.flush();
}

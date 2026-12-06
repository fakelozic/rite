const std = @import("std");

const Row = struct {
    id: i64,
    name: []const u8,
    ok: bool,
    values: []f64,
};
const Reply = struct { items: []Row };

const Digest = struct {
    count: usize = 0,
    sum: i64 = 0,

    fn base(d: *Digest, id: i64, name: []const u8, ok: bool, len: usize) void {
        d.count += 1;
        d.sum += id + @as(i64, @intFromBool(ok)) +
            @as(i64, @intCast(3 * name.len + 7 * len)) + name[0] + name[name.len - 1];
    }

    fn typed(d: *Digest, r: Row) void {
        d.base(r.id, r.name, r.ok, r.values.len);
        for (r.values) |x| d.sum += @intFromFloat(x * 8);
    }

    fn tree(d: *Digest, r: std.json.Value) void {
        const row = r.object;
        const xs = row.get("values").?.array.items;
        d.base(row.get("id").?.integer, row.get("name").?.string, row.get("ok").?.bool, xs.len);
        for (xs) |x| d.sum += @intFromFloat(x.float * 8);
    }

    fn parse(d: *Digest, comptime T: type, a: std.mem.Allocator, input: []const u8, lines: bool) !void {
        var memory: std.heap.ArenaAllocator = .init(a);
        defer memory.deinit();
        const result = try std.json.parseFromSliceLeaky(T, memory.allocator(), input, .{});
        if (T == Row) {
            d.typed(result);
        } else if (T == Reply) {
            for (result.items) |r| d.typed(r);
        } else if (lines) {
            d.tree(result);
        } else {
            for (result.object.get("items").?.array.items) |r| d.tree(r);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const typed = std.mem.eql(u8, args[1], "typed");
    const lines = std.mem.eql(u8, args[2], "lines");
    const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], init.gpa, .limited(100_000_000));
    defer init.gpa.free(input);
    var d: Digest = .{};
    if (lines) {
        var records = std.mem.splitScalar(u8, input, '\n');
        while (records.next()) |line| {
            if (line.len == 0) break;
            if (typed) try d.parse(Row, init.gpa, line, true) else try d.parse(std.json.Value, init.gpa, line, true);
        }
    } else if (typed) {
        try d.parse(Reply, init.gpa, input, false);
    } else {
        try d.parse(std.json.Value, init.gpa, input, false);
    }
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.print("{d} {d}\n", .{ d.count, d.sum });
    try out.interface.flush();
}

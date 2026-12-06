//! Compiled patterns, by their text. A `regex.Pattern` value holds only its source (so it copies,
//! compares and prints like any struct); the program and the VM's scratch memory live here, made
//! by `regex.compile` and found again by each method call. At most `max_entries` are kept; past
//! that the oldest is dropped and compiled again if it is used again (a few microseconds), so a
//! program that makes patterns in a loop can't fill memory with them.

const std = @import("std");
const rx = @import("../regex/regex.zig");

const Allocator = std.mem.Allocator;

pub const max_entries = 64;

pub const Cache = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(*rx.Regex) = .empty,
    /// keys, oldest first
    order: std.ArrayList([]const u8) = .empty,

    pub const Got = union(enum) { ok: *rx.Regex, err: rx.Error };

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        for (c.order.items) |k| c.drop(k);
        c.map.deinit(c.gpa);
        c.order.deinit(c.gpa);
    }

    fn drop(c: *Cache, key: []const u8) void {
        const r = c.map.fetchRemove(key).?.value;
        r.deinit();
        c.gpa.destroy(r);
        c.gpa.free(key);
    }

    /// The compiled `source`, compiling it now if it isn't here; an error's text is in `err_arena`.
    pub fn get(c: *Cache, source: []const u8, err_arena: Allocator) Allocator.Error!Got {
        if (c.map.get(source)) |r| return .{ .ok = r };
        const r = switch (try rx.Regex.compile(c.gpa, err_arena, source)) {
            .err => |e| return .{ .err = e },
            .ok => |r| r,
        };
        const box = try c.gpa.create(rx.Regex);
        box.* = r;
        errdefer {
            box.deinit();
            c.gpa.destroy(box);
        }
        if (c.order.items.len >= max_entries) {
            c.drop(c.order.items[0]);
            _ = c.order.orderedRemove(0);
        }
        const key = try c.gpa.dupe(u8, source);
        errdefer c.gpa.free(key);
        try c.order.append(c.gpa, key);
        errdefer _ = c.order.pop();
        try c.map.put(c.gpa, key, box);
        return .{ .ok = box };
    }
};

test "the cache keeps at most max_entries patterns and finds them again" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var c = Cache.init(gpa);
    defer c.deinit();
    for (0..max_entries + 10) |i| {
        const src = try std.fmt.allocPrint(arena.allocator(), "a{d}b", .{i});
        const r = (try c.get(src, arena.allocator())).ok;
        try std.testing.expectEqual(r, (try c.get(src, arena.allocator())).ok);
    }
    try std.testing.expectEqual(@as(usize, max_entries), c.map.count());
    try std.testing.expect((try c.get("(", arena.allocator())) == .err);
    // the oldest were dropped and come back compiled anew
    try std.testing.expect((try c.get("a0b", arena.allocator())).ok.isMatch("xa0b"));
}

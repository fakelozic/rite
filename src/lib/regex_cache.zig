//! Compiled patterns, by their text. A `regex.Pattern` value holds only its source (so it copies,
//! compares and prints like any struct); the program lives here, made by `regex.compile` and
//! found again by each method call.
//!
//! Memory stays small whatever a script does:
//!   - programs: at most `max_entries`, and at most `max_bytes` together (the newest is always
//!     kept); past either the oldest are dropped and compiled again if used again (a few
//!     microseconds);
//!   - the VM's scratch memory: one for all patterns (`cur.vm`), grown to the program in use. A
//!     call that needed more than `keep_scratch` gives it back when it ends (`trim`), so a big
//!     program used once doesn't hold megabytes for the rest of the run.

const std = @import("std");
const rx = @import("../regex/regex.zig");
const compiler = rx.compiler;

const Allocator = std.mem.Allocator;

pub const max_entries = 64;
pub const max_bytes = 4 << 20;
pub const keep_scratch = 256 << 10;

pub const Cache = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(*rx.Program) = .empty,
    /// keys, oldest first
    order: std.ArrayList([]const u8) = .empty,
    /// bytes the programs and their keys hold
    held: usize = 0,
    /// the pattern of the current call, on the shared scratch memory
    cur: rx.Regex,

    pub const Got = union(enum) { ok: *rx.Regex, err: rx.Error };

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa, .cur = .{ .gpa = gpa, .p = undefined, .vm = .init(gpa) } };
    }

    pub fn deinit(c: *Cache) void {
        for (c.order.items) |k| c.drop(k);
        c.map.deinit(c.gpa);
        c.order.deinit(c.gpa);
        c.cur.vm.deinit();
    }

    fn size(p: *const rx.Program, key: []const u8) usize {
        return p.arena.queryCapacity() + @sizeOf(rx.Program) + key.len;
    }

    fn drop(c: *Cache, key: []const u8) void {
        const p = c.map.fetchRemove(key).?.value;
        c.held -= size(p, key);
        compiler.destroy(c.gpa, p);
        c.gpa.free(key);
    }

    fn dropOldest(c: *Cache) void {
        c.drop(c.order.items[0]);
        _ = c.order.orderedRemove(0);
    }

    /// The compiled `source` on the shared scratch memory, compiling it now if it isn't here;
    /// an error's text is in `err_arena`. The result is valid until the next `get`.
    pub fn get(c: *Cache, source: []const u8, err_arena: Allocator) Allocator.Error!Got {
        const p = c.map.get(source) orelse switch (try compiler.compile(c.gpa, err_arena, source)) {
            .err => |e| return .{ .err = e },
            .ok => |p| try c.add(source, p),
        };
        try c.cur.vm.bind(p);
        c.cur.p = p;
        return .{ .ok = &c.cur };
    }

    fn add(c: *Cache, source: []const u8, p: *rx.Program) Allocator.Error!*rx.Program {
        errdefer compiler.destroy(c.gpa, p);
        const key = try c.gpa.dupe(u8, source);
        errdefer c.gpa.free(key);
        const n = size(p, key);
        while (c.order.items.len > 0 and (c.order.items.len >= max_entries or c.held + n > max_bytes)) c.dropOldest();
        try c.order.append(c.gpa, key);
        errdefer _ = c.order.pop();
        try c.map.put(c.gpa, key, p);
        c.held += n;
        return p;
    }

    /// End of a call: give back scratch memory over `keep_scratch`.
    pub fn trim(c: *Cache) void {
        if (c.cur.vm.bytes() > keep_scratch) c.cur.vm.release();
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
        const p = (try c.get(src, arena.allocator())).ok.p;
        try std.testing.expectEqual(p, (try c.get(src, arena.allocator())).ok.p);
    }
    try std.testing.expectEqual(@as(usize, max_entries), c.map.count());
    try std.testing.expect((try c.get("(", arena.allocator())) == .err);
    // the oldest were dropped and come back compiled anew
    try std.testing.expect(try (try c.get("a0b", arena.allocator())).ok.isMatch("xa0b"));
}

/// 32 groups and about 3,900 instructions: the biggest kind of program.
fn bigPattern(a: Allocator, i: usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.print(a, "x{d}", .{i});
    for (0..32) |_| try s.appendSlice(a, "(a?b?c?)");
    try s.appendSlice(a, "[a-z]{1000}[a-z]{1000}[a-z]{1000}[a-z]{600}");
    return s.items;
}

test "memory doesn't grow with the number of big patterns used" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var c = Cache.init(gpa);
    defer c.deinit();
    var peak_scratch: usize = 0;
    for (0..max_entries) |i| {
        const r = (try c.get(try bigPattern(arena.allocator(), i), arena.allocator())).ok;
        try std.testing.expect(r.p.insts.len > 3000 and r.p.ngroups == 32);
        _ = try r.findOnce("x1abc", true);
        peak_scratch = @max(peak_scratch, c.cur.vm.bytes());
        c.trim();
        // programs stay under their cap; the scratch is one program's worth, given back after
        try std.testing.expect(c.held <= max_bytes);
        try std.testing.expectEqual(@as(usize, 0), c.cur.vm.bytes());
    }
    // one program's scratch at most (about 4 MB), never one per pattern
    try std.testing.expect(peak_scratch > keep_scratch and peak_scratch < 5 << 20);
    try std.testing.expect(c.map.count() < max_entries);
    // a small program's scratch is kept between calls
    _ = try (try c.get("a+", arena.allocator())).ok.isMatch("aa");
    c.trim();
    try std.testing.expect(c.cur.vm.bytes() > 0);
}

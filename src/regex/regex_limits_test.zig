//! The published limits and the work budget: each compile-time limit fails with the limit, the
//! amount and the place; a single search is linear in the text; a whole walk (`find_all`) is
//! bounded even on the research's witness, `a.*z|a` over "aaa...", where every search rescans
//! the rest of the text.

const std = @import("std");
const re = @import("regex.zig");

const gpa = std.testing.allocator;
const limits = re.limits;

fn compileErr(pat: []const u8) !re.Error {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    switch (try re.Regex.compile(gpa, ea.allocator(), pat)) {
        .ok => |r| {
            var x = r;
            x.deinit();
            return error.TestUnexpectedResult;
        },
        .err => |e| return .{ .start = e.start, .end = e.end, .msg = "", .fix = e.fix },
    }
}

fn compileOk(pat: []const u8) !re.Regex {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    return switch (try re.Regex.compile(gpa, ea.allocator(), pat)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s}: {s}\n", .{ pat, e.msg });
            return error.TestUnexpectedResult;
        },
    };
}

test "compile-time limits" {
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    // groups: 32 is fine, the 33rd fails at its `(`
    var g: std.ArrayList(u8) = .empty;
    for (0..limits.groups) |_| try g.appendSlice(ar, "(a)");
    var r = try compileOk(g.items);
    r.deinit();
    try g.appendSlice(ar, "(b)");
    const eg = try compileErr(g.items);
    try std.testing.expectEqual(@as(u32, 3 * limits.groups), eg.start);
    // nesting: 64 deep is fine, 65 fails at the innermost `(`
    var n: std.ArrayList(u8) = .empty;
    for (0..limits.nesting) |_| try n.appendSlice(ar, "(?:");
    try n.append(ar, 'a');
    for (0..limits.nesting) |_| try n.append(ar, ')');
    r = try compileOk(n.items);
    r.deinit();
    const deep = try std.mem.concat(ar, u8, &.{ "(?:", n.items, ")" });
    const en = try compileErr(deep);
    try std.testing.expectEqual(@as(u32, 3 * limits.nesting), en.start);
    // instructions: the outer repeat is the one that goes over; nothing is expanded first
    const ei = try compileErr("x(a{1000}){1000}");
    try std.testing.expectEqual(@as(u32, 1), ei.start);
    try std.testing.expectEqual(@as(u32, 16), ei.end);
    _ = try compileErr("((((a{1000}){1000}){1000}){1000}){1000}");
    r = try compileOk("[a-z]{1000}[0-9]{1000}[A-Z]{1000}x{1000}");
    r.deinit();
    // pattern length
    const big = try ar.alloc(u8, limits.pattern_bytes + 1);
    @memset(big, 'a');
    const eb = try compileErr(big);
    try std.testing.expectEqual(limits.pattern_bytes, eb.start);
    // ranges: each `[a-a]` class is one range
    var cl: std.ArrayList(u8) = .empty;
    for (0..limits.ranges / 2 + 1) |i| try cl.print(ar, "[\\x{{{x}}}\\x{{{x}}}]|", .{ 0x1000 + 2 * i, 0x1000 + 2 * i + 4 });
    _ = try compileErr(cl.items);
}

test "a single search is linear in the text" {
    var r = try compileOk("(a|b)*c|(x+y)+z");
    defer r.deinit();
    var works: [3]u64 = undefined;
    for (&works, 0..) |*w, i| {
        const text = try gpa.alloc(u8, (@as(usize, 1) << @intCast(12 + i)));
        defer gpa.free(text);
        @memset(text, 'a');
        r.vm.work = 0;
        _ = r.findOnce(text, true);
        w.* = r.vm.work;
    }
    // doubling the text doubles the work (within a few percent), never squares it
    for (1..3) |i| {
        const ratio = @as(f64, @floatFromInt(works[i])) / @as(f64, @floatFromInt(works[i - 1]));
        try std.testing.expect(ratio > 1.9 and ratio < 2.1);
    }
}

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn walk(r: *re.Regex, text: []const u8) !usize {
    var it = r.iter(text, false);
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    return n;
}

test "the repeated-search witness is bounded by the budget" {
    var r = try compileOk("a.*z|a");
    defer r.deinit();
    // small texts: every `a` matches by itself, under the floor
    const small = try gpa.alloc(u8, 500);
    defer gpa.free(small);
    @memset(small, 'a');
    try std.testing.expectEqual(@as(usize, 500), try walk(&r, small));
    // a big one rescans quadratically, so the budget stops it, and the work done stays within
    // the budget plus one position's worth (the check runs once per position)
    const big = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(big);
    @memset(big, 'a');
    const t0 = nowNs();
    try std.testing.expectError(error.Limit, walk(&r, big));
    const ns = nowNs() - t0;
    const b = re.budget(r.p, big.len);
    try std.testing.expect(r.vm.work > b and r.vm.work < b + 4 * r.p.insts.len);
    // the budget is linear in the text: ~8 * 9 * 2^20 + 2^22 steps, well under a second even in Debug
    try std.testing.expect(ns < 5 * std.time.ns_per_s);
    // the same text with a `z` at the end is one match, found in one linear pass
    big[big.len - 1] = 'z';
    try std.testing.expectEqual(@as(usize, 1), try walk(&r, big));
}

test "an ordinary walk stays far under the budget" {
    var r = try compileOk("\\w+");
    defer r.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..20000) |_| try text.appendSlice(gpa, "word, ");
    try std.testing.expectEqual(@as(usize, 20000), try walk(&r, text.items));
    try std.testing.expect(r.vm.work * 10 < re.budget(r.p, text.items.len));
}

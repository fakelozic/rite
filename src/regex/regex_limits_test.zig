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
        _ = try r.findOnce(text, true);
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

test "a single search is under the budget too: a big program stops, it doesn't run for a minute" {
    // `.{1000}...z` keeps ~3,900 threads alive at every position of "aaa...": linear, but
    // ~7,800 units (~50 ms) per byte, about 50 s on 1 MB before the per-byte cap
    var r = try compileOk(".{1000}.{1000}.{1000}.{900}z");
    defer r.deinit();
    const text = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(text);
    @memset(text, 'a');
    const b = re.budget(r.p, text.len);
    try std.testing.expectEqual(re.budget_ceiling, b);
    try std.testing.expectError(error.Limit, r.findOnce(text, false));
    // it stopped right after the budget: within one position's worth of work
    try std.testing.expect(r.vm.work > b and r.vm.work < b + 4 * r.p.insts.len);
    try std.testing.expectError(error.Limit, r.isMatch(text));
    // a short text is under the floor and gets its answer
    try std.testing.expect(try r.findOnce(text[0..1000], false) == null);
}

test "the budget: per byte capped, the floor for small texts, the ceiling or a rate per byte in total" {
    var small = try compileOk("a+b");
    defer small.deinit();
    var big = try compileOk("[a-z]{1000}[0-9]{1000}");
    defer big.deinit();
    // a small program: budget_factor units per instruction per byte
    try std.testing.expectEqual(re.budget_factor * (small.p.insts.len + 1) * 1001 + re.budget_floor, re.budget(small.p, 1000));
    // a big one: at most max_per_byte
    try std.testing.expectEqual(re.max_per_byte * 1001 + re.budget_floor, re.budget(big.p, 1000));
    try std.testing.expectEqual(re.budget_floor + re.max_per_byte, re.budget(big.p, 0));
    // in total the ceiling, up to the text where `big_per_byte` per byte is more (2 MiB)
    try std.testing.expectEqual(re.budget_ceiling, re.budget(big.p, 1 << 20));
    try std.testing.expectEqual(re.budget_ceiling, re.budget(big.p, (re.budget_ceiling / re.big_per_byte) - 1));
    try std.testing.expectEqual(re.big_per_byte * ((16 << 20) + 1), re.budget(big.p, 16 << 20));
    // a small program's own rate is under `big_per_byte`: no total cap past 2 MiB
    try std.testing.expectEqual(re.perByte(small.p) * ((100 << 20) + 1) + re.budget_floor, re.budget(small.p, 100 << 20));
    // saturating, never wrapping
    try std.testing.expectEqual(std.math.maxInt(u64), re.budget(small.p, std.math.maxInt(usize)));
    // at every size, at least `min(perByte, big_per_byte)` per byte
    var len: usize = 1;
    while (len < 1 << 40) : (len = len * 3 + 1) {
        for ([_]*const re.Program{ small.p, big.p }) |p| {
            const rate = @min(re.perByte(p), re.big_per_byte);
            try std.testing.expect(re.budget(p, len) >= rate * len);
        }
    }
}

/// The work of one search per byte of `unit` repeated to `len` bytes, with no budget.
fn workPerByte(r: *re.Regex, unit: []const u8, len: usize, groups: bool) !u64 {
    const text = try gpa.alloc(u8, len);
    defer gpa.free(text);
    for (text, 0..) |*b, i| b.* = unit[i % unit.len];
    r.start(text.len);
    r.vm.limit = std.math.maxInt(u64);
    _ = try r.find(text, 0, groups);
    return r.vm.work / len;
}

test "the budget scales with the text: a search within the rate passes on any size, a costly one stops" {
    // a single search costs the same per byte at any size (research/regex-speed/README.md,
    // "Budget"), so its work on a small text tells whether the budget lets it through on a big
    // one; 16 MB of ASCII text with `[^Q]{1,40}Q` (111 units per byte) failed under a fixed 2^30
    // total, though it passed on 1 MB
    const Case = struct { []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ "[a-z]+x", "abcdefghijklmnop", true },
        .{ "(?:a|b)*a(?:a|b){12}x", "abbabaababbbabaa", true },
        .{ "[^Q]{1,40}Q", "aaaaaaaa", true },
        // DFA full, then the VM: about 1,000 units per byte; passes on 1 MB, stops past 2 MiB
        .{ "[a-z]{500}Z", "abcdefghijklmnop", false },
        // 3,900 threads alive at every byte: about 7,800 units per byte
        .{ ".{1000}.{1000}.{1000}.{900}z", "aaaaaaaaaaaaaaaa", false },
    };
    for (cases) |c| {
        var r = try compileOk(c[0]);
        defer r.deinit();
        // past the floor, but small enough for a Debug build
        const w = try workPerByte(&r, c[1], 8 << 10, true);
        errdefer std.debug.print("{s}: {d} units per byte\n", .{ c[0], w });
        for ([_]usize{ 16 << 20, 100 << 20, 1 << 30 }) |len| {
            try std.testing.expectEqual(c[2], w * len <= re.budget(r.p, len));
        }
    }
}

test "copying capture slots is charged" {
    // the same search, with 32 groups tracked or only the span: the copies cost extra work
    var g: std.ArrayList(u8) = .empty;
    defer g.deinit(gpa);
    for (0..32) |_| try g.appendSlice(gpa, "(.)");
    try g.appendSlice(gpa, ".{100}z");
    var r = try compileOk(g.items);
    defer r.deinit();
    const text = try gpa.alloc(u8, 4096);
    defer gpa.free(text);
    @memset(text, 'a');
    _ = try r.findOnce(text, false);
    const spans = r.vm.work;
    _ = try r.findOnce(text, true);
    const groups = r.vm.work;
    // each thread copies 66 slots (2 units) when queued and when it steps: about 4 units more
    // per visit than the 1 a visit costs, at least twice the work
    try std.testing.expect(groups > 2 * spans);
}

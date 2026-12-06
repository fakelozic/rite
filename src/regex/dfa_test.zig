//! The lazy DFA (`dfa.zig`) and the replay of groups (`replay.zig`): which patterns use them,
//! that they stop and hand over to the VM (state memory full, too much read in one call, a byte
//! above ASCII, a match too long to replay) with the plain VM's answers, that states belong to
//! one program, and that the work stays linear. `fixture.zig` runs every case with them on and
//! off (`filter_test.zig`, `fixture_test.zig`).

const std = @import("std");
const re = @import("regex.zig");
const ft = @import("filter_test.zig");
const replay = @import("replay.zig");

const gpa = std.testing.allocator;

fn compileOk(pat: []const u8) !re.Regex {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    return (try re.Regex.compile(gpa, ea.allocator(), pat)).ok;
}

test "which patterns the DFA takes" {
    const cases = .{
        .{ "level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}", true },
        .{ "(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+", true },
        .{ "request_id=[0-9a-f]{16}[^\\n]*expired", true },
        .{ "level=(WARN|ERROR) service=(auth|api) code=([45][0-9]{2})", true },
        .{ "\\Aab|c", true },
        .{ "é|ab", true },
        // an assertion after a character, or one the start context can't decide
        .{ "ab$", false },
        .{ "\\bab", false },
        .{ "a(?m:^)b", false },
        .{ "(?:^a)+", false },
    };
    inline for (cases) |c| {
        var r = try compileOk(c[0]);
        defer r.deinit();
        errdefer std.debug.print("pattern {s}\n", .{c[0]});
        try std.testing.expectEqual(c[1], r.p.dfa != null);
    }
}

fn spans(r: *re.Regex, text: []const u8, groups: bool, out: *std.ArrayList(usize)) !void {
    out.clearRetainingCapacity();
    var it = r.iter(text, groups);
    while (try it.next()) |m| try out.appendSlice(gpa, m);
}

/// The walk's slots with every fast path on equal the plain VM's; whether the DFA stopped for
/// the rest of that walk.
fn expectPlain(r: *re.Regex, text: []const u8, groups: bool) !bool {
    var fast: std.ArrayList(usize) = .empty;
    defer fast.deinit(gpa);
    var plain: std.ArrayList(usize) = .empty;
    defer plain.deinit(gpa);
    try spans(r, text, groups, &fast);
    const stopped = r.vm.dfa.stopped;
    const keep = r.p.fast;
    r.p.plain();
    defer r.p.fast = keep;
    try spans(r, text, groups, &plain);
    try std.testing.expectEqualSlices(usize, plain.items, fast.items);
    return stopped;
}

test "the DFA stops reading after four times the text, and the VM finishes the walk" {
    // every `a` is a start that reads to the end of the line: quadratic without the limit
    var r = try compileOk("a[^\\n]*(?:b|cc)");
    defer r.deinit();
    const text = try gpa.alloc(u8, 4096);
    defer gpa.free(text);
    @memset(text, 'a');
    text[text.len - 1] = 'c';
    try std.testing.expect(try expectPlain(&r, text, false));
    try ft.expectLinear("a[^\\n]*(?:b|cc)", "", "a", "c");
    try ft.expectLinear("a[^\\n]*(?:b|cc)", "", "a", "cc");
}

test "is_match stops at the first accepting state; find still reads to the match's end" {
    // one long line that starts with a match: the leftmost-first match is the whole line, but
    // "is there one" is answered after one byte
    const text = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(text);
    @memset(text, 'y');
    text[0] = 'x';
    var r = try compileOk("x[^\\n]*");
    defer r.deinit();
    try std.testing.expect(r.p.useDfa());
    try std.testing.expect(try r.isMatch(text));
    try std.testing.expect(r.vm.dfa.stats.matches > 0);
    errdefer std.debug.print("is_match work {d}\n", .{r.vm.work});
    try std.testing.expect(r.vm.work < 64);
    try std.testing.expectEqualSlices(usize, &.{ 0, text.len }, (try r.findOnce(text, false)).?);
    try std.testing.expect(r.vm.work >= text.len / 2);
    // the same answers as the plain VM, where an early accept and the leftmost-first end differ
    const cases = [_][2][]const u8{
        .{ "x[^\\n]*", "yyx" },   .{ "x[^\\n]*z", "xyyy" },       .{ "a+?|b", "aaab" },
        .{ "(?:ab|a)c", "abac" }, .{ "a(?:bc)*d|ab", "abcbcbx" }, .{ "\\Aab+", "abbb" },
        .{ "(?m)^ab", "x\nab" },  .{ "a{3}|b", "aab" },           .{ "", "" },
    };
    for (cases) |c| {
        var q = try compileOk(c[0]);
        defer q.deinit();
        const fast = try q.isMatch(c[1]);
        const keep = q.p.fast;
        q.p.plain();
        defer q.p.fast = keep;
        errdefer std.debug.print("{s} on {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqual(try q.isMatch(c[1]), fast);
    }
}

test "a full state memory, a byte above ASCII and a long match go to the VM" {
    var r = try compileOk("(a|ab)(c|bcd)([^\\n]*)");
    defer r.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "abcd x\nabé\nab\x80cd\nabcd");
    try buf.appendNTimes(gpa, 'z', 5000);
    const text = buf.items;
    _ = try expectPlain(&r, text, true);
    try std.testing.expect(r.vm.dfa.stats.quits > 0);
    try std.testing.expect(r.vm.replay.declined > 0);
    try std.testing.expect(r.vm.replay.done > 0);
    // room for two states only
    r.vm.dfa.cap = 2;
    r.vm.dfa.id = 0;
    r.vm.dfa.stats = .{};
    _ = try expectPlain(&r, text, true);
    try std.testing.expect(r.vm.dfa.stats.full > 0);
    try std.testing.expect(r.vm.dfa.bytes() > 0 and r.vm.dfa.bytes() <= 64 * 1024);
    try std.testing.expect(r.vm.replay.bytes() <= replay.max_bits / 8 + replay.max_frames * 24);
}

test "states belong to one program: two programs on one VM" {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    // the same instruction numbers and byte classes, opposite letters: one's states would give
    // the other wrong answers. No `first`: the DFA runs at every start, `a` and `b` alike
    const p1 = (try re.compiler.compile(gpa, ea.allocator(), "a+b")).ok;
    defer re.compiler.destroy(gpa, p1);
    const p2 = (try re.compiler.compile(gpa, ea.allocator(), "b+a")).ok;
    defer re.compiler.destroy(gpa, p2);
    try std.testing.expect(p1.id != p2.id);
    p1.fast.first = false;
    p2.fast.first = false;
    var r: re.Regex = .{ .gpa = gpa, .p = p1, .vm = .init(gpa) };
    defer r.vm.deinit();
    for (0..3) |_| {
        r.p = p1;
        try r.vm.bind(p1);
        try std.testing.expectEqualSlices(usize, &.{ 0, 3 }, (try r.findOnce("aab bba", false)).?);
        r.p = p2;
        try r.vm.bind(p2);
        try std.testing.expectEqualSlices(usize, &.{ 4, 7 }, (try r.findOnce("aab bba", false)).?);
    }
    try std.testing.expect(r.vm.dfa.stats.matches >= 6);
}

test "the DFA and the replay count their work: a call stops at the budget" {
    const text = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(text);
    @memset(text, 'a');
    var r = try compileOk("(a)[^\\n]*(?:b|cc)");
    defer r.deinit();
    const w = try ft.workOn(&r, text);
    try std.testing.expect(w >= text.len);
    var it = r.iter(text, false);
    r.vm.limit = w / 2;
    try std.testing.expectError(error.Limit, it.next());
}

test "the replay: priority order, bounded by the match's end, its bits and its stack" {
    // a thread of higher priority reads on past the match's end: the replay stops at the end
    var r = try compileOk("(a)(?:b[^\\n]*c|b)");
    defer r.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "ab");
    try buf.appendNTimes(gpa, 'z', 100);
    _ = try expectPlain(&r, buf.items, true);
    try std.testing.expect(r.vm.replay.done > 0);
    // 2,000 bytes fit the bits but not the stack (a frame per byte of `[^\n]*`): the VM does it
    var r2 = try compileOk("(a)([^\\n]*)");
    defer r2.deinit();
    buf.clearRetainingCapacity();
    try buf.append(gpa, 'a');
    try buf.appendNTimes(gpa, 'z', 2000);
    _ = try expectPlain(&r2, buf.items, true);
    try std.testing.expectEqual(@as(u64, 0), r2.vm.replay.done);
    try std.testing.expect(r2.vm.replay.declined > 0);
}

test "the replay tries each (instruction, position) once, and counts it" {
    // the greedy `a?` take every `a` first: without the marks this tries 2^12 paths
    var r = try compileOk("(a?){12}a{12}");
    defer r.deinit();
    const text = "aaaaaaaaaaaa";
    _ = try expectPlain(&r, text, true);
    r.start(text.len);
    _ = (try r.find(text, 0, false)).?;
    const span_work = r.vm.work;
    r.vm.replay.done = 0;
    r.start(text.len);
    _ = (try r.find(text, 0, true)).?;
    try std.testing.expectEqual(@as(u64, 1), r.vm.replay.done);
    // at least a unit per byte, at most one per (instruction, position)
    try std.testing.expect(r.vm.work >= span_work + text.len);
    try std.testing.expect(r.vm.work <= span_work + r.p.insts.len * (text.len + 1));
}

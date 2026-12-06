//! rite's engine against Go's `regexp` on two tables (`testdata/`), answers from
//! `research/regex/oracle`: rite's own cases (`rite.jsonl`), and the patterns and texts of Go's
//! `find_test.go` (`go_find.jsonl`, BSD-3-Clause, see `testdata/README.md`).

const std = @import("std");
const fixture = @import("fixture.zig");

fn run(comptime name: []const u8, min_cases: usize) !void {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var rep: fixture.Report = .{};
    try fixture.checkAll(gpa, arena.allocator(), @embedFile("testdata/" ++ name), &rep);
    for (rep.failures.items) |f| std.debug.print("{s}: {s}\n", .{ name, f });
    try std.testing.expect(rep.cases >= min_cases);
    try std.testing.expectEqual(@as(usize, 0), rep.failures.items.len);
}

test "rite's cases agree with Go" {
    try run("rite.jsonl", 147);
}

test "Go's find_test.go table agrees with Go" {
    try run("go_find.jsonl", 90);
}

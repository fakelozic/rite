//! Check rite's engine against answers Go's `regexp` gave (JSON lines from
//! `research/regex/oracle`): every match with its groups, `split`, `replace` with "<>", and
//! `replace_expand` with "<$<1>>" when the pattern has groups (each only when the line has it).
//! A pattern Go rejects must be rejected here too. Used by the unit tests (`fixture_test.zig`,
//! embedded tables) and by the differential fuzzer (`tools/regex_check.zig`).

const std = @import("std");
const rx = @import("regex.zig");
const ops = @import("ops.zig");

const Allocator = std.mem.Allocator;

pub const Case = struct {
    p: []const u8,
    t: []const u8,
    e: ?[]const u8 = null,
    m: ?[]const []const i64 = null,
    s: ?[]const []const u8 = null,
    r: ?[]const u8 = null,
    x: ?[]const u8 = null,
};

pub const Report = struct {
    cases: usize = 0,
    failures: std.ArrayList([]const u8) = .empty,
};

/// Check every line of `jsonl`; each disagreement is one line in `rep.failures` (in `a`).
pub fn checkAll(gpa: Allocator, a: Allocator, jsonl: []const u8, rep: *Report) !void {
    var lines = std.mem.splitScalar(u8, jsonl, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (line.len == 0) continue;
        const c = try std.json.parseFromSliceLeaky(Case, a, line, .{ .ignore_unknown_fields = true });
        rep.cases += 1;
        if (try checkOne(gpa, a, c)) |why| try rep.failures.append(a, try std.fmt.allocPrint(a, "line {d}: pattern {f} text {f}: {s}", .{ n, std.json.fmt(c.p, .{}), std.json.fmt(c.t, .{}), why }));
    }
}

/// Why rite disagrees with Go on `c`, or null when it agrees.
pub fn checkOne(gpa: Allocator, a: Allocator, c: Case) !?[]const u8 {
    var r = switch (try rx.Regex.compile(gpa, a, c.p)) {
        .err => |e| {
            if (c.e != null) return null;
            return try std.fmt.allocPrint(a, "rite rejects it (byte {d}: {s}), Go accepts it", .{ e.start, e.msg });
        },
        .ok => |r| r,
    };
    defer r.deinit();
    if (c.e) |e| return try std.fmt.allocPrint(a, "rite accepts it, Go rejects it: {s}", .{e});

    // matches
    var got: std.ArrayList([]const i64) = .empty;
    var it = r.iter(c.t, true);
    while (try it.next()) |m| {
        const row = try a.alloc(i64, m.len);
        for (m, row) |s, *d| d.* = if (s == rx.none) -1 else @intCast(s);
        try got.append(a, row);
    }
    const want = c.m orelse &.{};
    if (!sameRows(got.items, want)) return try std.fmt.allocPrint(a, "matches: want {f}, got {f}", .{ std.json.fmt(want, .{}), std.json.fmt(got.items, .{}) });

    // split (rite: an empty text is one empty field, whatever the pattern); a table without
    // `s` (Python's answers, research/regex/compare_py.py) checks matches only
    if (c.s) |s| {
        var fields: std.ArrayList([]const u8) = .empty;
        try ops.split(a, &fields, &r, c.t);
        const want_s: []const []const u8 = if (c.t.len == 0) &.{""} else s;
        if (!sameStrs(fields.items, want_s)) return try std.fmt.allocPrint(a, "split: want {f}, got {f}", .{ std.json.fmt(want_s, .{}), std.json.fmt(fields.items, .{}) });
    }

    var out: std.ArrayList(u8) = .empty;
    try ops.replace(a, &out, &r, c.t, "<>");
    if (c.r) |want_r| if (!std.mem.eql(u8, out.items, want_r)) return try std.fmt.allocPrint(a, "replace: want {f}, got {f}", .{ std.json.fmt(want_r, .{}), std.json.fmt(out.items, .{}) });

    if (c.x) |want_x| {
        const t = switch (try ops.Template.parse(a, r.p, "<$<1>>")) {
            .ok => |t| t,
            .bad => |b| return b.msg,
        };
        out.clearRetainingCapacity();
        try ops.replaceExpand(a, &out, &r, c.t, t);
        if (!std.mem.eql(u8, out.items, want_x)) return try std.fmt.allocPrint(a, "replace_expand: want {f}, got {f}", .{ std.json.fmt(want_x, .{}), std.json.fmt(out.items, .{}) });
    }

    // is_match and a single find agree with the walk
    if (r.isMatch(c.t) != (want.len > 0)) return "is_match disagrees with find_all";
    const first = r.findOnce(c.t, true);
    if ((first == null) != (want.len == 0)) return "find disagrees with find_all";
    if (first) |f| for (f, want[0]) |s, w| if ((if (s == rx.none) -1 else @as(i64, @intCast(s))) != w) return "find disagrees with the first of find_all";
    return null;
}

fn sameRows(x: []const []const i64, y: []const []const i64) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(i64, p, q)) return false;
    return true;
}

fn sameStrs(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

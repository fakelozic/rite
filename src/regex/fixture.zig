//! Check rite's engine against answers Go's `regexp` gave (JSON lines from
//! `research/regex/oracle`): every match with its groups, `split`, `replace` with "<>", and
//! `replace_expand` with "<$<1>>" when the pattern has groups (each only when the line has it).
//! A pattern Go rejects must be rejected here too. Used by the unit tests (`fixture_test.zig`,
//! embedded tables) and by the differential fuzzer (`tools/regex_check.zig`).

const std = @import("std");
const rx = @import("regex.zig");
const ops = @import("ops.zig");
const prog = @import("prog.zig");
const skip = @import("skip.zig");
const dfa_mod = @import("dfa.zig");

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
    /// what the fast paths did across every case (`fastPathsAgreeCounting`)
    stats: skip.Stats = .{},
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
        if (try checkOne(gpa, a, c, &rep.stats)) |why| try rep.failures.append(a, try std.fmt.allocPrint(a, "line {d}: pattern {f} text {f}: {s}", .{ n, std.json.fmt(c.p, .{}), std.json.fmt(c.t, .{}), why }));
    }
}

/// Why rite disagrees with Go on `c`, or null when it agrees.
pub fn checkOne(gpa: Allocator, a: Allocator, c: Case, stats: ?*skip.Stats) !?[]const u8 {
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
        try ops.splitAll(a, &fields, &r, c.t);
        const want_s: []const []const u8 = if (c.t.len == 0) &.{""} else s;
        if (!sameStrs(fields.items, want_s)) return try std.fmt.allocPrint(a, "split: want {f}, got {f}", .{ std.json.fmt(want_s, .{}), std.json.fmt(fields.items, .{}) });
    }

    var out: ops.Out = .empty;
    try ops.replace(a, &out, &r, c.t, "<>", ops.max_output);
    if (c.r) |want_r| if (!std.mem.eql(u8, out.items, want_r)) return try std.fmt.allocPrint(a, "replace: want {f}, got {f}", .{ std.json.fmt(want_r, .{}), std.json.fmt(out.items, .{}) });

    if (c.x) |want_x| {
        const t = switch (try ops.Template.parse(a, r.p, "<$<1>>")) {
            .ok => |t| t,
            .bad => |b| return b.msg,
        };
        out.clearRetainingCapacity();
        try ops.replaceExpand(a, &out, &r, c.t, t, ops.max_output);
        if (!std.mem.eql(u8, out.items, want_x)) return try std.fmt.allocPrint(a, "replace_expand: want {f}, got {f}", .{ std.json.fmt(want_x, .{}), std.json.fmt(out.items, .{}) });
    }

    // is_match and a single find agree with the walk
    if (try r.isMatch(c.t) != (want.len > 0)) return "is_match disagrees with find_all";
    const first = try r.findOnce(c.t, true);
    if ((first == null) != (want.len == 0)) return "find disagrees with find_all";
    if (first) |f| for (f, want[0]) |s, w| if ((if (s == rx.none) -1 else @as(i64, @intCast(s))) != w) return "find disagrees with the first of find_all";
    return fastPathsAgreeCounting(gpa, a, c.p, c.t, stats);
}

/// Why the fast paths (`Program.Fast`) and the plain VM disagree on `pattern` over `text` and
/// over `text` with some bytes made invalid UTF-8 (`b` -> FF, `c` -> a cut-off 3-byte sequence),
/// or null when every search gives the same answer both ways. Each fast path is checked on its
/// own and all of them together.
pub fn fastPathsAgree(gpa: Allocator, a: Allocator, pattern: []const u8, text: []const u8) !?[]const u8 {
    return fastPathsAgreeCounting(gpa, a, pattern, text, null);
}

/// The fast-path configurations checked against the plain VM.
pub const configs = [_]prog.Program.Fast{
    .all,
    .{ .anchor = true, .first = false, .exact = false, .req = false },
    .{ .anchor = false, .first = true, .exact = false, .req = false },
    .{ .anchor = false, .first = false, .exact = true, .req = false },
    .{ .anchor = false, .first = false, .exact = false, .req = true },
    .{ .anchor = false, .first = false, .exact = false, .req = false, .dfa = true },
    .{ .anchor = false, .first = true, .exact = false, .req = false, .dfa = true },
    .{ .anchor = false, .first = true, .exact = false, .req = false, .dfa = true, .replay = false },
};

/// The DFA's state limit in each run of `configs`, then all on with room for 3 states and 2
/// replay frames: the DFA fills up and the VM takes over mid-call, and long replays go to the VM.
const caps = blk: {
    var c: [configs.len + 1]u32 = @splat(dfa_mod.max_states);
    c[configs.len] = 3;
    break :blk c;
};

/// `fastPathsAgree`, adding what each fast path did to `stats` (when given).
pub fn fastPathsAgreeCounting(gpa: Allocator, a: Allocator, pattern: []const u8, text: []const u8, stats: ?*skip.Stats) !?[]const u8 {
    var fast = switch (try rx.Regex.compile(gpa, a, pattern)) {
        .ok => |r| r,
        .err => return null,
    };
    defer fast.deinit();
    var plain = (try rx.Regex.compile(gpa, a, pattern)).ok;
    defer plain.deinit();
    plain.p.plain();
    var bad: std.ArrayList(u8) = .empty;
    for (text) |ch| try bad.appendSlice(a, switch (ch) {
        'b' => "\xff",
        'c' => "\xe2\x82",
        else => &.{ch},
    });
    for (caps, 0..) |cap, i| {
        const cfg = if (i < configs.len) configs[i] else prog.Program.Fast.all;
        fast.p.fast = cfg;
        fast.vm.stats = .{};
        fast.vm.dfa.stats = .{};
        fast.vm.dfa.cap = cap;
        fast.vm.replay.frames = if (cap < dfa_mod.max_states) 2 else @import("replay.zig").max_frames;
        fast.vm.replay.done = 0;
        fast.vm.replay.declined = 0;
        fast.vm.dfa.id = 0; // forget the states: the new cap holds from the start
        if (try agree(a, &fast, &plain, &.{ text, bad.items })) |why| return try std.fmt.allocPrint(a, "{s} (fast paths {any})", .{ why, cfg });
        if (stats) |st| inline for (@typeInfo(skip.Stats).@"struct".field_names) |name| {
            @field(st, name) += @field(fast.vm.stats, name);
        };
        if (stats) |st| {
            st.dfa_matches += fast.vm.dfa.stats.matches;
            st.dfa_full += fast.vm.dfa.stats.full;
            st.replay_done += fast.vm.replay.done;
            st.replay_declined += fast.vm.replay.declined;
        }
    }
    return null;
}

fn agree(a: Allocator, fast: *rx.Regex, plain: *rx.Regex, texts: []const []const u8) !?[]const u8 {
    for (texts) |t| {
        for ([_]bool{ true, false }) |groups| {
            const x = try walk(a, fast, t, groups);
            const y = try walk(a, plain, t, groups);
            if (!sameRows(x, y)) return try std.fmt.allocPrint(a, "fast paths give {f}, the plain VM {f} on {f}", .{ std.json.fmt(x, .{}), std.json.fmt(y, .{}), std.json.fmt(t, .{}) });
            // a single search from every character boundary
            var from: usize = 0;
            while (from <= t.len) {
                fast.start(t.len);
                plain.start(t.len);
                const f = try fast.find(t, from, groups);
                const g = try plain.find(t, from, groups);
                if ((f == null) != (g == null) or (f != null and !std.mem.eql(usize, f.?, g.?))) return try std.fmt.allocPrint(a, "find from {d}: the fast paths and the plain VM disagree on {f}", .{ from, std.json.fmt(t, .{}) });
                const w = @import("pike.zig").decodeAt(t, from)[1];
                from += if (w == 0) 1 else w;
            }
        }
        if (try fast.isMatch(t) != try plain.isMatch(t)) return try std.fmt.allocPrint(a, "is_match: the fast paths and the plain VM disagree on {f}", .{std.json.fmt(t, .{})});
        // replace and split walk the same iterator; check their output too
        var o1: ops.Out = .empty;
        var o2: ops.Out = .empty;
        try ops.replace(a, &o1, fast, t, "<>", ops.max_output);
        try ops.replace(a, &o2, plain, t, "<>", ops.max_output);
        if (!std.mem.eql(u8, o1.items, o2.items)) return try std.fmt.allocPrint(a, "replace: the fast paths and the plain VM disagree on {f}", .{std.json.fmt(t, .{})});
        var s1: std.ArrayList([]const u8) = .empty;
        var s2: std.ArrayList([]const u8) = .empty;
        try ops.splitAll(a, &s1, fast, t);
        try ops.splitAll(a, &s2, plain, t);
        if (!sameStrs(s1.items, s2.items)) return try std.fmt.allocPrint(a, "split: the fast paths and the plain VM disagree on {f}", .{std.json.fmt(t, .{})});
    }
    return null;
}

fn walk(a: Allocator, r: *rx.Regex, t: []const u8, groups: bool) ![]const []const i64 {
    var rows: std.ArrayList([]const i64) = .empty;
    var it = r.iter(t, groups);
    while (try it.next()) |m| {
        const row = try a.alloc(i64, m.len);
        for (m, row) |s, *d| d.* = if (s == rx.none) -1 else @intCast(s);
        try rows.append(a, row);
    }
    return rows.items;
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

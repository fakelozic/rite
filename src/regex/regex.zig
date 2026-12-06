//! rite's regular expressions, std only (no interpreter types), so the checker can compile a
//! pattern literal at check time and report its error in place.
//!
//! - `Regex.compile(gpa, pattern)` parses (`syntax.zig`), compiles (`compile.zig`) and finds
//!   the fast paths (`literal.zig`, `filter.zig`); `find`/`isMatch` run the Pike VM
//!   (`pike.zig`), which jumps over text no match can start in (`skip.zig`) and asks a lazy
//!   DFA whether a match starts at a place (`dfa.zig`, groups by `replay.zig`), or skip the VM
//!   when the pattern is a plain class string (`filter.zig` `exact`).
//! - Matching is leftmost-first, as in Go and RE2, and linear in the text: no backtracking.
//! - `Iter` walks the non-overlapping matches the way Go's `FindAll` does: after an empty match
//!   it moves one character on, and an empty match right where the previous match ended is
//!   skipped.
//! - Every call has a work budget, `budget(prog, len)`: a single search (`is_match`, `find`)
//!   and a whole walk (`find_all`, `replace`, `split`, which share one). A single search is
//!   linear by construction, but its constant grows with the program; a walk can rescan the
//!   rest of the text after each match (`a.*z|a` on "aaaa..."). The budget bounds both in work
//!   per byte and, on texts up to 2 MiB, in total; past it the call fails with `error.Limit`.

const std = @import("std");
pub const prog = @import("prog.zig");
pub const pike = @import("pike.zig");
pub const compiler = @import("compile.zig");
pub const syntax = @import("syntax.zig");

const Allocator = std.mem.Allocator;
pub const Program = prog.Program;
pub const Error = syntax.Error;
pub const limits = prog.limits;
pub const none = pike.none;

/// The work budget of one call over `len` bytes (a single search or a whole walk), in the VM's
/// work units (`pike.zig`: instruction visits and capture copies; measured at 4 to 6 ns each,
/// ReleaseSafe on an i5-12400F). Two parts, the smaller wins:
///   - per byte: `perByte(p)` per byte, plus `budget_floor` (about 20-40 ms) so small texts
///     never hit it.
///       - `budget_factor` units per instruction per byte lets a walk rescan the text a few
///         times (a fixed pattern is still linear) but stops `a.*z|a` on "aaa...", where every
///         search rescans the rest of the text;
///       - `max_per_byte` caps that for big programs: at most about 10 us per byte of text,
///         where a plain search with a small pattern takes 0.1-40 ns. A single search with a
///         big program can need more: `.{3900}z` keeps 3,900 threads alive and needs 7,800
///         units (about 29 us) per byte;
///   - in total: `budget_ceiling` (about 4 to 6 s of work), or `big_per_byte` per byte when
///     that is more (texts over 2 MiB: at most about 3 us per byte, 5 min for 100 MB). One
///     search costs the same per byte at any size (its work is linear in the text for a fixed
///     pattern), so a call whose work per byte is within `min(perByte(p), big_per_byte)` passes
///     on a text of any size, a 100 MB log included, while a pathological pattern still stops.
///     Measured (research/regex-speed/README.md, "Budget"): ordinary searches take 0.1 to 7
///     units per byte, `[^Q]{1,40}Q` 111, a 300-word alternation of whole words 237;
///     `[a-z]{500}Z` takes 1,002 and stops above 2 MiB, the 3,000-instruction cases 6,000 to
///     18,000 and stop on any text past the floor.
pub const budget_factor: u64 = 8;
pub const max_per_byte: u64 = 2048;
pub const budget_floor: u64 = 1 << 22;
pub const budget_ceiling: u64 = 1 << 30;
pub const big_per_byte: u64 = 512;

pub fn perByte(p: *const Program) u64 {
    return @min(budget_factor * (@as(u64, p.insts.len) + 1), max_per_byte);
}

pub fn budget(p: *const Program, len: usize) u64 {
    const n = @as(u64, len) +| 1;
    return @min(perByte(p) *| n +| budget_floor, @max(budget_ceiling, big_per_byte *| n));
}

pub const Regex = struct {
    gpa: Allocator,
    p: *Program,
    vm: pike.Vm,

    pub const Compiled = union(enum) { ok: Regex, err: Error };

    /// Compile `pattern` into a program and scratch memory of its own (`deinit` frees both).
    /// An error's text is allocated in `err_arena`.
    pub fn compile(gpa: Allocator, err_arena: Allocator, pattern: []const u8) Allocator.Error!Compiled {
        switch (try compiler.compile(gpa, err_arena, pattern)) {
            .err => |e| return .{ .err = e },
            .ok => |p| {
                errdefer compiler.destroy(gpa, p);
                var vm: pike.Vm = .init(gpa);
                try vm.bind(p);
                return .{ .ok = .{ .gpa = gpa, .p = p, .vm = vm } };
            },
        }
    }

    pub fn deinit(r: *Regex) void {
        r.vm.deinit();
        compiler.destroy(r.gpa, r.p);
    }

    pub fn ngroups(r: *const Regex) u32 {
        return r.p.ngroups;
    }

    /// Is there a match anywhere in `hay`? Stops at the first one reached. Under the budget.
    pub fn isMatch(r: *Regex, hay: []const u8) error{Limit}!bool {
        r.start(hay.len);
        if (r.p.useExact()) return try r.findExact(hay, 0) != null;
        return r.vm.search(hay, 0, 0, true);
    }

    /// The leftmost-first match at or after `from`: its capture slots (2 per group, group 0
    /// first; `none` when a group took no part), or only group 0 without `groups`. The slice is
    /// the VM's: valid until the next search. Adds to the work of the current call (`start`).
    pub fn find(r: *Regex, hay: []const u8, from: usize, groups: bool) error{Limit}!?[]const usize {
        if (r.p.useExact()) return r.findExact(hay, from);
        const ns: usize = if (groups) r.p.slotCount() else 2;
        if (!try r.vm.search(hay, from, ns, false)) return null;
        return r.vm.matched[0..ns];
    }

    /// The pattern is a class string or an alternation of them (`filter.zig` `exact`): the first
    /// place `first` matches where an alternative does, the earliest alternative there.
    fn findExact(r: *Regex, hay: []const u8, from: usize) error{Limit}!?[]const usize {
        const f = &r.p.filters.first.?;
        var pos = from;
        const found = outer: while (f.next(hay, pos, &r.vm.work)) |c| {
            for (r.p.filters.exact) |*alt| if (alt.at(hay, c)) {
                r.vm.matched[0] = c;
                r.vm.matched[1] = c + alt.masks.len;
                break :outer true;
            };
            pos = c + 1;
        } else false;
        r.vm.work += 1;
        if (r.vm.work > r.vm.limit) return error.Limit;
        if (!found) return null;
        r.vm.stats.exact_hits += 1;
        return r.vm.matched[0..2];
    }

    /// A single search, under the budget.
    pub fn findOnce(r: *Regex, hay: []const u8, groups: bool) error{Limit}!?[]const usize {
        r.start(hay.len);
        return r.find(hay, 0, groups);
    }

    /// Walk every match of `hay` under one budget.
    pub fn iter(r: *Regex, hay: []const u8, groups: bool) Iter {
        r.start(hay.len);
        return .{ .r = r, .hay = hay, .groups = groups };
    }

    /// Start a call over `len` bytes: no work done yet, and its budget.
    pub fn start(r: *Regex, len: usize) void {
        r.vm.work = 0;
        r.vm.limit = budget(r.p, len);
        // the prefilters' scans were of another call's text (`skip.zig`)
        r.vm.skip = .{};
        r.vm.dfa.startCall(len);
    }
};

/// Non-overlapping matches in order, as Go's `FindAll` finds them.
pub const Iter = struct {
    r: *Regex,
    hay: []const u8,
    groups: bool,
    pos: usize = 0,
    prev_end: usize = none,
    done: bool = false,

    pub fn next(it: *Iter) error{Limit}!?[]const usize {
        while (!it.done and it.pos <= it.hay.len) {
            const m = try it.r.find(it.hay, it.pos, it.groups) orelse break;
            var accept = true;
            if (m[1] == it.pos) {
                // an empty match: never right after the previous match; then one character on
                if (m[0] == it.prev_end) accept = false;
                const w = pike.decodeAt(it.hay, it.pos)[1];
                if (w > 0) it.pos += w else it.done = true;
            } else it.pos = m[1];
            it.prev_end = m[1];
            if (accept) return m;
        }
        it.done = true;
        return null;
    }

    /// Work done so far and the budget, for the error message.
    pub fn work(it: *const Iter) struct { u64, u64 } {
        return .{ it.r.vm.work, it.r.vm.limit };
    }
};

/// `text` as a pattern that matches exactly it: every character with a meaning in a pattern
/// gets a backslash (Go's `QuoteMeta`).
pub fn escape(a: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, text.len);
    for (text) |c| {
        if (std.mem.indexOfScalar(u8, "\\.+*?()|[]{}^$", c) != null) try out.append(a, '\\');
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

test {
    _ = prog;
    _ = pike;
    _ = compiler;
    _ = syntax;
    _ = @import("scan.zig");
    _ = @import("filter.zig");
    _ = @import("filter_test.zig");
    _ = @import("dfa_test.zig");
    _ = @import("syntax_class.zig");
    _ = @import("syntax_group.zig");
    _ = @import("regex_test.zig");
    _ = @import("regex_limits_test.zig");
    _ = @import("fixture_test.zig");
}

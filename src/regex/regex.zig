//! rite's regular expressions, std only (no interpreter types), so the checker can compile a
//! pattern literal at check time and report its error in place.
//!
//! - `Regex.compile(gpa, pattern)` parses (`syntax.zig`), compiles (`compile.zig`) and finds
//!   the literal fast paths (`literal.zig`); `find`/`isMatch` run the Pike VM (`pike.zig`).
//! - Matching is leftmost-first, as in Go and RE2, and linear in the text: no backtracking.
//! - `Iter` walks the non-overlapping matches the way Go's `FindAll` does: after an empty match
//!   it moves one character on, and an empty match right where the previous match ended is
//!   skipped. A whole walk (`find_all`, `replace`, `split`) shares one work budget,
//!   `budget(prog, len)`: a fixed pattern can't take more than linear time even when every
//!   search rescans the rest of the text (`a.*z|a` on "aaaa..."); past it the walk fails with
//!   `error.Limit`. A single search needs no budget: it is linear by construction.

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

/// The work budget of a walk over `len` bytes: `budget_factor` steps per instruction per byte,
/// plus `budget_floor` so small texts never hit it.
pub const budget_factor: u64 = 8;
pub const budget_floor: u64 = 1 << 22;

pub fn budget(p: *const Program, len: usize) u64 {
    return budget_factor *| (@as(u64, p.insts.len) +| 1) *| (@as(u64, len) +| 1) +| budget_floor;
}

pub const Regex = struct {
    gpa: Allocator,
    p: *Program,
    vm: pike.Vm,

    pub const Compiled = union(enum) { ok: Regex, err: Error };

    /// Compile `pattern`. An error's text is allocated in `err_arena`.
    pub fn compile(gpa: Allocator, err_arena: Allocator, pattern: []const u8) Allocator.Error!Compiled {
        switch (try compiler.compile(gpa, err_arena, pattern)) {
            .err => |e| return .{ .err = e },
            .ok => |p| {
                errdefer compiler.destroy(gpa, p);
                return .{ .ok = .{ .gpa = gpa, .p = p, .vm = try pike.Vm.init(gpa, p) } };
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

    /// Is there a match anywhere in `hay`? Stops at the first one reached.
    pub fn isMatch(r: *Regex, hay: []const u8) bool {
        if (r.p.literal) return std.mem.find(u8, hay, r.p.prefix) != null;
        r.vm.limit = std.math.maxInt(u64);
        return r.vm.search(hay, 0, 0, true) catch unreachable;
    }

    /// The leftmost-first match at or after `from`: its capture slots (2 per group, group 0
    /// first; `none` when a group took no part), or only group 0 without `groups`. The slice is
    /// the VM's: valid until the next search.
    pub fn find(r: *Regex, hay: []const u8, from: usize, groups: bool) error{Limit}!?[]const usize {
        if (r.p.literal) {
            const at = from + (std.mem.find(u8, hay[from..], r.p.prefix) orelse return null);
            r.vm.work += (at - from) / 8 + 1;
            if (r.vm.work > r.vm.limit) return error.Limit;
            r.vm.matched[0] = at;
            r.vm.matched[1] = at + r.p.prefix.len;
            return r.vm.matched[0..2];
        }
        const ns: usize = if (groups) r.p.slotCount() else 2;
        if (!try r.vm.search(hay, from, ns, false)) return null;
        return r.vm.matched[0..ns];
    }

    /// A single search, with no budget.
    pub fn findOnce(r: *Regex, hay: []const u8, groups: bool) ?[]const usize {
        r.vm.work = 0;
        r.vm.limit = std.math.maxInt(u64);
        return r.find(hay, 0, groups) catch unreachable;
    }

    /// Walk every match of `hay` under one budget (`budget`).
    pub fn iter(r: *Regex, hay: []const u8, groups: bool) Iter {
        r.vm.work = 0;
        r.vm.limit = budget(r.p, hay.len);
        return .{ .r = r, .hay = hay, .groups = groups };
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
    _ = @import("syntax_class.zig");
    _ = @import("syntax_group.zig");
    _ = @import("regex_test.zig");
    _ = @import("regex_limits_test.zig");
    _ = @import("fixture_test.zig");
}

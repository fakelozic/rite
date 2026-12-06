//! A compiled pattern: a flat, immutable list of instructions for the Pike VM (`pike.zig`), its
//! character classes, and what the literal fast paths need (`literal.zig`). Built by
//! `compile.zig` from the tree `syntax.zig` parses. Everything lives in one arena that
//! `Program.deinit` frees.
//!
//! The instructions follow Thompson's construction with Go's priority rules: `split a, b` tries
//! `a` first, which is how alternation order and greedy versus lazy repetition become a
//! leftmost-first match (RE2 and Go semantics, not POSIX leftmost-longest).

const std = @import("std");
const filter = @import("filter.zig");
const dfa = @import("dfa.zig");

var next_id = std.atomic.Value(u64).init(1);

/// A number no other program of this process has (`dfa.zig` keeps states per program).
pub fn newId() u64 {
    return next_id.fetchAdd(1, .monotonic);
}

/// The published compile-time limits. A pattern over any of them fails to compile with the
/// limit, the amount, and the place in the pattern.
pub const limits = struct {
    /// bytes of pattern text
    pub const pattern_bytes: u32 = 32 * 1024;
    /// groups inside groups
    pub const nesting: u32 = 64;
    /// capture groups, not counting group 0 (the whole match)
    pub const groups: u32 = 32;
    /// the largest count in `{n}`, `{n,}` and `{n,m}`
    pub const repeat: u32 = 1000;
    /// instructions after repeats are expanded (`a{3}` is three)
    pub const insts: u32 = 4096;
    /// character ranges in all classes together
    pub const ranges: u32 = 16 * 1024;
};

pub const Op = enum(u8) {
    /// one code point equal to `a`
    char,
    /// one code point in class `a`
    class,
    /// any code point
    any,
    /// any code point but `\n`
    any_not_nl,
    /// go on at `a`, and at `b` with lower priority
    split,
    /// go on at `a`
    jmp,
    /// record the position in capture slot `a`
    save,
    /// go on only if assertion `a` (an `Assert`) holds here
    assert,
    /// a match
    match,
};

pub const Assert = enum(u8) {
    /// `\A`, or `^` without `(?m)`
    text_start,
    /// `\z`, or `$` without `(?m)`
    text_end,
    /// `^` with `(?m)`: the start, or after `\n`
    line_start,
    /// `$` with `(?m)`: the end, or before `\n`
    line_end,
    /// `\b`
    word,
    /// `\B`
    not_word,
};

pub const Inst = struct {
    op: Op,
    a: u32 = 0,
    b: u32 = 0,
};

pub const Range = struct { lo: u21, hi: u21 };

/// A set of code points: a bitmap for ASCII and sorted, disjoint ranges above it.
pub const Class = struct {
    ascii: [2]u64 = .{ 0, 0 },
    /// code points 0x80 and up, sorted and merged
    high: []const Range = &.{},

    pub fn has(c: Class, cp: u21) bool {
        if (cp < 128) return (c.ascii[cp >> 6] >> @intCast(cp & 63)) & 1 != 0;
        // binary search: classes like `[^\n]` have one range, Unicode ranges may have many
        var lo: usize = 0;
        var hi: usize = c.high.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const r = c.high[mid];
            if (cp < r.lo) {
                hi = mid;
            } else if (cp > r.hi) {
                lo = mid + 1;
            } else return true;
        }
        return false;
    }
};

pub const Program = struct {
    arena: std.heap.ArenaAllocator,
    insts: []const Inst,
    classes: []const Class,
    /// capture groups, not counting group 0
    ngroups: u32,
    /// the name of each group 1..ngroups (index 0 is group 1), null when it has none
    names: []const ?[]const u8,
    /// the instruction where every search starts (a `save 0`)
    start: u32 = 0,
    /// every match starts at the start of the text (`\A...`): search only there
    anchored: bool = false,
    /// every match starts at the start of a line (`(?m)^...`): when no thread runs, jump past
    /// the next `\n`
    line_anchored: bool = false,
    /// the prefilters (`filter.zig`)
    filters: filter.Filters = .{},
    /// the byte classes of the lazy DFA (`dfa.zig`), null when the program can't use it
    dfa: ?dfa.Info = null,
    id: u64 = 0,
    /// which fast paths are on; tests turn each off to check it gives the plain VM's answers
    fast: Fast = .{},

    pub fn deinit(p: *Program) void {
        p.arena.deinit();
    }

    /// The fast paths: each must give exactly the plain VM's answers (tests and the fuzzer run
    /// every case with each on alone, all on and all off: `fixture.zig`).
    pub const Fast = struct {
        /// `anchored` and `line_anchored` (`literal.zig`)
        anchor: bool = true,
        /// `filters.first`: start threads only where a match can start, jump there
        first: bool = true,
        /// `filters.exact`: no VM at all
        exact: bool = true,
        /// `filters.req`: stop when the required run is gone, jump to its line
        req: bool = true,
        /// `dfa`: decide at a start whether a match starts there, and its end
        dfa: bool = true,
        /// `replay.zig`: the groups of a match the DFA found, without the VM
        replay: bool = true,

        pub const all: Fast = .{};
        pub const none: Fast = .{ .anchor = false, .first = false, .exact = false, .req = false, .dfa = false, .replay = false };
    };

    /// Turn every fast path off: the plain VM.
    pub fn plain(p: *Program) void {
        p.fast = .none;
    }

    pub fn useFirst(p: *const Program) ?*const @import("scan.zig").Lit {
        return if (p.fast.first and p.filters.first != null) &p.filters.first.? else null;
    }

    pub fn useExact(p: *const Program) bool {
        return p.fast.exact and p.filters.exact.len > 0;
    }

    pub fn useReq(p: *const Program) ?*const @import("scan.zig").Lit {
        return if (p.fast.req and p.filters.req != null) &p.filters.req.? else null;
    }

    pub fn useDfa(p: *const Program) bool {
        return p.fast.dfa and p.dfa != null;
    }

    /// Capture slots a full search needs: a start and an end per group, group 0 included.
    pub fn slotCount(p: *const Program) usize {
        return 2 * (@as(usize, p.ngroups) + 1);
    }

    /// The group named `name`, 1-based.
    pub fn groupIndex(p: *const Program, name: []const u8) ?u32 {
        for (p.names, 0..) |n, i| if (n) |x| if (std.mem.eql(u8, x, name)) return @intCast(i + 1);
        return null;
    }
};

test "class membership: ASCII bitmap and high ranges" {
    var c: Class = .{ .high = &.{ .{ .lo = 0xE9, .hi = 0xE9 }, .{ .lo = 0x400, .hi = 0x4FF }, .{ .lo = 0x1F600, .hi = 0x1F64F } } };
    c.ascii[0] |= @as(u64, 1) << '0';
    c.ascii[1] |= @as(u64, 1) << ('z' - 64);
    try std.testing.expect(c.has('0'));
    try std.testing.expect(c.has('z'));
    try std.testing.expect(!c.has('a'));
    try std.testing.expect(c.has(0xE9));
    try std.testing.expect(!c.has(0xEA));
    try std.testing.expect(c.has(0x416));
    try std.testing.expect(c.has(0x1F600));
    try std.testing.expect(!c.has(0x1F650));
    try std.testing.expect(!c.has(0x10FFFF));
}

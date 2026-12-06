//! The Pike VM: runs a compiled program over the text once, all live threads in lockstep, so a
//! search takes time linear in the text (at most every instruction at every position). Threads
//! are kept in priority order and a thread that reaches an instruction another thread already
//! holds at this position is dropped, so the first (highest-priority) one wins: that is
//! leftmost-first matching, the same result Go's `regexp` gives (`exec.go`: `match`, `step`,
//! `add`). Each thread carries its capture slots; a search that only needs "is there a match"
//! carries none, one that needs the span carries two.
//!
//! - Unanchored search starts a new lowest-priority thread at each position until a match is
//!   found, instead of compiling a `.*?` in front.
//! - The epsilon closure (`add`) uses an explicit stack, never recursion: frames are "explore
//!   this instruction" and "put this capture slot back".
//! - `work` counts every instruction a thread visits (one per position) and every copy of
//!   capture slots (`copyCost`); a search stops with `error.Limit` once it passes `limit` (see
//!   `regex.zig` for the budget of a call).
//! - The text is UTF-8 (rite's `Str`); a byte that isn't is read as U+FFFD, one byte wide, like Go.
//! - With no thread running, the lazy DFA (`dfa.zig`) decides at each start whether a match
//!   starts there; the VM runs only where it can't (`replay.zig` fills in the groups).

const std = @import("std");
const prog = @import("prog.zig");
const skip_mod = @import("skip.zig");
const Dfa = @import("dfa.zig").Dfa;
const Replay = @import("replay.zig").Replay;

const Allocator = std.mem.Allocator;
const Program = prog.Program;

/// An unset capture slot.
pub const none = std.math.maxInt(usize);

const Queue = struct {
    sparse: []u32 = &.{},
    dense: []u32 = &.{},
    len: u32 = 0,
    /// `nslots` slots per dense entry
    slots: []usize = &.{},

    /// Room for `n` instructions with `nslots` slots each; the old contents are dropped.
    fn ensure(q: *Queue, a: Allocator, n: usize, nslots: usize) Allocator.Error!void {
        q.len = 0;
        if (q.sparse.len < n) {
            q.free(a);
            q.sparse = try a.alloc(u32, n);
            // any value works for a sparse set, but it must not be undefined memory
            @memset(q.sparse, 0);
            q.dense = try a.alloc(u32, n);
        }
        if (q.slots.len < n * nslots) {
            a.free(q.slots);
            q.slots = &.{};
            q.slots = try a.alloc(usize, n * nslots);
        }
    }

    fn free(q: *Queue, a: Allocator) void {
        a.free(q.sparse);
        a.free(q.dense);
        q.sparse = &.{};
        q.dense = &.{};
    }

    fn deinit(q: *Queue, a: Allocator) void {
        q.free(a);
        a.free(q.slots);
        q.slots = &.{};
    }

    fn bytes(q: *const Queue) usize {
        return (q.sparse.len + q.dense.len) * @sizeOf(u32) + q.slots.len * @sizeOf(usize);
    }

    inline fn contains(q: *const Queue, pc: u32) bool {
        const j = q.sparse[pc];
        return j < q.len and q.dense[j] == pc;
    }

    inline fn insert(q: *Queue, pc: u32) u32 {
        const j = q.len;
        q.dense[j] = pc;
        q.sparse[pc] = j;
        q.len += 1;
        return j;
    }
};

const Frame = union(enum) {
    explore: u32,
    restore: struct { slot: u32, val: usize },
};

/// The VM's scratch memory, not tied to one program: `bind` makes it ready for a program (it
/// grows to fit, never shrinks), `release` gives the memory back. An interpreter keeps one for
/// all its patterns (`lib/regex_cache.zig`); its size is about `2 * insts * (8 + 8 * slots)`
/// bytes for the largest program bound since the last `release` (4.3 MB at the limits:
/// 4,096 instructions, 32 groups).
pub const Vm = struct {
    gpa: Allocator,
    p: *const Program = undefined,
    q0: Queue = .{},
    q1: Queue = .{},
    stack: std.ArrayList(Frame) = .empty,
    /// the slots of the thread being followed through `add`
    caps: []usize = &.{},
    /// the slots of the best match so far
    matched: []usize = &.{},
    /// slots this search tracks: 0 (is there a match), 2 (its span) or `p.slotCount()`
    nslots: usize = 0,
    found: bool = false,
    /// the prefilters' state in the current search, and what they did (`skip.zig`)
    skip: skip_mod.Skip = .{},
    stats: skip_mod.Stats = .{},
    /// decides at a start, without the VM, whether a match starts there (`dfa.zig`)
    dfa: Dfa,
    /// the groups of a match the DFA found (`replay.zig`)
    replay: Replay,
    /// work done (see `cost`), across searches until reset by the caller
    work: u64 = 0,
    limit: u64 = std.math.maxInt(u64),

    pub fn init(gpa: Allocator) Vm {
        return .{ .gpa = gpa, .dfa = .{ .gpa = gpa }, .replay = .{ .gpa = gpa } };
    }

    /// Make the scratch ready for `p`.
    pub fn bind(vm: *Vm, p: *const Program) Allocator.Error!void {
        const n = p.insts.len;
        const ns = p.slotCount();
        errdefer vm.release();
        try vm.q0.ensure(vm.gpa, n, ns);
        try vm.q1.ensure(vm.gpa, n, ns);
        // each instruction is explored at most once per `add`, and pushes at most one frame
        vm.stack.clearRetainingCapacity();
        try vm.stack.ensureTotalCapacityPrecise(vm.gpa, n + 1);
        if (vm.caps.len < ns) {
            vm.gpa.free(vm.caps);
            vm.caps = &.{};
            vm.caps = try vm.gpa.alloc(usize, ns);
            vm.gpa.free(vm.matched);
            vm.matched = &.{};
            vm.matched = try vm.gpa.alloc(usize, ns);
        }
        vm.p = p;
    }

    /// Bytes of scratch memory held now.
    pub fn bytes(vm: *const Vm) usize {
        return vm.q0.bytes() + vm.q1.bytes() + vm.stack.capacity * @sizeOf(Frame) + (vm.caps.len + vm.matched.len) * @sizeOf(usize) + vm.dfa.bytes() + vm.replay.bytes();
    }

    /// Give all the scratch memory back; `bind` again before the next search.
    pub fn release(vm: *Vm) void {
        vm.q0.deinit(vm.gpa);
        vm.q1.deinit(vm.gpa);
        vm.stack.clearAndFree(vm.gpa);
        vm.gpa.free(vm.caps);
        vm.gpa.free(vm.matched);
        vm.caps = &.{};
        vm.matched = &.{};
        vm.dfa.deinit();
        vm.replay.deinit();
    }

    pub fn deinit(vm: *Vm) void {
        vm.release();
    }

    /// Search `hay` from byte `from` (a character boundary) for the leftmost-first match,
    /// tracking `nslots` capture slots. With `earliest`, stop at the first match reached (its
    /// slots are then meaningless): enough to answer "is there one". True when one was found;
    /// its slots are in `matched[0..nslots]`.
    pub fn search(vm: *Vm, hay: []const u8, from: usize, nslots: usize, earliest: bool) error{Limit}!bool {
        std.debug.assert(nslots <= vm.caps.len);
        const p = vm.p;
        vm.nslots = nslots;
        vm.found = false;
        var runq = &vm.q0;
        var nextq = &vm.q1;
        runq.len = 0;
        nextq.len = 0;
        vm.skip.prepare(p, hay);
        const filtered = vm.skip.active();
        const use_dfa = p.useDfa();
        var pos = from;
        var prev: i32 = if (from == 0) -1 else decodeBefore(hay, from);
        var cur, var width = decodeAt(hay, pos);
        while (true) {
            if (runq.len == 0) {
                if (vm.found) break;
                if (p.fast.anchor and p.anchored and pos != 0) break;
                if (p.fast.anchor and p.line_anchored and pos != 0 and prev != '\n') {
                    // only a line start can match: the next one is past the next `\n`
                    const nl = std.mem.indexOfScalarPos(u8, hay, pos, '\n') orelse break;
                    vm.work += (nl + 1 - pos) / 8;
                    pos = nl + 1;
                    prev = '\n';
                    cur, width = decodeAt(hay, pos);
                }
                if (filtered) {
                    // jump to where a match can start (`skip.zig`)
                    const to = vm.skip.nextStart(hay, pos, &vm.work, &vm.stats) orelse break;
                    if (to != pos) {
                        pos = to;
                        prev = decodeBefore(hay, pos);
                        cur, width = decodeAt(hay, pos);
                    }
                }
                if (use_dfa) switch (vm.dfa.run(p, hay, pos, &vm.work, earliest and nslots == 0)) {
                    .quit => {},
                    .none => {
                        // no match starts here: on to the next start
                        if (vm.work > vm.limit) return error.Limit;
                        if (width == 0) return false;
                        pos += width;
                        prev = cur;
                        cur, width = decodeAt(hay, pos);
                        continue;
                    },
                    .match => |end| {
                        if (vm.work > vm.limit) return error.Limit;
                        if (nslots <= 2) {
                            vm.found = true;
                            if (nslots == 2) vm.matched[0..2].* = .{ pos, end };
                            return true;
                        }
                        // the groups: replayed in the span, or by the VM from here
                        if (p.fast.replay and vm.replay.run(p, hay, pos, end, vm.caps[0..nslots], vm.matched[0..nslots], &vm.work)) {
                            if (vm.work > vm.limit) return error.Limit;
                            vm.found = true;
                            return true;
                        }
                    },
                };
            }
            if (!vm.found and (!filtered or vm.skip.startsAt(hay, pos, &vm.work, &vm.stats))) {
                @memset(vm.caps[0..nslots], none);
                vm.add(runq, p.start, pos, hay.len, prev, cur);
            }
            const next_pos = pos + width;
            const nx, const nwidth = decodeAt(hay, next_pos);
            if (vm.step(runq, nextq, cur, next_pos, hay.len, nx, earliest)) return true;
            if (width == 0) break;
            if (vm.work > vm.limit) return error.Limit;
            pos = next_pos;
            prev = cur;
            cur = nx;
            width = nwidth;
            const t = runq;
            runq = nextq;
            nextq = t;
            nextq.len = 0;
        }
        // a jump that scanned to the end of the text counts too
        if (vm.work > vm.limit) return error.Limit;
        return vm.found;
    }

    /// Follow thread `pc` through every instruction that consumes nothing (splits, jumps,
    /// captures, assertions) and queue the ones that do, in priority order.
    fn add(vm: *Vm, q: *Queue, pc0: u32, pos: usize, len: usize, prev: i32, next: i32) void {
        const insts = vm.p.insts;
        const ns = vm.nslots;
        vm.stack.appendAssumeCapacity(.{ .explore = pc0 });
        while (vm.stack.pop()) |f| {
            var pc = switch (f) {
                .restore => |r| {
                    vm.caps[r.slot] = r.val;
                    continue;
                },
                .explore => |x| x,
            };
            while (!q.contains(pc)) {
                const j = q.insert(pc);
                vm.work += 1;
                const in = insts[pc];
                switch (in.op) {
                    .split => {
                        vm.stack.appendAssumeCapacity(.{ .explore = in.b });
                        pc = in.a;
                    },
                    .jmp => pc = in.a,
                    .save => {
                        if (in.a < ns) {
                            vm.stack.appendAssumeCapacity(.{ .restore = .{ .slot = in.a, .val = vm.caps[in.a] } });
                            vm.caps[in.a] = pos;
                        }
                        pc += 1;
                    },
                    .assert => {
                        if (!holds(@fromBackingInt(@intCast(in.a)), pos, len, prev, next)) break;
                        pc += 1;
                    },
                    .char, .class, .any, .any_not_nl, .match => {
                        if (ns > 0) {
                            @memcpy(q.slots[j * ns ..][0..ns], vm.caps[0..ns]);
                            vm.work += copyCost(ns);
                        }
                        break;
                    },
                }
            }
        }
    }

    /// Advance every thread in `runq` over character `c` (-1 at the end of the text) into
    /// `nextq`. True when `earliest` and a match was reached.
    fn step(vm: *Vm, runq: *Queue, nextq: *Queue, c: i32, next_pos: usize, len: usize, nx: i32, earliest: bool) bool {
        const insts = vm.p.insts;
        const ns = vm.nslots;
        var j: u32 = 0;
        while (j < runq.len) : (j += 1) {
            const pc = runq.dense[j];
            const in = insts[pc];
            const ok = switch (in.op) {
                .match => {
                    vm.found = true;
                    if (earliest) return true;
                    if (ns > 0) {
                        @memcpy(vm.matched[0..ns], runq.slots[j * ns ..][0..ns]);
                        vm.work += copyCost(ns);
                    }
                    // leftmost-first: every thread after this one has lower priority
                    return false;
                },
                .char => c == in.a,
                .class => c >= 0 and vm.p.classes[in.a].has(@intCast(c)),
                .any => c >= 0,
                .any_not_nl => c >= 0 and c != '\n',
                else => false,
            };
            if (!ok) continue;
            vm.work += 1;
            if (ns > 0) {
                @memcpy(vm.caps[0..ns], runq.slots[j * ns ..][0..ns]);
                vm.work += copyCost(ns);
            }
            vm.add(nextq, pc + 1, next_pos, len, c, nx);
        }
        return false;
    }
};

/// The work a copy of `ns` capture slots costs: one unit per 32 slots. Measured (ReleaseSafe,
/// x86-64): an instruction visit takes about 5 ns and a copy of 66 slots (32 groups) about
/// 8 ns, so `work` tracks time for patterns with many groups too; spans (2 slots) cost nothing
/// extra.
inline fn copyCost(ns: usize) u64 {
    return ns >> 5;
}

fn isWord(c: i32) bool {
    return switch (c) {
        '0'...'9', 'A'...'Z', 'a'...'z', '_' => true,
        else => false,
    };
}

fn holds(a: prog.Assert, pos: usize, len: usize, prev: i32, next: i32) bool {
    return switch (a) {
        .text_start => pos == 0,
        .text_end => pos == len,
        .line_start => pos == 0 or prev == '\n',
        .line_end => pos == len or next == '\n',
        .word => isWord(prev) != isWord(next),
        .not_word => isWord(prev) == isWord(next),
    };
}

/// The code point at `pos` and its width; (-1, 0) at the end.
pub fn decodeAt(hay: []const u8, pos: usize) struct { i32, usize } {
    if (pos >= hay.len) return .{ -1, 0 };
    const b = hay[pos];
    if (b < 0x80) return .{ b, 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ 0xFFFD, 1 };
    if (pos + n > hay.len) return .{ 0xFFFD, 1 };
    const cp = std.unicode.utf8Decode(hay[pos .. pos + n]) catch return .{ 0xFFFD, 1 };
    return .{ cp, n };
}

/// The code point that ends at `pos` (`pos` > 0).
pub fn decodeBefore(hay: []const u8, pos: usize) i32 {
    var i = pos - 1;
    while (i > 0 and pos - i < 4 and hay[i] & 0xC0 == 0x80) i -= 1;
    const c, const w = decodeAt(hay, i);
    return if (i + w == pos) c else 0xFFFD;
}

test "decode at and before" {
    const s = "aé😀";
    try std.testing.expectEqual(@as(i32, 'a'), decodeAt(s, 0)[0]);
    try std.testing.expectEqual(@as(i32, 0xE9), decodeAt(s, 1)[0]);
    try std.testing.expectEqual(@as(usize, 4), decodeAt(s, 3)[1]);
    try std.testing.expectEqual(@as(i32, -1), decodeAt(s, 7)[0]);
    try std.testing.expectEqual(@as(i32, 0x1F600), decodeBefore(s, 7));
    try std.testing.expectEqual(@as(i32, 0xE9), decodeBefore(s, 3));
    try std.testing.expectEqual(@as(i32, 'a'), decodeBefore(s, 1));
    // a bad byte is U+FFFD, one byte wide, both ways
    try std.testing.expectEqual(@as(i32, 0xFFFD), decodeAt("\xff", 0)[0]);
    try std.testing.expectEqual(@as(i32, 0xFFFD), decodeBefore("a\x80", 2));
}

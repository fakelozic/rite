//! A small lazy DFA that answers one question for the Pike VM (`pike.zig`): does a match start
//! at this candidate (`filter.zig` `first`), and where does the leftmost-first one end?
//!
//! - A state is the ordered list of the VM's threads (instruction numbers, no capture slots)
//!   after following every instruction that consumes nothing, as the VM keeps them at one
//!   position: the first thread to reach an instruction wins it. A `match` cuts the threads
//!   after it, as in the VM, so the state keeps those before it and an `accept` mark; the last
//!   accept seen before the list dies is the match end. No new threads start: the search is
//!   anchored at the candidate, and candidates are tried in order, so the first one with a match
//!   is the leftmost.
//! - Bytes, not code points: only ASCII is read. A byte from 0x80 up stops the DFA (`.quit`)
//!   and the VM takes over at that candidate. Bytes that every instruction treats alike share a
//!   class (`analyze`), so a state's row has one entry per class.
//! - Assertions: only `\A` and `(?m)^`, and only where no character has been read yet (decided
//!   by the text before the candidate: three start states). Any other pattern isn't eligible.
//! - Memory: one block of about 56 KiB (`Mem`), allocated on first use and kept for the
//!   program; at most 256 states. When it is full, or a call has read more than four times its
//!   text (dense candidates whose runs overlap, `a[^\n]*b` on "aaaa..."), the DFA stops for the
//!   rest of the call and the VM goes on from the candidate: linear either way.

const std = @import("std");
const prog = @import("prog.zig");

const Allocator = std.mem.Allocator;
const Program = prog.Program;

/// Programs over this many instructions don't use the DFA.
pub const max_insts = 512;
pub const max_states = 256;
const trans_cap = 16 * 1024;
const pool_cap = 8 * 1024;
const table_cap = 1024;

/// What `analyze` found: each ASCII byte's class.
pub const Info = struct {
    class: [128]u8,
    nclass: u32,
};

/// Does instruction `in` take ASCII byte `b`?
pub fn consumes(p: *const Program, in: prog.Inst, b: u8) bool {
    return switch (in.op) {
        .char => in.a == b,
        .class => p.classes[in.a].has(b),
        .any => true,
        .any_not_nl => b != '\n',
        else => false,
    };
}

fn isConsuming(op: prog.Op) bool {
    return switch (op) {
        .char, .class, .any, .any_not_nl => true,
        else => false,
    };
}

/// Can `p` use the DFA? Its byte classes when it can.
pub fn analyze(p: *const Program, tmp: Allocator) Allocator.Error!?Info {
    const insts = p.insts;
    if (insts.len > max_insts) return null;
    for (insts) |in| if (in.op == .assert) {
        const a: prog.Assert = @fromBackingInt(@intCast(in.a));
        if (a != .text_start and a != .line_start) return null;
    };
    // no assertion may be reachable after a character was read
    const seen = try tmp.alloc(bool, insts.len);
    @memset(seen, false);
    var stack: std.ArrayList(u32) = .empty;
    for (insts, 0..) |in, pc| if (isConsuming(in.op)) try stack.append(tmp, @intCast(pc + 1));
    while (stack.pop()) |pc| {
        if (seen[pc]) continue;
        seen[pc] = true;
        const in = insts[pc];
        switch (in.op) {
            .assert => return null,
            .split => {
                try stack.append(tmp, in.a);
                try stack.append(tmp, in.b);
            },
            .jmp => try stack.append(tmp, in.a),
            .save => try stack.append(tmp, pc + 1),
            else => {},
        }
    }
    // classes: split the bytes by every consuming instruction
    var info: Info = .{ .class = @splat(0), .nclass = 1 };
    for (insts) |in| {
        if (!isConsuming(in.op)) continue;
        var remap: [256]u8 = @splat(0xFF);
        var n: u32 = 0;
        for (0..128) |b| {
            const key = @as(usize, info.class[b]) * 2 + @intFromBool(consumes(p, in, @intCast(b)));
            if (remap[key] == 0xFF) {
                remap[key] = @intCast(n);
                n += 1;
            }
            info.class[b] = remap[key];
        }
        info.nclass = n;
    }
    return info;
}

pub const Result = union(enum) {
    /// no match starts here
    none,
    /// the leftmost-first match from here ends at this byte
    match: usize,
    /// the DFA can't answer: the VM must
    quit,
};

const State = struct { off: u16, len: u16, accept: bool };

const unknown: u16 = 0xFFFF;

const Mem = struct {
    /// `nclass` entries per state: the next state, or `unknown`
    trans: [trans_cap]u16,
    /// each state's instruction list
    pool: [pool_cap]u16,
    states: [max_states]State,
    /// open addressing: state index + 1, 0 is empty
    table: [table_cap]u16,
    /// the start state of each context (text start, after `\n`, other), or `unknown`
    start: [3]u16,
    // scratch for building a state
    seen: [max_insts]u16,
    gen: u16,
    stack: [max_insts]u16,
    list: [max_insts]u16,
    nstates: u32,
    npool: u32,
};

pub const Dfa = struct {
    gpa: Allocator,
    mem: ?*Mem = null,
    /// the program the states belong to (`Program.id`: an address can be reused)
    id: u64 = 0,
    /// at most this many states (tests make it small to force the fallback)
    cap: u32 = max_states,
    /// bytes read in this call, and how many it may read before giving up for the call
    steps: u64 = 0,
    allow: u64 = 0,
    stopped: bool = false,
    stats: Stats = .{},

    pub const Stats = struct {
        runs: u64 = 0,
        matches: u64 = 0,
        quits: u64 = 0,
        states: u64 = 0,
        full: u64 = 0,
    };

    /// A new call over `len` bytes: it may read about four times the text.
    pub fn startCall(d: *Dfa, len: usize) void {
        d.steps = 0;
        d.allow = 4 *| @as(u64, len) +| 4096;
        d.stopped = false;
    }

    pub fn deinit(d: *Dfa) void {
        if (d.mem) |m| d.gpa.destroy(m);
        d.mem = null;
        d.id = 0;
    }

    pub fn bytes(d: *const Dfa) usize {
        return if (d.mem != null) @sizeOf(Mem) else 0;
    }

    fn ready(d: *Dfa, p: *const Program) ?*Mem {
        const m = d.mem orelse blk: {
            const m = d.gpa.create(Mem) catch return null;
            d.mem = m;
            d.id = 0;
            break :blk m;
        };
        if (d.id != p.id) {
            clear(m);
            d.id = p.id;
        }
        return m;
    }

    fn clear(m: *Mem) void {
        @memset(&m.table, 0);
        m.start = @splat(unknown);
        m.nstates = 0;
        m.npool = 0;
        @memset(&m.seen, 0);
        m.gen = 0;
    }

    /// The leftmost-first match that starts at `at` (a character boundary), if the DFA can say.
    /// With `earliest` ("is there one", no groups): the first accepting state ends the run, and
    /// its end is only where a match was seen, not where the leftmost-first one ends.
    pub fn run(d: *Dfa, p: *const Program, hay: []const u8, at: usize, work: *u64, earliest: bool) Result {
        if (d.stopped) return .quit;
        const info = &p.dfa.?;
        const m = d.ready(p) orelse return d.stop();
        d.stats.runs += 1;
        const ctx: u2 = if (at == 0) 0 else if (hay[at - 1] == '\n') 1 else 2;
        var s: u32 = m.start[ctx];
        if (s == unknown) {
            s = d.build(m, p, null, 0, ctx) orelse return d.stop();
            m.start[ctx] = @intCast(s);
        }
        // never read past what the call may still read
        const room = d.allow -| d.steps;
        const stop_at = if (room < hay.len - at) at + room else hay.len;
        var end: ?usize = null;
        var i = at;
        const result: Result = while (true) {
            const st = m.states[s];
            if (st.accept) {
                if (earliest) break .{ .match = i };
                end = i;
            }
            if (st.len == 0 or i == hay.len) break if (end) |e| .{ .match = e } else .none;
            if (i == stop_at) break d.stop();
            const b = hay[i];
            if (b >= 0x80) {
                d.stats.quits += 1;
                break .quit;
            }
            const cls = info.class[b];
            const t = m.trans[s * info.nclass + cls];
            s = if (t != unknown) t else blk: {
                const n = d.build(m, p, s, b, 2) orelse break d.stop();
                m.trans[s * info.nclass + cls] = @intCast(n);
                break :blk n;
            };
            i += 1;
        };
        d.steps += i - at;
        work.* += (i - at) / 2 + 1;
        if (result == .match) d.stats.matches += 1;
        return result;
    }

    fn stop(d: *Dfa) Result {
        d.stopped = true;
        d.stats.quits += 1;
        return .quit;
    }

    /// The state after state `from` reads byte `b`, or the start state of context `ctx` when
    /// `from` is null; null when the memory is full.
    fn build(d: *Dfa, m: *Mem, p: *const Program, from: ?u32, b: u8, ctx: u2) ?u32 {
        m.gen +%= 1;
        if (m.gen == 0) {
            @memset(&m.seen, 0);
            m.gen = 1;
        }
        var n: u32 = 0;
        var accept = false;
        if (from) |f| {
            const st = m.states[f];
            for (m.pool[st.off..][0..st.len]) |pc| {
                if (!consumes(p, p.insts[pc], b)) continue;
                if (closure(m, p, pc + 1, ctx, &n)) {
                    accept = true;
                    break;
                }
            }
        } else accept = closure(m, p, p.start, ctx, &n);
        const list = m.list[0..n];
        // the same state again?
        var h: u32 = @intFromBool(accept);
        for (list) |pc| h = (h ^ pc) *% 0x9E3779B1;
        var slot = (h >> 16) & (table_cap - 1);
        while (m.table[slot] != 0) : (slot = (slot + 1) & (table_cap - 1)) {
            const id = m.table[slot] - 1;
            const st = m.states[id];
            if (st.accept == accept and std.mem.eql(u16, m.pool[st.off..][0..st.len], list)) return id;
        }
        const nclass = p.dfa.?.nclass;
        const cap = @min(d.cap, trans_cap / nclass);
        if (m.nstates >= cap or m.npool + n > pool_cap or m.nstates >= table_cap / 2) {
            d.stats.full += 1;
            return null;
        }
        const id = m.nstates;
        m.nstates += 1;
        @memcpy(m.pool[m.npool..][0..n], list);
        m.states[id] = .{ .off = @intCast(m.npool), .len = @intCast(n), .accept = accept };
        m.npool += n;
        @memset(m.trans[id * nclass ..][0..nclass], unknown);
        m.table[slot] = @intCast(id + 1);
        d.stats.states += 1;
        return id;
    }
};

/// Add the threads `pc` leads to, in priority order, to `m.list[n..]` (each instruction once per
/// state); true when a `match` is reached, which ends the list.
fn closure(m: *Mem, p: *const Program, pc0: u32, ctx: u2, n: *u32) bool {
    var sp: usize = 0;
    m.stack[sp] = @intCast(pc0);
    sp += 1;
    while (sp > 0) {
        sp -= 1;
        var pc: u32 = m.stack[sp];
        while (m.seen[pc] != m.gen) {
            m.seen[pc] = m.gen;
            const in = p.insts[pc];
            switch (in.op) {
                .split => {
                    m.stack[sp] = @intCast(in.b);
                    sp += 1;
                    pc = in.a;
                },
                .jmp => pc = in.a,
                .save => pc += 1,
                .assert => {
                    const a: prog.Assert = @fromBackingInt(@intCast(in.a));
                    const ok = switch (a) {
                        .text_start => ctx == 0,
                        .line_start => ctx <= 1,
                        else => unreachable, // `analyze` refuses the others
                    };
                    if (!ok) break;
                    pc += 1;
                },
                .match => return true,
                .char, .class, .any, .any_not_nl => {
                    m.list[n.*] = @intCast(pc);
                    n.* += 1;
                    break;
                },
            }
        }
    }
    return false;
}

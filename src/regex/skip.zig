//! The prefilters (`filter.zig`) inside the Pike VM's searches: where a match can start, and how
//! far a search with no thread running can jump. What a scan found ("the next place at or after
//! x is v") stays true for any later question at or after x, so it is kept across the searches of
//! one call (a walk asks at ever later places): a call scans its text about once per filter,
//! linear. `Regex.start` forgets it all, and so does a search over another text or program.
//! Every answer keeps every place a match can start (the filters only rule out text no match can
//! have), so the VM's result is the plain VM's.

const std = @import("std");
const prog = @import("prog.zig");
const scan = @import("scan.zig");

const none = std.math.maxInt(usize);

/// How often each fast path did something, for tests: a fast path that never runs can't be
/// checked against the plain VM.
pub const Stats = struct {
    /// jumps to the next place `first` matches
    first_jumps: u64 = 0,
    /// positions where `first` kept a thread from starting
    first_skips: u64 = 0,
    /// searches ended because `req` was gone
    req_gone: u64 = 0,
    /// jumps to the line of `req`
    req_jumps: u64 = 0,
    /// matches found by `exact`
    exact_hits: u64 = 0,
    /// matches the DFA found (`dfa.zig`), and states it had no room for
    dfa_matches: u64 = 0,
    dfa_full: u64 = 0,
    /// groups replayed without the VM (`replay.zig`), and ones left to it
    replay_done: u64 = 0,
    replay_declined: u64 = 0,
};

pub const Skip = struct {
    first: ?*const scan.Lit = null,
    req: ?*const scan.Lit = null,
    req_off: u32 = 0,
    req_line: bool = false,
    /// the text and program the scans were on
    hay: []const u8 = "",
    p: ?*const prog.Program = null,
    fast: prog.Program.Fast = .none,
    /// the next place `first` matches at or after `cand_from` (`none`: no more)
    cand: usize = 0,
    cand_from: usize = none,
    /// the next place `req` matches at or after `req_from`, and the start of its line (at least
    /// `req_from - req_off`; `req_line` only)
    req_at: usize = 0,
    req_from: usize = none,
    line_at: usize = 0,

    /// Ready for a search over `hay` with `p`: what earlier searches of this call found is kept.
    pub fn prepare(s: *Skip, p: *const prog.Program, hay: []const u8) void {
        if (s.p == p and std.meta.eql(s.fast, p.fast) and s.hay.ptr == hay.ptr and s.hay.len == hay.len) return;
        s.* = .{
            .first = p.useFirst(),
            .req = p.useReq(),
            .req_off = p.filters.req_off,
            .req_line = p.filters.req_line,
            .hay = hay,
            .p = p,
            .fast = p.fast,
        };
    }

    pub fn active(s: *const Skip) bool {
        return s.first != null or s.req != null;
    }

    /// Can a match start at `pos`?
    pub fn startsAt(s: *Skip, hay: []const u8, pos: usize, work: *u64, st: *Stats) bool {
        const f = s.first orelse return true;
        s.findCand(f, hay, pos, work);
        if (s.cand == pos) return true;
        st.first_skips += 1;
        return false;
    }

    /// `cand`: the next place `first` matches at or after `pos`.
    fn findCand(s: *Skip, f: *const scan.Lit, hay: []const u8, pos: usize, work: *u64) void {
        if (pos >= s.cand_from and pos <= s.cand) return;
        s.cand = f.next(hay, pos, work) orelse none;
        s.cand_from = pos;
    }

    /// The first position at or after `pos` where a match can start, or null when none can.
    pub fn nextStart(s: *Skip, hay: []const u8, pos0: usize, work: *u64, st: *Stats) ?usize {
        var pos = pos0;
        while (true) {
            const before = pos;
            if (s.req) |r| {
                const q = pos +| s.req_off;
                if (q < s.req_from or s.req_at < q) {
                    const at = r.next(hay, q, work);
                    s.req_from = q;
                    s.req_at = at orelse none;
                    if (at) |h| {
                        // a match holding the run at `h` (or later) starts on its line
                        s.line_at = pos;
                        if (s.req_line) {
                            if (std.mem.lastIndexOfScalar(u8, hay[pos..h], '\n')) |nl| s.line_at = pos + nl + 1;
                            work.* += (h - pos) >> 4;
                        }
                    }
                }
                if (s.req_at == none) {
                    st.req_gone += 1;
                    return null;
                }
                if (s.line_at > pos) {
                    st.req_jumps += 1;
                    pos = s.line_at;
                }
            }
            if (s.first) |f| {
                s.findCand(f, hay, pos, work);
                if (s.cand == none) return null;
                if (s.cand > pos) {
                    st.first_jumps += 1;
                    pos = s.cand;
                }
            }
            if (pos == before) return pos;
        }
    }
};

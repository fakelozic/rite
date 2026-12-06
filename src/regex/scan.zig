//! Fast search for a class string: a fixed-width run of bytes where each place takes a set of
//! bytes (`Mask`), e.g. `ERROR`, `(?i)warn` ({w,W} {a,A} {r,R} {n,N}) or `\d{4}-\d{2}`. The
//! prefilters (`filter.zig`) describe every match's first bytes, or a run every match holds, as
//! one of these.
//!
//! `Lit.next` looks at two places of the run at once over a whole vector of starts (`@Vector`,
//! 16 bytes on SSE2, 32 with AVX2): the two places whose bytes are rarest by a fixed guess of
//! byte frequencies (`freq`), each a set of at most 4 bytes or a range of at most 10. A start
//! whose two places both match is checked byte by byte; the first that passes is the answer.
//! Like the generic SIMD substring search (first and last byte), but with rare places instead
//! of the ends, so a common first byte (`level=...`) doesn't make every position a candidate.
//! A probe of one byte or of a letter's two cases is one compare and gets its own loop, which
//! reads two vectors a round (measured on the log corpus of research/regex-speed: 0.85 -> 0.66 ms
//! for `ERROR`, 0.92 -> 0.76 ms for `(?i)warn`, for about 4 KB of code).
//! Work: one unit per 16 bytes scanned and one per candidate checked, so the caller's budget
//! sees dense false candidates too.

const std = @import("std");

/// A set of bytes.
pub const Mask = [4]u64;

pub fn has(m: *const Mask, b: u8) bool {
    return (m[b >> 6] >> @intCast(b & 63)) & 1 != 0;
}

pub fn add(m: *Mask, b: u8) void {
    m[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
}

pub fn count(m: *const Mask) u32 {
    var n: u32 = 0;
    for (m) |w| n += @popCount(w);
    return n;
}

/// A place in the run to test a vector of starts with: its bytes as a set (`n` 1..4) or, with
/// `n == 0`, the range `lo ... lo + span`.
pub const Probe = struct {
    off: u32 = 0,
    bytes: [4]u8 = .{ 0, 0, 0, 0 },
    n: u8 = 0,
    lo: u8 = 0,
    span: u8 = 0,
    /// `simplify` found two bytes that differ only in bit 5 and stored them as `{high, 0x20}`
    fold: bool = false,

    /// One byte, or two that differ only in bit 5 (a letter in both cases, or `@` and `` ` ``):
    /// `simplify` has made `bytes[0]` the byte to compare with after OR-ing in `bytes[1]` (0 or
    /// 0x20). Asked of the flag, never of the bytes: a plain pair `{c, ' '}` with c < 0x20 is
    /// stored as `{c, 0x20}` too, and `(v | 0x20) == c` never holds.
    fn simple(p: Probe) bool {
        return p.n == 1 or p.fold;
    }

    fn simplify(p: *Probe) void {
        if (p.n == 1) {
            p.bytes[1] = 0;
        } else if (p.n == 2 and p.bytes[0] & 0x20 == 0 and p.bytes[1] == p.bytes[0] | 0x20) {
            // `(v | 0x20) == high` holds for exactly these two bytes
            p.bytes = .{ p.bytes[1], 0x20, 0, 0 };
            p.fold = true;
        }
    }
};

pub const Lit = struct {
    masks: []const Mask,
    probes: [2]Probe,
    /// 1 or 2
    np: u8,

    /// Does the run match at `p`?
    pub fn at(l: *const Lit, hay: []const u8, p: usize) bool {
        if (p > hay.len or hay.len - p < l.masks.len) return false;
        for (l.masks, hay[p..][0..l.masks.len]) |*m, b| if (!has(m, b)) return false;
        return true;
    }

    /// The first start at or after `from` where the run matches, or null.
    pub fn next(l: *const Lit, hay: []const u8, from: usize, work: *u64) ?usize {
        // a probe of one byte, or of both cases of a letter, is one compare: give it its own
        // loop (most probes are)
        const one0 = l.probes[0].simple();
        const one1 = l.probes[1].simple();
        if (l.np == 1) return if (one0) l.nextN(1, true, true, hay, from, work) else l.nextN(1, false, false, hay, from, work);
        // `build` puts a simple probe first
        if (one1) return l.nextN(2, true, true, hay, from, work);
        if (one0) return l.nextN(2, true, false, hay, from, work);
        return l.nextN(2, false, false, hay, from, work);
    }

    /// The first start in `bits` (bit k: start `base + k`) where the run matches; past `last`
    /// (no start can follow) `last + 1`; null when none does.
    inline fn check(l: *const Lit, hay: []const u8, base: usize, bits0: anytype, last: usize, work: *u64) ?usize {
        var bits = bits0;
        while (bits != 0) : (bits &= bits - 1) {
            const c = base + @ctz(bits);
            if (c > last) return last + 1;
            work.* += 1;
            if (l.at(hay, c)) return c;
        }
        return null;
    }

    fn nextN(l: *const Lit, comptime np: u8, comptime one0: bool, comptime one1: bool, hay: []const u8, from: usize, work: *u64) ?usize {
        const len = l.masks.len;
        if (from > hay.len or hay.len - from < len) {
            work.* += (hay.len -| from) >> 4;
            return null;
        }
        const last = hay.len - len;
        const p0 = l.probes[0];
        const p1 = l.probes[np - 1];
        const omax = @max(p0.off, p1.off);
        var i = from;
        defer work.* += (i - from) >> 4;
        // two vectors a round: most rounds find nothing
        while (i + omax + 2 * V <= hay.len) : (i += 2 * V) {
            var a = lanes(one0, p0, hay[i + p0.off ..][0..V].*);
            var b = lanes(one0, p0, hay[i + V + p0.off ..][0..V].*);
            if (np == 2) {
                a &= lanes(one1, p1, hay[i + p1.off ..][0..V].*);
                b &= lanes(one1, p1, hay[i + V + p1.off ..][0..V].*);
            }
            if (!@reduce(.Or, a | b)) continue;
            const wide: @Int(.unsigned, 2 * V) = @as(@Int(.unsigned, 2 * V), @as(Bits, @bitCast(b))) << V | @as(Bits, @bitCast(a));
            if (l.check(hay, i, wide, last, work)) |c| {
                i = @min(c, last + 1);
                return if (c <= last) c else null;
            }
        }
        while (i + omax + V <= hay.len) : (i += V) {
            var hit = lanes(one0, p0, hay[i + p0.off ..][0..V].*);
            if (np == 2) hit &= lanes(one1, p1, hay[i + p1.off ..][0..V].*);
            if (l.check(hay, i, @as(Bits, @bitCast(hit)), last, work)) |c| {
                i = @min(c, last + 1);
                return if (c <= last) c else null;
            }
        }
        while (i <= last) : (i += 1) {
            if (l.at(hay, i)) return i;
        }
        return null;
    }
};

const V = std.simd.suggestVectorLength(u8) orelse 16;
const Vec = @Vector(V, u8);
const Bits = @Int(.unsigned, V);

/// Which of the `V` bytes in `v` the probe takes.
inline fn lanes(comptime one: bool, p: Probe, v: Vec) @Vector(V, bool) {
    // `simple`: OR-ing 0x20 makes both cases of a letter its small letter
    if (one) return (v | @as(Vec, @splat(p.bytes[1]))) == @as(Vec, @splat(p.bytes[0]));
    if (p.n == 0) return (v -% @as(Vec, @splat(p.lo))) <= @as(Vec, @splat(p.span));
    var hit = v == @as(Vec, @splat(p.bytes[0]));
    for (1..4) |k| {
        if (k < p.n) hit |= v == @as(Vec, @splat(p.bytes[k]));
    }
    return hit;
}

/// A guess of how common a byte is in text (higher is more common). Only the order matters: it
/// picks the places to probe.
pub fn freq(b: u8) u32 {
    if (std.mem.indexOfScalar(u8, "etaoinsrhl", b) != null) return 200;
    if (std.mem.indexOfScalar(u8, "\n\t.,-_=/:\"'()", b) != null) return 110;
    if (b == ' ') return 255;
    if (std.ascii.isLower(b)) return 150;
    if (std.ascii.isDigit(b)) return 130;
    if (std.ascii.isUpper(b)) return 60;
    if (b >= 0x21 and b <= 0x7e) return 50;
    if (b >= 0x80) return 40;
    return 10;
}

/// The probe for `m` and its cost (the sum of its bytes' `freq`), or null when the set is too
/// big to test cheaply.
fn probeFor(m: *const Mask, off: u32) ?struct { Probe, u32 } {
    const n = count(m);
    if (n == 0) return null;
    var p: Probe = .{ .off = off };
    var cost: u32 = 0;
    var lo: u32 = 256;
    var hi: u32 = 0;
    for (0..256) |bi| if (has(m, @intCast(bi))) {
        const b: u32 = @intCast(bi);
        cost += freq(@intCast(b));
        if (n <= 4) {
            p.bytes[p.n] = @intCast(b);
            p.n += 1;
        }
        lo = @min(lo, b);
        hi = b;
    };
    if (n <= 4) {
        p.simplify();
        return .{ p, cost };
    }
    // a range: every byte between lo and hi is in the set
    if (hi - lo + 1 != n or n > 10) return null;
    p.lo = @intCast(lo);
    p.span = @intCast(hi - lo);
    return .{ p, cost };
}

/// A `Lit` for `masks` (not copied), with its two best probes: the cheapest place, then the
/// cheapest other one; a tie goes to the later place (the start of a match is often common
/// text: a date, a key name). Null when no place can be probed.
pub fn build(masks: []const Mask) ?Lit {
    var best: [2]?struct { Probe, u32 } = .{ null, null };
    for (masks, 0..) |*m, i| {
        const c = probeFor(m, @intCast(i)) orelse continue;
        if (best[0] == null or c[1] <= best[0].?[1]) {
            best[1] = best[0];
            best[0] = c;
        } else if (best[1] == null or c[1] <= best[1].?[1]) best[1] = c;
    }
    const first = best[0] orelse return null;
    const second = best[1] orelse return .{ .masks = masks, .probes = .{ first[0], first[0] }, .np = 1 };
    // the scan's loops expect a simple probe first (`next`); the order is otherwise free
    if (second[0].simple() and !first[0].simple()) return .{ .masks = masks, .probes = .{ second[0], first[0] }, .np = 2 };
    return .{ .masks = masks, .probes = .{ first[0], second[0] }, .np = 2 };
}

fn maskOf(set: []const u8) Mask {
    var m: Mask = .{ 0, 0, 0, 0 };
    for (set) |b| add(&m, b);
    return m;
}

test "next finds every start, at every alignment and in the tail" {
    const masks = [_]Mask{ maskOf("Ee"), maskOf("R"), maskOf("R"), maskOf("O"), maskOf("R") };
    const l = build(&masks).?;
    try std.testing.expectEqual(@as(u8, 2), l.np);
    var buf: [200]u8 = undefined;
    for (0..buf.len - 5) |at| {
        @memset(&buf, 'R');
        @memcpy(buf[at..][0..5], "eRROR");
        buf[0] = 'x';
        var work: u64 = 0;
        // `RRROR`-like decoys before it never match: only `[Ee]RROR` does
        const want: ?usize = if (at == 0) null else at;
        try std.testing.expectEqual(want, l.next(&buf, 0, &work));
        try std.testing.expectEqual(want, l.next(&buf, if (at == 0) 0 else at, &work));
        try std.testing.expectEqual(@as(?usize, null), l.next(&buf, at + 1, &work));
    }
}

test "probes: a range, a set, none" {
    const digits = [_]Mask{ maskOf("0123456789"), maskOf("-") };
    const l = build(&digits).?;
    try std.testing.expectEqual(@as(u32, 1), l.probes[0].off); // `-` is rarer than a digit
    try std.testing.expectEqual(@as(u8, 0), l.probes[1].n); // the digits are a range
    try std.testing.expectEqual(@as(u8, 9), l.probes[1].span);
    var work: u64 = 0;
    try std.testing.expectEqual(@as(?usize, 6), l.next("a-b-c-1-", 0, &work));
    try std.testing.expectEqual(@as(?usize, null), l.next("1", 0, &work));
    const wide = [_]Mask{maskOf("abcdefghijklmnopqrstuvwxyz")};
    try std.testing.expect(build(&wide) == null);
}

test "a pair that differs in bit 5 is one compare, any other pair two" {
    const masks = [_]Mask{ maskOf("@`"), maskOf("Qq"), maskOf("!A") };
    const l = build(&masks).?;
    var simple: u32 = 0;
    for (l.probes) |p| simple += @intFromBool(p.simple());
    try std.testing.expect(simple >= 1);
    var buf: [100]u8 = undefined;
    for (0..buf.len - 3) |at| {
        @memset(&buf, 'p'); // 'p' | 0x20 is 'p': no false match through the OR
        for ([_][]const u8{ "@QA", "`q!", "@q!", "`QA" }) |needle| {
            @memcpy(buf[at..][0..3], needle);
            var work: u64 = 0;
            try std.testing.expectEqual(@as(?usize, at), l.next(&buf, 0, &work));
        }
        @memcpy(buf[at..][0..3], "PQA"); // 'P' (0x50) is not '@' (0x40)
        var work: u64 = 0;
        try std.testing.expectEqual(@as(?usize, null), l.next(&buf, 0, &work));
    }
}

test "any pair of bytes: the scan takes exactly its two bytes, a folded pair or not" {
    // every byte once, where the vector loops read it; then a filler in neither pair, so the
    // scalar tail can't answer for them
    var text: [256 + 64]u8 = undefined;
    for (0..256) |b| text[b] = @intCast(b);
    for (0..256) |a| {
        for (a + 1..256) |b| {
            const fill: u8 = for (0..256) |c| {
                if (c != a and c != b) break @intCast(c);
            } else unreachable;
            @memset(text[256..], fill);
            const masks = [_]Mask{maskOf(&.{ @intCast(a), @intCast(b) })};
            const l = build(&masks).?;
            errdefer std.debug.print("pair {x} {x}\n", .{ a, b });
            try std.testing.expectEqual(b == a | 0x20 and a & 0x20 == 0, l.probes[0].fold);
            var work: u64 = 0;
            try std.testing.expectEqual(@as(?usize, a), l.next(&text, 0, &work));
            try std.testing.expectEqual(@as(?usize, b), l.next(&text, a + 1, &work));
            try std.testing.expectEqual(@as(?usize, null), l.next(&text, b + 1, &work));
        }
    }
}

test "a space and a control byte on long texts: early, in the middle, at the end" {
    // `[ \t]`, `[[:blank:]]`, `[ \n]`: the pair sorts to `{c, 0x20}` but is not a folded one
    for ([_][]const u8{ " \t", "\n ", " \r", " \x01", "\x1f ", " \x00" }) |set| {
        const one = [_]Mask{maskOf(set)};
        const run = [_]Mask{ maskOf("x"), maskOf(set), maskOf("y") };
        const l1 = build(&one).?;
        const l3 = build(&run).?;
        for ([_]usize{ 65, 100, 200, 333 }) |len| {
            for ([_]usize{ 0, 1, len / 2, len - 40, len - 33, len - 2 }) |at| {
                for (set) |needle| {
                    var buf: [333]u8 = undefined;
                    const text = buf[0..len];
                    @memset(text, 'x');
                    text[at] = needle;
                    var work: u64 = 0;
                    errdefer std.debug.print("set {any}, len {d}, at {d}\n", .{ set, len, at });
                    try std.testing.expectEqual(@as(?usize, at), l1.next(text, 0, &work));
                    // `x[ \t]y`: the only `y` follows the needle
                    text[at + 1] = 'y';
                    const want: ?usize = if (at == 0) null else at - 1;
                    try std.testing.expectEqual(want, l3.next(text, 0, &work));
                }
            }
        }
    }
}

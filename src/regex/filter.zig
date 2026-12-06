//! The prefilters, read off the parsed tree at compile time (`compile.zig`). Each describes text
//! that every match must have, as a class string (`scan.zig`), so a search can jump over text
//! where no match can start; the Pike VM (`pike.zig`) still decides every match.
//!   - `first`: every match's first bytes. Built from the places at a fixed byte offset from
//!     the start: literals, ASCII classes, fixed repeats, alternatives merged place by place
//!     (`WARN|ERROR` -> `[WE][AR]R[NO]`). The VM starts a thread only where it matches, and
//!     with no thread running jumps to the next place it matches.
//!   - `exact`: the pattern is exactly that class string, or an alternation of class strings
//!     (`ERROR`, `(?i)warn`, `\d{4}-\d{2}`, `WARN|ERROR|TIMEOUT`), with no groups or
//!     assertions: a match is the first start where one matches, trying the alternatives in
//!     order (leftmost-first), with no VM at all.
//!   - `req`: a run every match holds after a part whose width varies a lot (`expired` in
//!     `request_id=\w+[^\n]*expired`). No run left in the text: no match. When nothing before
//!     the run can take a `\n`, a match starts on the line of the run's next occurrence.
//! A byte that isn't UTF-8 reads as U+FFFD, one byte wide, so only ASCII classes and code points
//! other than U+FFFD have a fixed width; a class with code points above ASCII gives its first
//! byte (any byte from 0x80) and ends the string there.

const std = @import("std");
const syn = @import("syntax.zig");
const prog = @import("prog.zig");
const scan = @import("scan.zig");

const Allocator = std.mem.Allocator;
const Mask = scan.Mask;
const inf = std.math.maxInt(u32);

/// The longest class string kept, in bytes.
pub const max_len = 64;
/// The most alternatives `exact` takes, and their places together.
pub const max_alts = 8;
pub const max_places = 128;
/// `req` only when the part before it varies by more bytes than this
pub const req_slack = 32;

pub const Filters = struct {
    first: ?scan.Lit = null,
    exact: []const scan.Lit = &.{},
    req: ?scan.Lit = null,
    /// bytes every match has before `req` starts
    req_off: u32 = 0,
    /// nothing before `req` can take a `\n`
    req_line: bool = false,
};

/// What a node matches, as far as the filters need.
const Info = struct {
    /// the bytes at offsets 0.. of every text it matches
    cs: []const Mask = &.{},
    minw: u32 = 0,
    maxw: u32 = 0,
    /// a fixed width, all of it in `cs`: a node after it starts at a known offset
    full: bool = true,
    /// it matches exactly the texts `cs` does (implies `full`)
    exact: bool = true,
    /// it can take a `\n`
    nl: bool = false,
};

const Analyzer = struct {
    t: *const syn.Tree,
    a: Allocator,

    fn info(z: *Analyzer, n: u32) Allocator.Error!Info {
        switch (z.t.nodes[n].kind) {
            .empty => return .{},
            .assert => return .{ .exact = false },
            .char => |cp| {
                if (cp == 0xFFFD) return .{ .cs = try z.one(high()), .minw = 1, .maxw = 3, .full = false, .exact = false };
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                const cs = try z.a.alloc(Mask, len);
                for (cs, buf[0..len]) |*m, b| m.* = single(b);
                return .{ .cs = cs, .minw = len, .maxw = len, .nl = cp == '\n' };
            },
            .class => |k| {
                var m: Mask = .{ 0, 0, 0, 0 };
                var wide = false;
                for (z.t.classes[k]) |r| {
                    var c: u32 = r.lo;
                    while (c <= r.hi and c < 128) : (c += 1) scan.add(&m, @intCast(c));
                    if (r.hi >= 128) wide = true;
                }
                const nl = scan.has(&m, '\n');
                if (!wide) return .{ .cs = try z.one(m), .minw = 1, .maxw = 1, .nl = nl };
                for (0x80..0x100) |b| scan.add(&m, @intCast(b));
                return .{ .cs = try z.one(m), .minw = 1, .maxw = 4, .full = false, .exact = false, .nl = nl };
            },
            .any, .any_not_nl => {
                var m: Mask = @splat(~@as(u64, 0));
                const any = z.t.nodes[n].kind == .any;
                if (!any) m[0] &= ~(@as(u64, 1) << '\n');
                return .{ .cs = try z.one(m), .minw = 1, .maxw = 4, .full = false, .exact = false, .nl = any };
            },
            .group => |g| return z.info(g.sub),
            .concat => |l| {
                var out: Info = .{};
                var cs: std.ArrayList(Mask) = .empty;
                for (z.t.kids[l.first..][0..l.len]) |k| {
                    const s = try z.info(k);
                    if (out.full) try z.extend(&cs, s, &out);
                    out.exact = out.exact and s.exact and out.full;
                    out.minw +|= s.minw;
                    out.maxw = addW(out.maxw, s.maxw);
                    out.nl = out.nl or s.nl;
                }
                out.cs = cs.items;
                return out;
            },
            .alt => |l| {
                const kids = z.t.kids[l.first..][0..l.len];
                var out: Info = .{ .exact = false, .minw = inf };
                var len: usize = max_len;
                const infos = try z.a.alloc(Info, kids.len);
                for (kids, infos) |k, *s| {
                    s.* = try z.info(k);
                    len = @min(len, s.cs.len);
                    out.minw = @min(out.minw, s.minw);
                    out.maxw = @max(out.maxw, s.maxw);
                    out.nl = out.nl or s.nl;
                }
                const cs = try z.a.alloc(Mask, len);
                @memset(cs, .{ 0, 0, 0, 0 });
                for (infos) |s| {
                    for (cs, s.cs[0..len]) |*m, x| {
                        for (m, x) |*w, v| w.* |= v;
                    }
                    out.full = out.full and s.full and s.cs.len == len;
                }
                out.cs = cs;
                return out;
            },
            .repeat => |r| {
                const s = try z.info(r.sub);
                var out: Info = .{ .nl = s.nl and r.max > 0, .minw = mulW(s.minw, r.min), .maxw = if (r.max == syn.inf) inf else mulW(s.maxw, r.max) };
                if (r.max == 0) return out;
                if (r.min == 0) {
                    out.full = false;
                    out.exact = false;
                    return out;
                }
                var cs: std.ArrayList(Mask) = .empty;
                var copy: Info = .{};
                for (0..r.min) |_| {
                    if (!copy.full) break;
                    try z.extend(&cs, s, &copy);
                }
                out.cs = cs.items;
                out.full = copy.full and r.min == r.max;
                out.exact = out.full and s.exact;
                return out;
            },
        }
    }

    /// Append `s.cs` to `cs` (a concatenation so far, all `full`); `acc.full` says whether the
    /// result still is. Past `max_len` the string is cut and no longer full.
    fn extend(z: *Analyzer, cs: *std.ArrayList(Mask), s: Info, acc: *Info) Allocator.Error!void {
        const room = max_len - cs.items.len;
        try cs.appendSlice(z.a, s.cs[0..@min(room, s.cs.len)]);
        acc.full = acc.full and s.full and s.cs.len <= room;
    }

    fn one(z: *Analyzer, m: Mask) Allocator.Error![]const Mask {
        const cs = try z.a.alloc(Mask, 1);
        cs[0] = m;
        return cs;
    }
};

fn single(b: u8) Mask {
    var m: Mask = .{ 0, 0, 0, 0 };
    scan.add(&m, b);
    return m;
}

fn high() Mask {
    return .{ 0, 0, ~@as(u64, 0), ~@as(u64, 0) };
}

fn addW(a: u32, b: u32) u32 {
    return if (a == inf or b == inf) inf else a +| b;
}

fn mulW(a: u32, n: u32) u32 {
    return if (a == inf) inf else std.math.mul(u32, a, n) catch inf - 1;
}

/// The filters of tree `t` (scratch in `tmp`), kept in `out` (the program's arena).
pub fn analyze(t: *const syn.Tree, tmp: Allocator, out: Allocator) Allocator.Error!Filters {
    var z: Analyzer = .{ .t = t, .a = tmp };
    var f: Filters = .{};
    const root = try z.info(t.root);
    if (root.cs.len > 0) f.first = try keep(out, root.cs);
    if (f.first == null) return f;
    if (t.ngroups == 0) f.exact = try exactAlts(&z, out, root, &f.first.?);
    // `req`: the best run of `full` parts of the top-level concatenation, after the first part
    // that isn't (the ones before it are in `first`)
    var top = t.root;
    while (t.nodes[top].kind == .group) top = t.nodes[top].kind.group.sub;
    const l = switch (t.nodes[top].kind) {
        .concat => |l| l,
        else => return f,
    };
    const kids = t.kids[l.first..][0..l.len];
    var off: u32 = 0;
    // the most bytes before the run: a candidate of `first` is checked in about that many
    var pre_max: u32 = 0;
    var nl = false;
    var varied = false;
    var best_cost: u64 = std.math.maxInt(u64);
    var i: usize = 0;
    while (i < kids.len) {
        const s = try z.info(kids[i]);
        if (!varied or !s.full or s.cs.len == 0) {
            if (!s.full) varied = true;
            off +|= s.minw;
            pre_max = addW(pre_max, s.maxw);
            nl = nl or s.nl;
            i += 1;
            continue;
        }
        // a run of full parts from kids[i]
        var cs: std.ArrayList(Mask) = .empty;
        var acc: Info = .{};
        var j = i;
        var width: u32 = 0;
        while (j < kids.len) : (j += 1) {
            const r = try z.info(kids[j]);
            if (!r.full or cs.items.len + r.cs.len > max_len) break;
            try z.extend(&cs, r, &acc);
            width += r.minw;
        }
        // worth it only when the part before it can be long (`[^\n]*`): after a short one,
        // checking each candidate of `first` costs less than finding the run's line (measured:
        // `research/regex/README.md`)
        const wide = pre_max == inf or pre_max - off > req_slack;
        if (wide and cs.items.len > 0) if (scan.build(cs.items)) |lit| {
            const cost = runCost(lit);
            if (cost < best_cost) {
                best_cost = cost;
                f.req = try keep(out, cs.items);
                f.req_off = off;
                f.req_line = !nl;
            }
        };
        // the run's parts count as before the next run
        for (kids[i..j]) |k| nl = nl or (try z.info(k)).nl;
        off +|= width;
        pre_max = addW(pre_max, width);
        i = j;
    }
    return f;
}

/// A run's cost: its probes' rarity, then the longer run.
fn runCost(l: scan.Lit) u64 {
    var c: u64 = 0;
    for (l.probes[0..l.np]) |p| {
        var s: u64 = 0;
        if (p.n == 0) {
            for (0..@as(usize, p.span) + 1) |k| s += scan.freq(@intCast(p.lo + k));
        } else for (p.bytes[0..p.n]) |b| {
            s += scan.freq(b);
        }
        c += s;
    }
    return c * 128 - l.masks.len;
}

fn keep(out: Allocator, cs: []const Mask) Allocator.Error!?scan.Lit {
    const owned = try out.dupe(Mask, cs);
    return scan.build(owned);
}

/// The alternatives when the pattern is exactly an alternation of class strings (or one).
fn exactAlts(z: *Analyzer, out: Allocator, root: Info, first: *const scan.Lit) Allocator.Error![]const scan.Lit {
    // one class string: `first` is it (its masks are shared; the `Lit` is copied, `first`
    // lives on the caller's stack)
    if (root.exact) return try out.dupe(scan.Lit, first[0..1]);
    var top = z.t.root;
    while (z.t.nodes[top].kind == .group) top = z.t.nodes[top].kind.group.sub;
    const l = switch (z.t.nodes[top].kind) {
        .alt => |l| l,
        else => return &.{},
    };
    if (l.len > max_alts) return &.{};
    const lits = try out.alloc(scan.Lit, l.len);
    var places: usize = 0;
    for (z.t.kids[l.first..][0..l.len], lits) |k, *lit| {
        const s = try z.info(k);
        if (!s.exact or s.cs.len == 0) return &.{};
        places += s.cs.len;
        if (places > max_places) return &.{};
        // only `at` is used: the probes can be anything
        lit.* = .{ .masks = try out.dupe(Mask, s.cs), .probes = .{ .{}, .{} }, .np = 1 };
    }
    return lits;
}

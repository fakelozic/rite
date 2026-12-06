//! The local time zone, for `time.local`: the offset from UTC at a given moment.
//!
//! Which zone, as glibc decides: `TZ` unset is `/etc/localtime`; `TZ` empty is UTC; `TZ=:Name` or
//! `TZ=Name` is `/usr/share/zoneinfo/Name` (or the file itself when Name starts with `/`); a `TZ`
//! that names no file is read as a POSIX rule (`IST-5:30`, `EST5EDT,M3.2.0,M11.1.0`). Anything
//! that can't be read is UTC, as in glibc: `time.local` never fails.
//!
//! In a TZif file (RFC 8536), the last transition at or before the moment gives the offset;
//! before the first, the first type does; after the last, the file's footer rule does (a "slim"
//! file has few transitions and leans on its footer; a "fat" one lists them up to 2037).

const std = @import("std");
const linux = std.os.linux;
const civil = @import("civil.zig");
const Allocator = std.mem.Allocator;

/// When a change happens in a year: `J`n (1-365, Feb 29 never counted), n (0-365), or `M`m.w.d
/// (day d, 0 = Sunday, of week w, 5 = last, of month m); at `secs` of local time.
const When = struct { kind: enum { julian, zero, month }, n: u16 = 0, m: u8 = 0, w: u8 = 0, d: u8 = 0, secs: i32 = 7200 };

/// A POSIX TZ rule; offsets are seconds east of UTC.
pub const Rule = struct {
    std_off: i32,
    dst: ?struct { off: i32, start: When, end: When } = null,

    pub fn offsetAt(r: Rule, t: i64) i32 {
        const dst = r.dst orelse return r.std_off;
        const y = civil.split(t + r.std_off).y;
        const start = whenAt(dst.start, y) - r.std_off;
        const end = whenAt(dst.end, y) - dst.off;
        const in_dst = if (start < end) (t >= start and t < end) else !(t >= end and t < start);
        return if (in_dst) dst.off else r.std_off;
    }
};

/// Local seconds of `w` in year `y`.
fn whenAt(w: When, y: i64) i64 {
    const jan1 = civil.daysFromCivil(y, 1, 1);
    const day = switch (w.kind) {
        .zero => jan1 + w.n,
        .julian => jan1 + w.n - 1 + @intFromBool(civil.isLeap(y) and w.n >= 60),
        .month => blk: {
            const first = civil.daysFromCivil(y, w.m, 1);
            var d: i64 = 1 + @mod(@as(i64, w.d) - civil.weekday(first), 7) + (@as(i64, w.w) - 1) * 7;
            while (d > civil.daysInMonth(y, w.m)) d -= 7;
            break :blk first + d - 1;
        },
    };
    return day * 86400 + w.secs;
}

pub fn parseRule(s: []const u8) ?Rule {
    var p: P = .{ .s = s };
    if (!p.name()) return null;
    const std_west = p.offset() orelse return null;
    var r: Rule = .{ .std_off = -std_west };
    if (p.done()) return r;
    if (!p.name()) return null;
    var dst_off = r.std_off + 3600;
    if (!p.done() and p.peek() != ',') dst_off = -(p.offset() orelse return null);
    // no rule given: the US rule, as glibc assumes
    var start: When = .{ .kind = .month, .m = 3, .w = 2, .d = 0 };
    var end: When = .{ .kind = .month, .m = 11, .w = 1, .d = 0 };
    if (p.eat(',')) {
        start = p.when() orelse return null;
        if (!p.eat(',')) return null;
        end = p.when() orelse return null;
    }
    if (!p.done()) return null;
    r.dst = .{ .off = dst_off, .start = start, .end = end };
    return r;
}

const P = struct {
    s: []const u8,
    i: usize = 0,

    fn done(p: *P) bool {
        return p.i >= p.s.len;
    }
    fn peek(p: *P) u8 {
        return if (p.done()) 0 else p.s[p.i];
    }
    fn eat(p: *P, ch: u8) bool {
        if (p.peek() != ch or p.done()) return false;
        p.i += 1;
        return true;
    }
    fn num(p: *P, max: u32) ?u32 {
        const at = p.i;
        var v: u32 = 0;
        while (!p.done() and std.ascii.isDigit(p.peek())) : (p.i += 1) {
            v = v * 10 + (p.peek() - '0');
            if (v > max) return null;
        }
        return if (p.i == at) null else v;
    }
    /// `EST`, or `<+0530>`
    fn name(p: *P) bool {
        if (p.eat('<')) {
            const end = std.mem.indexOfScalarPos(u8, p.s, p.i, '>') orelse return false;
            p.i = end + 1;
            return true;
        }
        const at = p.i;
        while (!p.done() and std.ascii.isAlphabetic(p.peek())) p.i += 1;
        return p.i - at >= 3;
    }
    /// [+-]hh[:mm[:ss]] in seconds (hours up to 167, as RFC 8536 allows in rule times)
    fn offset(p: *P) ?i32 {
        var sign: i32 = 1;
        if (p.eat('-')) sign = -1 else _ = p.eat('+');
        var v: i32 = @intCast((p.num(167) orelse return null) * 3600);
        if (p.eat(':')) {
            v += @intCast((p.num(59) orelse return null) * 60);
            if (p.eat(':')) v += @intCast(p.num(59) orelse return null);
        }
        return sign * v;
    }
    fn when(p: *P) ?When {
        var w: When = undefined;
        if (p.eat('J')) {
            const n = p.num(365) orelse return null;
            if (n < 1) return null;
            w = .{ .kind = .julian, .n = @intCast(n) };
        } else if (p.eat('M')) {
            const m = p.num(12) orelse return null;
            if (m < 1 or !p.eat('.')) return null;
            const wk = p.num(5) orelse return null;
            if (wk < 1 or !p.eat('.')) return null;
            w = .{ .kind = .month, .m = @intCast(m), .w = @intCast(wk), .d = @intCast(p.num(6) orelse return null) };
        } else {
            w = .{ .kind = .zero, .n = @intCast(p.num(365) orelse return null) };
        }
        if (p.eat('/')) w.secs = p.offset() orelse return null;
        return w;
    }
};

/// A loaded zone.
pub const Zone = struct {
    /// transition times, and the offset from each one on
    times: []const i64 = &.{},
    offsets: []const i32 = &.{},
    /// before the first transition (or with none)
    first: i32 = 0,
    /// after the last transition
    rule: ?Rule = null,

    pub const utc: Zone = .{};

    pub fn offsetAt(z: Zone, t: i64) i32 {
        if (z.times.len == 0 or t < z.times[0]) {
            if (z.times.len == 0) if (z.rule) |r| return r.offsetAt(t);
            return z.first;
        }
        if (t >= z.times[z.times.len - 1]) if (z.rule) |r| return r.offsetAt(t);
        // the last transition at or before t
        var lo: usize = 0;
        var hi: usize = z.times.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (z.times[mid] <= t) lo = mid else hi = mid;
        }
        return z.offsets[lo];
    }
};

/// The zone `TZ` (null: unset) names. Memory comes from `a` and lives as long as it does.
pub fn load(a: Allocator, tz: ?[]const u8) Zone {
    const v = tz orelse return fromFile(a, "/etc/localtime") orelse .utc;
    if (v.len == 0) return .utc;
    const name = if (v[0] == ':') v[1..] else v;
    if (name.len == 0) return .utc;
    if (std.mem.indexOfScalar(u8, name, 0) == null) {
        const path = if (name[0] == '/') name else std.mem.concat(a, u8, &.{ "/usr/share/zoneinfo/", name }) catch return .utc;
        if (fromFile(a, path)) |z| return z;
    }
    if (parseRule(v)) |r| return .{ .first = r.std_off, .rule = r };
    return .utc;
}

fn fromFile(a: Allocator, path: []const u8) ?Zone {
    const data = readSmall(a, path) orelse return null;
    return fromTzif(a, data);
}

pub fn fromTzif(a: Allocator, data: []const u8) ?Zone {
    var r: std.Io.Reader = .fixed(data);
    const tz = std.tz.Tz.parse(a, &r) catch return null;
    const times = a.alloc(i64, tz.transitions.len) catch return null;
    const offsets = a.alloc(i32, tz.transitions.len) catch return null;
    for (tz.transitions, times, offsets) |tr, *t, *o| {
        t.* = tr.ts;
        o.* = tr.timetype.offset;
    }
    var z: Zone = .{ .times = times, .offsets = offsets };
    if (tz.timetypes.len > 0) z.first = tz.timetypes[0].offset;
    if (tz.footer) |f| z.rule = parseRule(f);
    return z;
}

/// A file of at most 1 MiB, or null.
fn readSmall(a: Allocator, path: []const u8) ?[]u8 {
    const zp = a.dupeSentinel(u8, path, 0) catch return null;
    const rc = linux.open(zp, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS or st.size > 1 << 20) return null;
    const buf = a.alloc(u8, @intCast(st.size)) catch return null;
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf[n..].ptr, buf.len - n);
        switch (linux.errno(got)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

test "posix rules" {
    const ist = parseRule("IST-5:30").?;
    try std.testing.expectEqual(@as(i32, 19800), ist.offsetAt(0));
    const ny = parseRule("EST5EDT,M3.2.0,M11.1.0").?;
    // 2025-03-09 06:59:59Z is 01:59:59 EST; a second later it is 03:00:00 EDT
    try std.testing.expectEqual(@as(i32, -18000), ny.offsetAt(1741503599));
    try std.testing.expectEqual(@as(i32, -14400), ny.offsetAt(1741503600));
    // 2025-11-02 05:59:59Z is 01:59:59 EDT; a second later 01:00:00 EST
    try std.testing.expectEqual(@as(i32, -14400), ny.offsetAt(1762063199));
    try std.testing.expectEqual(@as(i32, -18000), ny.offsetAt(1762063200));
    // southern hemisphere: Sydney, DST from October to April
    const syd = parseRule("AEST-10AEDT,M10.1.0,M4.1.0/3").?;
    try std.testing.expectEqual(@as(i32, 39600), syd.offsetAt(1736000000)); // January
    try std.testing.expectEqual(@as(i32, 36000), syd.offsetAt(1751000000)); // June
    try std.testing.expectEqual(@as(i32, 19800), parseRule("<+0530>-5:30").?.offsetAt(0));
    for ([_][]const u8{ "", "X1", "EST", "EST5EDT,M3.2.0", "EST5EDT,M13.1.0,M11.1.0", "EST5x" }) |s| {
        try std.testing.expect(parseRule(s) == null);
    }
}

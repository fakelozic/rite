//! Calendar dates and ISO 8601 text, for `time`. Proleptic Gregorian calendar, any year; days are
//! counted from 1970-01-01 (Howard Hinnant's `days_from_civil` / `civil_from_days`). Leap seconds
//! don't exist here (like Unix time).

const std = @import("std");

pub const Date = struct { y: i64, m: u8, d: u8 };

/// Date and time of day, from Unix seconds already moved to the wanted zone.
pub const Fields = struct { y: i64, m: u8, d: u8, hh: u8, mm: u8, ss: u8 };

pub fn isLeap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

pub fn daysInMonth(y: i64, m: u8) u8 {
    return switch (m) {
        2 => if (isLeap(y)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days from 1970-01-01 to `y-m-d`.
pub fn daysFromCivil(y0: i64, m: u8, d: u8) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400; // 0..399
    const mp: i64 = if (m > 2) m - 3 else m + 9; // March is 0
    const doy = @divFloor(153 * mp + 2, 5) + d - 1; // 0..365
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; // 0..146096
    return era * 146097 + doe - 719468;
}

pub fn civilFromDays(z0: i64) Date {
    const z = z0 + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .y = yoe + era * 400 + @intFromBool(m <= 2), .m = m, .d = d };
}

/// 0 is Sunday.
pub fn weekday(days: i64) u8 {
    return @intCast(@mod(days + 4, 7));
}

pub fn split(t: i64) Fields {
    const days = @divFloor(t, 86400);
    const secs: u32 = @intCast(t - days * 86400);
    const date = civilFromDays(days);
    return .{ .y = date.y, .m = date.m, .d = date.d, .hh = @intCast(secs / 3600), .mm = @intCast(secs / 60 % 60), .ss = @intCast(secs % 60) };
}

/// `2026-12-06T14:03:00Z` (`sep` 'T', `zulu`) or `2026-12-06 14:03:00`. A year outside 0-9999
/// is written in full, with its sign when negative.
pub fn write(w: *std.Io.Writer, f: Fields, sep: u8, zulu: bool) std.Io.Writer.Error!void {
    if (f.y >= 0 and f.y <= 9999) try w.print("{d:0>4}", .{@as(u64, @intCast(f.y))}) else try w.print("{d}", .{f.y});
    try w.print("-{d:0>2}-{d:0>2}{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ f.m, f.d, sep, f.hh, f.mm, f.ss });
    if (zulu) try w.writeByte('Z');
}

pub const Parsed = union(enum) {
    /// Unix seconds
    ok: i64,
    /// what is wrong, for the message
    bad: []const u8,
};

/// `YYYY-MM-DD`, optionally followed by `T` (or a space) and `HH:MM`, `:SS`, a fraction of a
/// second (dropped), and a zone: `Z`, `+HH:MM`, `+HHMM` or `+HH`. No zone means UTC.
pub fn parseIso(s: []const u8) Parsed {
    var p: Scan = .{ .s = s };
    const y = p.digits(4) orelse return .{ .bad = "it should start with a 4-digit year" };
    if (!p.eat('-')) return .{ .bad = "a `-` should follow the year" };
    const m = p.digits(2) orelse return .{ .bad = "the month should be 2 digits" };
    if (!p.eat('-')) return .{ .bad = "a `-` should follow the month" };
    const d = p.digits(2) orelse return .{ .bad = "the day should be 2 digits" };
    if (m < 1 or m > 12) return .{ .bad = "the month should be 01 to 12" };
    if (d < 1 or d > daysInMonth(y, @intCast(m))) return .{ .bad = "that month doesn't have that day" };
    var t = daysFromCivil(y, @intCast(m), @intCast(d)) * 86400;
    if (p.done()) return .{ .ok = t };
    if (!(p.eat('T') or p.eat('t') or p.eat(' '))) return .{ .bad = "the time should follow `T` or a space" };
    const hh = p.digits(2) orelse return .{ .bad = "the hour should be 2 digits" };
    if (!p.eat(':')) return .{ .bad = "a `:` should follow the hour" };
    const mm = p.digits(2) orelse return .{ .bad = "the minutes should be 2 digits" };
    var ss: i64 = 0;
    if (p.eat(':')) {
        ss = p.digits(2) orelse return .{ .bad = "the seconds should be 2 digits" };
        if (p.eat('.') or p.eat(',')) {
            if (p.digits(1) == null) return .{ .bad = "a fraction needs digits after the `.`" };
            while (p.digits(1) != null) {}
        }
    }
    if (hh > 23 or mm > 59 or ss > 59) return .{ .bad = "the time should be 00:00:00 to 23:59:59" };
    t += hh * 3600 + mm * 60 + ss;
    if (p.done()) return .{ .ok = t };
    if (p.eat('Z') or p.eat('z')) {
        if (!p.done()) return .{ .bad = "nothing may follow `Z`" };
        return .{ .ok = t };
    }
    const sign: i64 = if (p.eat('+')) 1 else if (p.eat('-')) -1 else return .{ .bad = "after the time comes `Z`, `+HH:MM` or `-HH:MM`, or nothing" };
    const oh = p.digits(2) orelse return .{ .bad = "the zone's hours should be 2 digits" };
    var om: i64 = 0;
    if (!p.done()) {
        _ = p.eat(':');
        om = p.digits(2) orelse return .{ .bad = "the zone's minutes should be 2 digits" };
    }
    if (!p.done()) return .{ .bad = "unexpected text after the zone" };
    if (oh > 23 or om > 59) return .{ .bad = "the zone should be at most 23:59 from UTC" };
    return .{ .ok = t - sign * (oh * 3600 + om * 60) };
}

const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn done(p: *Scan) bool {
        return p.i == p.s.len;
    }

    fn eat(p: *Scan, ch: u8) bool {
        if (p.i < p.s.len and p.s[p.i] == ch) {
            p.i += 1;
            return true;
        }
        return false;
    }

    fn digits(p: *Scan, n: usize) ?i64 {
        if (p.i + n > p.s.len) return null;
        var v: i64 = 0;
        for (p.s[p.i .. p.i + n]) |ch| {
            if (ch < '0' or ch > '9') return null;
            v = v * 10 + (ch - '0');
        }
        p.i += n;
        return v;
    }
};

test "civil round trip" {
    var z: i64 = -800_000;
    while (z < 800_000) : (z += 97) {
        const c = civilFromDays(z);
        try std.testing.expectEqual(z, daysFromCivil(c.y, c.m, c.d));
    }
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 11017), daysFromCivil(2000, 3, 1));
    try std.testing.expectEqual(@as(u8, 4), weekday(0)); // a Thursday
}

test "iso" {
    const ok = struct {
        fn f(s: []const u8) !i64 {
            return switch (parseIso(s)) {
                .ok => |t| t,
                .bad => error.Bad,
            };
        }
    }.f;
    try std.testing.expectEqual(@as(i64, 0), try ok("1970-01-01"));
    try std.testing.expectEqual(@as(i64, 1765029780), try ok("2025-12-06T14:03:00Z"));
    try std.testing.expectEqual(@as(i64, 1765029780), try ok("2025-12-06 19:33:00+05:30"));
    try std.testing.expectEqual(@as(i64, 1765029780), try ok("2025-12-06T09:03:00.999-0500"));
    try std.testing.expectEqual(@as(i64, 1765029780), try ok("2025-12-06t14:03z"));
    try std.testing.expectEqual(@as(i64, 951782400), try ok("2000-02-29"));
    for ([_][]const u8{ "2001-02-29", "2025-13-01", "2025-12-06T24:00", "2025-12-06T10", "25-12-06", "2025-12-06Z", "2025-12-06T10:00+5", "2025-12-06T10:00:00.", "" }) |s| {
        try std.testing.expect(parseIso(s) == .bad);
    }
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&w, split(1765029780), 'T', true);
    try std.testing.expectEqualStrings("2025-12-06T14:03:00Z", w.buffered());
    w = .fixed(&buf);
    try write(&w, split(-1), ' ', false);
    try std.testing.expectEqualStrings("1969-12-31 23:59:59", w.buffered());
}

//! `time`: the clock, UTC and local date-time text, sleeping, reading ISO 8601 text. A moment is an
//! Int of Unix seconds (`now_ms` gives milliseconds, for measuring). Dates: `civil.zig`; the local
//! zone: `zone.zig`.

const std = @import("std");
const linux = std.os.linux;
const V = @import("../value.zig");
const cx = @import("ctx.zig");
const civil = @import("civil.zig");
const zone = @import("zone.zig");

const Value = V.Value;
const Ctx = cx.Ctx;
const RunError = cx.RunError;

/// Run `time` function `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    const it = c.it;
    switch (c.id) {
        .time_now => return .{ .int = clock().sec },
        .time_now_ms => {
            const ts = clock();
            return .{ .int = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000) };
        },
        .time_iso => return c.text(try text(c, civil.split(try inRange(c, c.args[0].int, 0)), 'T', true)),
        .time_local => {
            const t = c.args[0].int;
            if (it.zone == null) it.zone = zone.load(it.a, if (it.environ) |m| m.get("TZ") else null);
            // range first: a zone's rules add offsets to `t`, which must not overflow
            _ = try inRange(c, t, 0);
            const off = it.zone.?.offsetAt(t);
            return c.text(try text(c, civil.split(try inRange(c, t, off)), ' ', false));
        },
        .time_sleep => {
            const ms = c.args[0].int;
            if (ms < 0) return c.panic("a time to sleep can't be negative", .{});
            var req: linux.timespec = .{ .sec = @intCast(@divTrunc(ms, 1000)), .nsec = @intCast(@mod(ms, 1000) * 1_000_000) };
            while (true) {
                var rem: linux.timespec = undefined;
                if (linux.errno(linux.nanosleep(&req, &rem)) != .INTR) break;
                req = rem;
            }
            return .unit;
        },
        .time_parse_iso => return switch (civil.parseIso(c.str(0))) {
            .ok => |t| .{ .int = t },
            .bad => |why| c.fail(.invalid, "{s}; expected e.g. `2026-12-06`, `2026-12-06T14:03:00Z` or `2026-12-06 14:03:00+05:30`", .{why}),
        },
        else => unreachable,
    }
}

fn clock() linux.timespec {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return ts;
}

/// `t + off`, or a panic for a moment no calendar date fits (beyond about ±292 billion years).
fn inRange(c: *Ctx, t: i64, off: i32) RunError!i64 {
    const max = 100_000_000_000 * 365 * 86400; // far past any real date, far from overflow
    if (t > max or t < -max) return c.panic("{d} seconds is too far from 1970 to be a date", .{t});
    return t + off;
}

fn text(c: *Ctx, f: civil.Fields, sep: u8, zulu: bool) RunError![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(c.it.tmp);
    civil.write(&aw.writer, f, sep, zulu) catch return error.OutOfMemory;
    return aw.written();
}

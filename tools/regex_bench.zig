//! regex-bench CASE MODE: rite's regex engine on the log corpus of research/regex/bench.rs (the
//! same 131,072 generated lines; its four cases and the four of research/regex-speed), for
//! research/regex/bench_rite.sh. `captures` walks with every group's offsets, the rest with spans.
//! MODE `auto` uses the engine as `use regex` does (its literal fast paths); `none` turns them off
//! (every search runs the Pike VM), to compare with bench.rs's `none`. The walk is `find_all`'s
//! (whole-match offsets, one work budget). Prints one line in bench.rs's format: the match count,
//! a hash of every span (equal to bench.rs's when the matches are the same), the compile time and
//! seven scan times after one warm-up scan.

const std = @import("std");
const rite = @import("rite");
const rx = rite.regex;
const linux = std.os.linux;

const cases = [_][2][]const u8{
    .{ "rare-literal", "ERROR" },
    .{ "fields", "level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}" },
    .{ "anchored", "(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+" },
    .{ "absent", "request_id=[0-9a-f]{16}[^\\n]*expired" },
    .{ "alternation", "WARN|ERROR|TIMEOUT" },
    .{ "insensitive", "(?i)wArN" },
    .{ "digits", "\\d{4}-\\d{2}" },
    .{ "captures", "level=(WARN|ERROR) service=(auth|api) code=([45][0-9]{2})" },
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: regex-bench CASE auto|none\n", .{});
        return 64;
    }
    const pattern = for (cases) |c| {
        if (std.mem.eql(u8, c[0], args[1])) break c[1];
    } else {
        std.debug.print("unknown case {s}\n", .{args[1]});
        return 64;
    };
    const fast = std.mem.eql(u8, args[2], "auto");
    const log, const lines = try makeLog(gpa);
    defer gpa.free(log);

    const t0 = nowNs();
    var r = switch (try rx.Regex.compile(gpa, arena, pattern)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("bad pattern: {s}\n", .{e.msg});
            return 1;
        },
    };
    defer r.deinit();
    const build_ns = nowNs() - t0;
    if (!fast) r.p.plain();

    const groups = std.mem.eql(u8, args[1], "captures");
    const expected = try scan(&r, log, groups);
    var times: [7]u64 = undefined;
    for (&times) |*t| {
        const s = nowNs();
        const got = try scan(&r, log, groups);
        t.* = nowNs() - s;
        if (got[0] != expected[0] or got[1] != expected[1]) return error.Unstable;
    }
    var buf: [1024]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    try out.print("backend=rite build={s} case={s} mode={s} lines={d} bytes={d} matches={d} span_hash={x:0>16} build_ns={d} insts={d} scan_ns=[", .{ @tagName(@import("builtin").mode), args[1], args[2], lines, log.len, expected[0], expected[1], build_ns, r.p.insts.len });
    for (times, 0..) |t, i| try out.print("{s}{d}", .{ if (i > 0) ", " else "", t });
    try out.writeAll("]\n");
    try out.flush();
    return 0;
}

/// Every match of a `find_all` walk: (count, bench.rs's span hash).
fn scan(r: *rx.Regex, log: []const u8, groups: bool) !struct { u64, u64 } {
    var it = r.iter(log, groups);
    var count: u64 = 0;
    var hash: u64 = 0;
    while (try it.next()) |m| {
        count += 1;
        hash = (hash *% 31 +% m[0]) *% 31 +% m[1];
    }
    return .{ count, hash };
}

/// bench.rs's `make_log`.
fn makeLog(gpa: std.mem.Allocator) !struct { []u8, usize } {
    const n = 131_072;
    var log: std.ArrayList(u8) = try .initCapacity(gpa, n * 120);
    errdefer log.deinit(gpa);
    for (0..n) |i| {
        const level, const service, const code: u32 = if (i % 4096 == 0)
            .{ "ERROR", "auth", 503 }
        else if (i % 37 == 0)
            .{ "WARN", "api", 429 }
        else
            .{ "INFO", "web", 200 };
        try log.print(gpa, "2026-12-06T12:34:56Z level={s} service={s} code={d} request_id={x:0>16} path=/v1/jobs msg=processed request\n", .{ level, service, code, i });
    }
    return .{ try log.toOwnedSlice(gpa), n };
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

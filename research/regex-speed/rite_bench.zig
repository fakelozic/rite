// SPDX-License-Identifier: MPL-2.0
const std = @import("std");
const rx = @import("regex");

const Digest = struct { count: u64 = 0, spans: u64 = 0, groups: u64 = 0 };

fn scan(r: *rx.Regex, hay: []const u8, captures: bool) !Digest {
    var result: Digest = .{};
    var iter = r.iter(hay, captures);
    while (try iter.next()) |m| {
        result.count += 1;
        result.spans = (result.spans *% 31 +% m[0]) *% 31 +% m[1];
        for (m[2..]) |slot| result.groups = result.groups *% 31 +% slot;
    }
    return result;
}

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) return error.Usage;
    const hay = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 28));
    const t0 = now();
    var regex = switch (try rx.Regex.compile(init.gpa, arena, args[2])) {
        .ok => |r| r,
        .err => return error.BadPattern,
    };
    defer regex.deinit();
    const build_ns = now() - t0;
    const captures = std.mem.eql(u8, args[3], "groups");
    if (std.mem.eql(u8, args[4], "pike")) regex.p.plain();
    if (std.mem.eql(u8, args[4], "no-req")) regex.p.fast.req = false;
    if (std.mem.eql(u8, args[4], "no-first")) regex.p.fast.first = false;
    if (std.mem.eql(u8, args[4], "no-dfa")) regex.p.fast.dfa = false;
    const expected = try scan(&regex, hay, captures);
    var times: [7]u64 = undefined;
    for (&times) |*time| {
        const start = now();
        const got = try scan(&regex, hay, captures);
        time.* = now() - start;
        if (!std.meta.eql(got, expected)) return error.Unstable;
    }
    var buf: [1024]u8 = undefined;
    var writer: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &writer.interface;
    try out.print("matches={d} span_hash={x:0>16} capture_hash={x:0>16} build_ns={d} bytes={d} scratch_bytes={d} scan_ns=[", .{
        expected.count, expected.spans, expected.groups, build_ns, hay.len, regex.vm.bytes(),
    });
    for (times, 0..) |time, i| try out.print("{s}{d}", .{ if (i == 0) "" else ", ", time });
    try out.writeAll("]\n");
    try out.flush();
}

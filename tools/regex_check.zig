//! regex-check FILE [--any]: check rite's regex engine against the answers of Go's `regexp` in
//! FILE (JSON lines from research/regex/oracle), for the differential fuzzer
//! (scripts/regex_fuzz.sh). Prints one line per disagreement and exits 1 if there was any.
//! With `--any` (random bytes as patterns) a pattern only rite rejects is printed as `note:`
//! (rite refuses some patterns Go takes, on purpose) and doesn't fail the run; one only rite
//! accepts fails it, and patterns both accept must still give the same answers. A crash or a
//! hang is the fuzzer's to catch. The last line counts what each fast path did (`paths ...`).

const std = @import("std");
const rite = @import("rite");
const fixture = rite.regex_fixture;
const rx = rite.regex;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: regex-check FILE [--any]\n", .{});
        return 64;
    }
    const any = args.len > 2 and std.mem.eql(u8, args[2], "--any");
    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], gpa, .limited(1 << 30));
    defer gpa.free(data);
    var out_buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const out = &fw.interface;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var cases: usize = 0;
    var bad: usize = 0;
    var notes: usize = 0;
    // what each fast path did, so a run shows they were all exercised (scripts/regex_fuzz.sh)
    var stats: rite.regex_skip.Stats = .{};
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var ca = std.heap.ArenaAllocator.init(gpa);
        defer ca.deinit();
        const a = ca.allocator();
        const c = try std.json.parseFromSliceLeaky(fixture.Case, a, line, .{ .ignore_unknown_fields = true });
        cases += 1;
        if (any) {
            const rite_ok = switch (try rx.Regex.compile(gpa, a, c.p)) {
                .ok => |r| blk: {
                    var x = r;
                    x.deinit();
                    break :blk true;
                },
                .err => false,
            };
            if (rite_ok and c.e != null) {
                // rite refuses some patterns Go takes, on purpose; never the other way round
                bad += 1;
                try out.print("FAIL only rite accepts {f}: Go says {s}\n", .{ std.json.fmt(c.p, .{}), c.e.? });
                continue;
            }
            if (rite_ok != (c.e == null)) {
                notes += 1;
                try out.print("note: only Go accepts {f}\n", .{std.json.fmt(c.p, .{})});
                continue;
            }
        }
        if (try fixture.checkOne(gpa, a, c, &stats)) |why| {
            bad += 1;
            try out.print("FAIL pattern {f} text {f}: {s}\n", .{ std.json.fmt(c.p, .{}), std.json.fmt(c.t, .{}), why });
        }
    }
    try out.print("{d} cases, {d} disagree, {d} notes\n", .{ cases, bad, notes });
    try out.writeAll("paths");
    inline for (@typeInfo(rite.regex_skip.Stats).@"struct".field_names) |name| try out.print(" {s}={d}", .{ name, @field(stats, name) });
    try out.writeAll("\n");
    try out.flush();
    return if (bad > 0) 1 else 0;
}

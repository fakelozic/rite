//! Measures the libc-free src/lib/spawn.zig below the interpreter. Like `proc`, it gives each
//! run a scratch arena and frees the output with `spawn.freeOutput` after it.
const std = @import("std");
const spawn = @import("spawn");
const linux = std.os.linux;

fn nowNs() u64 {
    var t: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &t)) != .SUCCESS) unreachable;
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

fn memInfo(key: []const u8) !usize {
    const fd = linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.StatusOpen;
    defer _ = linux.close(@intCast(fd));
    var buf: [4096]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return error.StatusRead;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        return std.fmt.parseInt(usize, fields.next() orelse return error.MissingRss, 10);
    }
    return error.MissingRss;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const a = try init.minimal.args.toSlice(init.arena.allocator());
    const capture = std.mem.eql(u8, a[1], "capture");
    const mib = try std.fmt.parseInt(usize, a[2], 10);
    const count = try std.fmt.parseInt(usize, a[3], 10);
    const target_bytes = mib * 1024 * 1024;
    const current_bytes = try memInfo("VmRSS:") * 1024;
    if (target_bytes > current_bytes) {
        const pad = try gpa.alloc(u8, target_bytes - current_bytes);
        const mad = linux.madvise(pad.ptr, pad.len, linux.MADV.NOHUGEPAGE);
        if (linux.errno(mad) != .SUCCESS) return error.NoHugepage;
        var off: usize = 0;
        while (off < pad.len) : (off += 4096) {
            const p: *volatile u8 = &pad[off];
            p.* = @truncate(off / 4096);
        }
    }
    const resident = try memInfo("VmRSS:");
    const path = if (capture) a[4] else "/bin/true";
    const argv = [_:null]?[*:0]const u8{ path, if (capture) "emit" else null, if (capture) a[5].ptr else null };
    const bytes: usize = if (capture) try std.fmt.parseInt(usize, a[5], 10) else 0;
    const env = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
    const samples = try gpa.alloc(u64, count);
    const start = nowNs();
    for (samples) |*sample| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const before = nowNs();
        switch (try spawn.run(arena.allocator(), .{
            .path = path,
            .argv = &argv,
            .envp = &env,
            .max_out = if (capture) bytes / 2 else 16 << 20,
        })) {
            .no_start => |why| std.debug.panic("no_start {s} {s}", .{ @tagName(why.step), @tagName(why.errno) }),
            .done => |d| {
                defer spawn.freeOutput(d.out);
                defer spawn.freeOutput(d.err);
                if (d.code != 0 or d.timed_out or d.too_much != null) return error.ChildFailed;
                if (d.out.len != bytes / 2 or d.err.len != bytes / 2) return error.BadLength;
                if (capture and (d.out[0] != 'x' or d.err[d.err.len - 1] != 'x')) return error.BadOutput;
            },
        }
        sample.* = nowNs() - before;
    }
    const elapsed = nowNs() - start;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const peak = try memInfo("VmHWM:");
    var storage: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&storage, "{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t-\n", .{
        elapsed, peak, resident, samples[(count - 1) / 2], samples[(count * 95 + 99) / 100 - 1],
        if (capture) bytes else count,
    });
    if (linux.write(1, line.ptr, line.len) != line.len) return error.ResultWrite;
}

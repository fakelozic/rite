//! Exercise the original spawn launch/poll path and materialize two rite Str results.
const std = @import("std");
const spawn = @import("lib/spawn.zig");
const rc = @import("rc.zig");
const cx = @import("lib/ctx.zig");
const linux = std.os.linux;
const mode = @import("capture_mode.zig").mode;

fn printMemory(stage: []const u8, cap: usize, current: usize, copied: usize) void {
    const fd = linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) unreachable;
    defer _ = linux.close(@intCast(fd));
    var buf: [4096]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) unreachable;
    std.debug.print("stage={s} arena_capacity={d} current_cap={d} abandoned_or_moved_cap={d} old_used={d} final_copy={d}", .{
        stage, cap, current, spawn.dead_cap, spawn.dead_used, copied,
    });
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:") or std.mem.startsWith(u8, line, "VmHWM:")) {
            std.debug.print(" {s}", .{line});
        }
    }
    std.debug.print("\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const bytes = try std.fmt.parseInt(usize, args[2], 10);
    spawn.measure = args.len > 3;
    const argv = [_:null]?[*:0]const u8{ args[1], "emit", args[2] };
    const env = [_:null]?[*:0]const u8{};
    const heap = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const a = if (mode == 0) arena.allocator() else heap;
    var d = switch (try spawn.run(a, .{ .path = args[1], .argv = &argv, .envp = &env, .max_out = bytes / 2 })) {
        .no_start => return error.NoStart,
        .done => |d| d,
    };
    defer d.out_buf.deinit(a);
    defer d.err_buf.deinit(a);
    if (d.code != 0 or d.timed_out or d.too_much != null) return error.ChildFailed;
    if (d.out.len != bytes / 2 or d.err.len != bytes / 2) return error.Length;
    if (cx.firstBadUtf8(d.out) != null or cx.firstBadUtf8(d.err) != null) return error.Utf8;
    if (spawn.measure) printMemory("before-copy", arena.queryCapacity(), d.out_buf.capacity + d.err_buf.capacity, 0);
    const stdout = if (mode >= 2) try rc.adoptCapacity(heap, d.out_buf.allocatedSlice(), d.out.len) else try rc.newStr(heap, d.out);
    if (mode >= 2) d.out_buf = .empty;
    defer rc.release(heap, stdout);
    const stderr = if (mode >= 2) try rc.adoptCapacity(heap, d.err_buf.allocatedSlice(), d.err.len) else try rc.newStr(heap, d.err);
    if (mode >= 2) d.err_buf = .empty;
    defer rc.release(heap, stderr);
    if (spawn.measure) printMemory("after-copy", arena.queryCapacity(), d.out_buf.capacity + d.err_buf.capacity, if (mode >= 2) 0 else bytes);
    if (bytes != 0 and (stdout.str[0] != 'x' or stderr.str[stderr.str.len - 1] != 'x')) return error.Content;
    var line: [64]u8 = undefined;
    const msg = try std.fmt.bufPrint(&line, "{d}\n", .{stdout.str.len + stderr.str.len});
    if (linux.write(1, msg.ptr, msg.len) != msg.len) return error.Write;
}

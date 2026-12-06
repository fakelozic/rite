//! The Zig 0.17.1 Linux no-libc public thread path, including mmap, TLS and join.
const std = @import("std");
const linux = std.os.linux;

threadlocal var tls_example: u64 = 17;

fn child(result: *u64) void {
    result.* = tls_example;
    tls_example += 1;
}

fn now() u64 {
    var tp: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &tp)) != .SUCCESS) @panic("clock_gettime");
    return @as(u64, @intCast(tp.sec)) * std.time.ns_per_s + @as(u64, @intCast(tp.nsec));
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const stdout = &writer.interface;
    const iterations = 3000;
    for ([_]usize{ 256 << 10, 8 << 20 }) |stack| {
        var answer: u64 = 0;
        const warm = try std.Thread.spawn(.{ .stack_size = stack }, child, .{&answer});
        warm.join();
        const start = now();
        for (0..iterations) |_| {
            const thread = try std.Thread.spawn(.{ .stack_size = stack }, child, .{&answer});
            thread.join();
            if (answer != 17) return error.BadThreadLocal;
        }
        const ns = now() - start;
        try stdout.print("spawn stack_bytes={d} iterations={d} ns={d}\n", .{ stack, iterations, ns });
    }
    try stdout.flush();
}

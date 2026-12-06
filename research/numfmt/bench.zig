const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const trials = 7;

const ParseCase = struct {
    bits: u64,
    text: []const u8,
};

fn read(io: Io, a: Allocator, dir: []const u8, comptime stem: []const u8, case: []const u8, comptime ext: []const u8) ![]const u8 {
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/" ++ stem ++ "-{s}." ++ ext, .{ dir, case });
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32_000_000));
}

fn significantDigits(text: []const u8) usize {
    var count: usize = 0;
    var held_zeros: usize = 0;
    for (text) |c| switch (c) {
        'e', 'E' => break,
        '0' => if (count != 0) {
            held_zeros += 1;
        },
        '1'...'9' => {
            count += held_zeros + 1;
            held_zeros = 0;
        },
        else => {},
    };
    return @max(count, 1);
}

fn consume(buffer: *[64]u8, text: []const u8) u64 {
    std.mem.doNotOptimizeAway(buffer);
    return text.len + @as(u64, text[0]) + text[text.len - 1];
}

fn word(data: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, data[offset..][0..8], .little);
}

fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).toNanoseconds();
}

fn result(w: *Io.Writer, io: Io, start: i96, op: []const u8, case: []const u8, run: usize, count: usize, check: u64) !void {
    try w.print("op={s} backend=zig-{s} corpus={s} run={d} count={d} ns={d} check={d}\n", .{ op, @tagName(@import("builtin").mode), case, run, count, now(io) - start, check });
}

fn floatRun(w: *Io.Writer, io: Io, case: []const u8, input: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const count = input.len / 16;
    for (0..count) |i| {
        const bits = word(input, 16 * i);
        const text = try std.fmt.float.render(&buffer, @as(f64, @bitCast(bits)), .{});
        const parsed = try std.fmt.parseFloat(f64, text);
        if (@as(u64, @bitCast(parsed)) != bits or significantDigits(text) != word(input, 16 * i + 8)) {
            try w.print("float verification failed bits={x} text={s}\n", .{ bits, text });
            try w.flush();
            return error.InvalidRoundTrip;
        }
    }
    for (0..trials + 1) |run| {
        const start = now(io);
        var check: u64 = 0;
        for (0..count) |i| {
            const x: f64 = @bitCast(word(input, 16 * i));
            const text = std.fmt.float.render(&buffer, x, .{}) catch unreachable;
            check +%= consume(&buffer, text);
        }
        try result(w, io, start, "float", case, run, count, check);
    }
}

fn intRun(w: *Io.Writer, io: Io, case: []const u8, input: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const count = input.len / 8;
    for (0..count) |i| {
        const x: i64 = @bitCast(word(input, 8 * i));
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{x});
        if (try std.fmt.parseInt(i64, text, 10) != x) return error.InvalidInteger;
    }
    for (0..trials + 1) |run| {
        const start = now(io);
        var check: u64 = 0;
        for (0..count) |i| {
            const x: i64 = @bitCast(word(input, 8 * i));
            const text = std.fmt.bufPrint(&buffer, "{d}", .{x}) catch unreachable;
            check +%= consume(&buffer, text);
        }
        try result(w, io, start, "int", case, run, count, check);
    }
}

fn parseRun(w: *Io.Writer, io: Io, a: Allocator, case: []const u8, input: []const u8) !void {
    var cases: std.ArrayList(ParseCase) = .empty;
    defer cases.deinit(a);
    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const bits = try std.fmt.parseInt(u64, line[0..16], 16);
        try cases.append(a, .{ .bits = bits, .text = line[17..] });
    }
    for (cases.items) |entry| {
        const parsed = try std.fmt.parseFloat(f64, entry.text);
        if (@as(u64, @bitCast(parsed)) != entry.bits) {
            try w.print("parse verification failed expected={x} actual={x} text={s}\n", .{
                entry.bits, @as(u64, @bitCast(parsed)), entry.text,
            });
            try w.flush();
            return error.InvalidParse;
        }
    }
    for (0..trials + 1) |run| {
        const start = now(io);
        var check: u64 = 0;
        for (cases.items) |entry| {
            const parsed = std.fmt.parseFloat(f64, entry.text) catch unreachable;
            check +%= @as(u64, @bitCast(parsed));
        }
        try result(w, io, start, "parse", case, run, cases.items.len, check);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = args[1];
    var output_buffer: [4096]u8 = undefined;
    var output = Io.File.stdout().writerStreaming(io, &output_buffer);
    const w = &output.interface;
    for ([_][]const u8{ "short", "wide" }) |case| {
        const floats = try read(io, a, dir, "float", case, "bin");
        defer a.free(floats);
        try floatRun(w, io, case, floats);
        const ints = try read(io, a, dir, "int", case, "bin");
        defer a.free(ints);
        try intRun(w, io, case, ints);
    }
    for ([_][]const u8{ "short", "wide", "hard" }) |case| {
        const decimals = try read(io, a, dir, "parse", case, "txt");
        defer a.free(decimals);
        try parseRun(w, io, a, case, decimals);
    }
    const fixed: [6]f64 = .{ 2.5, -2.5, 2.675, 1.005, 0.125, -0.0 };
    for (fixed, 0..) |value, i| {
        const precision: usize = if (i < 2) 0 else 2;
        var buffer: [400]u8 = undefined;
        const text = try std.fmt.float.render(&buffer, value, .{ .mode = .decimal, .precision = precision });
        try w.print("fixed backend=zig-{s} bits={x} precision={d} out={s}\n", .{ @tagName(@import("builtin").mode), @as(u64, @bitCast(value)), precision, text });
    }
    try w.flush();
}

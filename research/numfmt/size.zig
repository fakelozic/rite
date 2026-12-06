// Export exactly one conversion so the object contains the code and tables it retains.
const std = @import("std");
const Mode = enum { format_float, format_int, parse_float };
const mode: Mode = @fromBackingInt(@intCast(@import("mode").operation));

export fn convert(input: u64, text: [*]u8, len: usize) u64 {
    return switch (mode) {
        .format_float => (std.fmt.float.render(text[0..len], @as(f64, @bitCast(input)), .{}) catch return 0).len,
        .format_int => (std.fmt.bufPrint(text[0..len], "{d}", .{@as(i64, @bitCast(input))}) catch return 0).len,
        .parse_float => @bitCast(std.fmt.parseFloat(f64, text[0..len]) catch return 0),
    };
}

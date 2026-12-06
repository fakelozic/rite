//! `deflate IN OUT`: IN's length (4 bytes, little-endian), then IN compressed with raw deflate
//! (RFC 1951) at the best level. For the docs bundle built into `rite` (build.zig): 592 KB of
//! HTML becomes about 50 KB, and `rite --docs` inflates it with std.compress.flate into one
//! buffer of that length when it serves the docs (src/docs.zig). Raw, without a gzip header or
//! checksum: the bytes are built into the binary, so they can't be damaged apart from it.

const std = @import("std");
const flate = std.compress.flate;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const data = try cwd.readFileAlloc(io, args[1], a, .limited(64 << 20));
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .little);
    const out = try std.mem.concat(a, u8, &.{ &len, try deflate(a, data) });
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out });
}

pub fn deflate(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 64 << 10);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var c = try flate.Compress.init(&out.writer, window, .raw, .best);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

test "what deflate writes, flate's decompressor reads back the same" {
    const t = std.testing;
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    for (0..5000) |i| try text.writer.print("<p>page {d}: the docs repeat a lot</p>\n", .{i % 37});
    const packed_ = try deflate(t.allocator, text.written());
    defer t.allocator.free(packed_);
    try t.expect(packed_.len * 10 < text.written().len);
    var in: std.Io.Reader = .fixed(packed_);
    var back: std.Io.Writer.Allocating = .init(t.allocator);
    defer back.deinit();
    var d: flate.Decompress = .init(&in, .raw, &.{});
    _ = try d.reader.streamRemaining(&back.writer);
    try t.expectEqualStrings(text.written(), back.written());
}

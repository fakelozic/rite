//! Editor positions (0-based line + character) and byte offsets, both ways. A `Lines` table is
//! built once per document version. Lines end at `\n`, `\r\n` or a lone `\r`, as editors count
//! them. A character is counted in UTF-16 code units (the LSP default) or in UTF-8 bytes,
//! whichever the client and server agreed on. Every input is clamped, never trusted: a line past
//! the end is the end of the text, a character past the end of its line is the line's end, and
//! a position inside a character (half of a surrogate pair) moves to that character's start.

const std = @import("std");

pub const Encoding = enum { utf8, utf16 };

pub const Position = struct { line: u32, character: u32 };

pub const Lines = struct {
    text: []const u8,
    /// byte offset where each line starts; `starts[0]` is 0
    starts: []const u32,

    pub fn init(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Lines {
        var starts: std.ArrayList(u32) = .empty;
        try starts.append(arena, 0);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '\n') {
                try starts.append(arena, @intCast(i + 1));
            } else if (c == '\r') {
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                try starts.append(arena, @intCast(i + 1));
            }
        }
        return .{ .text = text, .starts = try starts.toOwnedSlice(arena) };
    }

    /// Where line `line`'s text ends (before its line break).
    fn lineEnd(l: Lines, line: usize) u32 {
        if (line + 1 >= l.starts.len) return @intCast(l.text.len);
        var e = l.starts[line + 1];
        if (e > 0 and l.text[e - 1] == '\n') e -= 1;
        if (e > l.starts[line] and l.text[e - 1] == '\r') e -= 1;
        return e;
    }

    /// The byte offset of an editor position, clamped to the text.
    pub fn offset(l: Lines, p: Position, enc: Encoding) u32 {
        if (p.line >= l.starts.len) return @intCast(l.text.len);
        var i: u32 = l.starts[p.line];
        const end = l.lineEnd(p.line);
        var units: u32 = 0;
        while (i < end) {
            const n = charLen(l.text[i..end]);
            const w: u32 = switch (enc) {
                .utf8 => n,
                .utf16 => if (n == 4) 2 else 1,
            };
            if (units + w > p.character) break;
            units += w;
            i += n;
        }
        return i;
    }

    /// The editor position of byte `off` (clamped to the text, and moved back to the start of
    /// the character it is in).
    pub fn position(l: Lines, off: u32, enc: Encoding) Position {
        const o: u32 = @min(off, @as(u32, @intCast(l.text.len)));
        // the last line that starts at or before `o`
        var lo: usize = 0;
        var hi: usize = l.starts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (l.starts[mid] <= o) lo = mid else hi = mid;
        }
        const end = @min(o, l.lineEnd(lo));
        var i: u32 = l.starts[lo];
        var units: u32 = 0;
        while (i < end) {
            // the character's own length (not cut at `end`), so an offset inside a character
            // stops at its start; a stray byte is a character of its own, as in `offset`
            const n = charLen(l.text[i..]);
            if (i + n > end) break;
            units += switch (enc) {
                .utf8 => n,
                .utf16 => if (n == 4) 2 else 1,
            };
            i += n;
        }
        return .{ .line = @intCast(lo), .character = units };
    }
};

/// Bytes in the UTF-8 character at the start of `s` (1 for a byte that doesn't start a whole,
/// valid character, so broken text still moves forward one byte at a time).
fn charLen(s: []const u8) u32 {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return 1;
    if (n > s.len) return 1;
    _ = std.unicode.utf8Decode(s[0..n]) catch return 1;
    return n;
}

const testing = std.testing;

test "utf-16 and utf-8 columns with é € 🦀 and CRLF" {
    const a = testing.allocator;
    // é = 2 bytes / 1 unit, € = 3 bytes / 1 unit, 🦀 = 4 bytes / 2 units
    const text = "let s = \"é€🦀\"\r\nx\ry\n";
    const l = try Lines.init(a, text);
    defer a.free(l.starts);
    try testing.expectEqual(@as(usize, 4), l.starts.len);
    const crab = std.mem.find(u8, text, "🦀").?;
    const after = crab + 4;
    // utf-16: `let s = "` is 9 units, é 1, € 1, 🦀 2
    try testing.expectEqual(Position{ .line = 0, .character = 11 }, l.position(@intCast(crab), .utf16));
    try testing.expectEqual(Position{ .line = 0, .character = 13 }, l.position(@intCast(after), .utf16));
    try testing.expectEqual(Position{ .line = 0, .character = 14 }, l.position(@intCast(crab), .utf8));
    try testing.expectEqual(@as(u32, @intCast(crab)), l.offset(.{ .line = 0, .character = 11 }, .utf16));
    try testing.expectEqual(@as(u32, @intCast(after)), l.offset(.{ .line = 0, .character = 13 }, .utf16));
    try testing.expectEqual(@as(u32, @intCast(crab)), l.offset(.{ .line = 0, .character = 14 }, .utf8));
    // half of the surrogate pair, or the middle of a UTF-8 sequence: the character's start
    try testing.expectEqual(@as(u32, @intCast(crab)), l.offset(.{ .line = 0, .character = 12 }, .utf16));
    try testing.expectEqual(@as(u32, @intCast(crab)), l.offset(.{ .line = 0, .character = 15 }, .utf8));
    try testing.expectEqual(Position{ .line = 0, .character = 11 }, l.position(@intCast(crab + 2), .utf16));
    // past the end of a line: the line's end, before `\r\n`
    const eol: u32 = @intCast(std.mem.find(u8, text, "\r\n").?);
    try testing.expectEqual(eol, l.offset(.{ .line = 0, .character = 999 }, .utf16));
    // an offset between `\r` and `\n` is the end of the line
    try testing.expectEqual(Position{ .line = 0, .character = 14 }, l.position(eol + 1, .utf16));
    // a lone `\r` ends a line too
    try testing.expectEqual(Position{ .line = 1, .character = 0 }, l.position(eol + 2, .utf16));
    try testing.expectEqual(Position{ .line = 2, .character = 0 }, l.position(eol + 4, .utf16));
    try testing.expectEqual(eol + 4, l.offset(.{ .line = 2, .character = 0 }, .utf16));
    // past the last line: the end of the text; the empty last line exists
    try testing.expectEqual(@as(u32, @intCast(text.len)), l.offset(.{ .line = 3, .character = 5 }, .utf16));
    try testing.expectEqual(@as(u32, @intCast(text.len)), l.offset(.{ .line = 99, .character = 0 }, .utf16));
    try testing.expectEqual(Position{ .line = 3, .character = 0 }, l.position(999, .utf16));
}

test "empty text and broken UTF-8" {
    const a = testing.allocator;
    const l = try Lines.init(a, "");
    defer a.free(l.starts);
    try testing.expectEqual(@as(u32, 0), l.offset(.{ .line = 0, .character = 3 }, .utf16));
    try testing.expectEqual(Position{ .line = 0, .character = 0 }, l.position(5, .utf8));
    const b = try Lines.init(a, "a\xffb\xe2\x82");
    defer a.free(b.starts);
    try testing.expectEqual(Position{ .line = 0, .character = 3 }, b.position(3, .utf16));
    try testing.expectEqual(@as(u32, 5), b.offset(.{ .line = 0, .character = 9 }, .utf16));
}

test "stray continuation bytes at a line's start stay on that line" {
    const a = testing.allocator;
    // invalid UTF-8 (only a file from disk can hold it): each stray byte is one character
    const text = "a\n\x80\x80b\n";
    const l = try Lines.init(a, text);
    defer a.free(l.starts);
    try testing.expectEqual(Position{ .line = 1, .character = 0 }, l.position(2, .utf16));
    try testing.expectEqual(Position{ .line = 1, .character = 1 }, l.position(3, .utf16));
    try testing.expectEqual(Position{ .line = 1, .character = 2 }, l.position(4, .utf8));
    for (0..text.len + 1) |o| {
        const off: u32 = @intCast(o);
        try testing.expectEqual(off, l.offset(l.position(off, .utf16), .utf16));
    }
}

//! Text that isn't clean Unicode, at the JSON boundary, both ways.
//! - In: VS Code's `JSON.stringify` writes a lone UTF-16 surrogate (half of an emoji, left in a
//!   buffer mid-edit) as `\ud83d`, and `std.json` refuses the whole message for it. `fixSurrogates`
//!   rewrites each unpaired `\uD800`-`\uDFFF` escape to `�` in place: one UTF-16 unit for
//!   one, so every position the client sends still lines up.
//! - Out: `std.json.Stringify.write` writes a `[]const u8` that isn't valid UTF-8 as an ARRAY of
//!   numbers, which no client reads as text. Paths (percent-decoded from a URI) and file contents
//!   can hold any bytes, so every text field goes through `writeText`, which writes a JSON string
//!   with each invalid sequence replaced by U+FFFD.

const std = @import("std");
const Stringify = std.json.Stringify;
const Writer = std.Io.Writer;

/// Rewrites every unpaired surrogate escape in the JSON text `body` to `�` (same length).
pub fn fixSurrogates(body: []u8) void {
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] != '\\') {
            i += 1;
            continue;
        }
        const unit = escapedUnit(body, i) orelse {
            i += 2; // `\"`, `\\`, `\n`, ...: the escaped character is never a backslash itself
            continue;
        };
        switch (unit) {
            0xD800...0xDBFF => if (escapedUnit(body, i + 6)) |next| if (next >= 0xDC00 and next <= 0xDFFF) {
                i += 12; // a whole pair
                continue;
            },
            0xDC00...0xDFFF => {},
            else => {
                i += 6;
                continue;
            },
        }
        @memcpy(body[i + 2 .. i + 6], "FFFD");
        i += 6;
    }
}

/// The code unit of a `\uXXXX` escape starting at `body[i]`, or null if there is none there.
fn escapedUnit(body: []const u8, i: usize) ?u16 {
    if (i + 6 > body.len or body[i] != '\\' or body[i + 1] != 'u') return null;
    return std.fmt.parseInt(u16, body[i + 2 .. i + 6], 16) catch null;
}

/// Writes `s` as a JSON string; any bytes that aren't valid UTF-8 become U+FFFD.
pub fn writeText(js: *Stringify, s: []const u8) Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(s)) return js.write(s);
    try js.beginWriteRaw();
    const w = js.writer;
    try w.writeByte('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (validAt(s[i..])) |n| {
            i += n;
            continue;
        }
        try Stringify.encodeJsonStringChars(s[start..i], js.options, w);
        try Stringify.encodeJsonStringChars("\u{FFFD}", js.options, w);
        i += 1;
        start = i;
    }
    try Stringify.encodeJsonStringChars(s[start..], js.options, w);
    try w.writeByte('"');
    js.endWriteRaw();
}

/// The length of the valid UTF-8 character at the start of `s`, or null.
fn validAt(s: []const u8) ?usize {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    _ = std.unicode.utf8Decode(s[0..n]) catch return null;
    return n;
}

const testing = std.testing;

test "fixSurrogates: lone halves become U+FFFD, pairs and other escapes stay" {
    var buf = "{\"t\":\"a\\ud83d b\\ud83d\\ude00 c\\ude00 \\\\ud83d \\u00e9\\ud83d\"}".*;
    fixSurrogates(&buf);
    try testing.expectEqualStrings("{\"t\":\"a\\uFFFD b\\ud83d\\ude00 c\\uFFFD \\\\ud83d \\u00e9\\uFFFD\"}", &buf);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, &buf, .{});
    defer v.deinit();
    try testing.expectEqualStrings("a\u{FFFD} b\u{1F600} c\u{FFFD} \\ud83d \u{e9}\u{FFFD}", v.value.object.get("t").?.string);
    // cut short at the end: left alone (the parser reports it)
    var short = "\"\\ud8".*;
    fixSurrogates(&short);
    try testing.expectEqualStrings("\"\\ud8", &short);
}

test "writeText: a string, never an array, with bad bytes as U+FFFD" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var js: Stringify = .{ .writer = &aw.writer };
    try js.beginArray();
    try writeText(&js, "caf\xe9 \"q\"");
    try writeText(&js, "ok é");
    try writeText(&js, "\xe2\x82");
    try js.endArray();
    try testing.expectEqualStrings("[\"caf\u{FFFD} \\\"q\\\"\",\"ok é\",\"\u{FFFD}\u{FFFD}\"]", aw.written());
}

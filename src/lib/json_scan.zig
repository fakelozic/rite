//! The words of JSON for json.zig's decoder: strings (escapes decoded), numbers, `true`,
//! `false`, `null`, and the one spelling of an Int map key. Each reads at `d.i` and moves past
//! what it read; a problem is a syntax error at the place it starts.

const std = @import("std");
const json = @import("json.zig");
const msg = @import("json_msg.zig");
const I = @import("../interp.zig");

const Dec = json.Dec;
const EvalError = I.EvalError;

pub fn ws(d: *Dec) void {
    while (d.i < d.s.len) : (d.i += 1) switch (d.s[d.i]) {
        ' ', '\t', '\n', '\r' => {},
        else => return,
    };
}

pub const Word = enum {
    true_,
    false_,
    null_,
    pub fn len(w: Word) usize {
        return if (w == .false_) 5 else 4;
    }
};

/// `true`, `false` or `null` at `d.i` (not consumed); anything else is a syntax error.
pub fn word(d: *Dec) EvalError!Word {
    const rest = d.s[d.i..];
    inline for (.{ "true", "false", "null" }, .{ Word.true_, Word.false_, Word.null_ }) |lit, wd| {
        if (msg.isWord(rest, lit)) return wd;
    }
    var n: usize = 0;
    while (n < rest.len and n < 20 and std.ascii.isAlphabetic(rest[n])) n += 1;
    const fix = if (n > 0 and (std.mem.eql(u8, rest[0..n], "NaN") or std.mem.eql(u8, rest[0..n], "Infinity")))
        "; JSON has no NaN or Infinity"
    else if (n > 0 and (std.mem.eql(u8, rest[0..n], "True") or std.mem.eql(u8, rest[0..n], "False") or std.mem.eql(u8, rest[0..n], "None")))
        "; JSON writes `true`, `false` and `null`"
    else
        "";
    return d.syntax(d.i, "expected a value, got {f}{s}", .{ d.got(d.i), fix });
}

pub const Num = struct { text: []const u8, frac: bool };

/// A number at `d.i` (consumed): `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
pub fn number(d: *Dec) EvalError!Num {
    const start = d.i;
    var frac = false;
    if (d.s[d.i] == '-') d.i += 1;
    if (d.i < d.s.len and d.s[d.i] == '0') {
        d.i += 1;
        if (d.i < d.s.len and std.ascii.isDigit(d.s[d.i])) return d.syntax(start, "a number can't start with 0 (`{s}`)", .{d.s[start .. d.i + 1]});
    } else if (!try digits(d)) return d.syntax(start, "expected a number, got `-`", .{});
    if (d.i < d.s.len and d.s[d.i] == '.') {
        d.i += 1;
        frac = true;
        if (!try digits(d)) return d.syntax(d.i, "expected digits after the `.` of a number", .{});
    }
    if (d.i < d.s.len and (d.s[d.i] == 'e' or d.s[d.i] == 'E')) {
        d.i += 1;
        frac = true;
        if (d.i < d.s.len and (d.s[d.i] == '+' or d.s[d.i] == '-')) d.i += 1;
        if (!try digits(d)) return d.syntax(d.i, "expected digits after the `e` of a number", .{});
    }
    return .{ .text = d.s[start..d.i], .frac = frac };
}

fn digits(d: *Dec) EvalError!bool {
    const start = d.i;
    while (d.i < d.s.len and std.ascii.isDigit(d.s[d.i])) d.i += 1;
    return d.i > start;
}

/// The string at `d.i` (consumed), its escapes decoded. Without escapes it is a slice of the
/// text. With escapes it is in `d.esc`, one buffer for every string of the call, so it lasts
/// only until the next string is read; a `key` is copied on into the open object's key memory
/// (`Dec.keyText`), where it lasts while that object is read.
pub fn string(d: *Dec, comptime key: bool) EvalError![]const u8 {
    const start = d.i;
    d.i += 1;
    var plain = true;
    var run_start = d.i;
    while (true) {
        if (d.i >= d.s.len) return d.syntax(start, "this string never ends (no closing `\"`)", .{});
        const ch = d.s[d.i];
        if (ch == '"') break;
        if (ch < 0x20) return d.syntax(d.i, "a string can't hold a raw control character (byte 0x{x:0>2}); write it escaped, like `\\n`", .{ch});
        if (ch != '\\') {
            d.i += 1;
            continue;
        }
        if (plain) d.esc.clearRetainingCapacity();
        plain = false;
        try d.esc.appendSlice(d.heap(), d.s[run_start..d.i]);
        try escape(d);
        run_start = d.i;
    }
    const end = d.i;
    d.i += 1;
    if (plain) return d.s[start + 1 .. end];
    try d.esc.appendSlice(d.heap(), d.s[run_start..end]);
    if (key) return d.keyText(d.esc.items);
    return d.esc.items;
}

/// The escape at `d.i` (a `\`), consumed, its character added to `d.esc`.
fn escape(d: *Dec) EvalError!void {
    const at = d.i;
    if (d.i + 1 >= d.s.len) return d.syntax(at, "this string never ends (no closing `\"`)", .{});
    const e = d.s[d.i + 1];
    d.i += 2;
    const simple: ?u8 = switch (e) {
        '"' => '"',
        '\\' => '\\',
        '/' => '/',
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => null,
        else => {
            const n = std.unicode.utf8ByteSequenceLength(e) catch 1;
            return d.syntax(at, "unknown escape `\\{f}`; JSON has \\\" \\\\ \\/ \\b \\f \\n \\r \\t \\uXXXX", .{msg.Raw{ .s = d.s[at + 1 .. @min(d.s.len, at + 1 + n)] }});
        },
    };
    if (simple) |b| return d.esc.append(d.heap(), b);
    var cp: u21 = try hex4(d, at);
    if (cp >= 0xD800 and cp <= 0xDBFF) {
        // a high surrogate must be followed by a low one: `😀`
        if (d.i + 1 < d.s.len and d.s[d.i] == '\\' and d.s[d.i + 1] == 'u') {
            const save = d.i;
            d.i += 2;
            const lo = try hex4(d, save);
            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            } else return d.syntax(at, "lone surrogate `{s}` (a \\uD800-\\uDBFF escape must be followed by \\uDC00-\\uDFFF)", .{d.s[at .. at + 6]});
        } else return d.syntax(at, "lone surrogate `{s}` (a \\uD800-\\uDBFF escape must be followed by \\uDC00-\\uDFFF)", .{d.s[at .. at + 6]});
    } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
        return d.syntax(at, "lone surrogate `{s}` (a \\uDC00-\\uDFFF escape must follow \\uD800-\\uDBFF)", .{d.s[at .. at + 6]});
    }
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try d.esc.appendSlice(d.heap(), buf[0..n]);
}

fn hex4(d: *Dec, at: usize) EvalError!u21 {
    var v: u21 = 0;
    for (0..4) |k| {
        const ch = if (d.i + k < d.s.len) d.s[d.i + k] else 0;
        const h = std.fmt.charToDigit(ch, 16) catch return d.syntax(at, "`\\u` needs 4 hex digits", .{});
        v = v * 16 + h;
    }
    d.i += 4;
    return v;
}

/// Read past the value at `d.i` (a key nothing reads), checking that it is JSON.
pub fn skip(d: *Dec) EvalError!void {
    d.ws();
    if (d.i >= d.s.len) return d.syntax(d.i, "expected a value, got the end of the text", .{});
    switch (d.s[d.i]) {
        '{' => {
            try d.open(true);
            var first = true;
            while (try d.nextKey(first)) |k| : (first = false) {
                try d.unreadKey(k);
                try d.path.append(d.tmp(), .{ .key = k.text });
                try skip(d);
                _ = d.path.pop();
            }
        },
        '[' => {
            try d.open(false);
            var n: usize = 0;
            while (try d.nextItem(n == 0)) : (n += 1) {
                try d.path.append(d.tmp(), .{ .index = n });
                try skip(d);
                _ = d.path.pop();
            }
        },
        '"' => _ = try string(d, false),
        '-', '0'...'9' => _ = try number(d),
        else => d.i += (try word(d)).len(),
    }
}

/// `-?(0|[1-9][0-9]*)` that fits in an Int, `-0` excluded: the one spelling of an Int key.
pub fn strictInt(s: []const u8) ?i64 {
    const ds = if (std.mem.startsWith(u8, s, "-")) s[1..] else s;
    if (ds.len == 0 or (ds[0] == '0' and (ds.len > 1 or s.len > 1))) return null;
    for (ds) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

test "Int keys have one spelling" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 12), strictInt("12"));
    try t.expectEqual(@as(?i64, -3), strictInt("-3"));
    try t.expectEqual(@as(?i64, 0), strictInt("0"));
    for ([_][]const u8{ "01", "-0", "+1", "", "-", "1.0", "1e2", " 1", "99999999999999999999" }) |s| try t.expectEqual(@as(?i64, null), strictInt(s));
}

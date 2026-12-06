//! How `json.decode` and `json.encode` describe a problem: where it is in the data
//! (`.items[3].size`) and in the text (line, column), what the text has there (`string "12"`), and
//! what the type wanted (`Config (an object)`). `syntax`, `wrong` and `mismatch` end the decoder's
//! call with such a message.

const std = @import("std");
const T = @import("../types.zig");
const V = @import("../value.zig");
const I = @import("../interp.zig");
const Dec = @import("json.zig").Dec;

const EvalError = I.EvalError;

/// `json: line 3, column 9: <what>`: the text isn't JSON.
pub fn syntax(d: *Dec, at: usize, comptime fmt: []const u8, args: anytype) EvalError {
    var aw: std.Io.Writer.Allocating = .init(d.tmp());
    const lc = lineCol(d.s, at);
    aw.writer.print("json: line {d}, column {d}: " ++ fmt, .{ lc[0], lc[1] } ++ args) catch {};
    return d.c.it.failAt(d.c.e.span, .invalid, aw.written());
}

/// `json: .items[3].size: <what> (line 4, column 17)`: the JSON doesn't fit the type; `fix`
/// (may be empty) follows after `; `.
pub fn wrong(d: *Dec, at: usize, fix: []const u8, comptime fmt: []const u8, args: anytype) EvalError {
    var aw: std.Io.Writer.Allocating = .init(d.tmp());
    const w = &aw.writer;
    const lc = lineCol(d.s, at);
    w.writeAll("json: ") catch {};
    if (d.path.items.len > 0) {
        writePath(w, d.path.items) catch {};
        w.writeAll(": ") catch {};
    }
    w.print(fmt, args) catch {};
    w.print(" (line {d}, column {d})", .{ lc[0], lc[1] }) catch {};
    if (fix.len > 0) w.print("; {s}", .{fix}) catch {};
    return d.c.it.failAt(d.c.e.span, .invalid, aw.written());
}

/// `expected Config (an object), got an array`
pub fn mismatch(d: *Dec, at: usize, t: T.Id, fix: []const u8) EvalError {
    return d.wrong(at, fix, "expected {f}, got {f}", .{ Want{ .types = d.types, .a = d.tmp(), .t = t }, d.got(at) });
}


/// A step of the way to a value: a key of an object or an index of an array.
pub const Seg = union(enum) { key: []const u8, index: usize };

/// `.items[3].size`; a key that isn't a name is written `["Content-Type"]`.
pub fn writePath(w: *std.Io.Writer, path: []const Seg) !void {
    for (path) |s| switch (s) {
        .index => |i| try w.print("[{d}]", .{i}),
        .key => |k| if (isName(k)) try w.print(".{s}", .{k}) else {
            try w.writeByte('[');
            try V.writeQuoted(w, k);
            try w.writeByte(']');
        },
    };
}

fn isName(k: []const u8) bool {
    if (k.len == 0 or std.ascii.isDigit(k[0])) return false;
    for (k) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

/// `lit` (`null`, `true`, `false`) as a whole word at the start of `rest`: `nullify` isn't `null`.
pub fn isWord(rest: []const u8, lit: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, lit)) return false;
    return rest.len == lit.len or !(std.ascii.isAlphanumeric(rest[lit.len]) or rest[lit.len] == '_');
}

/// Line and column (in characters) of byte `at`, from 1; a byte-order mark at the start takes
/// no column.
pub fn lineCol(s: []const u8, at: usize) [2]usize {
    var line: usize = 1;
    var col: usize = 1;
    const from: usize = if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) @min(3, at) else 0;
    for (s[from..@min(at, s.len)]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else if (ch & 0xC0 != 0x80) col += 1;
    }
    return .{ line, col };
}

pub const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try V.writeQuoted(w, cut(q.s));
    }
};

/// At most 40 characters of `s`, `...` after a cut.
fn cut(s: []const u8) []const u8 {
    var n: usize = 0;
    for (s, 0..) |ch, i| {
        if (ch & 0xC0 == 0x80) continue;
        if (n == 40) return s[0..i];
        n += 1;
    }
    return s;
}

/// Text of the JSON as written, for a message: control characters (a raw line break inside an
/// unfinished string) become `\n` / `\u0001`, so a message stays on one line.
pub const Raw = struct {
    s: []const u8,
    pub fn format(r: Raw, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (r.s) |ch| switch (ch) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{ch}),
            else => try w.writeByte(ch),
        };
    }
};

/// What the text has at `i`, for messages: `string "12"`, `number 1.5`, `an object`, `` `]` ``.
pub const Got = struct {
    s: []const u8,
    i: usize,
    pub fn format(g: Got, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (g.i >= g.s.len) return w.writeAll("the end of the text");
        const rest = g.s[g.i..];
        switch (rest[0]) {
            '{' => try w.writeAll("an object"),
            '[' => try w.writeAll("an array"),
            '"' => {
                var j: usize = 1;
                while (j < rest.len and rest[j] != '"') j += if (rest[j] == '\\') 2 else 1;
                const body = rest[1..@min(j, rest.len)];
                const c = cut(body);
                try w.print("string \"{f}{s}\"", .{ Raw{ .s = c }, if (c.len < body.len) "..." else "" });
            },
            '-', '0'...'9' => {
                var j: usize = 0;
                while (j < rest.len and (std.ascii.isDigit(rest[j]) or std.mem.indexOfScalar(u8, ".eE+-", rest[j]) != null)) j += 1;
                try w.print("number {f}", .{Raw{ .s = cut(rest[0..j]) }});
            },
            else => {
                for ([_][]const u8{ "true", "false", "null" }) |lit| if (isWord(rest, lit)) return w.writeAll(lit);
                var n: usize = 0;
                while (n < rest.len and n < 20 and std.ascii.isAlphabetic(rest[n])) n += 1;
                if (n == 0) n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
                try w.print("`{f}`", .{Raw{ .s = rest[0..@min(n, rest.len)] }});
            },
        }
    }
};

/// The type a value should have, with its JSON shape: `Config (an object)`.
pub const Want = struct {
    types: *const T.Table,
    /// for the type's name
    a: std.mem.Allocator,
    t: T.Id,
    pub fn format(x: Want, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const types = x.types;
        try w.writeAll(types.name(x.a, x.t));
        switch (types.get(x.t)) {
            .struct_, .map => try w.writeAll(" (an object)"),
            .list => try w.writeAll(" (an array)"),
            .enum_ => |ei| {
                try w.writeAll(" (one of ");
                for (types.enums.items[ei].variants, 0..) |v, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("\"{s}\"", .{v.name});
                }
                try w.writeByte(')');
            },
            else => {},
        }
    }
};

test "line and column count characters; cuts at 40 characters" {
    const t = std.testing;
    try t.expectEqual([2]usize{ 1, 1 }, lineCol("abc", 0));
    try t.expectEqual([2]usize{ 2, 3 }, lineCol("a\néé", 5));
    try t.expectEqual([2]usize{ 1, 2 }, lineCol("\xEF\xBB\xBF{x", 4));
    const xs: [50]u8 = @splat('x');
    try t.expectEqual(@as(usize, 40), cut(&xs).len);
    var es: [100]u8 = undefined;
    for (0..50) |k| @memcpy(es[2 * k ..][0..2], "é");
    try t.expectEqual(@as(usize, 80), cut(&es).len);
    try t.expect(isName("port_2") and !isName("Content-Type") and !isName("2x") and !isName(""));
}

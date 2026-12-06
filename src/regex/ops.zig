//! The operations that walk every match (`regex.zig` `Iter`, one work budget per call):
//! `replace` with literal text, `replace_expand` with a template (`$<1>`, `$<name>`, `$$`), and
//! `split`. Their results match Go's `ReplaceAllLiteralString`, `ReplaceAllString` (for the
//! template forms rite accepts) and `Split(s, -1)`, except that splitting an empty text always
//! gives one empty field (Go gives none for an empty pattern).
//!
//! Results are capped: `replace` and `replace_expand` make at most `max_output` bytes, and
//! `find_all` and `split` (`lib/regex.zig`) build at most `max_result_bytes` of values. The
//! output of a replace grows in one heap buffer (`Out`): a big buffer grows in place (mremap),
//! so the peak is the output itself, and the caller can turn the buffer into the result
//! without copying it.

const std = @import("std");
const rx = @import("regex.zig");

const Allocator = std.mem.Allocator;

/// The most bytes `replace` and `replace_expand` make.
pub const max_output: usize = 1 << 30;
/// The most memory the values `find_all` and `split` give back may take, counted as each
/// value's size (`lib/regex.zig`).
pub const max_result_bytes: usize = 1 << 30;

pub const Error = Allocator.Error || error{ Limit, TooLong };

/// A replace's output: 8-byte aligned, so a string header can sit in front of the text.
pub const Out = std.array_list.Aligned(u8, .of(u64));

/// Every match of `r` in `hay` replaced by `with`, taken as plain text, appended to `out` (in
/// `gpa`): at most `max` bytes.
pub fn replace(gpa: Allocator, out: *Out, r: *rx.Regex, hay: []const u8, with: []const u8, max: usize) Error!void {
    var w: Writer = .{ .gpa = gpa, .out = out, .end = out.items.len +| max };
    var it = r.iter(hay, false);
    var last: usize = 0;
    while (try it.next()) |m| {
        try w.put(hay[last..m[0]]);
        try w.put(with);
        last = m[1];
    }
    try w.put(hay[last..]);
}

const Writer = struct {
    gpa: Allocator,
    out: *Out,
    /// `out` may grow up to this length
    end: usize,

    fn put(w: *Writer, s: []const u8) Error!void {
        if (s.len > w.end - w.out.items.len) return error.TooLong;
        try w.out.appendSlice(w.gpa, s);
    }
};

/// A parsed `replace_expand` template.
pub const Template = struct {
    parts: []const Part,

    pub const Part = union(enum) { text: []const u8, group: u32 };

    /// What is wrong with a template, and where (byte offsets into it).
    pub const Bad = struct { start: usize, end: usize, msg: []const u8, fix: []const u8 };

    pub const Parsed = union(enum) { ok: Template, bad: Bad };

    /// Parse `t` for `p`'s groups: `$<1>`, `$<name>`, `$$` for a `$`; anything else after `$` is
    /// an error. Not Go's `${1}`: in a rite string `{...}` puts a value in, so `"${1}"` would be
    /// `$1`, and Go reads `$1x` as the group named `1x`, which rite refuses to guess.
    pub fn parse(a: Allocator, p: *const rx.Program, t: []const u8) Allocator.Error!Parsed {
        var parts: std.ArrayList(Part) = .empty;
        var lit: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < t.len) {
            if (t[i] != '$') {
                try lit.append(a, t[i]);
                i += 1;
                continue;
            }
            if (i + 1 < t.len and t[i + 1] == '$') {
                try lit.append(a, '$');
                i += 2;
                continue;
            }
            if (i + 1 >= t.len or t[i + 1] != '<') {
                var end = @min(i + 2, t.len);
                while (end < t.len and end > i + 1 and std.ascii.isDigit(t[end - 1]) and std.ascii.isDigit(t[end])) end += 1;
                const fix = if (end > i + 1 and std.ascii.isDigit(t[i + 1]))
                    try std.fmt.allocPrint(a, "write the group as `$<{s}>`, and `$$` for a `$`", .{t[i + 1 .. end]})
                else
                    "write a group as `$<1>` or `$<name>`, and `$$` for a `$`";
                return .{ .bad = .{ .start = i, .end = end, .msg = try std.fmt.allocPrint(a, "`{s}` isn't a group reference", .{t[i..end]}), .fix = fix } };
            }
            const close = std.mem.indexOfScalarPos(u8, t, i + 2, '>') orelse
                return .{ .bad = .{ .start = i, .end = i + 2, .msg = try a.dupe(u8, "this `$<` is never closed"), .fix = "close it with `>`: `$<1>`" } };
            const ref = t[i + 2 .. close];
            const g: u32 = if (std.fmt.parseInt(u32, ref, 10)) |n| blk: {
                if (n > p.ngroups) return .{ .bad = .{ .start = i, .end = close + 1, .msg = try std.fmt.allocPrint(a, "`$<{s}>`: the pattern has {d} group(s)", .{ ref, p.ngroups }), .fix = "use a group the pattern has; `$<0>` is the whole match" } };
                break :blk n;
            } else |_| p.groupIndex(ref) orelse
                return .{ .bad = .{ .start = i, .end = close + 1, .msg = try std.fmt.allocPrint(a, "the pattern has no group named `{s}`", .{ref}), .fix = "name the group in the pattern: `(?P<name>...)`" } };
            if (lit.items.len > 0) try parts.append(a, .{ .text = try lit.toOwnedSlice(a) });
            try parts.append(a, .{ .group = g });
            i = close + 1;
        }
        if (lit.items.len > 0) try parts.append(a, .{ .text = try lit.toOwnedSlice(a) });
        return .{ .ok = .{ .parts = parts.items } };
    }
};

/// Every match replaced by `t` with its groups filled in (a group that took no part is
/// empty), appended to `out` (in `gpa`): at most `max` bytes.
pub fn replaceExpand(gpa: Allocator, out: *Out, r: *rx.Regex, hay: []const u8, t: Template, max: usize) Error!void {
    var w: Writer = .{ .gpa = gpa, .out = out, .end = out.items.len +| max };
    var it = r.iter(hay, true);
    var last: usize = 0;
    while (try it.next()) |m| {
        try w.put(hay[last..m[0]]);
        for (t.parts) |part| switch (part) {
            .text => |s| try w.put(s),
            .group => |g| if (m[2 * g] != rx.none) try w.put(hay[m[2 * g]..m[2 * g + 1]]),
        };
        last = m[1];
    }
    try w.put(hay[last..]);
}

/// The text between the matches, by Go's `Split(s, -1)` rules: a match that ends at byte 0 (an
/// empty match at the start) adds no field before it, and the text after the last match is a
/// field unless that match starts at the very end (an empty match there). So a match that takes
/// characters at either end gives an empty field there, and an empty match gives none. The empty
/// text gives one empty field (Go gives none when the pattern can match it). Fields are slices
/// of `hay`, one at a time, so the caller builds its result with nothing in between.
pub const Split = struct {
    it: rx.Iter,
    hay: []const u8,
    beg: usize = 0,
    end: usize = 0,
    state: enum { walking, last, done } = .walking,

    pub fn init(r: *rx.Regex, hay: []const u8) Split {
        return .{ .it = r.iter(hay, false), .hay = hay, .state = if (hay.len == 0) .last else .walking };
    }

    pub fn next(s: *Split) error{Limit}!?[]const u8 {
        while (s.state == .walking) {
            const m = try s.it.next() orelse {
                s.state = .last;
                break;
            };
            const field = s.hay[s.beg..m[0]];
            s.end = m[0];
            s.beg = m[1];
            if (m[1] != 0) return field;
        }
        if (s.state == .last) {
            s.state = .done;
            if (s.hay.len == 0 or s.end != s.hay.len) return s.hay[s.beg..];
        }
        return null;
    }
};

/// Every field of `split`, into `fields` (for tests and the fuzzer).
pub fn splitAll(a: Allocator, fields: *std.ArrayList([]const u8), r: *rx.Regex, hay: []const u8) (Allocator.Error || error{Limit})!void {
    var sp: Split = .init(r, hay);
    while (try sp.next()) |f| try fields.append(a, f);
}

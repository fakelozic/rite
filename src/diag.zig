//! Diagnostics: every problem has a code, an exact span, a message and (when we know one) a fix.
//! Printed for people (`file:line:col: error[E101]: ...`) or as JSON lines for tools.

const std = @import("std");
pub const Span = @import("ast.zig").Span;

pub const Diag = struct {
    code: []const u8,
    span: Span,
    message: []const u8,
    hint: ?[]const u8 = null,
    /// which file `span` is in: an index into `loader.Graph.files` (0, the entry, for one file)
    file: u32 = 0,
};

pub const List = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Diag) = .empty,
    /// the file the next diagnostics belong to (set by the loader and the checker)
    file: u32 = 0,

    pub fn add(self: *List, code: []const u8, span: Span, comptime fmt: []const u8, args: anytype) void {
        self.addHint(code, span, null, fmt, args);
    }

    pub fn addHint(self: *List, code: []const u8, span: Span, hint: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.gpa, fmt, args) catch "out of memory while reporting an error";
        self.items.append(self.gpa, .{ .code = code, .span = span, .message = msg, .hint = hint, .file = self.file }) catch {};
    }

    /// Format a hint now (it is kept with the diagnostic).
    pub fn fmtHint(self: *List, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        return std.fmt.allocPrint(self.gpa, fmt, args) catch null;
    }
};

pub const Pos = struct { line: u32, col: u32 };

pub fn position(src: []const u8, offset: u32) Pos {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..@min(offset, src.len)]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}

fn lineText(src: []const u8, offset: u32) []const u8 {
    const off = @min(offset, src.len);
    var a = off;
    while (a > 0 and src[a - 1] != '\n') a -= 1;
    var b = off;
    while (b < src.len and src[b] != '\n') b += 1;
    return src[a..b];
}

pub fn render(w: *std.Io.Writer, path: []const u8, src: []const u8, d: Diag) !void {
    const p = position(src, d.span.start);
    try w.print("{s}:{d}:{d}: error[{s}]: {s}\n", .{ path, p.line, p.col, d.code, d.message });
    const text = lineText(src, d.span.start);
    try w.print("  {s}\n  ", .{text});
    var i: u32 = 1;
    while (i < p.col) : (i += 1) try w.writeByte(if (text.len >= i and text[i - 1] == '\t') '\t' else ' ');
    const len = @max(1, @min(d.span.end -| d.span.start, @as(u32, @intCast(text.len)) -| (p.col - 1)));
    var k: u32 = 0;
    while (k < len) : (k += 1) try w.writeByte('^');
    try w.writeByte('\n');
    if (d.hint) |h| try w.print("  fix: {s}\n", .{h});
}

pub fn renderJson(w: *std.Io.Writer, path: []const u8, src: []const u8, d: Diag) !void {
    const p = position(src, d.span.start);
    const e = position(src, d.span.end);
    try w.writeAll("{\"file\":");
    try std.json.Stringify.value(path, .{}, w);
    try w.print(",\"line\":{d},\"col\":{d},\"end_line\":{d},\"end_col\":{d},\"code\":\"{s}\",\"message\":", .{ p.line, p.col, e.line, e.col, d.code });
    try std.json.Stringify.value(d.message, .{}, w);
    try w.writeAll(",\"fix\":");
    if (d.hint) |h| try std.json.Stringify.value(h, .{}, w) else try w.writeAll("null");
    try w.writeAll("}\n");
}

/// Edit distance (case-insensitive), for "did you mean" fixes. Names over 64 bytes count as far.
pub fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len > 64 or b.len > 64) return 99;
    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// The candidate closest to `name`, if it is close enough to be a likely typo.
pub fn closest(name: []const u8, cands: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = std.math.maxInt(usize);
    for (cands) |cand| {
        if (std.mem.eql(u8, cand, name) or std.mem.eql(u8, cand, "_")) continue;
        const d = editDistance(name, cand);
        if (d < best_d) {
            best_d = d;
            best = cand;
        }
    }
    const limit = @max(1, name.len / 3);
    if (best) |b| if (best_d <= limit or (best_d <= 2 and name.len >= 4)) return b;
    return null;
}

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

/// Longest source line shown whole; a longer one is cut to a window around the error.
const max_line = 160;

pub fn render(w: *std.Io.Writer, path: []const u8, src: []const u8, d: Diag) !void {
    const p = position(src, d.span.start);
    try w.print("{s}:{d}:{d}: error[{s}]: {s}\n", .{ path, p.line, p.col, d.code, d.message });
    const full = lineText(src, d.span.start);
    // the error's column within the line (0-based), and the part of the line that is shown
    var at: usize = p.col - 1;
    var from: usize = 0;
    var to: usize = full.len;
    if (full.len > max_line) {
        from = if (at > max_line / 2) at - max_line / 2 else 0;
        to = @min(full.len, from + max_line);
        from = charStart(full, from);
        to = charStart(full, to);
    }
    const text = full[from..to];
    at -= from;
    const pre = if (from > 0) "..." else "";
    try w.print("  {s}{s}{s}\n  {s}", .{ pre, text, if (to < full.len) "..." else "", if (from > 0) "   " else "" });
    for (text[0..@min(at, text.len)]) |ch| try w.writeByte(if (ch == '\t') '\t' else ' ');
    const len = @max(1, @min(d.span.end -| d.span.start, text.len -| at));
    var k: usize = 0;
    while (k < len) : (k += 1) try w.writeByte('^');
    try w.writeByte('\n');
    if (d.hint) |h| try w.print("  fix: {s}\n", .{h});
}

/// `i`, moved back to the start of the UTF-8 character it is in.
fn charStart(s: []const u8, i: usize) usize {
    var j = i;
    while (j > 0 and j < s.len and s[j] & 0xC0 == 0x80) j -= 1;
    return j;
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

test "a long line is shown as a window around the error" {
    var src: [1000]u8 = undefined;
    @memset(&src, 'a');
    @memcpy(src[600..603], "BAD");
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "f.rite", &src, .{ .span = .{ .start = 600, .end = 603 }, .code = "E000", .message = "m", .hint = null });
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    _ = lines.next();
    const text = lines.next().?;
    const carets = lines.next().?;
    try std.testing.expect(text.len < 200);
    try std.testing.expect(std.mem.startsWith(u8, text, "  ...") and std.mem.endsWith(u8, text, "..."));
    // the carets sit under BAD
    const at = std.mem.indexOf(u8, carets, "^^^").?;
    try std.testing.expectEqualStrings("BAD", text[at .. at + 3]);
}

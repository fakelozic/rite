//! The Markdown subset the docs use, turned into HTML: headings (with anchors), paragraphs, lists
//! (items may hold code blocks), tables, block quotes, fenced code (handed to a hook), and inline
//! `code`, **bold**, *em*, [links](target) and auto-linked error codes (E142).

const std = @import("std");
const hl = @import("highlight.zig");

pub const Heading = struct { level: u8, text: []const u8, id: []const u8 };

pub const Hooks = struct {
    ctx: *anyopaque,
    /// A fenced block. `info` is what follows the ``` ("rite", "rite error=E101", "").
    code: *const fn (ctx: *anyopaque, w: *std.Io.Writer, info: []const u8, code: []const u8) anyerror!void,
    /// Writes the href for a link target written in the docs ("errors/E142", "start#install").
    href: *const fn (ctx: *anyopaque, w: *std.Io.Writer, target: []const u8) anyerror!void,
    /// Is there a page for this error code? Then a bare `E142` in text becomes a link.
    has_error: *const fn (ctx: *anyopaque, code: []const u8) bool,
};

pub const Out = struct {
    headings: std.ArrayList(Heading) = .empty,
    /// plain text of the first paragraph, for search results
    summary: ?[]const u8 = null,
};

const R = struct {
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    hooks: Hooks,
    out: *Out,
    /// no auto-links in headings (an error page's title would link to itself)
    in_heading: bool = false,
};

pub fn render(a: std.mem.Allocator, w: *std.Io.Writer, src: []const u8, hooks: Hooks, out: *Out) anyerror!void {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));
    var r: R = .{ .a = a, .w = w, .hooks = hooks, .out = out };
    try blocks(&r, lines.items, false);
}

fn indentOf(l: []const u8) usize {
    var n: usize = 0;
    while (n < l.len and l[n] == ' ') n += 1;
    return n;
}
fn blank(l: []const u8) bool {
    return std.mem.trim(u8, l, " \t").len == 0;
}
/// "- x" -> 2, "12. x" -> 4, else 0
fn listMarker(l: []const u8) usize {
    if (std.mem.startsWith(u8, l, "- ")) return 2;
    var i: usize = 0;
    while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
    if (i > 0 and i + 1 < l.len and l[i] == '.' and l[i + 1] == ' ') return i + 2;
    return 0;
}
fn startsBlock(l: []const u8) bool {
    const t = std.mem.trimStart(u8, l, " ");
    return std.mem.startsWith(u8, t, "```") or (l.len > 0 and (l[0] == '#' or l[0] == '|' or l[0] == '>')) or listMarker(l) > 0;
}

fn headingLevel(l: []const u8) u8 {
    var n: u8 = 0;
    while (n < l.len and l[n] == '#') n += 1;
    return if (n >= 1 and n <= 4 and n < l.len and l[n] == ' ') n else 0;
}

fn blocks(r: *R, lines: []const []const u8, tight: bool) anyerror!void {
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (blank(line)) {
            i += 1;
            continue;
        }
        const ind = indentOf(line);
        const t = line[ind..];
        if (std.mem.startsWith(u8, t, "```")) {
            const info = std.mem.trim(u8, t[3..], " ");
            var code: std.ArrayList(u8) = .empty;
            var j = i + 1;
            while (j < lines.len and !std.mem.startsWith(u8, std.mem.trimStart(u8, lines[j], " "), "```")) : (j += 1) {
                const l = lines[j];
                try code.appendSlice(r.a, l[@min(ind, indentOf(l))..]);
                try code.append(r.a, '\n');
            }
            try r.hooks.code(r.hooks.ctx, r.w, info, std.mem.trimEnd(u8, code.items, "\n"));
            i = j + 1;
        } else if (headingLevel(line) > 0) {
            try heading(r, headingLevel(line), line[headingLevel(line) + 1 ..]);
            i += 1;
        } else if (line[0] == '|') {
            var j = i;
            while (j < lines.len and lines[j].len > 0 and lines[j][0] == '|') j += 1;
            try table(r, lines[i..j]);
            i = j;
        } else if (line[0] == '>') {
            var inner: std.ArrayList([]const u8) = .empty;
            var j = i;
            while (j < lines.len and lines[j].len > 0 and lines[j][0] == '>') : (j += 1) {
                const l = lines[j][1..];
                try inner.append(r.a, if (l.len > 0 and l[0] == ' ') l[1..] else l);
            }
            try r.w.writeAll("<blockquote>");
            try blocks(r, inner.items, false);
            try r.w.writeAll("</blockquote>\n");
            i = j;
        } else if (listMarker(line) > 0) {
            i = try list(r, lines, i);
        } else {
            var j = i;
            var text: std.ArrayList(u8) = .empty;
            while (j < lines.len and !blank(lines[j]) and (j == i or !startsBlock(lines[j]))) : (j += 1) {
                if (j > i) try text.append(r.a, '\n');
                try text.appendSlice(r.a, std.mem.trim(u8, lines[j], " "));
            }
            if (r.out.summary == null and !tight) r.out.summary = try plain(r.a, text.items);
            if (!tight) try r.w.writeAll("<p>");
            try inline_(r, text.items);
            try r.w.writeAll(if (tight) "\n" else "</p>\n");
            i = j;
        }
    }
}

fn list(r: *R, lines: []const []const u8, start: usize) anyerror!usize {
    const ordered = !std.mem.startsWith(u8, lines[start], "- ");
    try r.w.writeAll(if (ordered) "<ol>\n" else "<ul>\n");
    var i = start;
    while (i < lines.len and listMarker(lines[i]) > 0) {
        const m = listMarker(lines[i]);
        var item: std.ArrayList([]const u8) = .empty;
        try item.append(r.a, lines[i][m..]);
        var j = i + 1;
        while (j < lines.len) : (j += 1) {
            const l = lines[j];
            if (blank(l)) {
                // a blank line ends the item unless the next line is indented (more of this item)
                if (j + 1 < lines.len and indentOf(lines[j + 1]) >= 2 and !blank(lines[j + 1])) {
                    try item.append(r.a, "");
                    continue;
                }
                break;
            }
            if (indentOf(l) >= 2) {
                try item.append(r.a, l[@min(m, indentOf(l))..]);
            } else if (listMarker(l) > 0 or startsBlock(l)) {
                break;
            } else {
                try item.append(r.a, l); // lazy continuation of the paragraph
            }
        }
        try r.w.writeAll("<li>");
        try blocks(r, item.items, true);
        try r.w.writeAll("</li>\n");
        i = j;
        // one blank line between items keeps the list going
        if (i < lines.len and blank(lines[i]) and i + 1 < lines.len and listMarker(lines[i + 1]) > 0) i += 1;
    }
    try r.w.writeAll(if (ordered) "</ol>\n" else "</ul>\n");
    return i;
}

fn heading(r: *R, level: u8, text: []const u8) !void {
    const p = try plain(r.a, text);
    var id = try slug(r.a, p);
    var n: usize = 2;
    while (hasId(r, id)) : (n += 1) id = try r.a.print("{s}-{d}", .{ try slug(r.a, p), n });
    try r.out.headings.append(r.a, .{ .level = level, .text = p, .id = id });
    try r.w.print("<h{d} id=\"{s}\">", .{ level, id });
    r.in_heading = true;
    try inline_(r, text);
    r.in_heading = false;
    if (level > 1) try r.w.print("<a class=\"anchor\" href=\"#{s}\" aria-label=\"Link to this section\">#</a>", .{id});
    try r.w.print("</h{d}>\n", .{level});
}

fn hasId(r: *R, id: []const u8) bool {
    for (r.out.headings.items) |h| if (std.mem.eql(u8, h.id, id)) return true;
    return false;
}

fn cells(a: std.mem.Allocator, line: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_code = false;
    var start: usize = 1;
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '`') in_code = !in_code;
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == '|' and !in_code) {
            try out.append(a, std.mem.trim(u8, line[start..i], " "));
            start = i + 1;
        }
    }
    return out.toOwnedSlice(a);
}

fn table(r: *R, rows: []const []const u8) !void {
    try r.w.writeAll("<div class=\"table\"><table>\n");
    for (rows, 0..) |row, n| {
        if (n == 1) continue; // the |---| line
        const tag = if (n == 0) "th" else "td";
        try r.w.writeAll(if (n == 0) "<thead><tr>" else "<tr>");
        for (try cells(r.a, row)) |c| {
            try r.w.print("<{s}>", .{tag});
            // as on GitHub, `\|` in a cell is a plain `|`, even inside code
            try inline_(r, try std.mem.replaceOwned(u8, r.a, c, "\\|", "|"));
            try r.w.print("</{s}>", .{tag});
        }
        try r.w.writeAll(if (n == 0) "</tr></thead>\n<tbody>\n" else "</tr>\n");
    }
    try r.w.writeAll("</tbody></table></div>\n");
}

fn inline_(r: *R, s: []const u8) anyerror!void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '`') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, '`')) |end| {
                const c_ = s[i + 1 .. end];
                try r.w.writeAll("<code>");
                if (looksLikeCommand(c_)) try hl.escape(r.w, c_) else try hl.rite(r.w, c_);
                try r.w.writeAll("</code>");
                i = end + 1;
                continue;
            }
        } else if (c == '*' and i + 1 < s.len and s[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, s, i + 2, "**")) |end| {
                try r.w.writeAll("<strong>");
                try inline_(r, s[i + 2 .. end]);
                try r.w.writeAll("</strong>");
                i = end + 2;
                continue;
            }
        } else if (c == '*' and i + 1 < s.len and s[i + 1] != ' ') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, '*')) |end| {
                try r.w.writeAll("<em>");
                try inline_(r, s[i + 1 .. end]);
                try r.w.writeAll("</em>");
                i = end + 1;
                continue;
            }
        } else if (c == '[') {
            if (std.mem.indexOfPos(u8, s, i, "](")) |mid| if (std.mem.indexOfScalarPos(u8, s, mid, ')')) |end| {
                const target = s[mid + 2 .. end];
                const external = std.mem.startsWith(u8, target, "http");
                try r.w.writeAll("<a href=\"");
                if (external) try hl.escape(r.w, target) else try r.hooks.href(r.hooks.ctx, r.w, target);
                try r.w.writeAll(if (external) "\" rel=\"noopener\">" else "\">");
                try inline_(r, s[i + 1 .. mid]);
                try r.w.writeAll("</a>");
                i = end + 1;
                continue;
            };
        } else if (c == '\\' and i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) {
            try hl.escape(r.w, s[i + 1 .. i + 2]);
            i += 2;
            continue;
        } else if (c == 'E' and i + 4 <= s.len and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1])) and
            std.ascii.isDigit(s[i + 1]) and std.ascii.isDigit(s[i + 2]) and std.ascii.isDigit(s[i + 3]) and
            (i + 4 == s.len or !std.ascii.isAlphanumeric(s[i + 4])) and !r.in_heading and r.hooks.has_error(r.hooks.ctx, s[i .. i + 4]))
        {
            try r.w.writeAll("<a href=\"");
            try r.hooks.href(r.hooks.ctx, r.w, try r.a.print("errors/{s}", .{s[i .. i + 4]}));
            try r.w.print("\">{s}</a>", .{s[i .. i + 4]});
            i += 4;
            continue;
        }
        try hl.escape(r.w, s[i .. i + 1]);
        i += 1;
    }
}

/// Inline code that is a shell command or a path stays plain; everything else is coloured as rite.
fn looksLikeCommand(c: []const u8) bool {
    const starts = [_][]const u8{ "rite ", "zig ", "git ", "cp ", "cd ", "chmod ", "npm ", "./", "~", "$", "--", "#!" };
    for (starts) |p| if (std.mem.startsWith(u8, c, p)) return true;
    // a path: a `/` touching a letter or `.` on either side (`a / b` and `//` stay code)
    for (c, 0..) |ch, i| if (ch == '/') {
        const before = i > 0 and (std.ascii.isAlphanumeric(c[i - 1]) or c[i - 1] == '.');
        const after = i + 1 < c.len and (std.ascii.isAlphanumeric(c[i + 1]) or c[i + 1] == '.');
        if (before or after) return true;
    };
    return false;
}

/// Text without Markdown marks, for titles, the table of contents and search.
pub fn plain(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '`' or c == '*') continue;
        if (c == '\\' and i + 1 < s.len) {
            i += 1;
            try out.append(a, s[i]);
            continue;
        }
        if (c == ']' and i + 1 < s.len and s[i + 1] == '(') {
            i = std.mem.indexOfScalarPos(u8, s, i, ')') orelse s.len;
            continue;
        }
        // drop `[` only where it opens a link `[text](url)`; `List[T]` keeps its brackets
        if (c == '[') if (std.mem.indexOfScalarPos(u8, s, i, ']')) |e| if (e + 1 < s.len and s[e + 1] == '(') continue;
        try out.append(a, if (c == '\n') ' ' else c);
    }
    return out.toOwnedSlice(a);
}

pub fn slug(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(a, std.ascii.toLower(c));
        } else if ((c == ' ' or c == '-' or c == '_') and out.items.len > 0 and out.items[out.items.len - 1] != '-') {
            try out.append(a, '-');
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    if (out.items.len == 0) try out.appendSlice(a, "section");
    return out.toOwnedSlice(a);
}

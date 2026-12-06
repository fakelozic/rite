//! The site around the pages: navigation, the page template and the search index.

const std = @import("std");
const md = @import("md.zig");
const hl = @import("highlight.zig");

pub const NavPage = struct {
    /// Markdown file under docs/, or "@spec" (SPEC.md) or "@errors" (the generated error index)
    file: []const u8,
    /// output path without ".html"
    out: []const u8,
    title: []const u8,
};
pub const Section = struct { title: []const u8, pages: []const NavPage };

pub const nav = [_]Section{
    .{ .title = "Start", .pages = &.{
        .{ .file = "index.md", .out = "index", .title = "Welcome" },
        .{ .file = "start.md", .out = "start", .title = "Getting started" },
        .{ .file = "cli.md", .out = "cli", .title = "The rite command" },
    } },
    .{ .title = "Language", .pages = &.{
        .{ .file = "@spec", .out = "reference", .title = "Language reference" },
        .{ .file = "@errors", .out = "errors/index", .title = "Error codes" },
        .{ .file = "regex.md", .out = "regex", .title = "Regular expressions" },
    } },
    .{ .title = "Coming from", .pages = &.{
        .{ .file = "python.md", .out = "python", .title = "Python" },
    } },
};

/// One output page, after its body is rendered.
pub const Page = struct {
    out: []const u8,
    /// sidebar entry this page belongs to (error pages belong to "errors/index")
    nav_out: []const u8,
    title: []const u8,
    section: []const u8,
    body: []const u8,
    headings: []const md.Heading,
    summary: []const u8,
};

/// "../" once per folder level of `out`
pub fn rootOf(a: std.mem.Allocator, out: []const u8) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    for (out) |c| if (c == '/') try s.appendSlice(a, "../");
    return s.toOwnedSlice(a);
}

pub fn write(a: std.mem.Allocator, w: *std.Io.Writer, pages: []const Page, i: usize, version: []const u8) !void {
    const p = pages[i];
    const root = try rootOf(a, p.out);
    try w.writeAll(
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<meta name="color-scheme" content="light dark">
        \\
    );
    try w.writeAll("<title>");
    try hl.escape(w, p.title);
    try w.print(" · rite docs</title>\n<meta name=\"description\" content=\"", .{});
    try hl.escape(w, p.summary);
    try w.print("\">\n<link rel=\"icon\" href=\"{s}assets/icon.svg\" type=\"image/svg+xml\">\n<link rel=\"stylesheet\" href=\"{s}assets/style.css\">\n", .{ root, root });
    // set the theme before the first paint, so a dark page never flashes white
    try w.writeAll("<script>try{var t=localStorage.getItem('rite-theme');if(t)document.documentElement.dataset.theme=t}catch(e){}</script>\n</head>\n<body>\n");
    try w.print(
        \\<a class="skip" href="#main">Skip to content</a>
        \\<header class="topbar">
        \\<button class="icon-btn" id="menu-btn" type="button" aria-label="Open the menu" aria-controls="side" aria-expanded="false"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h16M4 12h16M4 17h16"/></svg></button>
        \\<a class="brand" href="{s}index.html"><span class="mark" aria-hidden="true">r</span>rite</a>
        \\<button class="icon-btn" type="button" data-search aria-label="Search"><svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/></svg></button>
        \\</header>
        \\<aside class="side" id="side">
        \\<a class="brand" href="{s}index.html"><span class="mark" aria-hidden="true">r</span>rite<span class="ver">{s}</span></a>
        \\<button class="search-btn" type="button" data-search><svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/></svg>Search<kbd>/</kbd></button>
        \\<nav aria-label="Docs">
        \\
    , .{ root, root, version });
    for (nav) |sec| {
        try w.print("<div class=\"nav-sec\"><div class=\"nav-title\">{s}</div>\n", .{sec.title});
        for (sec.pages) |np| {
            const here = std.mem.eql(u8, np.out, p.nav_out);
            try w.print("<a href=\"{s}{s}.html\"{s}>{s}</a>\n", .{ root, np.out, if (here) " aria-current=\"page\"" else "", np.title });
        }
        try w.writeAll("</div>\n");
    }
    try w.writeAll(
        \\</nav>
        \\<div class="side-foot"><button class="theme-btn" type="button" id="theme-btn">Theme: <span>system</span></button></div>
        \\</aside>
        \\<div class="scrim" id="scrim" hidden></div>
        \\<main id="main"><article class="doc">
        \\
    );
    try w.writeAll(p.body);
    try w.writeAll("</article>\n<nav class=\"pager\" aria-label=\"Previous and next page\">");
    if (i > 0) try w.print("<a class=\"prev\" href=\"{s}{s}.html\"><span>Previous</span>{s}</a>", .{ root, pages[i - 1].out, pages[i - 1].title });
    if (i + 1 < pages.len) try w.print("<a class=\"next\" href=\"{s}{s}.html\"><span>Next</span>{s}</a>", .{ root, pages[i + 1].out, pages[i + 1].title });
    try w.writeAll("</nav>\n</main>\n");
    var n_toc: usize = 0;
    for (p.headings) |h| if (h.level == 2 or h.level == 3) {
        n_toc += 1;
    };
    if (n_toc >= 2) {
        try w.writeAll("<aside class=\"toc\" aria-label=\"On this page\"><div class=\"toc-title\">On this page</div>\n");
        for (p.headings) |h| if (h.level == 2 or h.level == 3) {
            try w.print("<a class=\"l{d}\" href=\"#{s}\">", .{ h.level, h.id });
            try hl.escape(w, h.text);
            try w.writeAll("</a>\n");
        };
        try w.writeAll("</aside>\n");
    }
    try w.print(
        \\<div class="search" id="search" hidden role="dialog" aria-modal="true" aria-label="Search the docs">
        \\<div class="search-box"><input id="search-input" type="search" placeholder="Search the docs" autocomplete="off" spellcheck="false" aria-controls="search-results">
        \\<ol id="search-results" class="search-results" role="listbox"></ol>
        \\<div class="search-help"><span><kbd>↑</kbd><kbd>↓</kbd> move</span><span><kbd>Enter</kbd> open</span><span><kbd>Esc</kbd> close</span></div></div></div>
        \\<script>window.RITE_ROOT="{s}"</script>
        \\<script src="{s}assets/search-index.js"></script>
        \\<script src="{s}assets/app.js"></script>
        \\</body>
        \\</html>
        \\
    , .{ root, root, root });
}

fn jsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll(" "),
        '<' => try w.writeAll("\\u003c"),
        else => if (c < 0x20) try w.writeByte(' ') else try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// `window.RITE_INDEX = [...]`: one entry per page and per h2/h3. A script (not JSON) so it loads
/// from file:// pages, where browsers block fetch().
pub fn searchIndex(w: *std.Io.Writer, pages: []const Page) !void {
    try w.writeAll("window.RITE_INDEX=[\n");
    for (pages) |p| {
        try w.writeAll("{t:");
        try jsonStr(w, p.title);
        try w.writeAll(",s:");
        try jsonStr(w, p.section);
        try w.print(",u:\"{s}.html\",x:", .{p.out});
        try jsonStr(w, p.summary[0..@min(p.summary.len, 240)]);
        try w.writeAll("},\n");
        for (p.headings) |h| if (h.level == 2 or h.level == 3) {
            try w.writeAll("{t:");
            try jsonStr(w, h.text);
            try w.writeAll(",s:");
            try jsonStr(w, p.title);
            try w.print(",u:\"{s}.html#{s}\",x:\"\"}},\n", .{ p.out, h.id });
        };
    }
    try w.writeAll("];\n");
}

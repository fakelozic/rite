//! docgen DOCS_DIR SPEC.md OUT_BUNDLE
//! Turns docs/*.md, SPEC.md and docs/errors/E###.md into the HTML site and packs it into one file
//! that `rite` embeds. Every ```rite example is run through the real checker and interpreter, so
//! the pages show the compiler's actual messages and the program's actual output.
//!
//! Bundle format: "RITEDOCS 1\n" "id <hex>\n", then per file: "<path>\n<len>\n<bytes>".

const std = @import("std");
const rite = @import("rite");
const md = @import("md.zig");
const hl = @import("highlight.zig");
const site = @import("site.zig");

const Gen = struct {
    a: std.mem.Allocator,
    codes: []const []const u8,
    /// on an error page the runnable example is the fixed program
    error_page: bool = false,
    root: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const docs = try cwd.openDir(io, args[1], .{});

    // error pages, in code order
    var codes: std.ArrayList([]const u8) = .empty;
    {
        const edir = try docs.openDir(io, "errors", .{ .iterate = true });
        var it = edir.iterate();
        while (try it.next(io)) |e| {
            if (e.name.len == 7 and e.name[0] == 'E' and std.mem.endsWith(u8, e.name, ".md")) try codes.append(a, try a.dupe(u8, e.name[0..4]));
        }
        std.mem.sort([]const u8, codes.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
    }
    var g: Gen = .{ .a = a, .codes = codes.items };

    var pages: std.ArrayList(site.Page) = .empty;
    for (site.nav) |sec| for (sec.pages) |np| {
        g.root = try site.rootOf(a, np.out);
        g.error_page = false;
        const src = if (std.mem.eql(u8, np.file, "@spec"))
            try cwd.readFileAlloc(io, args[2], a, .limited(1 << 20))
        else if (std.mem.eql(u8, np.file, "@errors"))
            try errorIndex(a, io, docs, codes.items)
        else
            try docs.readFileAlloc(io, np.file, a, .limited(1 << 20));
        try pages.append(a, try renderPage(&g, src, np.out, np.out, np.title, sec.title));
        if (std.mem.eql(u8, np.file, "@errors")) {
            for (codes.items) |c| {
                const out = try a.print("errors/{s}", .{c});
                g.root = "../";
                g.error_page = true;
                const esrc = try docs.readFileAlloc(io, try a.print("errors/{s}.md", .{c}), a, .limited(1 << 20));
                var p = try renderPage(&g, esrc, out, np.out, null, "Error codes");
                if (p.headings.len > 0) p.title = p.headings[0].text;
                try pages.append(a, p);
            }
        }
    };

    var bundle: std.Io.Writer.Allocating = .init(a);
    var files: std.ArrayList(struct { path: []const u8, data: []const u8 }) = .empty;
    for (pages.items, 0..) |p, i| {
        var page: std.Io.Writer.Allocating = .init(a);
        try site.write(a, &page.writer, pages.items, i, "v0");
        try files.append(a, .{ .path = try a.print("{s}.html", .{p.out}), .data = page.written() });
    }
    var index: std.Io.Writer.Allocating = .init(a);
    try site.searchIndex(&index.writer, pages.items);
    try files.append(a, .{ .path = "assets/search-index.js", .data = index.written() });
    for ([_][]const u8{ "assets/style.css", "assets/app.js", "assets/icon.svg" }) |asset| {
        try files.append(a, .{ .path = asset, .data = try docs.readFileAlloc(io, asset, a, .limited(1 << 20)) });
    }
    var h = std.hash.Wyhash.init(0);
    for (files.items) |f| {
        h.update(f.path);
        h.update(f.data);
    }
    try bundle.writer.print("RITEDOCS 1\nid {x:0>16}\n", .{h.final()});
    for (files.items) |f| try bundle.writer.print("{s}\n{d}\n{s}", .{ f.path, f.data.len, f.data });
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = bundle.written() });
}

fn renderPage(g: *Gen, src: []const u8, out: []const u8, nav_out: []const u8, title: ?[]const u8, section: []const u8) !site.Page {
    var body: std.Io.Writer.Allocating = .init(g.a);
    var o: md.Out = .{};
    try md.render(g.a, &body.writer, src, .{ .ctx = g, .code = code, .href = href, .has_error = hasError }, &o);
    return .{
        .out = out,
        .nav_out = nav_out,
        .title = title orelse if (o.headings.items.len > 0) o.headings.items[0].text else out,
        .section = section,
        .body = body.written(),
        .headings = o.headings.items,
        .summary = o.summary orelse "",
    };
}

/// The generated "Error codes" page: every code with its title, grouped by range.
fn errorIndex(a: std.mem.Allocator, io: std.Io, docs: std.Io.Dir, codes: []const []const u8) ![]const u8 {
    var s: std.Io.Writer.Allocating = .init(a);
    const w = &s.writer;
    try w.writeAll(
        \\# Error codes
        \\
        \\When the checker finds a problem, nothing runs. Every problem has a code, a message, the place
        \\and a fix. Each page below shows a program with the problem, what `rite check` says about it,
        \\and the fixed program. `rite check --json` prints the same problems as JSON lines.
        \\
    );
    const groups = [_]struct { first: u8, title: []const u8 }{
        .{ .first = '0', .title = "Syntax (E0xx)" },
        .{ .first = '1', .title = "Declarations and statements (E1xx)" },
        .{ .first = '2', .title = "Values, types and calls (E2xx)" },
        .{ .first = '3', .title = "Files and modules (E3xx)" },
    };
    for (groups) |grp| {
        try w.print("\n## {s}\n\n", .{grp.title});
        for (codes) |c| {
            if (c[1] != grp.first) continue;
            const src = try docs.readFileAlloc(io, try a.print("errors/{s}.md", .{c}), a, .limited(1 << 20));
            const first = std.mem.sliceTo(src, '\n');
            const t = if (std.mem.indexOf(u8, first, ": ")) |k| first[k + 2 ..] else first;
            try w.print("- [{s}](errors/{s}): {s}\n", .{ c, c, t });
        }
    }
    try w.writeAll("\nE165 is retired: it reported `x op= y` changing the type of `x`, which can no longer happen.\nRetired codes are never reused.\n");
    return s.written();
}

fn hasError(ctx: *anyopaque, c: []const u8) bool {
    const g: *Gen = @ptrCast(@alignCast(ctx));
    for (g.codes) |k| if (std.mem.eql(u8, k, c)) return true;
    return false;
}

fn href(ctx: *anyopaque, w: *std.Io.Writer, target: []const u8) anyerror!void {
    const g: *Gen = @ptrCast(@alignCast(ctx));
    const hash = std.mem.indexOfScalar(u8, target, '#') orelse target.len;
    var path = target[0..hash];
    if (std.mem.endsWith(u8, path, ".md")) path = path[0 .. path.len - 3];
    if (path.len > 0) try w.print("{s}{s}.html", .{ g.root, path });
    try w.writeAll(target[hash..]);
}

fn code(ctx: *anyopaque, w: *std.Io.Writer, info: []const u8, src: []const u8) anyerror!void {
    const g: *Gen = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, info, "rite")) return example(g, w, src, false);
    if (std.mem.startsWith(u8, info, "rite error=")) return example(g, w, src, true);
    // a fragment (```, ```rite-frag, or ```rite-frag error=E123 on an error page) is highlighted
    // but not run; anything else is plain text
    const is_rite = info.len == 0 or std.mem.startsWith(u8, info, "rite-frag");
    try w.writeAll("<figure class=\"ex\"><div class=\"ex-head\"><span class=\"ex-tag\">");
    try hl.escape(w, if (is_rite) "rite" else info);
    try w.writeAll("</span><button class=\"copy\" type=\"button\">Copy</button></div><pre class=\"code\"><code>");
    if (is_rite) try hl.rite(w, src) else try hl.escape(w, src);
    try w.writeAll("</code></pre></figure>\n");
}

/// A whole program: checked, and run if it checks. A wrong example shows what `rite check` says.
fn example(g: *Gen, w: *std.Io.Writer, src: []const u8, wrong: bool) !void {
    // loaded the way `rite check example.rite` loads it, so a `use` example says what the
    // command would (the files it names don't exist here)
    var mem: rite.loader.Memory = .{};
    try mem.put(g.a, "example.rite", src);
    var diags: rite.diag.List = .{ .gpa = g.a };
    const graph = try rite.loader.load(g.a, mem.provider(), "example.rite", &diags, .{});
    const checked = try rite.check.checkGraph(g.a, &graph, &diags);
    const tag = if (wrong) "Refused by the checker" else if (g.error_page) "Fixed" else "rite";
    try w.print("<figure class=\"ex{s}\"><div class=\"ex-head\"><span class=\"ex-tag\">{s}</span><button class=\"copy\" type=\"button\">Copy</button></div><pre class=\"code\"><code>", .{ if (wrong) " bad" else if (g.error_page) " good" else "", tag });
    try hl.rite(w, src);
    try w.writeAll("</code></pre>");
    if (checked == null or diags.items.items.len > 0) {
        var msg: std.Io.Writer.Allocating = .init(g.a);
        for (diags.items.items) |d| try rite.diag.render(&msg.writer, "example.rite", src, d);
        try w.writeAll("<div class=\"ex-out diag\"><div class=\"ex-label\">rite check says</div><pre>");
        try diagHtml(w, msg.written());
        try w.writeAll("</pre></div></figure>\n");
        return;
    }
    const prog = checked.?;
    var out: std.Io.Writer.Allocating = .init(g.a);
    // `eprint` shows in the same output; `env.args()` is empty and there are no variables
    var it: rite.interp.Interp = .{ .a = g.a, .heap = g.a, .tmp = g.a, .prog = &prog, .out = &out.writer };
    var result: rite.interp.Error!void = {};
    const th = try std.Thread.spawn(.{ .stack_size = 256 << 20 }, runInterp, .{ &it, &result });
    th.join();
    result catch |e| switch (e) {
        error.Fail => try out.writer.print("error[{s}]: {s}\n", .{ @tagName(it.fail_kind), it.fail_msg }),
        error.Panic => try out.writer.print("panic: {s}\n", .{it.panic_msg}),
        error.Exit => {},
        else => return e,
    };
    const text = std.mem.trimEnd(u8, out.written(), "\n");
    if (text.len > 0) {
        try w.writeAll("<div class=\"ex-out\"><div class=\"ex-label\">Output</div><pre>");
        try hl.escape(w, text);
        try w.writeAll("</pre></div>");
    }
    try w.writeAll("</figure>\n");
}

fn runInterp(it: *rite.interp.Interp, result: *rite.interp.Error!void) void {
    result.* = it.run();
}

/// The terminal report, lightly marked: the headline, the caret line and the fix.
fn diagHtml(w: *std.Io.Writer, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var first = true;
    while (lines.next()) |l| {
        if (!first) try w.writeByte('\n');
        first = false;
        const t = std.mem.trimStart(u8, l, " ");
        const class: ?[]const u8 = if (std.mem.indexOf(u8, l, ": error[") != null) "d-head" else if (std.mem.startsWith(u8, t, "fix:")) "d-fix" else if (t.len > 0 and std.mem.trim(u8, t, "^~ ").len == 0) "d-caret" else null;
        if (class) |c| try w.print("<span class=\"{s}\">", .{c});
        try hl.escape(w, l);
        if (class != null) try w.writeAll("</span>");
    }
}

const std = @import("std");
const md = @import("md.zig");

const Ctx = struct {};
fn code(_: *anyopaque, w: *std.Io.Writer, info: []const u8, c: []const u8) anyerror!void {
    try w.print("[code {s}|{s}]", .{ info, c });
}
fn href(_: *anyopaque, w: *std.Io.Writer, target: []const u8) anyerror!void {
    try w.print("/{s}.html", .{target});
}
fn hasError(_: *anyopaque, c: []const u8) bool {
    return std.mem.eql(u8, c, "E142");
}

fn expectMd(src: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    var ctx: Ctx = .{};
    var out: md.Out = .{};
    try md.render(arena.allocator(), &aw.writer, src, .{ .ctx = &ctx, .code = code, .href = href, .has_error = hasError }, &out);
    try std.testing.expectEqualStrings(want, aw.written());
}

test "blocks" {
    try expectMd("# Title\n\nHello *you* and **all**.\n", "<h1 id=\"title\">Title</h1>\n<p>Hello <em>you</em> and <strong>all</strong>.</p>\n");
    try expectMd("## Two words\n", "<h2 id=\"two-words\">Two words<a class=\"anchor\" href=\"#two-words\" aria-label=\"Link to this section\">#</a></h2>\n");
    try expectMd("```rite error=E1\nlet x = 1\n```\n", "[code rite error=E1|let x = 1]");
    try expectMd("- a\n  b\n- c\n", "<ul>\n<li>a\nb\n</li>\n<li>c\n</li>\n</ul>\n");
    try expectMd("- one:\n  ```\n  x\n  ```\n", "<ul>\n<li>one:\n[code |x]</li>\n</ul>\n");
    try expectMd("1. a\n2. b\n", "<ol>\n<li>a\n</li>\n<li>b\n</li>\n</ol>\n");
    try expectMd("| A | B |\n| --- | --- |\n| `a|b` | c |\n", "<div class=\"table\"><table>\n<thead><tr><th>A</th><th>B</th></tr></thead>\n<tbody>\n<tr><td><code>a<span class=\"o\">|</span>b</code></td><td>c</td></tr>\n</tbody></table></div>\n");
    try expectMd("> note\n", "<blockquote><p>note</p>\n</blockquote>\n");
}

test "inline" {
    try expectMd("`xs.len()` `rite run x.rite` `a/b`\n", "<p><code>xs<span class=\"o\">.</span><span class=\"f\">len</span>()</code> <code>rite run x.rite</code> <code>a/b</code></p>\n");
    try expectMd("| A |\n| --- |\n| `\\|x\\|` |\n", "<div class=\"table\"><table>\n<thead><tr><th>A</th></tr></thead>\n<tbody>\n<tr><td><code><span class=\"o\">|</span>x<span class=\"o\">|</span></code></td></tr>\n</tbody></table></div>\n");
    try expectMd("# E142: x\n", "<h1 id=\"e142-x\">E142: x</h1>\n");
    try expectMd("see E142 and E999, `E142` [spec](reference#ops) <b>\n", "<p>see <a href=\"/errors/E142.html\">E142</a> and E999, <code><span class=\"t\">E142</span></code> <a href=\"/reference#ops.html\">spec</a> &lt;b&gt;</p>\n");
    try expectMd("a * b and \\*x\\*\n", "<p>a * b and *x*</p>\n");
}

test "plain keeps brackets that are not links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("List[T]", try md.plain(a, "List[T]"));
    try std.testing.expectEqualStrings("Map[K, V] and docs", try md.plain(a, "`Map[K, V]` and [docs](x.md)"));
}

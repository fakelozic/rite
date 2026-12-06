//! Syntax highlighting for rite code in the docs, done at build time so the site needs no JS for it.
//! Classes: k keyword, l literal (true/false/none), t type, f function, s string, e escape or
//! interpolation brace, n number, c comment, o operator.

const std = @import("std");

const keywords = [_][]const u8{
    "fn",    "let",    "var",   "const", "if",    "else",  "while", "for",
    "in",    "break",  "continue", "return", "struct", "enum", "match", "and",
    "or",    "not",    "use",   "allow", "self",  "fail",  "some",  "ok",
    "err",   "pub",
};
const literals = [_][]const u8{ "true", "false", "none" };

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}
fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
fn oneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, word)) return true;
    return false;
}

pub fn escape(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(c),
    };
}

fn span(w: *std.Io.Writer, class: []const u8, s: []const u8) !void {
    try w.print("<span class=\"{s}\">", .{class});
    try escape(w, s);
    try w.writeAll("</span>");
}

/// Writes `code` as highlighted HTML (no surrounding <pre>).
pub fn rite(w: *std.Io.Writer, code: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    var after_fn = false;
    while (i < code.len) {
        const c = code[i];
        if (c == '#') {
            const end = std.mem.indexOfScalarPos(u8, code, i, '\n') orelse code.len;
            try span(w, "c", code[i..end]);
            i = end;
        } else if (c == '"') {
            i = try string(w, code, i);
        } else if (std.ascii.isDigit(c)) {
            var j = i + 1;
            while (j < code.len and (isIdent(code[j]) or (code[j] == '.' and j + 1 < code.len and std.ascii.isDigit(code[j + 1])) or
                ((code[j] == '+' or code[j] == '-') and (code[j - 1] == 'e' or code[j - 1] == 'E')))) j += 1;
            try span(w, "n", code[i..j]);
            i = j;
        } else if (isIdentStart(c)) {
            var j = i + 1;
            while (j < code.len and isIdent(code[j])) j += 1;
            const word = code[i..j];
            var k = j;
            while (k < code.len and code[k] == ' ') k += 1;
            const called = k < code.len and code[k] == '(';
            if (oneOf(word, &literals)) {
                try span(w, "l", word);
            } else if (oneOf(word, &keywords)) {
                try span(w, "k", word);
            } else if (after_fn or called) {
                try span(w, "f", word);
            } else if (std.ascii.isUpper(word[0])) {
                try span(w, "t", word);
            } else {
                try escape(w, word);
            }
            after_fn = std.mem.eql(u8, word, "fn");
            i = j;
            continue;
        } else if (std.mem.indexOfScalar(u8, "=<>!+-*/%?|.", c) != null) {
            var j = i + 1;
            while (j < code.len and std.mem.indexOfScalar(u8, "=<>!+-*/%?|.", code[j]) != null) j += 1;
            try span(w, "o", code[i..j]);
            i = j;
        } else {
            try escape(w, code[i .. i + 1]);
            i += 1;
        }
        if (c != ' ') after_fn = false;
    }
}

/// A string starting at code[start] == '"'. Escapes and `{{`/`}}` are marked; `{expr}` is
/// highlighted as code. Returns the index after the closing quote (or the end of the line).
fn string(w: *std.Io.Writer, code: []const u8, start: usize) std.Io.Writer.Error!usize {
    try w.writeAll("<span class=\"s\">\"");
    var i = start + 1;
    while (i < code.len and code[i] != '"' and code[i] != '\n') {
        const c = code[i];
        if (c == '\\' and i + 1 < code.len) {
            try span(w, "e", code[i .. i + 2]);
            i += 2;
        } else if ((c == '{' or c == '}') and i + 1 < code.len and code[i + 1] == c) {
            try span(w, "e", code[i .. i + 2]);
            i += 2;
        } else if (c == '{') {
            var depth: usize = 1;
            var j = i + 1;
            while (j < code.len and code[j] != '\n') : (j += 1) {
                if (code[j] == '{') depth += 1;
                if (code[j] == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            try span(w, "e", "{");
            try w.writeAll("</span>");
            try rite(w, code[i + 1 .. j]);
            try w.writeAll("<span class=\"s\">");
            if (j < code.len and code[j] == '}') {
                try span(w, "e", "}");
                j += 1;
            }
            i = j;
        } else {
            try escape(w, code[i .. i + 1]);
            i += 1;
        }
    }
    if (i < code.len and code[i] == '"') {
        try w.writeByte('"');
        i += 1;
    }
    try w.writeAll("</span>");
    return i;
}

fn expectHtml(code: []const u8, want: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try rite(&aw.writer, code);
    try std.testing.expectEqualStrings(want, aw.written());
}

test "highlight" {
    try expectHtml("let x = 1 # hi", "<span class=\"k\">let</span> x <span class=\"o\">=</span> <span class=\"n\">1</span> <span class=\"c\"># hi</span>");
    try expectHtml("fn area(w: Float) -> Float!", "<span class=\"k\">fn</span> <span class=\"f\">area</span>(w: <span class=\"t\">Float</span>) <span class=\"o\">-&gt;</span> <span class=\"t\">Float</span><span class=\"o\">!</span>");
    try expectHtml("\"a {n} {{\"", "<span class=\"s\">\"a <span class=\"e\">{</span></span>n<span class=\"s\"><span class=\"e\">}</span> <span class=\"e\">{{</span>\"</span>");
    try expectHtml("xs.len() ?? none", "xs<span class=\"o\">.</span><span class=\"f\">len</span>() <span class=\"o\">??</span> <span class=\"l\">none</span>");
    try expectHtml("if (a) and b", "<span class=\"k\">if</span> (a) <span class=\"k\">and</span> b");
    try expectHtml("fail(\"x\")", "<span class=\"k\">fail</span>(<span class=\"s\">\"x\"</span>)");
    try expectHtml("1e+20 0xff 1_000 2.5", "<span class=\"n\">1e+20</span> <span class=\"n\">0xff</span> <span class=\"n\">1_000</span> <span class=\"n\">2.5</span>");
}

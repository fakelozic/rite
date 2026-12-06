//! rite's own engine tests: priority, greedy and lazy repeats, nullable loops, unset versus empty
//! groups, UTF-8 and CRLF, empty-match iteration, and the parser's errors (each points at the
//! exact bytes and gives a fix). The Go-checked tables are in `fixture_test.zig`.

const std = @import("std");
const re = @import("regex.zig");

const gpa = std.testing.allocator;

/// Every match of `pat` in `text` with its groups, as Go's `FindAllStringSubmatchIndex`
/// writes them: `[[s0 e0 s1 e1 ...] ...]`, -1 for a group that took no part.
pub fn allMatches(a: std.mem.Allocator, pat: []const u8, text: []const u8) ![]const u8 {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    var r = switch (try re.Regex.compile(gpa, ea.allocator(), pat)) {
        .ok => |r| r,
        .err => |e| return std.fmt.allocPrint(a, "error {d}-{d}: {s}", .{ e.start, e.end, e.msg }),
    };
    defer r.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    var it = r.iter(text, true);
    try out.writer.writeByte('[');
    var first = true;
    while (try it.next()) |m| {
        if (!first) try out.writer.writeByte(' ');
        first = false;
        try out.writer.writeByte('[');
        for (m, 0..) |s, i| {
            if (i > 0) try out.writer.writeByte(' ');
            if (s == re.none) try out.writer.writeAll("-1") else try out.writer.print("{d}", .{s});
        }
        try out.writer.writeByte(']');
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

fn expectAll(pat: []const u8, text: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const got = try allMatches(arena.allocator(), pat, text);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("pattern {s} on \"{s}\":\n  want {s}\n  got  {s}\n", .{ pat, text, want, got });
        return error.TestUnexpectedResult;
    }
}

fn expectErr(pat: []const u8, start: u32, end: u32, msg_part: []const u8) !void {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    switch (try re.Regex.compile(gpa, ea.allocator(), pat)) {
        .ok => |r| {
            var x = r;
            x.deinit();
            std.debug.print("pattern {s}: compiled, want an error\n", .{pat});
            return error.TestUnexpectedResult;
        },
        .err => |e| {
            if (e.start != start or e.end != end or std.mem.indexOf(u8, e.msg, msg_part) == null or e.fix.len == 0) {
                std.debug.print("pattern {s}: got {d}-{d} \"{s}\" (fix \"{s}\"), want {d}-{d} \"{s}\"\n", .{ pat, e.start, e.end, e.msg, e.fix, start, end, msg_part });
                return error.TestUnexpectedResult;
            }
        },
    }
}

test "leftmost-first: the first alternative wins, not the longest" {
    try expectAll("a|ab", "ab", "[[0 1]]");
    try expectAll("ab|a", "ab", "[[0 2]]");
    try expectAll("(a|ab)(c|bcd)", "abcd", "[[0 4 0 1 1 4]]");
    // the leftmost start wins over any priority
    try expectAll("b|ab", "ab", "[[0 2]]");
}

test "greedy and lazy" {
    try expectAll("a+", "aaa", "[[0 3]]");
    try expectAll("a+?", "aaa", "[[0 1] [1 2] [2 3]]");
    try expectAll("a*?b", "aab", "[[0 3]]");
    try expectAll("(a+)(a*)", "aaa", "[[0 3 0 3 3 3]]");
    try expectAll("(a+?)(a*)", "aaa", "[[0 3 0 1 1 3]]");
    try expectAll("a{2,3}", "aaaaaaa", "[[0 3] [3 6]]");
    try expectAll("a{2,3}?", "aaaaa", "[[0 2] [2 4]]");
    try expectAll("a{2,}", "a aa aaaa", "[[2 4] [5 9]]");
    try expectAll("<.+?>", "<a><b>", "[[0 3] [3 6]]");
    try expectAll("<.+>", "<a><b>", "[[0 6]]");
}

test "unset and empty groups are different" {
    // group 2 takes no part: -1; group 1 matches empty text: equal start and end
    try expectAll("(a*)|(b)", "c", "[[0 0 0 0 -1 -1] [1 1 1 1 -1 -1]]");
    try expectAll("(a)|(b)", "b", "[[0 1 -1 -1 0 1]]");
    try expectAll("x(y?)z", "xz", "[[0 2 1 1]]");
    try expectAll("x(y)?z", "xz", "[[0 2 -1 -1]]");
    // the last iteration of a repeated group wins
    try expectAll("(a|b)+", "ab", "[[0 2 1 2]]");
    // a group in an iteration that didn't happen keeps the earlier iteration's value
    try expectAll("(?:(a)|b)+", "ab", "[[0 2 0 1]]");
}

test "empty matches: one character on, never right after a match" {
    try expectAll("", "abc", "[[0 0] [1 1] [2 2] [3 3]]");
    try expectAll("a*", "baaac", "[[0 0] [1 4] [5 5]]");
    try expectAll("a*", "", "[[0 0]]");
    try expectAll("x*", "é😀", "[[0 0] [2 2] [6 6]]");
    try expectAll("\\b", "ab cd", "[[0 0] [2 2] [3 3] [5 5]]");
}

test "UTF-8: dot and classes take whole characters, offsets are bytes" {
    try expectAll(".", "aé😀", "[[0 1] [1 3] [3 7]]");
    try expectAll("[é-ë]+", "café ë", "[[3 5] [6 8]]");
    try expectAll("[^a]", "aé", "[[1 3]]");
    try expectAll("\\x{1F600}", "a😀", "[[1 5]]");
    try expectAll("😀+", "😀😀x", "[[0 8]]");
    // \w is ASCII, as in Go
    try expectAll("\\w+", "naïve", "[[0 2] [4 6]]");
}

test "anchors, lines and CRLF" {
    try expectAll("^a", "aa", "[[0 1]]");
    try expectAll("a$", "aa\n", "[]");
    try expectAll("(?m)^a", "a\na\r\na", "[[0 1] [2 3] [5 6]]");
    // `$` with (?m) is before `\n`, so a `\r` stays in front of it
    try expectAll("(?m)a$", "a\r\na\n", "[[3 4]]");
    try expectAll("(?m)a\\r?$", "a\r\na\n", "[[0 2] [3 4]]");
    try expectAll("\\Aa|b\\z", "ab", "[[0 1] [1 2]]");
    try expectAll("(?m)^$", "a\n\nb", "[[2 2]]");
    try expectAll("(?m)^", "a\nb\n", "[[0 0] [2 2] [4 4]]");
}

test "flags" {
    try expectAll("(?i)abc", "xABcx", "[[1 4]]");
    try expectAll("a(?i)b|c", "aBC", "[[0 2] [2 3]]");
    try expectAll("(?i:a)b", "AbAB", "[[0 2]]");
    try expectAll("(?i)[a-c]+", "xAbCd", "[[1 4]]");
    try expectAll("(?i)[^a]", "aAb", "[[2 3]]");
    try expectAll("(?s).+", "a\nb", "[[0 3]]");
    try expectAll(".+", "a\nb", "[[0 1] [2 3]]");
    try expectAll("(?i)é", "É", "[]"); // ASCII folding only
    try expectAll("(?i-i)a", "A", "[]");
}

test "classes and escapes" {
    try expectAll("[]a]+", "a]b", "[[0 2]]");
    try expectAll("[a-]+", "a-b", "[[0 2]]");
    try expectAll("[\\d-]+", "1-2 x", "[[0 3]]");
    try expectAll("[[:alpha:]]+", "ab1", "[[0 2]]");
    try expectAll("[[:^digit:]x]+", "1ab2", "[[1 3]]");
    try expectAll("[\\[\\]]", "[]", "[[0 1] [1 2]]");
    try expectAll("\\.\\*\\{", "a.*{", "[[1 4]]");
    try expectAll("\\s+", "a \t\nb\x0bc", "[[1 4]]");
    try expectAll("\\D\\S\\W", "a1 x!y", "[[0 3]]");
    try expectAll("\\x41\\x{42}", "AB", "[[0 2]]");
    try expectAll("a}", "a}", "[[0 2]]");
}

test "parse errors point at the exact bytes" {
    try expectErr("(ab", 0, 1, "never closed");
    try expectErr("ab)", 2, 3, "closes no group");
    try expectErr("[ab", 0, 1, "never closed");
    try expectErr("a**", 1, 3, "can't follow another repeat");
    try expectErr("*a", 0, 1, "nothing to repeat");
    try expectErr("a*+", 1, 3, "possessive");
    try expectErr("(\\w+)\\1", 5, 7, "backreference");
    try expectErr("a(?=b)", 1, 4, "lookahead");
    try expectErr("(?<=a)b", 0, 4, "lookbehind");
    try expectErr("(?<y>a)", 0, 3, "`(?<` isn't how rite names a group");
    try expectErr("(?>a)", 0, 3, "atomic");
    try expectErr("\\p{L}", 0, 2, "Unicode classes");
    try expectErr("a\\Z", 1, 3, "\\Z");
    try expectErr("[z-a]", 1, 4, "runs backwards");
    try expectErr("a{,3}", 1, 3, "least count");
    try expectErr("a{3", 1, 2, "doesn't start a repeat");
    try expectErr("a{5,2}", 1, 6, "less than the least");
    try expectErr("a{1001}", 1, 7, "over the limit");
    try expectErr("^*", 0, 2, "can't be repeated");
    try expectErr("(?P<a>x)(?P<a>y)", 12, 13, "used twice");
    try expectErr("(?P<1a>x)", 4, 6, "valid group name");
    try expectErr("(?x)a", 2, 3, "verbose");
    try expectErr("(?q)a", 2, 3, "unknown flag");
    try expectErr("\\q", 0, 2, "unknown escape");
    try expectErr("a\\", 1, 2, "lone");
    try expectErr("[[:foo:]]", 1, 8, "unknown class");
    try expectErr("\\x{D800}", 0, 8, "isn't a Unicode character");
    // a sign is not a hex digit (Go refuses these; `parseInt` alone would take them)
    try expectErr("\\x-0", 0, 4, "two hex digits");
    try expectErr("\\x+9", 0, 4, "two hex digits");
    try expectErr("\\x{-0}", 0, 6, "isn't a hex number");
    try expectErr("\\x{+b}", 0, 6, "isn't a hex number");
    try expectErr("[a\\bc]", 2, 4, "class");
}

test "escape gives a pattern for the text itself" {
    const s = "a.b*c(d)[e]{f}|g^h$i\\j+k?";
    const p = try re.escape(gpa, s);
    defer gpa.free(p);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const want = try std.fmt.allocPrint(arena.allocator(), "[[0 {d}]]", .{s.len});
    try expectAll(p, s, want);
}

test "literal fast path and prefix skip give the same answers" {
    try expectAll("needle", "hay needle hay needle", "[[4 10] [15 21]]");
    try expectAll("ab(c|d)", "xxabd abc", "[[2 5 4 5] [6 9 8 9]]");
    try expectAll("ab\\b", "abc ab", "[[4 6]]");
    try expectAll("é+x", "aééx", "[[1 6]]");
    // (?m)^: the skip goes to each line start, empty lines and the very end included
    try expectAll("(?m)^b", "b\nab\nb\n\nb", "[[0 1] [5 6] [8 9]]");
    try expectAll("(?m)^", "a\n\nb\n", "[[0 0] [2 2] [3 3] [5 5]]");
    try expectAll("(?m)^x*", "ab\nxx\r\nx", "[[0 0] [3 5] [7 8]]");
    try expectAll("(?m)^a|b", "cb\na", "[[1 2] [3 4]]");
}

test "a `[:` with no `:]` after it is a literal `[`, as in Go" {
    // `[:]` holds no `:]` of its own: its `:` belongs to the opener (this used to panic)
    try expectAll("[[:]]", "[:]x", "[[1 3]]"); // the class `[[:]`, then a literal `]`
    try expectAll("[[:]", ":[", "[[0 1] [1 2]]");
    try expectAll("[[:]+", "a[::[b", "[[1 5]]");
    try expectErr("[[:]a:]]", 1, 7, "unknown class `[:]a:]`");
    try expectErr("[[:]:]", 1, 6, "unknown class");
    try expectAll("[[:alpha:][:]x", "a:x[", "[[1 3]]");
}

test "every prefix of every class syntax compiles or fails cleanly" {
    const syntaxes = [_][]const u8{
        "[[:alpha:]]",  "[[:^alpha:]x]", "[[:]]",       "[[:]a:]]",       "[[:^:]]",
        "[^[:digit:]]", "[a-z[:space:]]", "[[:foo:]]x", "[\\d-x]",        "[\\x{41}-\\x{5A}]",
        "[]a]",         "[^]a]",          "[a-]",       "[[:word:]-z]",   "(?i)[[:^lower:]]",
        "[[::]]",       "[[:::]]",        "[:alpha:]",  "[[[:alpha:]]]",  "[\\[:alpha:]]",
    };
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    for (syntaxes) |s| {
        for (0..s.len + 1) |n| {
            // the prefix alone, and with the closers an editor adds after the cursor
            for ([_][]const u8{ "", "]", "]]", ":]]", "a" }) |tail| {
                const pat = try std.mem.concat(ea.allocator(), u8, &.{ s[0..n], tail });
                switch (try re.Regex.compile(gpa, ea.allocator(), pat)) {
                    .ok => |r| {
                        var x = r;
                        _ = try x.isMatch("a[:]b");
                        x.deinit();
                    },
                    .err => |e| try std.testing.expect(e.start <= e.end and e.end <= pat.len and e.fix.len > 0),
                }
            }
        }
    }
}

test "(?i) folds a negated named class before negating it, as Go does" {
    try expectAll("(?i)[[:^lower:]]", "aA1", "[[2 3]]");
    try expectAll("(?i)[[:^upper:]]", "aA1", "[[2 3]]");
    try expectAll("(?i)[[:^alpha:]x]", "aXx1", "[[1 2] [2 3] [3 4]]");
    try expectAll("(?i)[^[:lower:]]", "aA1", "[[2 3]]");
    try expectAll("[[:^lower:]]", "aA1", "[[1 2] [2 3]]");
    // \W and \D hold no letters, so folding them changes nothing, before or after
    try expectAll("(?i)[\\W]", "aA!", "[[2 3]]");
    try expectAll("(?i)[\\D]", "a1", "[[0 1]]");
}

test "U+FFFD: a bad byte is U+FFFD on every path, fast or not (Go agrees)" {
    // the literal path, the prefix skip and the VM must all read `\xff` as U+FFFD
    try expectAll("\\x{FFFD}", "x\xffy", "[[1 2]]");
    try expectAll("\\x{FFFD}y", "x\xffy", "[[1 3]]");
    try expectAll("(?:\\x{FFFD}|zzz)y", "x\xffy", "[[1 3]]");
    try expectAll("a\\x{FFFD}b", "a\xe2\x82b a\xef\xbf\xbdb", "[[5 10]]");
    try expectAll("a\\x{FFFD}", "a\xe2\x82b", "[[0 2]]");
    // the real character, three bytes, matches too
    try expectAll("\\x{FFFD}", "\xef\xbf\xbd", "[[0 3]]");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const fixture = @import("fixture.zig");
    for ([_][]const u8{ "\\x{FFFD}", "\\x{FFFD}y", "x\\x{FFFD}", "(?m)^\\x{FFFD}", "\\A\\x{FFFD}" }) |p| {
        for ([_][]const u8{ "x\xffy", "\xff", "a\n\xffy", "\xef\xbf\xbd\xff" }) |t| {
            if (try fixture.fastPathsAgree(gpa, arena.allocator(), p, t)) |why| {
                std.debug.print("{s} on {f}: {s}\n", .{ p, std.json.fmt(t, .{}), why });
                return error.TestUnexpectedResult;
            }
        }
    }
}

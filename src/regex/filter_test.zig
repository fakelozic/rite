//! The prefilters (`filter.zig`, `scan.zig`, `skip.zig`): which ones a pattern gets, that every
//! one gives exactly the plain VM's answers (each on alone and all together, `fixture.zig`), on
//! the research's traps, random texts, every vector alignment and a text that ends right before
//! an unreadable page; and that their work stays linear in the text.

const std = @import("std");
const re = @import("regex.zig");
const fixture = @import("fixture.zig");
const skip = @import("skip.zig");

const gpa = std.testing.allocator;

fn compileOk(pat: []const u8) !re.Regex {
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    return (try re.Regex.compile(gpa, ea.allocator(), pat)).ok;
}

fn expectAgree(pat: []const u8, text: []const u8, stats: ?*skip.Stats) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    if (try fixture.fastPathsAgreeCounting(gpa, arena.allocator(), pat, text, stats)) |why| {
        std.debug.print("{s} on {f}: {s}\n", .{ pat, std.json.fmt(text, .{}), why });
        return error.TestUnexpectedResult;
    }
}

test "the benchmark patterns get the filters they are meant to" {
    const Want = struct { []const u8, bool, usize, bool, bool };
    // pattern, first, exact alternatives, req, req_line
    const cases = [_]Want{
        .{ "ERROR", true, 1, false, false },
        // ` service=` comes after a part of two close widths: checking `first`'s candidates is
        // cheaper than a required run
        .{ "level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}", true, 0, false, false },
        .{ "(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+", true, 0, false, false },
        .{ "request_id=[0-9a-f]{16}[^\\n]*expired", true, 0, true, true },
        .{ "WARN|ERROR|TIMEOUT", true, 3, false, false },
        .{ "(?i)wArN", true, 1, false, false },
        .{ "\\d{4}-\\d{2}", true, 1, false, false },
        .{ "level=(WARN|ERROR) service=(auth|api) code=([45][0-9]{2})", true, 0, false, false },
        // a part that varies by more than `req_slack` bytes before the run
        .{ "level=\\w{1,40} service=", true, 0, true, true },
        // a `.` can take `\n` with (?s): the run is still required, but not on one line
        .{ "(?s)id=.*expired", true, 0, true, false },
        // nullable, or no byte set small enough to probe: no filter
        .{ "a*", false, 0, false, false },
        .{ "[a-z]+x", false, 0, false, false },
        // groups and assertions are never exact
        .{ "(ERROR)", true, 0, false, false },
        .{ "\\bERROR", true, 0, false, false },
    };
    for (cases) |c| {
        var r = try compileOk(c[0]);
        defer r.deinit();
        const f = r.p.filters;
        errdefer std.debug.print("pattern {s}\n", .{c[0]});
        try std.testing.expectEqual(c[1], f.first != null);
        try std.testing.expectEqual(c[2], f.exact.len);
        try std.testing.expectEqual(c[3], f.req != null);
        try std.testing.expectEqual(c[4], f.req_line);
    }
    // the merged first bytes of an alternation, and the fixed offset of the anchored case's
    // probes: they fall on `level=WARN`, not on the date every line has
    var r = try compileOk("(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+");
    defer r.deinit();
    for (r.p.filters.first.?.probes) |p| try std.testing.expect(p.off >= 27 and p.off <= 30);
}

test "the research's traps and leftmost-first corners agree with the plain VM" {
    const cases = [_][2][]const u8{
        // an earlier required-literal hit can belong to a later-starting match
        .{ "(?:a.*b|c)d", "a cdbd" },
        .{ "(?:a[^\\n]*b|c)d", "a cdbd\nx cd" },
        .{ "a[^\\n]*b", "a b b\nab ba b" },
        .{ "x[^\\n]*expired", "expired x\nx expired expired\nxx\nexpired" },
        .{ "a|ab", "abab a" },
        .{ "ab|a", "abab a" },
        .{ "aba", "ababababa" },
        .{ "a?b", "ab b aab" },
        .{ "(a?)*b", "aab b" },
        .{ "a+?b", "aaab" },
        .{ "(?:ab)+|a", "abababa" },
        .{ "\\bab\\b", "ab abab ab" },
        .{ "(?m)^ab$", "ab\r\nab\nab" },
        .{ "(?m)ab$", "ab\r\nab\nab" },
        .{ "(?i)é|ab", "AB é É aB" },
        .{ "é[0-9]", "é1 \xc3\xa9x é2" },
        .{ "日本", "日日本本日本" },
        .{ "(?i)wArN", "WARN warn wArN WAR NwarN" },
        .{ "WARN|ERROR|TIMEOUT", "TIMEOUERRORWARNWARTIMEOUT" },
        .{ "\\d{4}-\\d{2}", "12345-672345-90 123-45 1234-5" },
        .{ "a.c|abd", "abd abc a\nc" },
        .{ "(?s)a.c", "a\nc a\xffc" },
        .{ "[^a]x", "éx ax \xffx" },
        // a class above ASCII merged with a literal: its first byte is any byte from 0x80
        .{ "[é-ë]|ab", "é ab ë \xff" },
        .{ "\\x{FFFD}|ab", "\xff ab \xef\xbf\xbd" },
        .{ "x\\x{FFFD}", "x\xff x\xef\xbf\xbd" },
        .{ "(?:a|b)c[^\\n]*d", "ac bcd\nbc d" },
        .{ "ab[^\\n]*cd|ef", "ab ef cd" },
        .{ "", "abc" },
        .{ "a{0}b", "ab" },
        .{ "(?:)ab", "aab" },
    };
    var stats: skip.Stats = .{};
    for (cases) |c| try expectAgree(c[0], c[1], &stats);
}

test "random texts: every fast path alone and together equals the plain VM, and each one runs" {
    const pats = [_][]const u8{
        "ab",          "a|ab",             "ab|a",      "abc|bcd|cd", "(?i)ab",    "(?i)aB|c",        "a[bc]d", "[ab]{2}c",
        "a[^\\n]*d",   "(?:ab|c)[^\\n]*d", "(a)b|c(d)", "\\bab",      "(?m)^ab",   "(?m)^a[^\\n]*d$", "a.*d",   "(?s)a.*d",
        "(?:a.*b|c)d", "a+b",              "(a|b)+d",   "ab?c",       "a\\nb",
        "é|ab",
        "\\Aab",       "a\\d\\d",          "\\w+d",     "[^a]b",      "(?:ab){2}", "ab[cd]{2,3}",
    };
    const alpha = [_][]const u8{ "a", "b", "c", "d", " ", "\n", "é", "1", "A", "B" };
    var prng: std.Random.DefaultPrng = .init(1729);
    const rand = prng.random();
    var stats: skip.Stats = .{};
    var buf: [64]u8 = undefined;
    for (pats) |pat| {
        for (0..60) |_| {
            var n: usize = 0;
            const len = rand.uintLessThan(usize, 14);
            for (0..len) |_| {
                const s = alpha[rand.uintLessThan(usize, alpha.len)];
                @memcpy(buf[n..][0..s.len], s);
                n += s.len;
            }
            try expectAgree(pat, buf[0..n], &stats);
        }
    }
    // the tests above can only vouch for a fast path that actually ran
    inline for (@typeInfo(skip.Stats).@"struct".field_names) |name| {
        errdefer std.debug.print("{s} never ran\n", .{name});
        try std.testing.expect(@field(stats, name) > 0);
    }
}

test "a space and a control byte as a class, on texts longer than two vectors" {
    // `{c, ' '}` with c < 0x20 sorts like a folded letter pair (`{c, 0x20}`) but isn't one: the
    // vector loops must still find it, whether it is the pattern, its first bytes or a run every
    // match holds. Texts of 70 and 130 bytes put a match in the two-vector loop, the one-vector
    // loop and the scalar tail.
    const Case = struct { []const u8, []const []const u8 };
    const blank: []const []const u8 = &.{ " ", "\t" };
    const cases = [_]Case{
        .{ "[ \\t]", blank },               .{ "[\\t ]", blank },             .{ "[[:blank:]]", blank },
        .{ "\\t| ", blank },                .{ "(?:\\t| )", blank },          .{ "[ \\t]+", blank },
        .{ "[ \\n]", &.{"\n"} },            .{ "[ \\r]", &.{"\r"} },          .{ "x[ \\t]y", &.{ "x y", "x\ty" } },
        .{ "x[^\\n]*[ \\t]Q", &.{"x\tQ"} }, .{ "(?m)^#[ \\t]", &.{"\n#\t"} }, .{ "k[ \\t]*=", &.{"k\t="} },
        .{ "[ \\t]+$", &.{" \n"} },
    };
    var stats: skip.Stats = .{};
    for (cases) |c| {
        for ([_]usize{ 70, 130 }) |len| {
            for ([_]usize{ 1, len / 2, len - 6 }) |at| {
                for (c[1]) |needle| {
                    var buf: [130]u8 = undefined;
                    const text = buf[0..len];
                    @memset(text, 'a');
                    @memcpy(text[at..][0..needle.len], needle);
                    try expectAgree(c[0], text, &stats);
                }
            }
        }
    }
    // and the answer itself, not only agreement
    var r = try compileOk("[ \\t]");
    defer r.deinit();
    var text: [300]u8 = @splat('a');
    text[3] = '\t';
    text[150] = ' ';
    r.start(text.len);
    try std.testing.expectEqual(@as(usize, 3), (try r.find(&text, 0, false)).?[0]);
    r.start(text.len);
    try std.testing.expectEqual(@as(usize, 150), (try r.find(&text, 4, false)).?[0]);
    try std.testing.expect(try r.isMatch(text[100..]));
}

test "every vector alignment, the scalar tail, and a text that ends at an unreadable page" {
    // page_size_min is the real page size on x86-64 (4 KiB); bigger pages only move the guard
    const page = std.heap.page_size_min;
    const mem = try std.posix.mmap(null, 2 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.mprotect(mem[page..].ptr, page, .{}));
    const pats = [_][]const u8{ "ERROR", "(?i)warn", "WARN|ERROR|TIMEOUT", "\\d{4}-\\d{2}", "level=(WARN|ERROR) x", "x[^\\n]*expired" };
    const needles = [_][]const u8{ "ERROR", "wArN", "TIMEOUT", "2026-12", "level=ERROR x", "x expired" };
    for (pats, needles) |pat, needle| {
        var r = try compileOk(pat);
        defer r.deinit();
        for (0..100) |len| {
            if (len < needle.len) continue;
            // the text is the last `len` bytes of the readable page: any read past it faults
            const text = mem[page - len .. page];
            for (0..len - needle.len + 1) |at| {
                @memset(text, 'R');
                @memcpy(text[at..][0..needle.len], needle);
                for ([_]bool{ true, false }) |groups| {
                    r.start(text.len);
                    const m = (try r.find(text, 0, groups)) orelse return error.TestUnexpectedResult;
                    try std.testing.expectEqual(at, m[0]);
                    try std.testing.expectEqual(at + needle.len, m[1]);
                }
                try std.testing.expect(try r.isMatch(text));
            }
            // the needle cut short by the page end: no match, and no read past it
            for (1..needle.len) |k| {
                @memset(text, 'R');
                @memcpy(text[len - k ..], needle[0..k]);
                try std.testing.expect(!try r.isMatch(text));
                r.start(text.len);
                try std.testing.expect(try r.find(text, 0, true) == null);
            }
        }
    }
}

pub fn workOn(r: *re.Regex, text: []const u8) !u64 {
    var it = r.iter(text, false);
    while (try it.next()) |_| {}
    return r.vm.work;
}

/// The work of a walk over `head`, then `unit` repeated to 2^12, 2^13 and 2^14 bytes, then
/// `tail`, doubles with the text.
pub fn expectLinear(pat: []const u8, head: []const u8, unit: []const u8, tail: []const u8) !void {
    var r = try compileOk(pat);
    defer r.deinit();
    var works: [3]u64 = undefined;
    for (&works, 0..) |*w, i| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendSlice(gpa, head);
        while (text.items.len < @as(usize, 1) << @intCast(12 + i)) try text.appendSlice(gpa, unit);
        try text.appendSlice(gpa, tail);
        w.* = try workOn(&r, text.items);
    }
    for (1..3) |i| {
        const ratio = @as(f64, @floatFromInt(works[i])) / @as(f64, @floatFromInt(works[i - 1]));
        errdefer std.debug.print("{s}: work {any}\n", .{ pat, works });
        try std.testing.expect(ratio > 1.7 and ratio < 2.3);
    }
}

test "adversarial texts: the filters' work grows linearly with the text" {
    // dense candidates that fail late: the probes match at every other byte
    try expectLinear("ERROR", "", "OROR", "");
    try expectLinear("ORORORORX", "", "OR", "");
    // a merged alternation whose first bytes match everywhere
    try expectLinear("aaaab|aaaac", "", "a", "");
    // starts that die at once on one long line before a required run, again and again
    try expectLinear("a[bc]x?y[^\\n]*expired", "", "acz", " y expired\n");
    // a thread that lives across the whole text while the next start is far away
    try expectLinear("a[^\\n]*Q|zz", "a", "b", "");
    // the same with no DFA (a `\\b` after a character): the VM's thread lives across the text
    try expectLinear("a[^\\n]*Q\\b|zz", "a", "b", "");
    // a required run on every line, far from a start that never comes
    try expectLinear("zz[^\\n]*expired", "", "expired a\n", "");
    // matches everywhere
    try expectLinear("\\d{4}-\\d{2}", "", "2026-12-06 ", "");
    try expectLinear("(?i)ab", "", "aBxAb", "");
}

test "the filters count their work and stop at the budget" {
    const text = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(text);
    @memset(text, 'R');
    // exact, first and req each scan the whole text: about one unit per 16 bytes, not zero
    for ([_][]const u8{ "ERROR", "ERROR\\b", "x[^\\n]*ERROR" }) |pat| {
        var r = try compileOk(pat);
        defer r.deinit();
        try std.testing.expect(try r.findOnce(text, false) == null);
        errdefer std.debug.print("{s}: work {d}\n", .{ pat, r.vm.work });
        try std.testing.expect(r.vm.work >= text.len / 20 and r.vm.work < text.len / 4);
        // a budget smaller than the scan: the call fails with `Limit`, never a wrong answer
        r.start(text.len);
        r.vm.limit = 1000;
        try std.testing.expectError(error.Limit, r.find(text, 0, false));
    }
}

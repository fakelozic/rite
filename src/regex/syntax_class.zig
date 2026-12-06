//! Classes and escapes for the pattern parser (`syntax.zig`): `[...]`, `[[:alpha:]]`, `\d \s \w`
//! (ASCII, as in Go), `\x41`, `\x{1F600}`, `\n \t \r \f \v \a`, `\` before punctuation, and the
//! errors for escapes rite doesn't have (`\1`, `\p{L}`, `\Z`, ...). Also the range-set helpers:
//! ASCII case folding, sorting and merging, negation.

const std = @import("std");
const syn = @import("syntax.zig");

const Allocator = std.mem.Allocator;
const Parser = syn.Parser;
const Range = syn.Range;
const ParseError = syn.ParseError;
const max_cp: u21 = 0x10FFFF;

const Ranges = std.ArrayList(Range);

/// What an escape stands for.
const Escaped = union(enum) {
    char: u21,
    /// a Perl class (`\d`), possibly negated (`\D`)
    perl: struct { which: u8, negated: bool },
    assert: syn.Assert,
};

/// `\` outside a class: a literal, a Perl class or an assertion.
pub fn parseEscapeAtom(p: *Parser) ParseError!u32 {
    const start = p.pos;
    switch (try parseEscape(p, false)) {
        .char => |cp| return syn.literal(p, cp, start),
        .assert => |a| return p.node(.{ .assert = a }, start),
        .perl => |pc| {
            var r: Ranges = .empty;
            try perlRanges(p.a, &r, pc.which);
            return p.classNode(&r, pc.negated, start);
        },
    }
}

fn parseEscape(p: *Parser, in_class: bool) ParseError!Escaped {
    const start = p.pos;
    p.pos += 1; // the backslash
    if (p.atEnd()) return p.fail(start, start + 1, "write `\\\\` to match a backslash", "the pattern ends with a lone `\\`", .{});
    const c = p.peek();
    if (c >= 0x80) {
        _, const n = p.cpAt(p.pos);
        return p.fail(start, p.pos + n, "write the character without the backslash", "unknown escape `\\{s}`", .{p.src[p.pos .. p.pos + n]});
    }
    p.pos += 1;
    switch (c) {
        'd', 's', 'w' => return .{ .perl = .{ .which = c, .negated = false } },
        'D', 'S', 'W' => return .{ .perl = .{ .which = std.ascii.toLower(c), .negated = true } },
        'n' => return .{ .char = '\n' },
        't' => return .{ .char = '\t' },
        'r' => return .{ .char = '\r' },
        'f' => return .{ .char = 0x0C },
        'v' => return .{ .char = 0x0B },
        'a' => return .{ .char = 0x07 },
        'x' => return .{ .char = try hexEscape(p, start) },
        'b', 'B', 'A', 'z' => {
            if (in_class) return p.fail(start, p.pos, "move it out of the `[...]`; inside a class only characters count", "`\\{c}` matches a position, so it can't be in a class", .{c});
            return .{ .assert = switch (c) {
                'b' => .word,
                'B' => .not_word,
                'A' => .text_start,
                else => .text_end,
            } };
        },
        'Z' => return p.fail(start, p.pos, "write `\\z` for the end of the text (or `\\n?\\z` to allow one final newline)", "`\\Z` isn't supported", .{}),
        '1'...'9' => return p.fail(start, p.pos, "capture both parts and compare them in rite: `m.group(1) == m.group(2)`", "backreference `\\{c}` isn't supported (rite matches in linear time)", .{c}),
        'k', 'g' => return p.fail(start, p.pos, "capture both parts and compare them in rite: `m.named(\"a\") == m.named(\"b\")`", "backreference `\\{c}` isn't supported (rite matches in linear time)", .{c}),
        '0' => return p.fail(start, p.pos, "write `\\x00` for the NUL character", "octal escapes like `\\0` aren't supported", .{}),
        'p', 'P' => return p.fail(start, p.pos, "list the characters in a class instead, e.g. `[a-zA-Zà-ÿ]`; `\\w` is ASCII letters, digits and `_`", "Unicode classes `\\{c}{{...}}` aren't supported", .{c}),
        'Q', 'E' => return p.fail(start, p.pos, "build the pattern with `regex.escape(text)` to match text exactly", "`\\Q...\\E` isn't supported", .{}),
        else => {
            if (std.ascii.isAlphanumeric(c)) {
                return p.fail(start, p.pos, "write the letter without the backslash; the escapes are \\d \\s \\w \\D \\S \\W \\b \\B \\A \\z \\n \\t \\r \\f \\v \\a \\x", "unknown escape `\\{c}`", .{c});
            }
            // `\` before any other ASCII character (punctuation, a space) is that character
            return .{ .char = c };
        },
    }
}

/// `\xHH` or `\x{H...}` (the `\x` is already read).
fn hexEscape(p: *Parser, start: u32) ParseError!u21 {
    const bad = "write two hex digits (`\\x41`) or a code point in braces (`\\x{1F600}`)";
    if (p.peek() == '{') {
        p.pos += 1;
        const ds = p.pos;
        while (!p.atEnd() and p.peek() != '}') p.pos += 1;
        if (p.atEnd()) return p.fail(start, ds, bad, "this `\\x{{` is never closed", .{});
        const digits = p.src[ds..p.pos];
        p.pos += 1;
        // only hex digits: `parseInt` would also take a sign (`\x{-0}`, `\x{+b}`), Go doesn't
        if (!allHex(digits)) return p.fail(start, p.pos, bad, "`{s}` isn't a hex number", .{digits});
        const v = std.fmt.parseInt(u32, digits, 16) catch return p.fail(start, p.pos, bad, "`{s}` isn't a hex number", .{digits});
        if (digits.len == 0 or digits.len > 6 or v > max_cp or (v >= 0xD800 and v <= 0xDFFF)) {
            return p.fail(start, p.pos, "use a code point from 0 to 10FFFF that isn't a surrogate (D800-DFFF)", "`\\x{{{s}}}` isn't a Unicode character", .{digits});
        }
        return @intCast(v);
    }
    if (p.pos + 2 > p.src.len) return p.fail(start, @intCast(p.src.len), bad, "`\\x` needs two hex digits", .{});
    const digits = p.src[p.pos .. p.pos + 2];
    if (!allHex(digits)) return p.fail(start, p.pos + 2, bad, "`\\x` needs two hex digits", .{});
    const v = std.fmt.parseInt(u8, digits, 16) catch return p.fail(start, p.pos + 2, bad, "`\\x` needs two hex digits", .{});
    p.pos += 2;
    return v;
}

fn allHex(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// `[...]` at `p.pos`.
pub fn parseClass(p: *Parser) ParseError!u32 {
    const start = p.pos;
    p.pos += 1;
    var negated = false;
    if (p.peek() == '^') {
        negated = true;
        p.pos += 1;
    }
    var r: Ranges = .empty;
    var first = true;
    while (true) {
        if (p.atEnd()) return p.fail(start, start + 1, "close it with `]`, or write `\\[` to match a bracket", "this `[` is never closed", .{});
        const c = p.peek();
        if (c == ']' and !first) break;
        first = false;
        const item_start = p.pos;
        // [:alpha:]
        if (c == '[' and p.peekAt(1) == ':') {
            if (try posixClass(p, &r)) continue;
        }
        const lo = try classAtom(p, &r) orelse continue;
        // a range `a-z`, unless the `-` is the last thing before `]`
        if (p.peek() == '-' and p.peekAt(1) != ']' and p.pos + 1 < p.src.len) {
            p.pos += 1;
            const hi_start = p.pos;
            const hi = try classAtom(p, &r) orelse return p.fail(item_start, p.pos, "write a range between two characters, like `a-z`; put `-` last to match it", "a class like `\\d` can't end a range", .{});
            if (hi < lo) return p.fail(item_start, p.pos, "write the smaller character first", "the range `{s}` runs backwards", .{p.src[item_start..p.pos]});
            _ = hi_start;
            try r.append(p.a, .{ .lo = lo, .hi = hi });
        } else try r.append(p.a, .{ .lo = lo, .hi = lo });
    }
    p.pos += 1; // ]
    return p.classNode(&r, negated, start);
}

/// One character in a class, or null when it was a Perl class (added to `r` already).
fn classAtom(p: *Parser, r: *Ranges) ParseError!?u21 {
    const start = p.pos;
    if (p.peek() == '\\') {
        switch (try parseEscape(p, true)) {
            .char => |cp| return cp,
            .perl => |pc| {
                var sub: Ranges = .empty;
                try perlRanges(p.a, &sub, pc.which);
                if (pc.negated) try negateFolded(p, &sub);
                try r.appendSlice(p.a, sub.items);
                if (p.peek() == '-' and p.peekAt(1) != ']' and p.pos + 1 < p.src.len) {
                    return p.fail(start, p.pos + 1, "write a range between two characters, like `a-z`; put `-` last to match it", "a class like `\\d` can't start a range", .{});
                }
                return null;
            },
            .assert => unreachable, // parseEscape refuses them in a class
        }
    }
    const cp, const n = p.cpAt(p.pos);
    p.pos += n;
    return cp;
}

const posix = [_]struct { []const u8, []const Range }{
    .{ "alnum", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
    .{ "alpha", &.{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
    .{ "ascii", &.{.{ .lo = 0, .hi = 0x7F }} },
    .{ "blank", &.{ .{ .lo = '\t', .hi = '\t' }, .{ .lo = ' ', .hi = ' ' } } },
    .{ "cntrl", &.{ .{ .lo = 0, .hi = 0x1F }, .{ .lo = 0x7F, .hi = 0x7F } } },
    .{ "digit", &.{.{ .lo = '0', .hi = '9' }} },
    .{ "graph", &.{.{ .lo = '!', .hi = '~' }} },
    .{ "lower", &.{.{ .lo = 'a', .hi = 'z' }} },
    .{ "print", &.{.{ .lo = ' ', .hi = '~' }} },
    .{ "punct", &.{ .{ .lo = '!', .hi = '/' }, .{ .lo = ':', .hi = '@' }, .{ .lo = '[', .hi = '`' }, .{ .lo = '{', .hi = '~' } } },
    .{ "space", &.{ .{ .lo = '\t', .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } } },
    .{ "upper", &.{.{ .lo = 'A', .hi = 'Z' }} },
    .{ "word", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } } },
    .{ "xdigit", &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'F' }, .{ .lo = 'a', .hi = 'f' } } },
};

/// `[:name:]` or `[:^name:]` inside a class. False when it isn't one (then `[` is a literal).
fn posixClass(p: *Parser, r: *Ranges) ParseError!bool {
    const rest = p.src[p.pos..];
    // look for the closing `:]` after the opening `[:`, never inside it: in `[:]` the opener's
    // own `:` is followed by `]` (Go: `strings.Index(t[2:], ":]")`)
    const close = 2 + (std.mem.indexOf(u8, rest[2..], ":]") orelse return false);
    var name = rest[2..close];
    const neg = name.len > 0 and name[0] == '^';
    if (neg) name = name[1..];
    for (posix) |e| if (std.mem.eql(u8, e[0], name)) {
        var sub: Ranges = .empty;
        try sub.appendSlice(p.a, e[1]);
        // fold before negating, as Go's `appendGroup` does: `(?i)[[:^lower:]]` is "not a
        // letter of either case", and folding `[^a-z]` afterwards would add `a-z` back
        if (neg) try negateFolded(p, &sub);
        try r.appendSlice(p.a, sub.items);
        p.pos += @intCast(close + 2);
        return true;
    };
    return p.fail(p.pos, p.pos + @as(u32, @intCast(close + 2)), "the classes are alnum alpha ascii blank cntrl digit graph lower print punct space upper word xdigit", "unknown class `{s}`", .{rest[0 .. close + 2]});
}

/// A negated named class inside `[...]`: fold it first under `(?i)`, then negate it.
fn negateFolded(p: *Parser, sub: *Ranges) Allocator.Error!void {
    if (p.flags.i) try foldAscii(p.a, sub);
    normalize(sub);
    try negate(p.a, sub);
}

/// `\d` `\s` `\w` as Go has them (ASCII only).
fn perlRanges(a: Allocator, r: *Ranges, which: u8) Allocator.Error!void {
    switch (which) {
        'd' => try r.append(a, .{ .lo = '0', .hi = '9' }),
        's' => try r.appendSlice(a, &.{ .{ .lo = '\t', .hi = '\n' }, .{ .lo = 0x0C, .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } }),
        'w' => try r.appendSlice(a, &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } }),
        else => unreachable,
    }
}

/// Add the other ASCII case of every ASCII letter in `r` (`(?i)`). Non-ASCII letters keep
/// their case: v1 folds ASCII only.
pub fn foldAscii(a: Allocator, r: *Ranges) Allocator.Error!void {
    const n = r.items.len;
    for (0..n) |i| {
        const x = r.items[i];
        const lo = @max(x.lo, 'a');
        const hi = @min(x.hi, 'z');
        if (lo <= hi) try r.append(a, .{ .lo = lo - 32, .hi = hi - 32 });
        const ulo = @max(x.lo, 'A');
        const uhi = @min(x.hi, 'Z');
        if (ulo <= uhi) try r.append(a, .{ .lo = ulo + 32, .hi = uhi + 32 });
    }
}

fn lessThan(_: void, x: Range, y: Range) bool {
    return x.lo < y.lo;
}

/// Sort and merge overlapping or touching ranges.
pub fn normalize(r: *Ranges) void {
    if (r.items.len < 2) return;
    std.mem.sortUnstable(Range, r.items, {}, lessThan);
    var out: usize = 0;
    for (r.items[1..]) |x| {
        const last = &r.items[out];
        if (@as(u32, x.lo) <= @as(u32, last.hi) + 1) {
            last.hi = @max(last.hi, x.hi);
        } else {
            out += 1;
            r.items[out] = x;
        }
    }
    r.items.len = out + 1;
}

/// Every code point not in `r` (`r` must be normalized).
pub fn negate(a: Allocator, r: *Ranges) Allocator.Error!void {
    var out: Ranges = .empty;
    var next: u32 = 0;
    for (r.items) |x| {
        if (x.lo > next) try out.append(a, .{ .lo = @intCast(next), .hi = x.lo - 1 });
        next = @as(u32, x.hi) + 1;
    }
    if (next <= max_cp) try out.append(a, .{ .lo = @intCast(next), .hi = max_cp });
    r.* = out;
}

test "normalize, negate, fold" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var r: Ranges = .empty;
    try r.appendSlice(ar, &.{ .{ .lo = 'x', .hi = 'z' }, .{ .lo = 'a', .hi = 'c' }, .{ .lo = 'b', .hi = 'd' }, .{ .lo = 'e', .hi = 'e' } });
    normalize(&r);
    try std.testing.expectEqualSlices(Range, &.{ .{ .lo = 'a', .hi = 'e' }, .{ .lo = 'x', .hi = 'z' } }, r.items);
    try foldAscii(ar, &r);
    normalize(&r);
    try std.testing.expectEqualSlices(Range, &.{ .{ .lo = 'A', .hi = 'E' }, .{ .lo = 'X', .hi = 'Z' }, .{ .lo = 'a', .hi = 'e' }, .{ .lo = 'x', .hi = 'z' } }, r.items);
    var n: Ranges = .empty;
    try n.append(ar, .{ .lo = 0, .hi = '\n' - 1 });
    try n.append(ar, .{ .lo = '\n' + 1, .hi = max_cp });
    try negate(ar, &n);
    try std.testing.expectEqualSlices(Range, &.{.{ .lo = '\n', .hi = '\n' }}, n.items);
    var e: Ranges = .empty;
    try negate(ar, &e);
    try std.testing.expectEqualSlices(Range, &.{.{ .lo = 0, .hi = max_cp }}, e.items);
}

//! Pattern text -> a small tree (`Tree`), with an error that points at the exact bytes and says
//! how to rewrite them. The syntax is a subset of Go's `regexp/syntax` (RE2): literals, `.`,
//! `[...]` classes, `|`, `* + ? {n} {n,} {n,m}` and their lazy forms (`*?`), `(...)`, `(?:...)`,
//! `(?P<name>...)`, `^ $ \A \z \b \B`, ASCII `\d \s \w` (and `\D \S \W`), `[[:alpha:]]` classes,
//! and the flags `i` (ASCII case-insensitive), `m` (`^`/`$` at lines), `s` (`.` takes `\n`),
//! as `(?i)` or `(?i:...)`. Constructs a linear-time engine can't run (backreferences,
//! lookaround, atomic groups, possessive repeats) fail with the rewrite to use instead.
//! Classes and escapes are in `syntax_class.zig`, groups and flags in `syntax_group.zig`.

const std = @import("std");
const prog = @import("prog.zig");
const cls = @import("syntax_class.zig");
const group = @import("syntax_group.zig");

const Allocator = std.mem.Allocator;
const limits = prog.limits;
pub const Range = prog.Range;
pub const Assert = prog.Assert;

/// The most a repeat can say: `{n,}` and `*` have no upper bound.
pub const inf = std.math.maxInt(u32);

pub const Kind = union(enum) {
    empty,
    char: u21,
    /// index into `Tree.classes`
    class: u32,
    any,
    any_not_nl,
    assert: Assert,
    /// `cap` 0: a group that doesn't capture
    group: struct { sub: u32, cap: u32 },
    repeat: struct { sub: u32, min: u32, max: u32, greedy: bool },
    /// `Tree.kids[first..][0..len]`
    concat: struct { first: u32, len: u32 },
    alt: struct { first: u32, len: u32 },
};

pub const Node = struct { kind: Kind, start: u32, end: u32 };

pub const Tree = struct {
    nodes: []const Node,
    kids: []const u32,
    /// each class's ranges: sorted, merged, over all code points
    classes: []const []const Range,
    ngroups: u32,
    /// group 1's name first; null for a group without one
    names: []const ?[]const u8,
    root: u32,
};

/// What is wrong, where (byte offsets into the pattern, `end` exclusive) and how to fix it.
pub const Error = struct {
    start: u32,
    end: u32,
    msg: []const u8,
    fix: []const u8,
};

pub const Flags = struct { i: bool = false, m: bool = false, s: bool = false };

pub const Parser = struct {
    a: Allocator,
    src: []const u8,
    pos: u32 = 0,
    flags: Flags = .{},
    depth: u32 = 0,
    nodes: std.ArrayList(Node) = .empty,
    kids: std.ArrayList(u32) = .empty,
    classes: std.ArrayList([]const Range) = .empty,
    nranges: u32 = 0,
    names: std.ArrayList(?[]const u8) = .empty,
    /// where each named group's name is, for "used twice" errors
    name_pos: std.ArrayList(u32) = .empty,
    err: ?Error = null,

    pub fn fail(p: *Parser, start: u32, end: u32, fix: []const u8, comptime fmt: []const u8, args: anytype) error{Syntax} {
        const msg = std.fmt.allocPrint(p.a, fmt, args) catch "the pattern is too large to describe";
        p.err = .{ .start = start, .end = @min(@max(end, start), @as(u32, @intCast(p.src.len))), .msg = msg, .fix = fix };
        return error.Syntax;
    }

    pub fn atEnd(p: *const Parser) bool {
        return p.pos >= p.src.len;
    }

    pub fn peek(p: *const Parser) u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else 0;
    }

    pub fn peekAt(p: *const Parser, k: u32) u8 {
        return if (p.pos + k < p.src.len) p.src[p.pos + k] else 0;
    }

    /// The code point at `pos` and its length (the pattern is checked to be UTF-8 first).
    pub fn cpAt(p: *const Parser, at: u32) struct { u21, u32 } {
        const b = p.src[at];
        if (b < 0x80) return .{ b, 1 };
        const n: u3 = std.unicode.utf8ByteSequenceLength(b) catch unreachable;
        return .{ std.unicode.utf8Decode(p.src[at .. at + n]) catch unreachable, n };
    }

    pub fn node(p: *Parser, kind: Kind, start: u32) Allocator.Error!u32 {
        try p.nodes.append(p.a, .{ .kind = kind, .start = start, .end = p.pos });
        return @intCast(p.nodes.items.len - 1);
    }

    /// A class node from `ranges` (normalized here); folded for `(?i)` first, then negated.
    pub fn classNode(p: *Parser, ranges: *std.ArrayList(Range), negate: bool, start: u32) (Allocator.Error || error{Syntax})!u32 {
        if (p.flags.i) try cls.foldAscii(p.a, ranges);
        cls.normalize(ranges);
        if (negate) try cls.negate(p.a, ranges);
        p.nranges += @intCast(ranges.items.len);
        if (p.nranges > limits.ranges) {
            return p.fail(start, p.pos, "use fewer or simpler classes", "the classes have {d} ranges together, over the limit of {d}", .{ p.nranges, limits.ranges });
        }
        try p.classes.append(p.a, try ranges.toOwnedSlice(p.a));
        return p.node(.{ .class = @intCast(p.classes.items.len - 1) }, start);
    }
};

pub const ParseError = Allocator.Error || error{Syntax};

/// Parse `src` into a tree allocated in `a`. On `error.Syntax`, `p.err` says what's wrong.
pub fn parse(p: *Parser) ParseError!Tree {
    if (p.src.len > limits.pattern_bytes) {
        return p.fail(limits.pattern_bytes, @intCast(p.src.len), "split it into smaller patterns, or search for plain text with `s.contains(...)`", "the pattern is {d} bytes, over the limit of {d}", .{ p.src.len, limits.pattern_bytes });
    }
    if (!std.unicode.utf8ValidateSlice(p.src)) {
        var i: u32 = 0;
        while (i < p.src.len) {
            const n: u32 = std.unicode.utf8ByteSequenceLength(p.src[i]) catch break;
            if (i + n > p.src.len) break;
            _ = std.unicode.utf8Decode(p.src[i .. i + n]) catch break;
            i += n;
        }
        return p.fail(i, i + 1, "write the pattern as UTF-8 text; use `\\x{...}` for a code point", "the pattern isn't UTF-8 text (byte {d})", .{i});
    }
    const root = try parseAlt(p);
    if (!p.atEnd()) {
        // only an unmatched `)` stops the top level early
        return p.fail(p.pos, p.pos + 1, "remove it, or write `\\)` for a literal parenthesis", "this `)` closes no group", .{});
    }
    return .{
        .nodes = p.nodes.items,
        .kids = p.kids.items,
        .classes = p.classes.items,
        .ngroups = @intCast(p.names.items.len),
        .names = p.names.items,
        .root = root,
    };
}

/// branch | branch | ...
pub fn parseAlt(p: *Parser) ParseError!u32 {
    const start = p.pos;
    var branches: std.ArrayList(u32) = .empty;
    try branches.append(p.a, try parseConcat(p));
    while (p.peek() == '|') {
        p.pos += 1;
        try branches.append(p.a, try parseConcat(p));
    }
    if (branches.items.len == 1) return branches.items[0];
    const first: u32 = @intCast(p.kids.items.len);
    try p.kids.appendSlice(p.a, branches.items);
    return p.node(.{ .alt = .{ .first = first, .len = @intCast(branches.items.len) } }, start);
}

fn parseConcat(p: *Parser) ParseError!u32 {
    const start = p.pos;
    var items: std.ArrayList(u32) = .empty;
    while (!p.atEnd() and p.peek() != '|' and p.peek() != ')') {
        const atom = try parseAtom(p) orelse continue;
        try items.append(p.a, try parseRepeat(p, atom));
    }
    if (items.items.len == 0) return p.node(.empty, start);
    if (items.items.len == 1) return items.items[0];
    const first: u32 = @intCast(p.kids.items.len);
    try p.kids.appendSlice(p.a, items.items);
    return p.node(.{ .concat = .{ .first = first, .len = @intCast(items.items.len) } }, start);
}

/// One atom, or null for `(?i)` (which only changes the flags).
fn parseAtom(p: *Parser) ParseError!?u32 {
    const start = p.pos;
    const c = p.peek();
    switch (c) {
        '(' => return group.parseGroup(p),
        '[' => return try cls.parseClass(p),
        '.' => {
            p.pos += 1;
            return try p.node(if (p.flags.s) .any else .any_not_nl, start);
        },
        '^' => {
            p.pos += 1;
            return try p.node(.{ .assert = if (p.flags.m) .line_start else .text_start }, start);
        },
        '$' => {
            p.pos += 1;
            return try p.node(.{ .assert = if (p.flags.m) .line_end else .text_end }, start);
        },
        '\\' => return try cls.parseEscapeAtom(p),
        '*', '+', '?' => return p.fail(start, start + 1, "put something before it, or write it with a backslash (`\\*`) to match it literally", "nothing to repeat before `{c}`", .{c}),
        '{' => {
            if (repeatForm(p.src[p.pos..]) != null) return p.fail(start, start + 1, "put something before it, or write `\\{` to match a brace", "nothing to repeat before `{{`", .{});
            return braceError(p);
        },
        else => {
            const cp, const n = p.cpAt(p.pos);
            p.pos += n;
            return try literal(p, cp, start);
        },
    }
}

/// A literal code point; with `(?i)` an ASCII letter matches both cases.
pub fn literal(p: *Parser, cp: u21, start: u32) ParseError!u32 {
    if (p.flags.i and cp < 128 and std.ascii.isAlphabetic(@intCast(cp))) {
        var r: std.ArrayList(Range) = .empty;
        try r.append(p.a, .{ .lo = cp, .hi = cp });
        return p.classNode(&r, false, start);
    }
    return p.node(.{ .char = cp }, start);
}

fn braceError(p: *Parser) error{Syntax} {
    const s = p.src[p.pos..];
    if (s.len > 1 and s[1] == ',') {
        return p.fail(p.pos, p.pos + 2, "write the least count too: `{0,n}`", "a repeat needs its least count: `{{,n}}` isn't a repeat", .{});
    }
    return p.fail(p.pos, p.pos + 1, "write `\\{` to match a brace; a repeat looks like `{3}`, `{2,}` or `{2,5}`", "this `{{` doesn't start a repeat", .{});
}

const Rep = struct { min: u32, max: u32, len: u32 };

/// `{n}`, `{n,}` or `{n,m}` at the start of `s` (counts saturate; checked by the caller).
fn repeatForm(s: []const u8) ?Rep {
    if (s.len < 3 or s[0] != '{') return null;
    var i: u32 = 1;
    const min, const n1 = number(s[i..]) orelse return null;
    i += n1;
    var max = min;
    if (i < s.len and s[i] == ',') {
        i += 1;
        if (number(s[i..])) |r| {
            max = r[0];
            i += r[1];
        } else max = inf;
    }
    if (i >= s.len or s[i] != '}') return null;
    return .{ .min = min, .max = max, .len = i + 1 };
}

fn number(s: []const u8) ?struct { u32, u32 } {
    var v: u32 = 0;
    var i: u32 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        v = std.math.mul(u32, v, 10) catch limits.repeat + 1;
        v = std.math.add(u32, v, s[i] - '0') catch limits.repeat + 1;
        v = @min(v, limits.repeat + 1);
    }
    if (i == 0) return null;
    return .{ v, i };
}

fn parseRepeat(p: *Parser, atom: u32) ParseError!u32 {
    const start = p.nodes.items[atom].start;
    const op_start = p.pos;
    var min: u32 = undefined;
    var max: u32 = undefined;
    switch (p.peek()) {
        '*' => {
            min = 0;
            max = inf;
            p.pos += 1;
        },
        '+' => {
            min = 1;
            max = inf;
            p.pos += 1;
        },
        '?' => {
            min = 0;
            max = 1;
            p.pos += 1;
        },
        '{' => {
            const r = repeatForm(p.src[p.pos..]) orelse return braceError(p);
            const text = p.src[p.pos .. p.pos + r.len];
            if (r.min > limits.repeat or (r.max != inf and r.max > limits.repeat)) {
                return p.fail(p.pos, p.pos + r.len, "use a smaller count, or `+`/`*` when any number will do", "the repeat `{s}` is over the limit of {d}", .{ text, limits.repeat });
            }
            if (r.max < r.min) {
                return p.fail(p.pos, p.pos + r.len, "write the smaller count first", "in `{s}` the most is less than the least", .{text});
            }
            min = r.min;
            max = r.max;
            p.pos += r.len;
        },
        else => return atom,
    }
    const kind = p.nodes.items[atom].kind;
    if (kind == .assert) {
        return p.fail(start, p.pos, "remove the repeat: an assertion matches no text, so repeating it changes nothing", "`{s}` can't be repeated", .{p.src[start..op_start]});
    }
    var greedy = true;
    if (p.peek() == '?') {
        greedy = false;
        p.pos += 1;
    }
    const nx = p.peek();
    if (nx == '+' and greedy) {
        return p.fail(op_start, p.pos + 1, "remove the `+`: rite never backtracks, so a plain repeat is already as fast", "possessive repeats like `{s}+` aren't supported", .{p.src[op_start..p.pos]});
    }
    if (nx == '*' or nx == '+' or nx == '?' or (nx == '{' and repeatForm(p.src[p.pos..]) != null)) {
        return p.fail(op_start, p.pos + 1, "repeat a group instead: `(?:x*)+`, or use one repeat", "a repeat can't follow another repeat (`{s}{c}`)", .{ p.src[op_start..p.pos], nx });
    }
    return p.node(.{ .repeat = .{ .sub = atom, .min = min, .max = max, .greedy = greedy } }, start);
}

test "repeat forms" {
    try std.testing.expectEqual(Rep{ .min = 3, .max = 3, .len = 3 }, repeatForm("{3}").?);
    try std.testing.expectEqual(Rep{ .min = 2, .max = inf, .len = 4 }, repeatForm("{2,}").?);
    try std.testing.expectEqual(Rep{ .min = 2, .max = 15, .len = 6 }, repeatForm("{2,15}x").?);
    try std.testing.expect(repeatForm("{,3}") == null);
    try std.testing.expect(repeatForm("{a}") == null);
    try std.testing.expect(repeatForm("{3") == null);
    // huge counts saturate just over the limit, never overflow
    try std.testing.expectEqual(limits.repeat + 1, repeatForm("{99999999999999999999}").?.min);
}

//! Groups for the pattern parser (`syntax.zig`): `(...)`, `(?:...)`, `(?P<name>...)`, the flag
//! groups `(?i)` and `(?i:...)`, and the errors for the group forms rite doesn't have
//! (lookaround, `(?<name>`, backreferences, atomic groups, comments, conditionals).

const std = @import("std");
const syn = @import("syntax.zig");
const prog = @import("prog.zig");

const Parser = syn.Parser;
const ParseError = syn.ParseError;
const limits = prog.limits;

pub fn parseGroup(p: *Parser) ParseError!?u32 {
    const start = p.pos;
    p.pos += 1; // (
    var cap: u32 = 0;
    const saved = p.flags;
    if (p.peek() == '?') {
        const rest = p.src[p.pos + 1 ..];
        const two = p.src[start..@min(p.src.len, p.pos + 2)];
        if (std.mem.startsWith(u8, rest, "P<")) {
            p.pos += 3;
            cap = try groupName(p, start, '>');
        } else if (std.mem.startsWith(u8, rest, ":")) {
            p.pos += 2;
        } else if (std.mem.startsWith(u8, rest, "=") or std.mem.startsWith(u8, rest, "!")) {
            return p.fail(start, p.pos + 2, "capture the part you want instead, and check what follows it in rite (e.g. `(\\w+)foo`, then `m.group(1)`)", "lookahead `{s}` isn't supported (rite matches in linear time)", .{two});
        } else if (std.mem.startsWith(u8, rest, "<=") or std.mem.startsWith(u8, rest, "<!")) {
            return p.fail(start, p.pos + 3, "capture the part you want instead, and check what comes before it in rite (e.g. `foo(\\w+)`, then `m.group(1)`)", "lookbehind `{s}` isn't supported (rite matches in linear time)", .{p.src[start..@min(p.src.len, p.pos + 3)]});
        } else if (std.mem.startsWith(u8, rest, "<") or std.mem.startsWith(u8, rest, "'")) {
            return p.fail(start, p.pos + 2, "write a named group as `(?P<name>...)`", "`{s}` isn't how rite names a group", .{two});
        } else if (std.mem.startsWith(u8, rest, "P=") or std.mem.startsWith(u8, rest, "P>")) {
            return p.fail(start, p.pos + 3, "capture both parts and compare them in rite: `m.named(\"a\") == m.named(\"b\")`", "backreference `{s}` isn't supported (rite matches in linear time)", .{p.src[start..@min(p.src.len, p.pos + 3)]});
        } else if (std.mem.startsWith(u8, rest, ">")) {
            return p.fail(start, p.pos + 2, "use a plain group `(?:...)`: rite never backtracks, so an atomic group isn't needed for speed", "atomic groups `(?>...)` aren't supported", .{});
        } else if (std.mem.startsWith(u8, rest, "#")) {
            return p.fail(start, p.pos + 2, "remove the comment; put it in a rite `#` comment next to the pattern", "comments `(?#...)` aren't supported", .{});
        } else if (std.mem.startsWith(u8, rest, "(")) {
            return p.fail(start, p.pos + 2, "match each case with its own pattern and choose in rite", "conditionals `(?(...)...)` aren't supported", .{});
        } else {
            p.pos += 1;
            if (try flagGroup(p, start)) return null;
        }
    } else {
        cap = try newGroup(p, null, start);
    }
    p.depth += 1;
    if (p.depth > limits.nesting) {
        return p.fail(start, start + 1, "flatten the pattern; groups that only group can often go", "groups are nested more than {d} deep", .{limits.nesting});
    }
    const sub = try syn.parseAlt(p);
    p.depth -= 1;
    if (p.peek() != ')') {
        return p.fail(start, start + 1, "close it with `)` at the end of the group, or write `\\(` for a literal parenthesis", "this `(` is never closed", .{});
    }
    p.pos += 1;
    p.flags = saved;
    return try p.node(.{ .group = .{ .sub = sub, .cap = cap } }, start);
}

/// `(?ims-ims)` or `(?ims-ims:`. True when it was `(?flags)`, which sets the flags for the rest
/// of the enclosing group; false for `(?flags:`, whose group the caller parses.
fn flagGroup(p: *Parser, start: u32) ParseError!bool {
    var on = true;
    var any = false;
    var f = p.flags;
    while (!p.atEnd()) {
        const c = p.peek();
        switch (c) {
            'i', 'm', 's' => {
                switch (c) {
                    'i' => f.i = on,
                    'm' => f.m = on,
                    else => f.s = on,
                }
                any = true;
            },
            '-' => {
                if (!on) return p.fail(p.pos, p.pos + 1, "write one `-`, then the flags to turn off: `(?i-ms)`", "two `-` in the flags", .{});
                on = false;
                any = false;
            },
            ')', ':' => {
                if (!any) return p.fail(start, p.pos + 1, "write the flags, e.g. `(?i)`; the flags are `i`, `m` and `s`", "empty flags `{s}`", .{p.src[start .. p.pos + 1]});
                p.pos += 1;
                p.flags = f;
                return c == ')';
            },
            'U' => return p.fail(p.pos, p.pos + 1, "write each lazy repeat with `?` after it: `*?`, `+?`", "the flag `U` (swap greedy and lazy) isn't supported", .{}),
            'x' => return p.fail(p.pos, p.pos + 1, "write the pattern without spaces and comments", "the flag `x` (verbose patterns) isn't supported", .{}),
            else => {
                const cp, const n = p.cpAt(p.pos);
                _ = cp;
                return p.fail(p.pos, p.pos + n, "the flags are `i` (ignore ASCII case), `m` (`^` and `$` at line ends) and `s` (`.` matches `\\n`)", "unknown flag `{s}`", .{p.src[p.pos .. p.pos + n]});
            },
        }
        p.pos += 1;
    }
    return p.fail(start, start + 2, "close it with `)`", "this `(?` is never closed", .{});
}

/// `name>` after `(?P<`.
fn groupName(p: *Parser, start: u32, close: u8) ParseError!u32 {
    const name_start = p.pos;
    while (!p.atEnd() and p.peek() != close) p.pos += 1;
    if (p.atEnd()) return p.fail(start, name_start, "close the name with `>`: `(?P<name>...)`", "this group's name is never closed", .{});
    const name = p.src[name_start..p.pos];
    if (name.len == 0) return p.fail(start, p.pos + 1, "write a name: `(?P<year>...)`", "the group name is empty", .{});
    for (name, 0..) |c, i| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_') or (i == 0 and std.ascii.isDigit(c))) {
            return p.fail(name_start, p.pos, "use letters, digits and `_`, not starting with a digit", "`{s}` isn't a valid group name", .{name});
        }
    }
    for (p.names.items, p.name_pos.items) |n, at| if (n) |x| if (std.mem.eql(u8, x, name)) {
        return p.fail(name_start, p.pos, "give each group its own name", "the group name `{s}` is used twice (first at byte {d})", .{ name, at });
    };
    p.pos += 1; // >
    return newGroup(p, name, name_start);
}

fn newGroup(p: *Parser, name: ?[]const u8, at: u32) ParseError!u32 {
    if (p.names.items.len >= limits.groups) {
        return p.fail(at, at + 1, "make groups that don't need capturing `(?:...)`", "more than {d} capture groups", .{limits.groups});
    }
    try p.names.append(p.a, name);
    try p.name_pos.append(p.a, at);
    return @intCast(p.names.items.len);
}

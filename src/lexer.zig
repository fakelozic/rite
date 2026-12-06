//! Turns source text into tokens. A newline becomes a `newline` token only where it can end a
//! statement: not inside `(` or `[`, and not after a token that needs more (an operator, `,`, `{`).

const std = @import("std");

pub const Tag = enum {
    // literals and names
    ident,
    int,
    float,
    string,
    // keywords
    kw_fn,
    kw_let,
    kw_var,
    kw_const,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_in,
    kw_break,
    kw_continue,
    kw_return,
    kw_struct,
    kw_enum,
    kw_match,
    kw_true,
    kw_false,
    kw_none,
    kw_and,
    kw_or,
    kw_not,
    kw_use,
    kw_pub,
    kw_allow,
    kw_self,
    // punctuation
    l_paren,
    r_paren,
    l_bracket,
    r_bracket,
    l_brace,
    r_brace,
    comma,
    colon,
    dot,
    dot_dot,
    dot_dot_eq,
    arrow,
    fat_arrow,
    question,
    question_question,
    bang,
    eq,
    eq_eq,
    bang_eq,
    lt,
    lt_eq,
    gt,
    gt_eq,
    plus,
    minus,
    star,
    slash,
    slash_slash,
    percent,
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    slash_slash_eq,
    percent_eq,
    pipe,
    underscore,
    newline,
    eof,
    invalid,
};

pub const Token = struct {
    tag: Tag,
    start: u32,
    end: u32,
};

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "fn", .kw_fn },         .{ "let", .kw_let },           .{ "var", .kw_var },
    .{ "const", .kw_const },   .{ "if", .kw_if },             .{ "else", .kw_else },
    .{ "while", .kw_while },   .{ "for", .kw_for },           .{ "in", .kw_in },
    .{ "break", .kw_break },   .{ "continue", .kw_continue }, .{ "return", .kw_return },
    .{ "struct", .kw_struct }, .{ "enum", .kw_enum },         .{ "match", .kw_match },
    .{ "true", .kw_true },     .{ "false", .kw_false },       .{ "none", .kw_none },
    .{ "and", .kw_and },       .{ "or", .kw_or },             .{ "not", .kw_not },
    .{ "use", .kw_use },       .{ "allow", .kw_allow },       .{ "self", .kw_self },
    .{ "pub", .kw_pub },       .{ "_", .underscore },
});

/// Every keyword, for editor completion.
pub fn keywordNames() []const []const u8 {
    return keywords.keys();
}

/// Is `name` a keyword (so it can't name a module, a variable, ...)?
pub fn isKeyword(name: []const u8) bool {
    return keywords.get(name) != null;
}

/// Can a statement end right after this token? Decides whether a newline is significant.
fn endsStatement(tag: Tag) bool {
    return switch (tag) {
        .ident,
        .int,
        .float,
        .string,
        .r_paren,
        .r_bracket,
        .r_brace,
        .question,
        .bang,
        .kw_true,
        .kw_false,
        .kw_none,
        .kw_self,
        .kw_break,
        .kw_continue,
        .kw_return,
        .underscore,
        => true,
        else => false,
    };
}

pub const Error = struct {
    pos: u32,
    message: []const u8,
    fix: []const u8,
};

pub const Result = struct {
    tokens: []Token,
    err: ?Error,
};

/// Tokenize all of `src`. On a lexical error, `err` is set and tokens end with `eof` at that point.
pub fn tokenize(gpa: std.mem.Allocator, src: []const u8) !Result {
    return tokenizeOpts(gpa, src, .{});
}

pub const Options = struct {
    /// Editor mode (`parser.parseRecover`): `fn`, `struct`, `enum`, `const`, `use`, `allow` or `pub` at
    /// the start of a line closes every open `(` and `[`, so a `(` left open while typing doesn't
    /// swallow the newlines of the rest of the file. None of these keywords can appear inside
    /// `(`/`[` in a valid program, and the parser fails at or before such a keyword anyway, so
    /// the first error is the same as without this.
    editor: bool = false,
};

pub fn tokenizeOpts(gpa: std.mem.Allocator, src: []const u8, opts: Options) !Result {
    var list: std.ArrayList(Token) = .empty;
    errdefer list.deinit(gpa);
    // Depth of ( and [ only: inside them newlines never end anything. `{` is a block or a map
    // literal; the parser skips newlines inside map literals itself.
    var depth: u32 = 0;
    var i: u32 = 0;
    const n: u32 = @intCast(src.len);
    // a UTF-8 byte order mark at the start (some Windows editors write one) is skipped
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) i = 3;
    if (badText(src)) |bad| return fail(gpa, &list, bad.pos, bad.message, bad.fix);
    while (true) {
        // skip spaces, tabs, carriage returns and comments; turn newlines into tokens
        while (i < n) {
            const c = src[i];
            if (c == ' ' or c == '\t' or c == '\r') {
                i += 1;
            } else if (c == '#') {
                while (i < n and src[i] != '\n') i += 1;
            } else if (c == '\n') {
                if (depth == 0 and list.items.len > 0 and endsStatement(list.items[list.items.len - 1].tag)) {
                    try list.append(gpa, .{ .tag = .newline, .start = i, .end = i + 1 });
                }
                i += 1;
            } else break;
        }
        if (i >= n) {
            if (list.items.len > 0 and list.items[list.items.len - 1].tag != .newline and
                endsStatement(list.items[list.items.len - 1].tag))
            {
                try list.append(gpa, .{ .tag = .newline, .start = n, .end = n });
            }
            try list.append(gpa, .{ .tag = .eof, .start = n, .end = n });
            return .{ .tokens = try list.toOwnedSlice(gpa), .err = null };
        }
        const start = i;
        const c = src[i];
        var tag: Tag = .invalid;
        if (isIdentStart(c)) {
            while (i < n and isIdentChar(src[i])) i += 1;
            tag = keywords.get(src[start..i]) orelse .ident;
            if (opts.editor and (start == 0 or src[start - 1] == '\n')) switch (tag) {
                .kw_fn, .kw_struct, .kw_enum, .kw_const, .kw_use, .kw_allow, .kw_pub => depth = 0,
                else => {},
            };
        } else if (std.ascii.isDigit(c)) {
            tag = .int;
            if (c == '0' and i + 1 < n and (src[i + 1] == 'x' or src[i + 1] == 'X')) {
                i += 2;
                while (i < n and (std.ascii.isHex(src[i]) or src[i] == '_')) i += 1;
            } else if (c == '0' and i + 1 < n and src[i + 1] == 'o') {
                // `0o755`, for file modes (a digit 8 or 9 is caught when the number is parsed)
                i += 2;
                while (i < n and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
            } else {
                while (i < n and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
                // a fraction needs a digit after the dot, so `0..n` stays a range
                if (i + 1 < n and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
                    tag = .float;
                    i += 1;
                    while (i < n and (std.ascii.isDigit(src[i]) or src[i] == '_')) i += 1;
                }
                if (i < n and (src[i] == 'e' or src[i] == 'E')) {
                    var j = i + 1;
                    if (j < n and (src[j] == '+' or src[j] == '-')) j += 1;
                    if (j < n and std.ascii.isDigit(src[j])) {
                        tag = .float;
                        i = j;
                        while (i < n and std.ascii.isDigit(src[i])) i += 1;
                    }
                }
            }
            if (i < n and isIdentChar(src[i])) {
                return fail(gpa, &list, i, "a number can't run straight into a letter", "put an operator between them, e.g. `3 * x`");
            }
        } else if (c == '"') {
            i += 1;
            var brace: u32 = 0; // inside an interpolation `{...}`, quotes belong to the expression
            while (true) {
                if (i >= n or (src[i] == '\n' and brace == 0)) {
                    return fail(gpa, &list, start, "this string has no closing quote", "close it with `\"` on the same line; write `\\n` for a line break");
                }
                const d = src[i];
                if (d == '\\') {
                    i += 2;
                    continue;
                }
                if (brace == 0 and d == '"') {
                    i += 1;
                    break;
                }
                if (d == '{') {
                    if (brace == 0 and i + 1 < n and src[i + 1] == '{') {
                        i += 2;
                        continue;
                    }
                    brace += 1;
                } else if (d == '}' and brace > 0) {
                    brace -= 1;
                } else if (d == '"' and brace > 0) {
                    // a string inside an interpolation: skip to its end
                    i += 1;
                    while (i < n and src[i] != '"' and src[i] != '\n') : (i += 1) {
                        if (src[i] == '\\') i += 1;
                    }
                }
                i += 1;
            }
            tag = .string;
        } else {
            i += 1;
            const nx: u8 = if (i < n) src[i] else 0;
            const nx2: u8 = if (i + 1 < n) src[i + 1] else 0;
            switch (c) {
                '(' => {
                    tag = .l_paren;
                    depth += 1;
                },
                ')' => {
                    tag = .r_paren;
                    depth -|= 1;
                },
                '[' => {
                    tag = .l_bracket;
                    depth += 1;
                },
                ']' => {
                    tag = .r_bracket;
                    depth -|= 1;
                },
                '{' => tag = .l_brace,
                '}' => tag = .r_brace,
                ',' => tag = .comma,
                ':' => tag = .colon,
                '|' => if (nx == '|') {
                    return fail(gpa, &list, start, "rite writes `or`, not `||`", "write `a or b`");
                } else {
                    tag = .pipe;
                },
                '&' => return fail(gpa, &list, start, if (nx == '&') "rite writes `and`, not `&&`" else "rite has no `&` operator", "write `a and b`"),
                '.' => if (nx == '.') {
                    if (nx2 == '=') {
                        tag = .dot_dot_eq;
                        i += 2;
                    } else {
                        tag = .dot_dot;
                        i += 1;
                    }
                } else {
                    tag = .dot;
                },
                '-' => if (nx == '>') {
                    tag = .arrow;
                    i += 1;
                } else if (nx == '=') {
                    tag = .minus_eq;
                    i += 1;
                } else {
                    tag = .minus;
                },
                '=' => if (nx == '>') {
                    tag = .fat_arrow;
                    i += 1;
                } else if (nx == '=') {
                    tag = .eq_eq;
                    i += 1;
                } else {
                    tag = .eq;
                },
                '?' => if (nx == '?') {
                    tag = .question_question;
                    i += 1;
                } else {
                    tag = .question;
                },
                '!' => if (nx == '=') {
                    tag = .bang_eq;
                    i += 1;
                } else {
                    tag = .bang;
                },
                '<' => if (nx == '=') {
                    tag = .lt_eq;
                    i += 1;
                } else {
                    tag = .lt;
                },
                '>' => if (nx == '=') {
                    tag = .gt_eq;
                    i += 1;
                } else {
                    tag = .gt;
                },
                '+' => if (nx == '=') {
                    tag = .plus_eq;
                    i += 1;
                } else {
                    tag = .plus;
                },
                '*' => if (nx == '=') {
                    tag = .star_eq;
                    i += 1;
                } else {
                    tag = .star;
                },
                '%' => if (nx == '=') {
                    tag = .percent_eq;
                    i += 1;
                } else {
                    tag = .percent;
                },
                '/' => if (nx == '/') {
                    if (nx2 == '=') {
                        tag = .slash_slash_eq;
                        i += 2;
                    } else {
                        tag = .slash_slash;
                        i += 1;
                    }
                } else if (nx == '=') {
                    tag = .slash_eq;
                    i += 1;
                } else {
                    tag = .slash;
                },
                ';' => return fail(gpa, &list, start, "rite has no semicolons", "remove the `;`: a newline ends a statement"),
                else => return fail(gpa, &list, start, "this character isn't part of rite's syntax", "remove it; text goes in double quotes, comments start with `#`"),
            }
        }
        try list.append(gpa, .{ .tag = tag, .start = start, .end = i });
    }
}

fn fail(gpa: std.mem.Allocator, list: *std.ArrayList(Token), pos: u32, message: []const u8, fix: []const u8) !Result {
    try list.append(gpa, .{ .tag = .eof, .start = pos, .end = pos });
    return .{ .tokens = try list.toOwnedSlice(gpa), .err = .{ .pos = pos, .message = message, .fix = fix } };
}

/// The first thing that makes `src` not plain UTF-8 text with `\n` (or `\r\n`) line ends.
fn badText(src: []const u8) ?Error {
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c < 0x80) {
            if (c == '\r' and (i + 1 == src.len or src[i + 1] != '\n')) {
                return .{ .pos = @intCast(i), .message = "a carriage return (\\r) without a newline after it: rite files end lines with \\n or \\r\\n", .fix = "save the file with Unix (\\n) line endings" };
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (len == 0 or i + len > src.len or !std.unicode.utf8ValidateSlice(src[i .. i + len])) {
            return .{ .pos = @intCast(i), .message = "the file isn't UTF-8 text here", .fix = "save the file as UTF-8 (rite source is always UTF-8)" };
        }
        i += len;
    }
    return null;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn tagsOf(gpa: std.mem.Allocator, src: []const u8) ![]Tag {
    const r = try tokenize(gpa, src);
    defer gpa.free(r.tokens);
    const out = try gpa.alloc(Tag, r.tokens.len);
    for (r.tokens, out) |t, *o| o.* = t.tag;
    return out;
}

test "newlines only where a statement can end" {
    const gpa = std.testing.allocator;
    const tags = try tagsOf(gpa, "let x = 1 +\n  2\nfoo(a,\n b)\n");
    defer gpa.free(tags);
    try std.testing.expectEqualSlices(Tag, &.{
        .kw_let, .ident,   .eq,    .int,   .plus,  .int,     .newline,
        .ident,  .l_paren, .ident, .comma, .ident, .r_paren, .newline,
        .eof,
    }, tags);
}

test "ranges, floats and operators" {
    const gpa = std.testing.allocator;
    const tags = try tagsOf(gpa, "0..n 1.5 0..=3 a // b ?? c -> x! != y");
    defer gpa.free(tags);
    try std.testing.expectEqualSlices(Tag, &.{
        .int,               .dot_dot, .ident, .float, .int,  .dot_dot_eq, .int,   .ident,   .slash_slash, .ident,
        .question_question, .ident,   .arrow, .ident, .bang, .bang_eq,    .ident, .newline, .eof,
    }, tags);
}

test "strings with interpolation and quotes inside" {
    const gpa = std.testing.allocator;
    const r = try tokenize(gpa, "\"a {m.get(\"k\") ?? 0} {{x}}\" z");
    defer gpa.free(r.tokens);
    try std.testing.expect(r.err == null);
    try std.testing.expectEqual(Tag.string, r.tokens[0].tag);
    try std.testing.expectEqual(Tag.ident, r.tokens[1].tag);
}

test "errors" {
    const gpa = std.testing.allocator;
    const r = try tokenize(gpa, "let x = 1;");
    defer gpa.free(r.tokens);
    try std.testing.expect(r.err != null);
}

test "source text: BOM, UTF-8, line ends" {
    const gpa = std.testing.allocator;
    const ok = try tokenize(gpa, "\xEF\xBB\xBFfn main() {\r\n}\r\n");
    defer gpa.free(ok.tokens);
    try std.testing.expect(ok.err == null);
    try std.testing.expectEqual(Tag.kw_fn, ok.tokens[0].tag);
    try std.testing.expectEqual(@as(u32, 3), ok.tokens[0].start);
    for ([_]struct { src: []const u8, pos: u32 }{
        .{ .src = "let s = \"p\xe9ar\"", .pos = 10 },
        .{ .src = "# \xff comment\nfn", .pos = 2 },
        .{ .src = "fn main() {\r}\r", .pos = 11 },
        .{ .src = "x\xf0\x9f\x98", .pos = 1 }, // cut short at the end
        .{ .src = "\xEF\xBB", .pos = 0 },
    }) |t| {
        const r = try tokenize(gpa, t.src);
        defer gpa.free(r.tokens);
        try std.testing.expectEqual(t.pos, r.err.?.pos);
    }
}

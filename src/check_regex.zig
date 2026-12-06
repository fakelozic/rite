//! What the checker knows about `regex`:
//!   - E282: `regex.compile("...")` with a pattern written as a plain string literal is compiled
//!     at check time, and a bad pattern is reported at the exact characters of the literal
//!     (the pattern's byte offsets mapped back through the string's escapes), with the fix;
//!   - E284: `{4}` inside such a literal is string interpolation, not a repeat: `"[0-9]{4}"` is
//!     the pattern `[0-9]4`. An Int literal in braces there is refused with the fix `{{4}}`
//!     (`{2,5}` is already a syntax error, E029, whose fix also says `{{`);
//!   - E283: `regex.Pattern` and `regex.Match` are made only by the library (`sealed`): no
//!     `regex.Match { ... }` and no `m.start = 3`, so a value always says what was matched;
//!   - the fix for a method another language has (`re.search`, `m.start()`): `methodAlias`.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const rx = @import("regex/regex.zig");
const chk = @import("check.zig");
const stdlib = @import("stdlib.zig");

const Checker = chk.Checker;
const Expr = ast.Expr;
const Span = ast.Span;

/// Check the pattern argument of `regex.compile(...)`.
pub fn checkPattern(c: *Checker, arg: *Expr) void {
    const parts = switch (arg.kind) {
        .string => |p| p,
        else => return,
    };
    const src = c.diags_src;
    var all_lit = true;
    for (parts) |part| switch (part) {
        .expr => |e| if (isCount(e)) {
            // from the `{` to the `}` around it
            var s: Span = .{ .start = e.span.start, .end = e.span.end };
            while (s.start > arg.span.start and src[s.start] != '{') s.start -= 1;
            while (s.end < arg.span.end and src[s.end - 1] != '}') s.end += 1;
            const text = src[s.start..s.end];
            c.err("E284", s, c.hint("write `{{{s}}}` for the repeat; `{{...}}` in a string puts a value in", .{text}), "`{s}` in this pattern is string interpolation, so the pattern gets `{s}`, not a repeat", .{ text, src[e.span.start..e.span.end] });
            return;
        } else {
            all_lit = false;
        },
        .lit => {},
    };
    // only a pattern that is all literal text can be compiled now
    if (!all_lit) return;
    var pat: std.ArrayList(u8) = .empty;
    for (parts) |part| pat.appendSlice(c.arena, part.lit) catch return;
    var gpa_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer gpa_arena.deinit();
    const ga = gpa_arena.allocator();
    switch (rx.compiler.compile(ga, ga, pat.items) catch return) {
        .ok => {},
        .err => |e| {
            const start = sourceOffset(src, arg.span, e.start);
            const end = @max(sourceOffset(src, arg.span, e.end), start + 1);
            const fix = c.arena.dupe(u8, e.fix) catch return;
            const backslash = std.mem.indexOfScalar(u8, fix, '\\') != null;
            c.err("E282", .{ .start = start, .end = end }, if (backslash) c.hint("{s} (in a rite string, write each `\\` twice: `\\\\d`)", .{fix}) orelse fix else fix, "bad pattern: {s}", .{e.msg});
        },
    }
}

/// `{4}` or `{2,5}`-like interpolation: an Int literal.
fn isCount(e: *const Expr) bool {
    return e.kind == .int;
}

/// The source offset of byte `off` of the string value of the literal at `lit` (which has only
/// literal parts): walk the source, counting the bytes each escape or `{{` stands for.
fn sourceOffset(src: []const u8, lit: Span, off: u32) u32 {
    var i: u32 = lit.start + 1; // after the opening quote
    const end = lit.end - 1;
    var n: u32 = 0;
    while (i < end and n < off) {
        if (src[i] == '\\' or (src[i] == '{' and i + 1 < end and src[i + 1] == '{') or (src[i] == '}' and i + 1 < end and src[i + 1] == '}')) {
            i += 2;
        } else i += 1;
        n += 1;
    }
    return i;
}

/// E283 for `Name { ... }` of a sealed library type.
pub fn sealedLit(c: *Checker, span: Span, info: T.StructInfo) bool {
    if (!info.sealed) return false;
    c.err("E283", span, sealedFix(info.name), "a `{s}` can't be built directly", .{info.name});
    return true;
}

/// E283 for `m.start = ...` on a sealed library type (`obj_ty` is the type of `m`); true when given.
pub fn sealedAssign(c: *Checker, span: Span, obj_ty: T.Id) bool {
    if (obj_ty == 0 or obj_ty == T.invalid) return false;
    const si = switch (c.types.get(obj_ty)) {
        .struct_ => |si| si,
        else => return false,
    };
    const info = c.types.structs.items[si];
    if (!info.sealed) return false;
    c.err("E283", span, "read the fields; to keep changed values, copy them into variables or a struct of your own", "the fields of a `{s}` can't be changed", .{info.name});
    return true;
}

fn sealedFix(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "regex.Pattern")) return "make one with `regex.compile(pattern)?`";
    return "get one from `re.find(text)?` or `re.find_all(text)?`";
}

/// A fix for a method another language has under another name (`re.search(...)`), or for a
/// field called like a method (`m.start()`).
pub fn methodAlias(recv: stdlib.Ty, name: []const u8) ?[]const u8 {
    const pairs = [_]struct { stdlib.Ty, []const u8, []const u8 }{
        .{ .regex_pattern, "search", "use `re.find(text)?`: the first match, a `regex.Match?`" },
        .{ .regex_pattern, "match", "use `re.find(text)?` with a pattern that starts with `^`" },
        .{ .regex_pattern, "fullmatch", "compile `^(?:...)$`, then `re.is_match(text)?`" },
        .{ .regex_pattern, "test", "use `re.is_match(text)?`" },
        .{ .regex_pattern, "matches", "use `re.is_match(text)?`" },
        .{ .regex_pattern, "exec", "use `re.find(text)?`" },
        .{ .regex_pattern, "findall", "use `re.find_all(text)?`" },
        .{ .regex_pattern, "finditer", "use `for m in re.find_all(text)? { ... }`" },
        .{ .regex_pattern, "find_iter", "use `for m in re.find_all(text)? { ... }`" },
        .{ .regex_pattern, "captures", "use `re.find(text)?`, then `m.group(1)` (a `Str?`)" },
        .{ .regex_pattern, "sub", "use `re.replace(text, with)?` (plain text) or `re.replace_expand(text, \"$<1>\")?` (with groups)" },
        .{ .regex_pattern, "replace_all", "use `re.replace(text, with)?`: it replaces every match" },
        .{ .regex_pattern, "replace_first", "take the first match with `re.find(text)?` and join `text[0..m.start]`, the new text and `text[m.end..text.len()]`" },
        .{ .regex_pattern, "groups", "count them in the pattern; read one with `m.group(i)`" },
        .{ .regex_match, "start", "read the field: `m.start` (no `()`); group `i`'s start is in `m.span(i)`, a `regex.Span?`" },
        .{ .regex_match, "end", "read the field: `m.end` (no `()`); group `i`'s end is in `m.span(i)`, a `regex.Span?`" },
        .{ .regex_match, "text", "read the field: `m.text` (no `()`)" },
        .{ .regex_match, "groups", "read each group with `m.group(i)` (a `Str?`)" },
        .{ .regex_match, "groupdict", "read a named group with `m.named(name)` (a `Str?`)" },
        .{ .regex_match, "get", "use `m.group(i)` or `m.named(name)`" },
        .{ .regex_match, "name", "use `m.named(name)`" },
    };
    for (pairs) |pr| if (pr[0] == recv and std.mem.eql(u8, pr[1], name)) return pr[2];
    return null;
}

test "source offsets through escapes" {
    // "a\\d{{2}}x": the value is `a\d{2}x`
    const src = "x = \"a\\\\d{{2}}x\"";
    const lit: Span = .{ .start = 4, .end = @intCast(src.len) };
    try std.testing.expectEqual(@as(u32, 5), sourceOffset(src, lit, 0)); // a
    try std.testing.expectEqual(@as(u32, 6), sourceOffset(src, lit, 1)); // the `\\`
    try std.testing.expectEqual(@as(u32, 8), sourceOffset(src, lit, 2)); // d
    try std.testing.expectEqual(@as(u32, 9), sourceOffset(src, lit, 3)); // `{{`
    try std.testing.expectEqual(@as(u32, 14), sourceOffset(src, lit, 6)); // x
}

/// Every call `re.name(...)`, `m.name(...)` or `regex.name(...)` written in a fix (between
/// backticks): a call that can fail must be followed by `?`, or the fix, applied as written,
/// gives E142. Returns how many such calls it checked.
fn checkFixCalls(fix: []const u8) !usize {
    var checked: usize = 0;
    var parts = std.mem.splitScalar(u8, fix, '`');
    var inside = false;
    while (parts.next()) |code| : (inside = !inside) {
        if (!inside) continue;
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, code, pos, '(')) |open| : (pos = open + 1) {
            var s = open;
            while (s > 0 and (std.ascii.isAlphanumeric(code[s - 1]) or code[s - 1] == '_')) s -= 1;
            if (s == 0 or code[s - 1] != '.') continue;
            var r = s - 1;
            while (r > 0 and std.ascii.isAlphanumeric(code[r - 1])) r -= 1;
            const recv = code[r .. s - 1];
            const name = code[s..open];
            const f: *const stdlib.Fn = if (std.mem.eql(u8, recv, "re"))
                stdlib.findMethod(.regex_pattern, name) orelse return error.UnknownMethod
            else if (std.mem.eql(u8, recv, "m"))
                stdlib.findMethod(.regex_match, name) orelse return error.UnknownMethod
            else if (std.mem.eql(u8, recv, "regex")) blk: {
                for (&stdlib.fns) |*x| if (x.module == .regex and x.recv == null and std.mem.eql(u8, x.name, name)) break :blk x;
                return error.UnknownFunction;
            } else continue;
            var depth: usize = 0;
            const close = for (code[open..], open..) |ch, i| {
                if (ch == '(') depth += 1;
                if (ch == ')') {
                    depth -= 1;
                    if (depth == 0) break i;
                }
            } else return error.Unclosed;
            if (f.fallible) {
                if (close + 1 >= code.len or code[close + 1] != '?') return error.MissingQuestionMark;
                checked += 1;
            }
        }
    }
    return checked;
}

test "every regex fix applies as written: a call that can fail has its `?`" {
    var n: usize = 0;
    inline for (.{ stdlib.Ty.regex_pattern, stdlib.Ty.regex_match }) |recv| {
        const names = [_][]const u8{ "search", "match", "fullmatch", "test", "matches", "exec", "findall", "finditer", "find_iter", "captures", "sub", "replace_all", "replace_first", "groups", "start", "end", "text", "groupdict", "get", "name" };
        for (names) |name| if (methodAlias(recv, name)) |fix| {
            n += checkFixCalls(fix) catch |e| {
                std.debug.print("the fix for `{s}` doesn't apply as written: {s}\n", .{ name, fix });
                return e;
            };
        };
    }
    for ([_][]const u8{ "regex.Pattern", "regex.Match" }) |ty| n += checkFixCalls(sealedFix(ty)) catch |e| {
        std.debug.print("the fix for building a `{s}` doesn't apply as written: {s}\n", .{ ty, sealedFix(ty) });
        return e;
    };
    // the checker above really looks: a fix without its `?` is caught
    try std.testing.expectError(error.MissingQuestionMark, checkFixCalls("use `re.find(text)`"));
    try std.testing.expectEqual(@as(usize, 1), try checkFixCalls("use `re.replace(text, f(x))?`"));
    try std.testing.expect(n >= 15);
}

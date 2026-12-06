//! Fix texts for messages: suggestions for misspelled names, lists of choices, hints for
//! names from other languages.

const std = @import("std");
const ast = @import("ast.zig");
const T = @import("types.zig");
const diag = @import("diag.zig");
const loader = @import("loader.zig");
const lexer = @import("lexer.zig");
const stdlib = @import("stdlib.zig");
const chk = @import("check.zig");

const Id = T.Id;
const Expr = ast.Expr;
const Stmt = ast.Stmt;
const Span = ast.Span;
const Checker = chk.Checker;
const declare = Checker.declare;

/// The fix for an unknown type name when no declared one is close.
pub fn typeFix(c: *Checker) ?[]const u8 {
    var names: std.ArrayList(u8) = .empty;
    var it = c.type_by_name.keyIterator();
    while (it.next()) |k| names.print(c.arena, ", `{s}`", .{k.*}) catch return null;
    return c.hint("use one of `Int`, `Float`, `Bool`, `Str`, `List[T]`, `Map[K, V]`{s}, or declare it with `struct` or `enum`", .{names.items});
}

/// The fix for `x.Name` in a type when `x` isn't a module of this file.
pub fn moduleFix(c: *Checker, name: []const u8) ?[]const u8 {
    if (stdlib.moduleByName(name) != null) return c.hint("bring in the built-in module first: add `use {s}` at the top of the file", .{name});
    var names: std.ArrayList([]const u8) = .empty;
    var it = c.modules.keyIterator();
    while (it.next()) |k| names.append(c.arena, k.*) catch {};
    if (diag.closest(name, names.items)) |b| return c.hint("did you mean `{s}`?", .{b});
    return c.hint("load the file first: `use \"./{s}.rite\"`", .{name});
}

/// "its fields are: `a`, `b`" (or "it has no fields"), for a fix when nothing is close
pub fn oneOf(c: *Checker, what: []const u8, names: []const []const u8) ?[]const u8 {
    if (names.len == 0) return c.hint("it has no {s}", .{what});
    var buf: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| {
        if (i > 0) buf.appendSlice(c.arena, ", ") catch return null;
        buf.print(c.arena, "`{s}`", .{n}) catch return null;
    }
    return c.hint("its {s} are: {s}", .{ what, buf.items });
}

pub fn unknownName(c: *Checker, name: []const u8, s: Span) void {
    const seen = c.unknown_seen.getOrPut(c.arena, name) catch return;
    if (seen.found_existing) return;
    if (builtinFreeHint(name)) |h| {
        c.err("E274", s, h, "rite has no `{s}`", .{name});
        return;
    }
    if (stdlib.moduleByName(name) != null) {
        c.err("E290", s, c.hint("add `use {s}` at the top of the file", .{name}), "`{s}` isn't declared: it's a built-in module, and a file must `use` it", .{name});
        return;
    }
    var cands: std.ArrayList([]const u8) = .empty;
    for (c.locals.items) |l| cands.append(c.arena, l.name) catch {};
    var it = c.func_by_name.keyIterator();
    while (it.next()) |k| cands.append(c.arena, k.*) catch {};
    var it2 = c.const_by_name.keyIterator();
    while (it2.next()) |k| cands.append(c.arena, k.*) catch {};
    var it3 = c.modules.keyIterator();
    while (it3.next()) |k| cands.append(c.arena, k.*) catch {};
    c.err("E290", s, c.suggest(name, cands.items) orelse c.hint("declare it first: `let {s} = ...`", .{name}), "`{s}` isn't declared", .{name});
}

/// "did you mean `x`?" using edit distance.
pub fn suggest(c: *Checker, name: []const u8, cands: []const []const u8) ?[]const u8 {
    const b = diag.closest(name, cands) orelse return null;
    return c.hint("did you mean `{s}`?", .{b});
}

/// Other languages' free functions, with the rite way to say them.
pub fn builtinFreeHint(name: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, name, "len")) return "use the method: `x.len()`";
    if (eq(u8, name, "str") or eq(u8, name, "String")) return "use `Str(x)`, or interpolation `\"{x}\"`";
    if (eq(u8, name, "int")) return "use `Int(x)` for a Float, or `s.to_int() ?? 0` for a Str";
    if (eq(u8, name, "float")) return "use `Float(n)` for an Int, or `s.to_float() ?? 0.0` for a Str";
    if (eq(u8, name, "range")) return "use a range in the loop: `for i in 0..n`";
    if (eq(u8, name, "sorted")) return "sort in place with `xs.sort()` or `xs.sort_by_key(|x| x.size)`";
    if (eq(u8, name, "enumerate")) return "loop over the index: `for i in 0..xs.len() { let x = xs[i] }`";
    if (eq(u8, name, "isinstance") or eq(u8, name, "type") or eq(u8, name, "typeof")) return "types are known before running; use `match` on an enum to tell cases apart";
    if (eq(u8, name, "println") or eq(u8, name, "printf") or eq(u8, name, "console")) return "use `print(x)`";
    if (eq(u8, name, "open")) return "use the `fs` module: `use fs`, then `fs.read(path)?` or `fs.write(path, text)?`";
    if (eq(u8, name, "input")) return "reading standard input isn't available yet; pass values as arguments and read them with `env.args()` (after `use env`)";
    if (eq(u8, name, "sys") or eq(u8, name, "os")) return "use the built-in modules: `use fs` for files, `use env` for arguments and environment variables";
    if (eq(u8, name, "null") or eq(u8, name, "nil") or eq(u8, name, "None")) return "write `none`";
    if (eq(u8, name, "True")) return "write `true`";
    if (eq(u8, name, "False")) return "write `false`";
    return null;
}

pub fn typeCandidates(c: *Checker) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    list.appendSlice(c.arena, &.{ "Int", "Float", "Bool", "Str", "List", "Map", "ErrorKind" }) catch {};
    var it = c.type_by_name.keyIterator();
    while (it.next()) |k| list.append(c.arena, k.*) catch {};
    return list.items;
}

pub fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

//! Tests for member completion: `regex.`, `re.`, `m.` and the rest, in a file being edited (the
//! statement with the dot doesn't parse yet).

const std = @import("std");
const diag = @import("../diag.zig");
const loader = @import("../loader.zig");
const check = @import("../check.zig");
const complete = @import("complete.zig");
const index = @import("index.zig");

const Fx = struct { g: loader.Graph, an: check.GraphAnalysis, src: []const u8 };

fn load(a: std.mem.Allocator, text: []const u8) !*Fx {
    var mem: loader.Memory = .{};
    try mem.put(a, "app/main.rite", text);
    var diags: diag.List = .{ .gpa = a };
    const fx = try a.create(Fx);
    fx.src = text;
    fx.g = try loader.load(a, mem.provider(), "app/main.rite", &diags, .{ .recover = true });
    fx.an = try check.analyzeGraph(a, &fx.g, &diags);
    return fx;
}

/// Completion right after the first `needle`.
fn at(a: std.mem.Allocator, fx: *Fx, needle: []const u8) ![]complete.Item {
    const p = std.mem.find(u8, fx.src, needle) orelse @panic("needle not found");
    return complete.items(a, .{ .g = &fx.g, .an = &fx.an }, 0, @intCast(p + needle.len));
}

fn detail(items: []const complete.Item, label: []const u8) ?[]const u8 {
    for (items) |it| if (std.mem.eql(u8, it.label, label)) return it.detail;
    return null;
}

fn expectHas(items: []const complete.Item, label: []const u8, want: []const u8) !void {
    const d = detail(items, label) orelse {
        std.debug.print("missing completion `{s}`; got:", .{label});
        for (items) |it| std.debug.print(" {s}", .{it.label});
        std.debug.print("\n", .{});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(want, d);
}

const src =
    \\use regex
    \\
    \\struct Point {
    \\    x: Int
    \\    fn twice(self) -> Int {
    \\        return self.x * 2
    \\    }
    \\}
    \\
    \\enum Color {
    \\    red
    \\    green
    \\}
    \\
    \\fn main()! {
    \\    let re = regex.compile("[0-9]+")?
    \\    let p = Point { x: 1 }
    \\    let word = "w"
    \\    if let m = re.find("a1")? {
    \\        print(m.text)
    \\    }
    \\    let c = Color.red
    \\    print("{p.x} {word} {c}")
    \\    re.
    \\}
;

test "member completion: a module, library types, a struct, Str, an enum" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a, src);

    const mod = try at(a, fx, "regex.");
    try expectHas(mod, "compile", "regex.compile(pattern: Str) -> regex.Pattern!");
    try expectHas(mod, "escape", "regex.escape(text: Str) -> Str");
    try expectHas(mod, "Match", "regex.Match");
    try std.testing.expect(detail(mod, "find") == null); // a method, not a module function
    try std.testing.expect(detail(mod, "main") == null);

    // `re.` on the line being typed (it doesn't parse): the pattern's field and methods
    const pat = try at(a, fx, "    re.");
    try expectHas(pat, "source", "Str");
    try expectHas(pat, "find", "regex.Pattern.find(text: Str) -> regex.Match?!");
    try expectHas(pat, "find_all", "regex.Pattern.find_all(text: Str) -> List[regex.Match]!");
    try expectHas(pat, "replace_expand", "regex.Pattern.replace_expand(text: Str, template: Str) -> Str!");
    try std.testing.expect(detail(pat, "group") == null);

    const m = try at(a, fx, "print(m.");
    try expectHas(m, "start", "Int");
    try expectHas(m, "text", "Str");
    try expectHas(m, "group", "regex.Match.group(index: Int) -> Str?");
    try expectHas(m, "named", "regex.Match.named(name: Str) -> Str?");
    try expectHas(m, "span", "regex.Match.span(index: Int) -> regex.Span?");
    // hidden fields stay hidden
    try std.testing.expectEqual(@as(usize, 6), m.len);

    const pt = try at(a, fx, "{p.");
    try expectHas(pt, "x", "Int");
    try expectHas(pt, "twice", "fn Point.twice(self) -> Int");

    const w = try at(a, fx, "{word");
    try std.testing.expect(detail(w, "word") != null); // not after a dot: names in scope

    const col = try at(a, fx, "Color.");
    try expectHas(col, "green", "Color");
}

test "member completion: nothing after a call, an index or a number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a, "fn main() {\n    let xs = [1]\n    print(xs[0].)\n    print(f().)\n    print(1.)\n}\n");
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, "xs[0].")).len);
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, "f().")).len);
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, "(1.")).len);
}

test "hover on regex calls, methods and fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a, src);
    const w: index.find.World = .{ .g = &fx.g, .an = &fx.an };
    const cases = [_][2][]const u8{
        .{ "regex.comp", "regex.compile(pattern: Str) -> regex.Pattern!" },
        .{ "re.fi", "regex.Pattern.find(text: Str) -> regex.Match?!" },
        .{ "m.te", "regex.Match.text: Str" },
        .{ "let r", "let re: regex.Pattern" },
    };
    for (cases) |cs| {
        const p = std.mem.find(u8, src, cs[0]).?;
        const h = (try index.hover(a, w, 0, @intCast(p + cs[0].len - 1))) orelse {
            std.debug.print("no hover at `{s}`\n", .{cs[0]});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(cs[1], h.code);
    }
}

test "member completion while typing mid-function: the next line may start with a keyword" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // `re.` is being typed above more code: the statement ends at the dot, so the function
    // still parses around it and `re` is known
    for ([_][]const u8{ "let x = 1", "var y = 2", "if true {\n    }", "for i in 0..2 {\n    }", "return", "match 1 {\n        _ => print(1)\n    }", "# a note\n    let z = 3", "}", "print(1)" }) |next| {
        const text = try std.fmt.allocPrint(a, "use regex\n\nfn main()! {{\n    let re = regex.compile(\"a+\")?\n    re.\n    {s}\n}}\n", .{next});
        const fx = try load(a, text);
        const pat = try at(a, fx, "    re.");
        _ = detail(pat, "find_all") orelse {
            std.debug.print("no members after `re.` when the next line is `{s}`\n", .{next});
            return error.TestUnexpectedResult;
        };
        try expectHas(pat, "source", "Str");
    }
}

test "editor mode: a chain written over two lines still parses as one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var mem: loader.Memory = .{};
    try mem.put(a, "app/main.rite", "fn main() {\n    let t = \" a \".\n        trim()\n    print(t)\n}\n");
    var diags: diag.List = .{ .gpa = a };
    var g = try loader.load(a, mem.provider(), "app/main.rite", &diags, .{ .recover = true });
    _ = try check.analyzeGraph(a, &g, &diags);
    for (diags.items.items) |d| std.debug.print("unexpected: {s} {s}\n", .{ d.code, d.message });
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);
}

test "member completion: nothing inside the text of a string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a, "use regex\n\nfn main()! {\n    let re = regex.compile(\"a\")?\n    print(\"use regex. then re. and {re.source}\")\n}\n");
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, "use regex.")).len);
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, "then re.")).len);
    // inside `{...}` it is code again
    try expectHas(try at(a, fx, "{re."), "source", "Str");
}

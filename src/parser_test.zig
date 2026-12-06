//! Parser tests: the spec's examples parse, syntax errors have codes, spans, recovery, nesting.

const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");

const Parser = parser.Parser;
const Span = ast.Span;
const max_nesting = parser.max_nesting;
const parse = parser.parse;
const parseRecover = parser.parseRecover;

fn parseOk(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diags: diag.List = .{ .gpa = arena_state.allocator() };
    _ = parse(arena_state.allocator(), src, &diags) catch |e| {
        for (diags.items.items) |d| std.debug.print("{s}: {s}\n", .{ d.code, d.message });
        return e;
    };
}

fn parseErr(src: []const u8, code: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diags: diag.List = .{ .gpa = arena_state.allocator() };
    if (parse(arena_state.allocator(), src, &diags)) |_| {
        return error.TestExpectedError;
    } else |_| {
        try std.testing.expectEqualStrings(code, diags.items.items[0].code);
    }
}

test "parses the spec's examples" {
    try parseOk(
        \\const LIMIT = 200
        \\struct Point {
        \\    x: Int
        \\    y: Int
        \\    fn dist2(self) -> Int { return self.x * self.x + self.y * self.y }
        \\}
        \\enum Shape {
        \\    circle(r: Float)
        \\    rect(w: Float, h: Float)
        \\    empty
        \\}
        \\fn area(s: Shape) -> Float {
        \\    match s {
        \\        circle(r) => return 3.14159 * r * r
        \\        rect(w, h) => return w * h
        \\        empty => return 0.0
        \\    }
        \\}
        \\fn parse_port(s: Str) -> Int! {
        \\    let n = s.to_int() ?? fail("not a number: {s}")
        \\    if n < 1 or n > 65535 { fail("out of range: {n}") }
        \\    return n
        \\}
        \\fn main()! {
        \\    var total: Int = 0
        \\    let p = Point { x: 3, y: 4 }
        \\    for i in 0..10 { total += i }
        \\    let m: Map[Str, List[Int]] = {
        \\        "a": [1, 2],
        \\        "b": []
        \\    }
        \\    for (k, v) in m { print("{k}={v.len()}") }
        \\    if let v = m.get("a") { print(v) } else { print("none") }
        \\    let port = parse_port("80")?
        \\    let xs = [3, 1, 2]
        \\    xs.sort_by(|a, b| a < b)
        \\    print("{p.dist2()} {xs[0..2]} {{literal}}")
        \\}
    );
}

test "syntax errors have codes" {
    try parseErr("fn main() { let x = 1; }", "E000");
    try parseErr("fn main() { let x }", "E015");
    try parseErr("fn f(x) {}", "E010");
    try parseErr("fn main() { if x: { } }", "E017");
    try parseErr("fn main() { let y = None }", "E026");
    try parseErr("fn main() { let y = (1, 2) }", "E027");
    try parseErr("fn main() { if 1 < 2 < 3 { } }", "E023");
    try parseErr("let x = 1", "E005");
    try parseErr("print(1)", "E006");
    try parseErr("fn main() { f(x = 1) }", "E024");
    try parseErr("fn main() { let s = \"a {\" }", "E000");
    try parseErr("fn main() { let s = \"a }\" }", "E029");
    try parseErr("fn main() { let s = \"a {}\" }", "E029");
}

test "declarations keep their name span and their full span" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\const LIMIT = 2 + 3
        \\struct Point {
        \\    x: Int
        \\    tags: List[Str]?
        \\    fn sum(var self, d: Int) -> Int! {
        \\        return self.x + d
        \\    }
        \\}
        \\enum Shape {
        \\    circle(r: Float)
        \\    empty
        \\}
        \\fn main() {
        \\}
        \\
    ;
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parse(arena, src, &diags);
    const t = std.testing;
    const cut = struct {
        fn f(s: []const u8, sp: Span) []const u8 {
            return s[sp.start..sp.end];
        }
    }.f;
    const k = prog.decls[0].const_;
    try t.expectEqualStrings("LIMIT", cut(src, k.span));
    try t.expectEqualStrings("const LIMIT = 2 + 3", cut(src, k.decl_span));
    const st = prog.decls[1].struct_;
    try t.expectEqualStrings("Point", cut(src, st.span));
    try t.expect(std.mem.startsWith(u8, cut(src, st.decl_span), "struct Point {"));
    try t.expect(std.mem.endsWith(u8, cut(src, st.decl_span), "    }\n}"));
    try t.expectEqualStrings("tags", cut(src, st.fields[1].span));
    try t.expectEqualStrings("tags: List[Str]?", cut(src, st.fields[1].decl_span));
    const m = st.methods[0];
    try t.expectEqualStrings("sum", cut(src, m.span));
    try t.expect(std.mem.startsWith(u8, cut(src, m.decl_span), "fn sum(var self"));
    try t.expect(std.mem.endsWith(u8, cut(src, m.decl_span), "return self.x + d\n    }"));
    const en = prog.decls[2].enum_;
    try t.expectEqualStrings("Shape", cut(src, en.span));
    try t.expectEqualStrings("enum Shape {\n    circle(r: Float)\n    empty\n}", cut(src, en.decl_span));
    try t.expectEqualStrings("circle(r: Float)", cut(src, en.variants[0].decl_span));
    try t.expectEqualStrings("r: Float", cut(src, en.variants[0].fields[0].decl_span));
    try t.expectEqualStrings("empty", cut(src, en.variants[1].decl_span));
    const f = prog.decls[3].func;
    try t.expectEqualStrings("main", cut(src, f.span));
    try t.expectEqualStrings("fn main() {\n}", cut(src, f.decl_span));
}

test "struct literals inside list and map literals in headers; `_` in map loops" {
    try parseOk("fn main() {\n    for x in [C { n: 1 }] {\n    }\n    if {\"a\": C { n: 1 }}.len() > 0 {\n    }\n}\n");
    try parseOk("fn main() {\n    for (_, v) in m {\n    }\n    for (k, _) in m {\n    }\n}\n");
    // a bare struct literal in a header is still the body's `{`
    try parseErr("fn main() {\n    if c == C { n: 1 } {\n    }\n}\n", "E001");
}

test "i64's minimum can be written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parse(arena, "const A = -9223372036854775808\nconst B = -0x8000_0000_0000_0000\n", &diags);
    try std.testing.expectEqual(std.math.minInt(i64), prog.decls[0].const_.value.kind.int);
    try std.testing.expectEqual(std.math.minInt(i64), prog.decls[1].const_.value.kind.int);
    try parseOk("fn main() {\n    match n {\n        -9223372036854775808 => print(1)\n        _ => print(2)\n    }\n}\n");
    try parseErr("const A = 9223372036854775808\n", "E025");
    try parseErr("const A = --9223372036854775808\n", "E025");
    try parseErr("const A = -9223372036854775809\n", "E025");
}

/// `parseRecover` must give exactly the diagnostic `parse` gives (or none when `parse` succeeds).
fn expectSameFirstError(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d1: diag.List = .{ .gpa = arena };
    var d2: diag.List = .{ .gpa = arena };
    const ok = if (parse(arena, src, &d1)) |_| true else |_| false;
    _ = try parseRecover(arena, src, &d2);
    try std.testing.expectEqual(d1.items.items.len, d2.items.items.len);
    try std.testing.expectEqual(ok, d2.items.items.len == 0);
    if (!ok) {
        const a = d1.items.items[0];
        const b = d2.items.items[0];
        try std.testing.expectEqualStrings(a.code, b.code);
        try std.testing.expectEqualStrings(a.message, b.message);
        try std.testing.expectEqual(a.span, b.span);
    }
}

test "parseRecover: skips a broken declaration and keeps the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src =
        \\let top = 1
        \\fn a(n: Int) -> Int {
        \\    let x = (n +
        \\}
        \\fn b() -> Int {
        \\    return 1
        \\}
        \\struct P {
        \\    x: Int
        \\    y Int
        \\    fn m(self) {
        \\    }
        \\}
        \\fn main() {
        \\    print(b())
        \\}
        \\
    ;
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parseRecover(arena, src, &diags);
    const t = std.testing;
    try t.expectEqual(@as(usize, 1), diags.items.items.len);
    try t.expectEqual(@as(usize, 5), prog.decls.len);
    // `let` at the top level is an error (E005, the one reported) but keeps its name
    try t.expectEqualStrings("E005", diags.items.items[0].code);
    try t.expectEqualStrings("top", prog.decls[0].broken.name.?);
    // the signature parsed, so `a` keeps it, with an empty body
    const a = prog.decls[1].func;
    try t.expect(a.broken);
    try t.expectEqualStrings("a", a.name);
    try t.expectEqual(@as(usize, 1), a.params.len);
    try t.expectEqual(@as(usize, 0), a.body.stmts.len);
    try t.expectEqualStrings("fn a(n: Int) -> Int {\n    let x = (n +\n}", src[a.decl_span.start..a.decl_span.end]);
    try t.expectEqualStrings("b", prog.decls[2].func.name);
    try t.expect(!prog.decls[2].func.broken);
    // a struct keeps only its name; the method inside it is not a sync point (it's indented)
    const p = prog.decls[3].broken;
    try t.expectEqual(.struct_, p.kind);
    try t.expectEqualStrings("P", p.name.?);
    try t.expectEqualStrings("P", src[p.span.start..p.span.end]);
    try t.expect(std.mem.endsWith(u8, src[p.decl_span.start..p.decl_span.end], "    }\n}"));
    try t.expectEqualStrings("main", prog.decls[4].func.name);
    // the first error is the one `parse` reports
    try expectSameFirstError(src);
}

test "parseRecover: the first error is always the one `parse` reports" {
    const cases = [_][]const u8{
        "fn main() {\n    print(1)\n}\n",
        "",
        "fn",
        "fn main(",
        "fn main() {\n    let x =\n}\nfn f() {\n    let = 2\n}\n",
        "struct S {\n    x Int\n}\nfn main() {\n    let s = S { x: 1 }\n}\n",
        "print(1)\nprint(2)\nfn main() {\n}\n",
        "fn main() {\n    let s = \"abc\n}\nfn f() {\n    let y = )\n}\n",
        "fn main() {\n    let x = 1;\n}\nfn f() {\n    @\n}\n",
        "fn main() {\n    let s = \"a {1 +} b\"\n}\n",
        "fn main() {\n    let s = \"a {\"\n}\n",
        "enum E {\n}\nfn main() {\n}\n",
        "fn f(x) {\n}\nfn main() {\n}\n",
        "const A: Int = 1\nconst B = 2\n",
        "use\nallow read\nallow foo \"x\"\n",
        "fn main() {\n    if true {\n        print(1)\n",
    };
    for (cases) |c| try expectSameFirstError(c);
}

test "parseRecover: a lexer error keeps the declarations after it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "fn a() {\n    let s = \"abc\n    print(s)\n}\nfn b() {\n    let x = 1;\n}\nfn main() {\n}\n";
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parseRecover(arena, src, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.items.len);
    try std.testing.expectEqualStrings("E000", diags.items.items[0].code);
    try std.testing.expectEqual(@as(usize, 3), prog.decls.len);
    try std.testing.expect(prog.decls[0].func.broken);
    try std.testing.expect(prog.decls[1].func.broken);
    try std.testing.expect(!prog.decls[2].func.broken);
    try expectSameFirstError(src);
}

test "nesting deeper than max_nesting is E033, not a stack overflow" {
    const gpa = std.testing.allocator;
    const n = 10_000;
    const shapes = [_]struct { open: []const u8, mid: []const u8, close: []const u8, pre: []const u8, post: []const u8 }{
        .{ .pre = "fn main() {\n    let x = ", .open = "(", .mid = "1", .close = ")", .post = "\n}\n" },
        .{ .pre = "fn main() {\n    let x = ", .open = "[", .mid = "1", .close = "]", .post = "\n}\n" },
        .{ .pre = "fn main() {\n", .open = "if true {\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n", .open = "{\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n    print(", .open = "not ", .mid = "true", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(", .open = "-", .mid = "x", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(1", .open = " + 1", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(true", .open = " or true", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(a", .open = " ?? a", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(s", .open = ".len()", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    let f = ", .open = "|x| ", .mid = "x", .close = "", .post = "\n}\n" },
        .{ .pre = "fn main() {\n    if x == 0 {\n    }", .open = " else if x == 1 {\n    }", .mid = "", .close = "", .post = "\n}\n" },
        .{ .pre = "fn f(x: ", .open = "List[", .mid = "Int", .close = "]", .post = ") {\n}\n" },
    };
    for (shapes) |sh| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, sh.pre);
        for (0..n) |_| try buf.appendSlice(gpa, sh.open);
        try buf.appendSlice(gpa, sh.mid);
        for (0..n) |_| try buf.appendSlice(gpa, sh.close);
        try buf.appendSlice(gpa, sh.post);
        try parseErr(buf.items, "E033");
        try expectSameFirstError(buf.items);
    }
}

//! Checker tests: good programs pass with no diagnostics; each bad program gets the right code
//! and, where we promise one, a fix that says the right thing.
const std = @import("std");
const parser = @import("parser.zig");
const check = @import("check.zig");
const diag = @import("diag.zig");

const Result = struct { diags: []diag.Diag, ok: bool };

fn run(arena: std.mem.Allocator, src: []const u8) !Result {
    var diags: diag.List = .{ .gpa = arena };
    const prog = parser.parse(arena, src, &diags) catch |e| switch (e) {
        error.Syntax => return everyDiagHasAFix(.{ .diags = diags.items.items, .ok = false }),
        else => return e,
    };
    const r = try check.check(arena, src, prog, &diags);
    return everyDiagHasAFix(.{ .diags = diags.items.items, .ok = r != null });
}

/// The spec promises that every problem comes with its fix.
fn everyDiagHasAFix(r: Result) !Result {
    for (r.diags) |d| if (d.hint == null) {
        std.debug.print("{s} has no fix: {s}\n", .{ d.code, d.message });
        return error.DiagnosticWithoutFix;
    };
    return r;
}

fn expectOk(src: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try run(a.allocator(), src);
    if (!r.ok or r.diags.len > 0) {
        for (r.diags) |d| std.debug.print("unexpected {s}: {s} (fix: {s})\n", .{ d.code, d.message, d.hint orelse "-" });
        return error.UnexpectedDiagnostics;
    }
}

/// The program must fail with `code`, and if `fix` is given, some diagnostic with that code must
/// carry a fix containing it.
fn expectErr(src: []const u8, code: []const u8, fix: ?[]const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try run(a.allocator(), src);
    for (r.diags) |d| if (std.mem.eql(u8, d.code, code)) {
        if (fix) |f| {
            const h = d.hint orelse continue;
            if (std.mem.indexOf(u8, h, f) == null) continue;
        }
        return;
    };
    std.debug.print("wanted {s} (fix containing {s}) for:\n{s}\ngot:\n", .{ code, fix orelse "-", src });
    for (r.diags) |d| std.debug.print("  {s}: {s} (fix: {s})\n", .{ d.code, d.message, d.hint orelse "-" });
    return error.MissingDiagnostic;
}

test "a full good program" {
    try expectOk(
        \\const LIMIT = 10
        \\const NAME = "rite {LIMIT}"
        \\
        \\struct Point {
        \\    x: Int
        \\    y: Int
        \\    fn sum(self) -> Int {
        \\        return self.x + self.y
        \\    }
        \\    fn scaled(self, k: Int) -> Point {
        \\        return Point { x: self.x * k, y: self.y * k }
        \\    }
        \\}
        \\
        \\enum Shape {
        \\    circle(r: Float)
        \\    rect(w: Float, h: Float)
        \\    empty
        \\}
        \\
        \\fn area(s: Shape) -> Float {
        \\    match s {
        \\        circle(r) => return 3.14159 * r * r
        \\        rect(w, h) => return w * h
        \\        empty => return 0.0
        \\    }
        \\}
        \\
        \\fn parse_port(s: Str) -> Int! {
        \\    let n = s.to_int() ?? -1
        \\    if n < 0 or n > 65535 {
        \\        fail("bad port: {s}")
        \\    }
        \\    return n
        \\}
        \\
        \\fn find(xs: List[Int], want: Int) -> Int? {
        \\    for i in 0..xs.len() {
        \\        if xs[i] == want {
        \\            return i
        \\        }
        \\    }
        \\    return none
        \\}
        \\
        \\fn main()! {
        \\    let p = Point { x: 1, y: 2 }
        \\    print(p.sum())
        \\    print(p.scaled(3).x)
        \\    let shapes = [Shape.circle(1.0), Shape.rect(2.0, 3.0), Shape.empty]
        \\    var total = 0.0
        \\    for s in shapes {
        \\        total += area(s)
        \\    }
        \\    print("total {total}")
        \\    let port = parse_port("8080")?
        \\    let fallback = parse_port("x") ?? 80
        \\    print(port + fallback)
        \\    match parse_port("99999") {
        \\        ok(v) => print(v)
        \\        err(e) => print("failed: {e.message}")
        \\    }
        \\    var counts: Map[Str, Int] = {}
        \\    for w in "a b a".split(" ") {
        \\        counts[w] = (counts.get(w) ?? 0) + 1
        \\    }
        \\    for (k, v) in counts {
        \\        print("{k}={v}")
        \\    }
        \\    if let i = find([1, 2, 3], 2) {
        \\        print(i)
        \\    } else {
        \\        print("missing")
        \\    }
        \\    var names = ["b", "a"]
        \\    names.sort()
        \\    names.push("c")
        \\    print(names.join(","))
        \\    var pts = [Point { x: 2, y: 0 }, Point { x: 1, y: 0 }]
        \\    pts.sort_by_key(|pt| pt.x)
        \\    let half = Float(7) / 2.0
        \\    let whole = 7 / 2
        \\    let m: Int? = none
        \\    if m == none {
        \\        print("{half} {whole} {LIMIT} {NAME}")
        \\    }
        \\    var n = 0
        \\    for {
        \\        n += 1
        \\        if n > 3 {
        \\            break
        \\        }
        \\    }
        \\    match n {
        \\        4 => print("four")
        \\        _ => print("other")
        \\    }
        \\    let sub = "hello"[1..3]
        \\    print(sub.upper_ascii())
        \\}
    );
}

test "main: missing, params, return type" {
    try expectErr("fn helper() {\n}\n", "E107", "fn main()");
    try expectErr("fn main(x: Int) {\n}\n", "E106", null);
    try expectErr("fn main() -> Int {\n    return 1\n}\n", "E106", null);
}

test "python habits get the rite spelling" {
    try expectErr("fn main() {\n    let xs = [1]\n    print(len(xs))\n}\n", "E274", "x.len()");
    try expectErr("fn main() {\n    var xs = [1]\n    xs.append(2)\n}\n", "E276", ".push(");
    try expectErr("fn main() {\n    let s = \"ab\"\n    print(s.startswith(\"a\"))\n}\n", "E276", "starts_with");
    try expectErr("fn main() {\n    let s = \"ab\"\n    print(s.strip())\n}\n", "E276", "trim");
    try expectErr("fn main() {\n    print(str(1))\n}\n", "E274", "Str(x)");
    try expectErr("fn main() {\n    for i in range(3) {\n        print(i)\n    }\n}\n", "E274", "0..n");
    try expectErr("fn main() {\n    let s = \"5\"\n    print(int(s))\n}\n", "E274", "to_int");
    try expectErr("fn f(x: int) {\n}\nfn main() {\n}\n", "E110", "Int");
    try expectErr("fn f(x: dict) {\n}\nfn main() {\n}\n", "E110", "Map[K, V]");
    try expectErr("fn main() {\n    let m = {\"a\": 1}\n    print(m.items())\n}\n", "E276", "for (k, v)");
    try expectErr("fn main() {\n    let s = \"a\"\n    print(s.format())\n}\n", "E276", "interpolation");
}

test "numbers never mix silently" {
    try expectErr("fn main() {\n    let a = 1 + 2.0\n}\n", "E261", "Float(n)");
    try expectOk("fn main() {\n    let a: Int = 7 / 2\n    let b: Float = 7.0 / 2.0\n    let c: Int = -7 % 2\n    print(\"{a} {b} {c}\")\n}\n");
    try expectErr("fn main() {\n    let a = 7 // 2\n}\n", "E031", "a / b");
    try expectErr("fn main() {\n    var a = 7\n    a //= 2\n}\n", "E031", "/=");
    try expectErr("fn main() {\n    // a note\n    print(1)\n}\n", "E032", "#");
    try expectErr("fn main() {\n    let a = \"n=\" + 1\n}\n", "E261", "interpolation");
    try expectErr("fn main() {\n    let x: Float = 1\n}\n", "E201", "Float(");
    try expectErr("fn main() {\n    var n = 1\n    n += 0.5\n}\n", "E261", null);
    try expectErr("fn main() {\n    print(1 < 2.0)\n}\n", "E221", "Float(n)");
    try expectErr("fn main() {\n    print(Int(\"5\"))\n}\n", "E272", "to_int");
}

test "errors must be handled" {
    const f = "fn get() -> Int! {\n    fail(\"no\")\n}\n";
    try expectErr(f ++ "fn main() {\n    let x = get()\n}\n", "E142", "?");
    try expectErr(f ++ "fn main() {\n    get()\n}\n", "E142", null);
    try expectErr(f ++ "fn main() {\n    let x = get()?\n}\n", "E230", "fn main()!");
    try expectErr(f ++ "fn main() {\n    print(get() + 1)\n}\n", "E261", null);
    try expectErr("fn main() {\n    fail(\"x\")\n}\n", "E252", "fn main()!");
    try expectErr("fn main()! {\n    let s = \"1\"\n    let n = s.to_int()?\n}\n", "E231", "??");
    try expectErr("fn main()! {\n    let n = 1?\n}\n", "E231", "remove");
    try expectErr("fn main() {\n    let n = 1 ?? 2\n}\n", "E232", null);
    try expectOk(f ++ "fn main()! {\n    let x = get()?\n    let y = get() ?? 0\n    print(x + y)\n}\n");
}

test "optionals must be unwrapped" {
    try expectErr("fn main() {\n    let s = \"1\"\n    let n = s.to_int() + 1\n}\n", "E261", "unwrap");
    try expectErr("fn main() {\n    let x = none\n}\n", "E140", "Int?");
    try expectErr("fn main() {\n    let n = 1\n    if let v = n {\n        print(v)\n    }\n}\n", "E144", null);
    try expectErr("fn main() {\n    let n = 1\n    print(n == none)\n}\n", "E221", null);
    try expectErr("fn main() {\n    let xs = [1]\n    if xs {\n        print(1)\n    }\n}\n", "E200", "len()");
}

test "names: no shadowing, unknown names get suggestions, let is fixed" {
    try expectErr("fn main() {\n    let count = 1\n    let count = 2\n}\n", "E120", "count2");
    try expectErr("fn main() {\n    let x = 1\n    if true {\n        let x = 2\n    }\n}\n", "E120", null);
    try expectErr("fn main() {\n    let total = 1\n    print(totl)\n}\n", "E290", "total");
    try expectErr("fn main() {\n    let x = 1\n    x = 2\n}\n", "E160", "var x");
    try expectErr("fn main() {\n    y = 2\n}\n", "E161", "var y");
    try expectErr("const K = 1\nfn main() {\n    K = 2\n}\n", "E160", null);
    try expectErr("fn main() {\n    print(None)\n}\n", "E026", null);
    try expectErr("fn f() {\n}\nfn f() {\n}\nfn main() {\n}\n", "E101", null);
    // sibling scopes may reuse a name
    try expectOk("fn main() {\n    if true {\n        let x = 1\n        print(x)\n    }\n    if true {\n        let x = 2\n        print(x)\n    }\n}\n");
}

test "structs and enums" {
    const p = "struct P {\n    x: Int\n    y: Int\n}\n";
    try expectErr(p ++ "fn main() {\n    let a = P { x: 1 }\n}\n", "E242", "y:");
    try expectErr(p ++ "fn main() {\n    let a = P { x: 1, y: 2, z: 3 }\n}\n", "E241", null);
    try expectErr(p ++ "fn main() {\n    let a = P { x: 1, y: 2 }\n    print(a.xx)\n}\n", "E245", "`x`");
    try expectErr(p ++ "fn main() {\n    let a = P { x: 1, y: 2 }\n    a.x = 3\n}\n", "E160", "var a");
    try expectOk(p ++ "fn main() {\n    var a = P { x: 1, y: 2 }\n    a.x = 3\n    print(a.x)\n}\n");
    try expectErr(p ++ "fn main() {\n    let a = P(1, 2)\n}\n", "E273", "P {");
    const e = "enum E {\n    a\n    b(n: Int)\n    c\n}\n";
    try expectErr(e ++ "fn main() {\n    let v = E.a\n    match v {\n        a => print(1)\n    }\n}\n", "E184", "b, c");
    try expectErr(e ++ "fn main() {\n    let v = E.d\n}\n", "E182", null);
    try expectErr(e ++ "fn main() {\n    let v = E.b\n}\n", "E243", "E.b(n)");
    try expectErr(e ++ "fn main() {\n    let v = E.a()\n}\n", "E243", null);
    try expectErr(e ++ "fn main() {\n    let v = E.b(1)\n    match v {\n        b(x, y) => print(x)\n        _ => print(0)\n    }\n}\n", "E181", null);
    try expectErr(e ++ "fn main() {\n    let v = E.a\n    match v {\n        _ => print(0)\n        a => print(1)\n    }\n}\n", "E186", null);
}

test "control flow" {
    try expectErr("fn f(x: Int) -> Int {\n    if x > 0 {\n        return 1\n    }\n}\nfn main() {\n}\n", "E130", null);
    try expectOk("fn f(x: Int) -> Int {\n    if x > 0 {\n        return 1\n    } else {\n        return 2\n    }\n}\nfn main() {\n    print(f(1))\n}\n");
    try expectErr("fn main() {\n    break\n}\n", "E153", null);
    try expectErr("fn main() {\n    return\n    print(1)\n}\n", "E131", null);
    try expectErr("fn main() {\n    let a = 1\n    a == 2\n}\n", "E143", "=");
    try expectErr("fn main() {\n    1 + 2\n}\n", "E143", null);
    try expectErr("fn f() {\n    return 1\n}\nfn main() {\n}\n", "E154", "->");
    try expectErr("fn main() {\n    for c in \"abc\" {\n        print(c)\n    }\n}\n", "E152", "split");
    try expectErr("fn main() {\n    let m = {\"a\": 1}\n    for k in m {\n        print(k)\n    }\n}\n", "E151", "(k, v)");
    try expectErr("fn main() {\n    let xs = [1]\n    for i in 0..xs {\n        print(i)\n    }\n}\n", "E150", "for x in xs");
    // `for` is the only loop: conditional and endless forms
    try expectOk("fn main() {\n    var n = 0\n    for n < 3 {\n        n += 1\n    }\n    for (n > 0) and true {\n        n -= 1\n    }\n    print(n)\n}\n");
    try expectOk("fn f() -> Int {\n    var n = 0\n    for {\n        n += 1\n        if n > 3 {\n            return n\n        }\n    }\n}\nfn main() {\n    print(f())\n}\n");
    try expectErr("fn f() -> Int {\n    for {\n        break\n    }\n}\nfn main() {\n}\n", "E130", null);
    try expectErr("fn main() {\n    var n = 0\n    for n {\n        n += 1\n    }\n}\n", "E200", null);
    try expectErr("fn main() {\n    var n = 0\n    while n < 3 {\n        n += 1\n    }\n}\n", "E030", "for cond");
}

test "collections" {
    try expectErr("fn main() {\n    let xs = []\n}\n", "E213", "List[Int]");
    try expectErr("fn main() {\n    let xs = [1, \"a\"]\n}\n", "E201", null);
    try expectErr("fn main() {\n    let xs = [1]\n    print(xs[1.0])\n}\n", "E170", null);
    try expectErr("fn main() {\n    let s = \"abc\"\n    print(s[0])\n}\n", "E171", "s[i..i+1]");
    try expectErr("fn main() {\n    var m: Map[Str, Int] = {}\n    m[\"a\"] += 1\n}\n", "E163", "?? 0");
    try expectErr("fn main() {\n    let m: Map[List[Int], Int] = {}\n}\n", "E111", null);
    try expectErr("struct P {\n    x: Int\n}\nfn main() {\n    var ps = [P { x: 1 }]\n    ps.sort()\n}\n", "E278", "sort_by_key");
    try expectErr("fn main() {\n    var xs = [1]\n    xs.push(\"a\")\n}\n", "E201", null);
    try expectErr("fn main() {\n    var xs = [1]\n    xs.sort_by_key(|a, b| a)\n}\n", "E277", "|x|");
    try expectErr("fn main() {\n    var xs = [[1]]\n    xs.sort_by_key(|x| x)\n}\n", "E277", "Int, Float or Str");
    try expectErr("fn main() {\n    var xs = [1]\n    xs.sort_by(|a, b| a < b)\n}\n", "E276", "sort_by_key");
    try expectErr("fn main() {\n    let s = \"a\"\n    print(s.upper())\n}\n", "E276", "upper_ascii");
    // nested optionals are forbidden, written or inferred
    try expectErr("fn main() {\n    var x: Int?? = none\n}\n", "E008", "single");
    try expectErr("fn f(m: Map[Str, Int?]) {\n}\nfn main() {\n}\n", "E112", null);
    try expectErr("fn f(xs: List[Int?]) {\n}\nfn main() {\n}\n", "E112", null);
    try expectErr("fn main() {\n    let x: Int? = none\n    let xs = [x]\n}\n", "E112", "if let");
    try expectErr("fn main() {\n    let x: Int? = none\n    let m = {\"a\": x}\n}\n", "E112", null);
    try expectErr("fn main() {\n    let xs = [none, 1]\n}\n", "E112", null);
    // safe twins give optionals
    try expectOk("fn main() {\n    var xs = [1, 2]\n    let a: Int? = xs.pop()\n    let b: Int? = xs.get(5)\n    print(\"{a ?? 0} {b ?? 0}\")\n}\n");
    try expectErr("fn main() {\n    var xs = [1]\n    let a: Int = xs.pop()\n}\n", "E201", null);
    try expectErr("fn main() {\n    let xs = [1]\n    xs.pop()\n}\n", "E160", "var");
    try expectErr("fn main() {\n    let f = |x| x\n}\n", "E250", null);
}

test "constants and declarations" {
    try expectErr("fn two() -> Int {\n    return 2\n}\nconst K = two()\nfn main() {\n}\n", "E103", null);
    try expectErr("use fs\nfn main() {\n}\n", "E105", null);
    try expectErr("fn f(x: Int) -> Int {\n    return x\n}\nfn main() {\n    print(f(1, 2))\n}\n", "E270", null);
    try expectErr("fn f(x: Int) -> Int {\n    return x\n}\nfn main() {\n    let g = f\n}\n", "E212", "f(...)");
    try expectErr("fn f(x: Int) -> Int {\n    return x\n}\nfn main() {\n    print(f(\"a\"))\n}\n", "E201", null);
    try expectErr("fn f(x: Int) -> Int {\n    return \"a\"\n}\nfn main() {\n}\n", "E201", null);
}

test "one mistake gives one error" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    // a misspelled name used three times: one E290
    const r1 = try run(a.allocator(), "fn main() {\n    let total = 1\n    print(totl)\n    print(totl + 1)\n    print(totl)\n}\n");
    try std.testing.expectEqual(@as(usize, 1), r1.diags.len);
    // assigning an undeclared name, then using it: one E161
    const r2 = try run(a.allocator(), "fn main() {\n    total = 5\n    print(total + 1)\n}\n");
    try std.testing.expectEqual(@as(usize, 1), r2.diags.len);
    try std.testing.expectEqualStrings("E161", r2.diags[0].code);
    // `const X = none`: only E104
    const r3 = try run(a.allocator(), "const X = none\nfn main() {\n}\n");
    try std.testing.expectEqual(@as(usize, 1), r3.diags.len);
    try std.testing.expectEqualStrings("E104", r3.diags[0].code);
}

test "every diagnostic is collected, not just the first" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try run(a.allocator(), "fn main() {\n    let a = 1 + 2.0\n    let b = true < 2\n    print(nope)\n}\n");
    try std.testing.expect(r.diags.len >= 3);
}

test "values are values: changes go through var" {
    try expectErr("fn main() {\n    let xs = [1]\n    xs.push(2)\n}\n", "E160", "var xs");
    try expectErr("fn main() {\n    let xs = [1]\n    xs[0] = 2\n}\n", "E160", "var xs");
    try expectErr("fn main() {\n    let m = {\"a\": 1}\n    m[\"b\"] = 2\n}\n", "E160", "var m");
    try expectErr("fn add(xs: List[Int]) {\n    xs.push(1)\n}\nfn main() {\n}\n", "E160", "var out = xs");
    try expectErr("fn main() {\n    var xs = [[1]]\n    for x in xs {\n        x.push(2)\n    }\n}\n", "E160", "xs[i]");
    const p = "struct C {\n    n: Int\n    fn bump(self) {\n        self.n += 1\n    }\n}\nfn main() {\n}\n";
    try expectErr(p, "E160", "fn bump(var self");
    const q = "struct C {\n    n: Int\n    fn bump(var self) {\n        self.n += 1\n    }\n}\n";
    try expectOk(q ++ "fn main() {\n    var c = C { n: 1 }\n    c.bump()\n    print(c.n)\n}\n");
    try expectErr(q ++ "fn main() {\n    let c = C { n: 1 }\n    c.bump()\n}\n", "E160", "var c");
    try expectErr(q ++ "fn make() -> C {\n    return C { n: 0 }\n}\nfn main() {\n    make().bump()\n}\n", "E166", null);
    // nested places
    try expectOk("struct P {\n    tags: List[Str]\n}\nfn main() {\n    var ps = [P { tags: [] }]\n    ps[0].tags.push(\"a\")\n    print(ps[0].tags.len())\n}\n");
    try expectErr("fn main() {\n    let xs = [1]\n    print(xs[-1])\n}\n", "E172", "xs.last()");
}

/// Exactly one diagnostic, with this code.
fn expectOnly(src: []const u8, code: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try run(a.allocator(), src);
    if (r.diags.len != 1 or !std.mem.eql(u8, r.diags[0].code, code)) {
        std.debug.print("wanted only {s} for:\n{s}\ngot:\n", .{ code, src });
        for (r.diags) |d| std.debug.print("  {s}: {s}\n", .{ d.code, d.message });
        return error.WrongDiagnostics;
    }
}

test "a struct and an enum with the same name: one E101, no crash" {
    // used to reach the wrong union arm in the second pass (a panic)
    try expectOnly("struct X {\n    a: Int\n}\nenum X {\n    b\n}\nfn main() {\n}\n", "E101");
    try expectOnly("enum X {\n    b\n}\nstruct X {\n    a: Int\n}\nfn main() {\n}\n", "E101");
    // the second of two same-named structs is skipped, not merged into the first
    try expectOnly("struct X {\n    a: Int\n    fn m(self) {\n    }\n}\nstruct X {\n    b: Int\n    fn m(self) {\n    }\n}\nfn main() {\n    let x = X { a: 1 }\n    x.m()\n}\n", "E101");
    try expectOnly("enum X {\n    b\n}\nenum X {\n    c(n: Int)\n}\nfn main() {\n    let x = X.b\n    match x {\n        b => print(1)\n    }\n}\n", "E101");
}

test "`x += fail(...)`: no crash" {
    // the compound-assignment check asserted the result had x's type; `fail` gives `never`
    try expectOk("fn f() -> Int! {\n    var t = 0\n    t += fail(\"no\")\n    return t\n}\nfn main()! {\n    print(f()?)\n}\n");
    try expectErr("fn main() {\n    var t = 0.0\n    t += fail(\"no\")\n}\n", "E252", null);
}

test "analyze keeps types when the program has an error" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const src =
        \\fn bad() -> Int {
        \\    return "x"
        \\}
        \\fn main() {
        \\    let n = 1.5 * 2.0
        \\    print(n)
        \\}
        \\
    ;
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parser.parse(arena, src, &diags);
    const an = try check.analyze(arena, src, prog, &diags);
    try std.testing.expectEqual(@as(usize, 1), an.diags.len);
    try std.testing.expectEqualStrings("E201", an.diags[0].code);
    try std.testing.expect(an.main != null);
    const main_fn = an.funcs[an.main.?].decl;
    try std.testing.expectEqualStrings("main", main_fn.name);
    const value = main_fn.body.stmts[0].kind.let.value;
    try std.testing.expectEqualStrings("Float", an.types.name(arena, value.ty));
    try std.testing.expectEqualStrings("Float", an.types.name(arena, value.kind.binary.lhs.ty));
    // the call `print(n)` resolved `n` to its local slot
    const arg = main_fn.body.stmts[1].kind.expr.kind.call.args[0];
    try std.testing.expectEqual(main_fn.body.stmts[0].kind.let.slot, arg.res.local);
    try std.testing.expectEqual(an.prog.decls.len, prog.decls.len);

    // `check` on the same source still says no
    var diags2: diag.List = .{ .gpa = arena };
    const prog2 = try parser.parse(arena, src, &diags2);
    try std.testing.expect((try check.check(arena, src, prog2, &diags2)) == null);
    try std.testing.expectEqual(@as(usize, 1), diags2.items.items.len);
}

test "analyze on a good program matches check" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const src = "const K = 2\nfn main() {\n    print(K)\n}\n";
    var diags: diag.List = .{ .gpa = arena };
    const an = try check.analyze(arena, src, try parser.parse(arena, src, &diags), &diags);
    try std.testing.expectEqual(@as(usize, 0), an.diags.len);
    try std.testing.expectEqual(@as(usize, 1), an.consts.len);
    try std.testing.expectEqualStrings("main", an.funcs[an.main.?].decl.name);
}

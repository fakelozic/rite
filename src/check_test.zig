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
    try expectErr("use os\nfn main() {\n}\n", "E105", "use fs");
    try expectErr("use csv\nfn main() {\n}\n", "E105", "later");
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

test "list and map literals: items must be handled values" {
    const bad = "fn bad() -> Int! {\n    fail(\"bad\")\n}\nfn u() {\n}\n";
    // an unhandled error inside a literal used to pass the checker and fail out of `main`
    try expectOnly(bad ++ "fn main() {\n    let xs = [bad()]\n    print(xs)\n}\n", "E142");
    try expectOnly(bad ++ "fn main() {\n    let m = {\"k\": bad()}\n    print(m)\n}\n", "E142");
    try expectOnly(bad ++ "fn main() {\n    let m = {bad(): \"v\"}\n    print(m)\n}\n", "E142");
    try expectOnly(bad ++ "fn main() {\n    let xs: List[Int] = [1, bad()]\n    print(xs)\n}\n", "E142");
    try expectOnly(bad ++ "fn main() {\n    let xs = [[bad()]]\n    print(xs)\n}\n", "E142");
    try expectOnly(bad ++ "fn main() {\n    print([bad()].len())\n}\n", "E142");
    try expectErr(bad ++ "fn main() {\n    let xs = [bad()]\n}\n", "E142", "?? default");
    // a call that returns nothing has no value to put in
    try expectOnly(bad ++ "fn main() {\n    let xs = [print(1)]\n}\n", "E141");
    try expectOnly(bad ++ "fn main() {\n    let xs = [1, u()]\n    print(xs)\n}\n", "E141");
    try expectOnly(bad ++ "fn main() {\n    let m = {\"k\": u()}\n}\n", "E141");
    try expectOnly(bad ++ "fn main() {\n    let m = {u(): 1}\n}\n", "E141");
    try expectOnly("fn f()! {\n}\nfn main() {\n    let xs = [f()]\n}\n", "E142");
    // handled ones are fine
    try expectOk(bad ++ "fn main()! {\n    let xs = [bad()?, bad() ?? 0]\n    let m = {\"k\": bad() ?? 1}\n    print(xs)\n    print(m)\n}\n");
}

test "arithmetic with `fail` still checks the other side" {
    const bad = "fn bad() -> Int! {\n    fail(\"bad\")\n}\n";
    try expectOnly(bad ++ "fn main()! {\n    print(bad() + fail(\"x\"))\n}\n", "E142");
    try expectOnly(bad ++ "fn main()! {\n    let x = fail(\"x\") * bad()\n}\n", "E142");
    try expectOk(bad ++ "fn main()! {\n    print(bad()? + fail(\"x\"))\n}\n");
}

test "recursive structs and enums can be compared" {
    // the equality check used to recurse forever (a checker segfault)
    const node = "struct Node {\n    v: Int\n    next: Node?\n}\n";
    try expectOk(node ++ "fn main() {\n    let a = Node { v: 1, next: none }\n    print(a == a)\n    print(a != a)\n    print([a].contains(a))\n}\n");
    const tree = "enum Tree {\n    leaf\n    node(l: Tree, r: Tree)\n}\n";
    try expectOk(tree ++ "fn main() {\n    let t = Tree.node(Tree.leaf, Tree.leaf)\n    print(t == Tree.leaf)\n    print([t].contains(t))\n}\n");
    try expectOk("struct Node {\n    children: List[Node]\n}\nfn main() {\n    let n = Node { children: [] }\n    print(n == n)\n}\n");
    try expectOk("struct A {\n    b: B?\n}\nstruct B {\n    a: A?\n    m: Map[Str, A]\n}\nfn main() {\n    let x = A { b: none }\n    print(x == x)\n}\n");
}

test "built-in names can't be declared again" {
    try expectOnly("fn print(x: Int) {\n}\nfn main() {\n    print(1)\n}\n", "E101");
    try expectErr("fn print(x: Int) {\n}\nfn main() {\n}\n", "E101", "pick another name; `print` is built in");
    try expectOnly("fn fail(x: Str) {\n}\nfn main() {\n}\n", "E101");
    try expectOnly("fn Int(x: Float) -> Int {\n    return 1\n}\nfn main() {\n    print(Int(2.0))\n}\n", "E101");
    try expectOnly("struct Str {\n    x: Int\n}\nfn main() {\n    let s = Str { x: 1 }\n    print(s.x)\n}\n", "E101");
    try expectOnly("struct Float {\n    x: Int\n}\nfn main() {\n}\n", "E101");
    try expectOnly("enum Bool {\n    yes\n}\nfn main() {\n    print(Bool.yes)\n}\n", "E101");
    try expectOnly("enum List {\n    a\n}\nfn main() {\n}\n", "E101");
    try expectOnly("struct Map {\n    x: Int\n}\nfn main() {\n}\n", "E101");
    try expectErr("struct Map {\n    x: Int\n}\nfn main() {\n}\n", "E101", "`Map` is built in");
    // names that only look similar are fine
    try expectOk("fn print_all(xs: List[Int]) {\n    print(xs)\n}\nstruct Strs {\n    x: Int\n}\nfn main() {\n    print_all([1])\n}\n");
}

test "`none == none` is refused with the right reason" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const r = try run(a.allocator(), "fn main() {\n    print(none == none)\n}\n");
    try std.testing.expectEqual(@as(usize, 1), r.diags.len);
    try std.testing.expectEqualStrings("E221", r.diags[0].code);
    try std.testing.expect(std.mem.indexOf(u8, r.diags[0].message, "always true") != null);
    const r2 = try run(a.allocator(), "fn main() {\n    print(none != none)\n}\n");
    try std.testing.expect(std.mem.indexOf(u8, r2.diags[0].message, "always false") != null);
    // a non-optional with `none` keeps its message
    const r3 = try run(a.allocator(), "fn main() {\n    print(1 == none)\n}\n");
    try std.testing.expect(std.mem.indexOf(u8, r3.diags[0].message, "is always false") != null);
}

test "literal forms that used to be refused" {
    // a struct literal inside a list or map literal in an `if`/`for` header
    try expectOk("struct C {\n    n: Int\n}\nfn main() {\n    for x in [C { n: 1 }] {\n        print(x.n)\n    }\n    for (k, v) in {\"a\": C { n: 2 }} {\n        print(v.n)\n    }\n    if [C { n: 1 }].len() == 1 {\n        print(1)\n    }\n}\n");
    // `_` in either place of a map loop
    try expectOk("fn main() {\n    let m = {\"a\": 1}\n    for (_, v) in m {\n        print(v)\n    }\n    for (k, _) in m {\n        print(k)\n    }\n}\n");
    // i64's minimum, as a value and as a pattern
    try expectOk("fn main() {\n    let n = -9223372036854775808\n    match n {\n        -9223372036854775808 => print(n)\n        _ => print(0)\n    }\n}\n");
    try expectErr("fn main() {\n    print(--9223372036854775808)\n}\n", "E025", null);
    try expectErr("fn main() {\n    print(-9223372036854775809)\n}\n", "E025", null);
}

/// parseRecover + analyze; returns the diagnostics.
fn analyzeRecovered(arena: std.mem.Allocator, src: []const u8) !check.Analysis {
    var diags: diag.List = .{ .gpa = arena };
    const prog = try parser.parseRecover(arena, src, &diags);
    return check.analyze(arena, src, prog, &diags);
}

test "analyze on a recovered program: broken declarations cause no further errors" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const src =
        \\fn half(n: Int) -> Int {
        \\    return n /
        \\}
        \\fn gone(
        \\struct P {
        \\    x Int
        \\}
        \\enum Shape {
        \\    circle(r Float)
        \\}
        \\const K = (1 +
        \\fn use_them(p: P, s: Shape) -> Int {
        \\    let q = P { x: 1 }
        \\    let c = Shape.circle(1.0)
        \\    match s {
        \\        circle(r) => print(r)
        \\        _ => print(0)
        \\    }
        \\    gone(1, 2)
        \\    print(q.x + p.x + K)
        \\    return half(4) + gone()
        \\}
        \\fn main() {
        \\    let h = half(2)
        \\    print(h)
        \\    let w = half("no")
        \\}
        \\
    ;
    const an = try analyzeRecovered(arena, src);
    const t = std.testing;
    // the syntax error, then only the real mistake in a declaration that parsed
    try t.expectEqual(@as(usize, 2), an.diags.len);
    try t.expectEqualStrings("E001", an.diags[0].code);
    try t.expectEqualStrings("E201", an.diags[1].code);
    // `half` kept its signature, so `h` is an Int
    const main_fn = an.funcs[an.main.?].decl;
    try t.expectEqualStrings("Int", an.types.name(arena, main_fn.body.stmts[0].kind.let.value.ty));
}

test "analyze on a recovered program: a lexer error, then the rest still checks" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const an = try analyzeRecovered(arena, "fn f() -> Int {\n    let s = \"open\n    return 1\n}\nfn main() {\n    print(f())\n    print(nope)\n}\n");
    try std.testing.expectEqual(@as(usize, 2), an.diags.len);
    try std.testing.expectEqualStrings("E000", an.diags[0].code);
    try std.testing.expectEqualStrings("E290", an.diags[1].code);
}

test "the deepest nesting the parser allows still checks without running out of stack" {
    const gpa = std.testing.allocator;
    const Shape = struct { pre: []const u8, open: []const u8, mid: []const u8, close: []const u8, post: []const u8 };
    const shapes = [_]Shape{
        .{ .pre = "fn main() {\n    let x = ", .open = "(", .mid = "1", .close = ")", .post = "\n    print(x)\n}\n" },
        .{ .pre = "fn main() {\n    let x = ", .open = "[", .mid = "1", .close = "]", .post = "\n    print(x)\n}\n" },
        .{ .pre = "fn main() {\n", .open = "if true {\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n    let x = 1\n", .open = "for x > 0 {\n", .mid = "print(1)\n", .close = "}\n", .post = "}\n" },
        .{ .pre = "fn main() {\n    print(", .open = "not ", .mid = "true", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    let x = 1\n    print(", .open = "-", .mid = "x", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    print(1", .open = " + 1", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    let a: Int? = 1\n    print(a", .open = " ?? a", .mid = "", .close = "", .post = " ?? 0)\n}\n" },
        .{ .pre = "fn main() {\n    let s = \"a\"\n    print(s", .open = ".trim()", .mid = "", .close = "", .post = ")\n}\n" },
        .{ .pre = "fn main() {\n    let x = 3\n    if x == 0 {\n    }", .open = " else if x == 1 {\n    }", .mid = "", .close = "", .post = "\n}\n" },
        .{ .pre = "fn f(x: ", .open = "List[", .mid = "Int", .close = "]", .post = ") {\n}\nfn main() {\n}\n" },
        .{ .pre = "fn main() {\n    let x = ", .open = "{1: ", .mid = "1", .close = "}", .post = "\n    print(x)\n}\n" },
    };
    for (shapes) |sh| {
        var deepest: ?[]u8 = null;
        defer if (deepest) |d| gpa.free(d);
        var n: usize = 1;
        while (n < 2 * parser.max_nesting) : (n += 1) {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(gpa);
            try buf.appendSlice(gpa, sh.pre);
            for (0..n) |_| try buf.appendSlice(gpa, sh.open);
            try buf.appendSlice(gpa, sh.mid);
            for (0..n) |_| try buf.appendSlice(gpa, sh.close);
            try buf.appendSlice(gpa, sh.post);
            var ar = std.heap.ArenaAllocator.init(gpa);
            defer ar.deinit();
            var diags: diag.List = .{ .gpa = ar.allocator() };
            if (parser.parse(ar.allocator(), buf.items, &diags)) |_| {
                if (deepest) |d| gpa.free(d);
                deepest = try buf.toOwnedSlice(gpa);
            } else |_| {
                buf.deinit(gpa);
                try std.testing.expectEqualStrings("E033", diags.items.items[0].code);
                break;
            }
        } else return error.NestingLimitNeverHit;
        // check it
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const r = try run(ar.allocator(), deepest.?);
        if (r.diags.len > 0) {
            std.debug.print("{s}: {s}\n", .{ r.diags[0].code, r.diags[0].message });
            return error.UnexpectedDiagnostics;
        }
    }
}

test "unknown types and variants with no close name still get a fix" {
    // these had no fix when no declared name was close (found by the prefix test)
    try expectErr("struct Point {\n    x: Int\n}\nfn f() -> Qqqqq {\n}\nfn main() {\n}\n", "E110", "`Point`, or declare it");
    try expectErr("fn main() {\n    let q = Qqqqq { x: 1 }\n}\n", "E240", "declare it with `struct`");
    const shape = "enum Shape {\n    circle(r: Float)\n    empty\n}\n";
    try expectErr(shape ++ "fn main() {\n    let s = Shape.zzzzzz\n}\n", "E182", "its variants are: `circle`, `empty`");
    try expectErr(shape ++ "fn main() {\n    let s = Shape.zzzzzz(1.0)\n}\n", "E182", "its variants are");
    try expectErr(shape ++ "fn main() {\n    match Shape.empty {\n        zzzzzz => print(1)\n        _ => print(2)\n    }\n}\n", "E182", "its variants are");
}

// ---------- programs of several files (`loader` + `checkGraph`) ----------

const loader = @import("loader.zig");
const interp = @import("interp.zig");

/// Load `files` (path, text; the first is the entry) from memory and check them together.
fn loadAll(arena: std.mem.Allocator, files: []const [2][]const u8, diags: *diag.List) !loader.Graph {
    var mem: loader.Memory = .{};
    for (files) |f| try mem.put(arena, f[0], f[1]);
    return loader.load(arena, mem.provider(), files[0][0], diags, .{});
}

test "modules: one file reached by three paths loads once; its constants are computed once" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var diags: diag.List = .{ .gpa = arena };
    const g = try loadAll(arena, &.{
        .{
            "app/main.rite",
            \\use "./left.rite"
            \\use "./sub/right.rite"
            \\use "./shared/../shared/point.rite"
            \\fn main() {
            \\    print(right.show(left.make()))
            \\    print(point.SCALE)
            \\}
            \\
        },
        .{ "app/left.rite", "use \"./shared/point.rite\"\npub fn make() -> point.Point {\n    return point.Point { x: point.SCALE }\n}\n" },
        .{ "app/sub/right.rite", "use \"../shared/point.rite\" as p\npub fn show(q: p.Point) -> Str {\n    return \"{q.x}\"\n}\n" },
        .{ "app/shared/point.rite", "pub const SCALE = 5 * 2\npub struct Point {\n    x: Int\n}\n" },
    }, &diags);
    const t = std.testing;
    try t.expectEqual(@as(usize, 4), g.files.len);
    // each file after the files it uses; the entry last
    try t.expectEqualStrings("app/shared/point.rite", g.files[g.order[0]].path);
    try t.expectEqual(@as(u32, 0), g.order[g.order.len - 1]);
    const prog = (try check.checkGraph(arena, &g, &diags)) orelse {
        for (diags.items.items) |d| std.debug.print("{s}: {s}\n", .{ d.code, d.message });
        return error.CheckFailed;
    };
    try t.expectEqual(@as(usize, 1), prog.consts.len);
    var user_structs: usize = 0; // the built-in `fs.Info` is in the table too
    for (prog.types.structs.items) |st| if (st.file != @import("types.zig").builtin_file) {
        user_structs += 1;
    };
    try t.expectEqual(@as(usize, 1), user_structs);
    var out: std.Io.Writer.Allocating = .init(arena);
    var it: interp.Interp = .{ .a = arena, .heap = arena, .tmp = arena, .prog = &prog, .out = &out.writer };
    try it.run();
    try t.expectEqualStrings("10\n10\n", out.written());
}

test "modules: diagnostics carry their file; a check error in a used file stops the program" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var diags: diag.List = .{ .gpa = arena };
    const g = try loadAll(arena, &.{
        .{ "main.rite", "use \"./lib/calc.rite\"\nfn main() {\n    print(calc.half(4))\n    print(calc.secret())\n}\n" },
        .{ "lib/calc.rite", "pub fn half(n: Int) -> Int {\n    return \"half\"\n}\nfn secret() -> Int {\n    return 1\n}\n" },
    }, &diags);
    try std.testing.expect((try check.checkGraph(arena, &g, &diags)) == null);
    const ds = diags.items.items;
    try std.testing.expectEqual(@as(usize, 2), ds.len);
    try std.testing.expectEqualStrings("E201", ds[0].code);
    try std.testing.expectEqualStrings("lib/calc.rite", g.files[ds[0].file].path);
    try std.testing.expectEqualStrings("E304", ds[1].code);
    try std.testing.expectEqualStrings("main.rite", g.files[ds[1].file].path);
    try std.testing.expect(std.mem.indexOf(u8, ds[1].hint.?, "lib/calc.rite on line 4") != null);
}

test "modules: one text on its own: check says the use isn't loaded, analyze stays quiet" {
    const src = "use \"./util.rite\"\nfn main() {\n    print(util.f(1))\n}\n";
    try expectErr(src, "E301", "rite check FILE");
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var diags: diag.List = .{ .gpa = a.allocator() };
    const prog = try parser.parseRecover(a.allocator(), src, &diags);
    const an = try check.analyze(a.allocator(), src, prog, &diags);
    try std.testing.expectEqual(@as(usize, 0), an.diags.len);
}

test "modules: names of used files" {
    const lib = "pub struct P {\n    x: Int\n}\npub enum E {\n    a\n    b(n: Int)\n}\npub const K = 3\npub fn f(n: Int) -> Int {\n    return n\n}\n";
    const T = struct {
        /// exactly one diagnostic, `code`, whose fix (or message) contains `fix`; or none
        fn one(main_src: []const u8, code: ?[]const u8, fix: ?[]const u8) !void {
            var a = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer a.deinit();
            const arena = a.allocator();
            var diags: diag.List = .{ .gpa = arena };
            const g = try loadAll(arena, &.{ .{ "main.rite", main_src }, .{ "lib.rite", lib } }, &diags);
            _ = try check.checkGraph(arena, &g, &diags);
            const ds = diags.items.items;
            for (ds) |d| if (d.hint == null) return error.DiagnosticWithoutFix;
            if (code == null) {
                if (ds.len == 0) return;
            } else if (ds.len == 1 and std.mem.eql(u8, ds[0].code, code.?) and
                (fix == null or std.mem.indexOf(u8, ds[0].hint.?, fix.?) != null or std.mem.indexOf(u8, ds[0].message, fix.?) != null)) return;
            std.debug.print("wanted {s} ({s}) for:\n{s}\ngot:\n", .{ code orelse "nothing", fix orelse "-", main_src });
            for (ds) |d| std.debug.print("  {s}: {s} (fix: {s})\n", .{ d.code, d.message, d.hint orelse "-" });
            return error.WrongDiagnostics;
        }
    };
    const pre = "use \"./lib.rite\"\nfn main() {\n";
    try T.one(pre ++ "    let p: lib.P = lib.P { x: lib.K }\n    let e = lib.E.b(lib.f(p.x))\n    match e {\n        a => print(0)\n        b(n) => print(n)\n    }\n    print(lib.E.a)\n}\n", null, null);
    try T.one(pre ++ "    print(lib.g(1))\n}\n", "E290", "did you mean `lib.f`?");
    try T.one(pre ++ "    let x: lib.Pp = lib.P { x: 1 }\n}\n", "E290", "did you mean `lib.P`?");
    try T.one(pre ++ "    print(lib.E.zzzz)\n}\n", "E182", "its variants are");
    try T.one(pre ++ "    print(lib.f)\n}\n", "E212", "call it: `lib.f(...)`");
    try T.one(pre ++ "    print(lib.P)\n}\n", "E212", null);
    try T.one(pre ++ "    print(lib.K(1))\n}\n", "E279", "use it without `()`");
    try T.one(pre ++ "    print(lib.P(1))\n}\n", "E273", "lib.P {");
    try T.one(pre ++ "    print(lib)\n}\n", "E212", "lib.name");
    try T.one(pre ++ "    let lib = 1\n}\n", "E120", null);
    try T.one(pre ++ "    lib.K = 4\n}\n", "E160", null);
    try T.one(pre ++ "    let x: lib.f = 1\n}\n", "E110", "is a function");
    try T.one(pre ++ "    let x: lb.P = lib.P { x: 1 }\n    print(x)\n}\n", "E110", "did you mean `lib`?");
    try T.one(pre ++ "    let x: Int = lib.P { x: 1 }\n}\n", "E201", "`lib.P`");
    try T.one("use \"./lib.rite\"\nfn lib() {\n}\nfn main() {\n}\n", "E101", null);
    try T.one("use \"./lib.rite\"\nuse \"./lib.rite\"\nfn main() {\n}\n", "E101", "as lib2");
    try T.one("use \"./lib.rite\" as Lib\nfn main() {\n    print(Lib.K)\n}\n", "E303", "as lib");
    try T.one("use \"./lib.rite\" as match\nfn main() {\n}\n", "E002", null);
    try T.one("pub use \"./lib.rite\"\nfn main() {\n}\n", "E034", null);
    try T.one("use \"./lib.rite\"\nuse \"./main.rite\" as me\nfn main() {\n}\n", "E302", "main.rite -> main.rite");
    try T.one("use \"./lib.rite\"\nconst K2 = lib.K * 2\nfn main() {\n    print(K2)\n}\n", null, null);
}

test "built-in modules: use, calls, types, error kinds" {
    // calls are typed from the table; results that can fail must be handled
    try expectOk("use fs\nfn main()! {\n    let s: Str = fs.read(\"/proc/self/status\")?\n    let b: Bool = fs.exists(s)?\n    let xs: List[fs.Info] = fs.list(\".\")?\n    print(\"{b} {xs.len()}\")\n}\n");
    try expectErr("use fs\nfn main() {\n    let s = fs.read(\"x\")\n}\n", "E142", null);
    try expectErr("fn main() {\n    print(fs.exists(\"x\"))\n}\n", "E290", "use fs");
    try expectErr("fn main() {\n    let i: fs.Info? = none\n}\n", "E110", "use fs");
    try expectErr("use fs\nfn main() {\n    print(fs.exist(\"x\"))\n}\n", "E290", "fs.exists");
    try expectErr("use fs\nfn main() {\n    print(fs.listdir(\".\"))\n}\n", "E290", "fs.list");
    try expectErr("use fs\nfn main()! {\n    fs.rmtree(\"x\")?\n}\n", "E290", "fs.remove_tree");
    // octal literals for modes; a bad digit is "not a valid number", not "doesn't fit"
    try expectOk("fn main() {\n    print(0o755 + 0o1_0)\n}\n");
    try expectErr("fn main() {\n    print(0o8)\n}\n", "E025", "octal digits are 0 to 7");
    try expectErr("fn main() {\n    print(0x)\n}\n", "E025", "0o755");
    // a pattern's type in front: three parts at most
    try expectErr("enum E {\n    a\n}\nfn main() {\n    match E.a {\n        x.y.E.a => print(1)\n    }\n}\n", "E021", "`a =>`");
    try expectErr("use fs\nfn main() {\n    print(fs.exists(1))\n}\n", "E201", null);
    try expectErr("use fs\nfn main() {\n    print(fs.exists())\n}\n", "E270", "fs.exists(path: Str) -> Bool");
    try expectErr("use fs\nfn main() {\n    let f = fs.read\n}\n", "E212", null);
    try expectErr("use fs\nuse fs\nfn main() {\n}\n", "E101", null);
    try expectErr("use fs\nfn main() {\n    let fs = 1\n}\n", "E120", null);
    try expectErr("use fs\nfn main() {\n    let x: fs.read = 1\n}\n", "E110", null);
    // module types are real types: named, matched, compared
    try expectOk("use fs\nfn kind_name(k: fs.Kind) -> Str {\n    match k {\n        file => return \"file\"\n        dir => return \"dir\"\n        link => return \"link\"\n        other => return \"other\"\n    }\n}\nfn main()! {\n    let i = fs.info(\".\")?\n    print(kind_name(i.kind))\n    print(i.kind == fs.Kind.dir)\n}\n");
    // error kinds
    try expectOk("fn f()! {\n    fail(\"x\")\n}\nfn main() {\n    match f() {\n        ok(_) => print(\"ok\")\n        err(e) => {\n            let k: ErrorKind = e.kind\n            print(k == ErrorKind.other)\n        }\n    }\n}\n");
    try expectErr("fn f()! {\n    fail(\"x\")\n}\nfn main() {\n    match f() {\n        ok(_) => print(\"ok\")\n        err(e) => print(e.kidn)\n    }\n}\n", "E245", "kind");
    try expectErr("enum ErrorKind {\n    a\n}\nfn main() {\n}\n", "E101", null);
    // eprint, exit
    try expectOk("fn main() {\n    eprint(\"warn\")\n    exit(3)\n}\n");
    try expectOk("fn pick(n: Int) -> Int {\n    if n > 0 {\n        return n\n    }\n    exit(1)\n}\nfn main() {\n    print(pick(2))\n}\n");
    try expectErr("fn main() {\n    exit(\"1\")\n}\n", "E201", null);
    try expectErr("fn main() {\n    exit(1)\n    print(2)\n}\n", "E131", null);
    try expectErr("fn main() {\n    eprint(1, 2)\n}\n", "E270", null);
    try expectErr("fn main(args: List[Str]) {\n}\n", "E106", "env.args()");
}

test "a match on ErrorKind needs a `_` arm, even when it lists every kind" {
    // the library adds kinds as it grows; a program that lists today's must still compile then
    const every = "fn f()! {\n    fail(\"x\")\n}\nfn main() {\n    match f() {\n        ok(_) => print(0)\n        err(e) => match e.kind {\n            not_found => print(1)\n            permission => print(1)\n            exists => print(1)\n            not_empty => print(1)\n            not_dir => print(1)\n            is_dir => print(1)\n            loop => print(1)\n            busy => print(1)\n            no_space => print(1)\n            invalid => print(1)\n            failed => print(1)\n            timeout => print(1)\n            io => print(1)\n            other => print(1)\n            limit => print(1)\n        }\n    }\n}\n";
    try expectErr(every, "E184", "rite adds kinds");
    const some = "fn f()! {\n    fail(\"x\")\n}\nfn main() {\n    match f() {\n        ok(_) => print(0)\n        err(e) => match e.kind {\n            not_found => print(1)\n            _ => print(2)\n        }\n    }\n}\n";
    try expectOk(some);
}

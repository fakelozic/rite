//! Tests for the editor index: definition, hover and outline on fixed programs, checked from
//! memory with editor recovery, as the language server will run them.

const std = @import("std");
const diag = @import("../diag.zig");
const loader = @import("../loader.zig");
const check = @import("../check.zig");
const index = @import("index.zig");

const main_src =
    \\use "./geo.rite"
    \\use fs
    \\
    \\const LIMIT = 10
    \\
    \\struct Point {
    \\    x: Int
    \\    y: Int
    \\    fn sum(self) -> Int {
    \\        return self.x + self.y
    \\    }
    \\}
    \\
    \\enum Shape {
    \\    circle(r: Float)
    \\    empty
    \\}
    \\
    \\fn area(s: Shape) -> Float {
    \\    match s {
    \\        circle(r) => return r * r
    \\        empty => return 0.0
    \\    }
    \\}
    \\
    \\fn main()! {
    \\    let p = Point { x: 1, y: 2 }
    \\    var total = p.sum() + LIMIT
    \\    var names: List[Str] = ["a"]
    \\    names.push("b")
    \\    for v in [1, 2] {
    \\        total += v
    \\    }
    \\    let t = fs.read("x.txt")?
    \\    let g: geo.Box = geo.Box { w: 2 }
    \\    print("{total} {area(Shape.circle(1.0))} {geo.double(g.w)} {t}")
    \\}
;

const geo_src =
    \\pub struct Box {
    \\    w: Int
    \\}
    \\
    \\pub fn double(n: Int) -> Int {
    \\    return n * 2
    \\}
;

const Fixture = struct {
    g: loader.Graph,
    an: check.GraphAnalysis,

    fn w(f: *Fixture) index.find.World {
        return .{ .g = &f.g, .an = &f.an };
    }
};

fn load(arena: std.mem.Allocator) !Fixture {
    var mem: loader.Memory = .{};
    try mem.put(arena, "app/main.rite", main_src);
    try mem.put(arena, "app/geo.rite", geo_src);
    var diags: diag.List = .{ .gpa = arena };
    const g = try loader.load(arena, mem.provider(), "app/main.rite", &diags, .{ .recover = true });
    const an = try check.analyzeGraph(arena, &g, &diags);
    for (an.diags) |d| std.debug.print("unexpected diagnostic {s}: {s}\n", .{ d.code, d.message });
    try std.testing.expectEqual(@as(usize, 0), an.diags.len);
    return .{ .g = g, .an = an };
}

/// The offset of the `nth` (0-based) `needle` in `src`, plus `delta`.
fn at(src: []const u8, needle: []const u8, nth: usize, delta: u32) u32 {
    var from: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const p = std.mem.findPos(u8, src, from, needle) orelse @panic("needle not found");
        if (i == nth) return @as(u32, @intCast(p)) + delta;
        from = p + 1;
    }
}

fn expectDef(f: *Fixture, src: []const u8, use: []const u8, nth: usize, want_file: u32, decl: []const u8, decl_nth: usize) !void {
    const loc = index.definition(f.w(), 0, at(src, use, nth, 1)) orelse {
        std.debug.print("no definition for `{s}` #{d}\n", .{ use, nth });
        return error.TestUnexpectedResult;
    };
    const target_src = f.g.files[want_file].src;
    try std.testing.expectEqual(want_file, loc.file);
    try std.testing.expectEqual(at(target_src, decl, decl_nth, 0), loc.span.start);
}

fn expectHover(arena: std.mem.Allocator, f: *Fixture, use: []const u8, nth: usize, want: []const u8) !void {
    const h = try index.hover(arena, f.w(), 0, at(main_src, use, nth, 1)) orelse {
        std.debug.print("no hover for `{s}` #{d}\n", .{ use, nth });
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(want, h.code);
}

test "definition: locals, params, bindings, functions, methods, types, fields, variants, modules" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var f = try load(a.allocator());
    try expectDef(&f, main_src, "total", 1, 0, "total", 0); // a use of a `var`
    try expectDef(&f, main_src, "total", 2, 0, "total", 0); // `total += v`
    try expectDef(&f, main_src, "v\n", 0, 0, "v in", 0); // loop variable
    try expectDef(&f, main_src, "r * r", 0, 0, "r) =>", 0); // match binding
    try expectDef(&f, main_src, "s {", 0, 0, "s: Shape", 0); // parameter
    try expectDef(&f, main_src, "self.x", 0, 0, "sum", 0); // `self` is declared at the method
    try expectDef(&f, main_src, "LIMIT\n", 0, 0, "LIMIT", 0);
    try expectDef(&f, main_src, "sum()", 0, 0, "sum", 0); // method call
    try expectDef(&f, main_src, "area(Shape", 0, 0, "area", 0);
    try expectDef(&f, main_src, "Point {", 1, 0, "Point", 0); // struct literal
    try expectDef(&f, main_src, "x: 1", 0, 0, "x: Int", 0); // field in a literal
    try expectDef(&f, main_src, "x + self", 0, 0, "x: Int", 0); // field read
    try expectDef(&f, main_src, "Shape)", 0, 0, "Shape", 0); // type in a signature
    try expectDef(&f, main_src, "Shape.circle", 0, 0, "Shape", 0); // enum name in a value
    try expectDef(&f, main_src, "circle(1", 0, 0, "circle", 0); // variant
    try expectDef(&f, main_src, "circle(r) =>", 0, 0, "circle", 0); // variant in a pattern
    try expectDef(&f, main_src, "double(g", 0, 1, "double", 0); // function in another file
    try expectDef(&f, main_src, "Box =", 0, 1, "Box", 0); // qualified type
    try expectDef(&f, main_src, "Box {", 0, 1, "Box", 0); // qualified struct literal
    try expectDef(&f, main_src, "w: 2", 0, 1, "w: Int", 0); // its field
    try expectDef(&f, main_src, "geo.double", 0, 1, "pub struct", 0); // a module: the file's start
    // built-in names have no source
    try std.testing.expect(index.definition(f.w(), 0, at(main_src, "read(", 0, 1)) == null);
    try std.testing.expect(index.definition(f.w(), 0, at(main_src, "push(", 0, 1)) == null);
    // nothing under the cursor
    try std.testing.expect(index.definition(f.w(), 0, at(main_src, "0.0", 0, 1)) == null);
}

test "hover: what each name is, written as rite" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var f = try load(arena);
    try expectHover(arena, &f, "total", 1, "var total: Int");
    try expectHover(arena, &f, "names", 0, "var names: List[Str]");
    try expectHover(arena, &f, "v\n", 0, "(loop variable) v: Int");
    try expectHover(arena, &f, "r * r", 0, "(binding) r: Float");
    try expectHover(arena, &f, "s {", 0, "(parameter) s: Shape");
    try expectHover(arena, &f, "self.x", 0, "self: Point");
    try expectHover(arena, &f, "LIMIT\n", 0, "const LIMIT: Int");
    try expectHover(arena, &f, "sum()", 0, "fn Point.sum(self) -> Int");
    try expectHover(arena, &f, "main", 0, "fn main()!");
    try expectHover(arena, &f, "area(Shape", 0, "fn area(s: Shape) -> Float");
    try expectHover(arena, &f, "Point {", 1, "struct Point {\n    x: Int\n    y: Int\n}");
    try expectHover(arena, &f, "Shape {", 0, "enum Shape {\n    circle(r: Float)\n    empty\n}");
    try expectHover(arena, &f, "x: 1", 0, "Point.x: Int");
    try expectHover(arena, &f, "circle(1", 0, "Shape.circle(r: Float)");
    try expectHover(arena, &f, "push(", 0, "List[Str].push(Str)");
    try expectHover(arena, &f, "read(", 0, "fs.read(path: Str) -> Str!");
    try expectHover(arena, &f, "fs\n", 0, "use fs");
    try expectHover(arena, &f, "double(g", 0, "pub fn double(n: Int) -> Int");
    try expectHover(arena, &f, "geo.double", 0, "use \"app/geo.rite\" as geo");
}

test "outline: declarations with their members, ranges and details" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const f = try load(arena);
    const syms = try index.symbols(arena, main_src, f.g.files[0].prog.?);
    const want = [_][]const u8{ "LIMIT", "Point", "Shape", "area", "main" };
    try std.testing.expectEqual(want.len, syms.len);
    for (want, syms) |n, s| try std.testing.expectEqualStrings(n, s.name);
    try std.testing.expectEqual(index.SymbolKind.struct_, syms[1].kind);
    try std.testing.expectEqual(@as(usize, 3), syms[1].children.len);
    try std.testing.expectEqualStrings("Int", syms[1].children[0].detail);
    try std.testing.expectEqual(index.SymbolKind.method, syms[1].children[2].kind);
    try std.testing.expectEqualStrings("(self) -> Int", syms[1].children[2].detail);
    try std.testing.expectEqualStrings("(r: Float)", syms[2].children[0].detail);
    try std.testing.expectEqualStrings("(s: Shape) -> Float", syms[3].detail);
    try std.testing.expectEqualStrings("()!", syms[4].detail);
    // ranges hold their names
    for (syms) |s| try std.testing.expect(s.range.start <= s.selection.start and s.selection.end <= s.range.end);
}

const dup_src =
    \\struct P {
    \\    x: Int
    \\}
    \\
    \\struct P {
    \\    a: Int
    \\    b: Int
    \\    c: Int
    \\}
    \\
    \\enum E {
    \\    one
    \\}
    \\
    \\enum E {
    \\    uno
    \\    dos
    \\    tres
    \\}
    \\
    \\fn main() {
    \\    let p = P { x: 1 }
    \\    print("{p.x}")
    \\}
;

test "a type declared twice: the second one's fields and variants mean nothing (no crash, no jump to the first)" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var mem: loader.Memory = .{};
    try mem.put(arena, "dup.rite", dup_src);
    var diags: diag.List = .{ .gpa = arena };
    const g = try loader.load(arena, mem.provider(), "dup.rite", &diags, .{ .recover = true });
    var f: Fixture = .{ .g = g, .an = try check.analyzeGraph(arena, &g, &diags) };
    try std.testing.expect(f.an.diags.len >= 2); // E101 twice
    for ([_][]const u8{ "a: Int", "b: Int", "c: Int", "uno", "dos", "tres", "P {\n    a", "E {\n    uno" }) |name| {
        const off = at(dup_src, name, 0, 0);
        try std.testing.expect(index.definition(f.w(), 0, off) == null);
        try std.testing.expect((try index.hover(arena, f.w(), 0, off)) == null);
    }
    // the first declaration still answers
    try std.testing.expectEqualStrings("P.x: Int", (try index.hover(arena, f.w(), 0, at(dup_src, "x: Int", 0, 0))).?.code);
    try std.testing.expectEqualStrings("E.one", (try index.hover(arena, f.w(), 0, at(dup_src, "one", 0, 0))).?.code);
    try std.testing.expectEqual(at(dup_src, "x: Int", 0, 0), index.definition(f.w(), 0, at(dup_src, "x: 1", 0, 0)).?.span.start);
}

const typo_src =
    \\enum Shape {
    \\    circle(r: Float)
    \\    rect(w: Float, h: Float)
    \\}
    \\
    \\fn area(s: Shape) -> Float {
    \\    match s {
    \\        squar(x) => return x
    \\        rect(w, h) => return w * h
    \\    }
    \\}
    \\
    \\fn main() {
    \\    print("{area(Shape.circle(1.0))}")
    \\}
;

test "a misspelled variant in a match arm means nothing (not the enum's first variant)" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var mem: loader.Memory = .{};
    try mem.put(arena, "typo.rite", typo_src);
    var diags: diag.List = .{ .gpa = arena };
    const g = try loader.load(arena, mem.provider(), "typo.rite", &diags, .{ .recover = true });
    var f: Fixture = .{ .g = g, .an = try check.analyzeGraph(arena, &g, &diags) };
    try std.testing.expect(f.an.diags.len >= 1); // E182
    const off = at(typo_src, "squar", 0, 1);
    try std.testing.expect(index.definition(f.w(), 0, off) == null);
    try std.testing.expect((try index.hover(arena, f.w(), 0, off)) == null);
    // the arm after it still resolves
    try std.testing.expectEqualStrings("Shape.rect(w: Float, h: Float)", (try index.hover(arena, f.w(), 0, at(typo_src, "rect(w, h)", 0, 1))).?.code);
}

//! Tests for completion v0: which names are offered where, and with what type.

const std = @import("std");
const diag = @import("../diag.zig");
const loader = @import("../loader.zig");
const check = @import("../check.zig");
const index = @import("index.zig");
const complete = @import("complete.zig");

const src =
    \\use "./geo.rite"
    \\use fs
    \\
    \\const LIMIT = 10
    \\
    \\struct Point {
    \\    x: Int
    \\    fn twice(self, k: Int) -> Int {
    \\        return self.x * k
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
    \\        circle(radius) => return radius * radius
    \\        empty => return 0.0
    \\    }
    \\}
    \\
    \\fn main()! {
    \\    let first = 1
    \\    var names: List[Str] = ["a"]
    \\    for i in 0..3 {
    \\        let inner = i
    \\        print("{inner}")
    \\    }
    \\    for n in names {
    \\        print(n)
    \\    }
    \\    names.sort_by_key(|item: Str| item.len())
    \\    let keys = "k"
    \\    print("{first} {keys}")
    \\    # a comment
    \\}
;

const geo_src =
    \\pub fn double(n: Int) -> Int {
    \\    return n * 2
    \\}
;

const Fx = struct { g: loader.Graph, an: check.GraphAnalysis };

fn load(a: std.mem.Allocator) !*Fx {
    var mem: loader.Memory = .{};
    try mem.put(a, "app/main.rite", src);
    try mem.put(a, "app/geo.rite", geo_src);
    var diags: diag.List = .{ .gpa = a };
    const fx = try a.create(Fx);
    fx.g = try loader.load(a, mem.provider(), "app/main.rite", &diags, .{ .recover = true });
    fx.an = try check.analyzeGraph(a, &fx.g, &diags);
    for (fx.an.diags) |d| std.debug.print("unexpected diagnostic {s}: {s}\n", .{ d.code, d.message });
    try std.testing.expectEqual(@as(usize, 0), fx.an.diags.len);
    return fx;
}

/// The offset right after the `nth` `needle` (plus `delta`).
fn after(needle: []const u8, nth: usize, delta: i32) u32 {
    var from: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const p = std.mem.findPos(u8, src, from, needle) orelse @panic("needle not found");
        if (i == nth) return @intCast(@as(i64, @intCast(p + needle.len)) + delta);
        from = p + 1;
    }
}

fn find(items: []const complete.Item, label: []const u8) ?complete.Item {
    for (items) |it| if (std.mem.eql(u8, it.label, label)) return it;
    return null;
}

fn expectHas(items: []const complete.Item, label: []const u8, detail: ?[]const u8) !void {
    const it = find(items, label) orelse {
        std.debug.print("missing completion `{s}`\n", .{label});
        return error.TestUnexpectedResult;
    };
    if (detail) |d| try std.testing.expectEqualStrings(d, it.detail);
}

fn expectNot(items: []const complete.Item, label: []const u8) !void {
    if (find(items, label) != null) {
        std.debug.print("unexpected completion `{s}`\n", .{label});
        return error.TestUnexpectedResult;
    }
}

fn at(a: std.mem.Allocator, fx: *Fx, off: u32) ![]complete.Item {
    return complete.items(a, .{ .g = &fx.g, .an = &fx.an }, 0, off);
}

test "completion: locals in scope, with types; loop and match bindings only in their bodies" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a);

    // inside the first loop body, after `let inner`
    const in_loop = try at(a, fx, after("print(\"{inner}", 0, -9));
    try expectHas(in_loop, "i", "Int");
    try expectHas(in_loop, "inner", "Int");
    try expectHas(in_loop, "first", "Int");
    try expectHas(in_loop, "names", "List[Str]");
    try expectNot(in_loop, "n");
    try expectNot(in_loop, "keys");

    // inside the second loop: `n`, but not the first loop's names
    const in_each = try at(a, fx, after("print(n", 0, -1));
    try expectHas(in_each, "n", "Str");
    try expectNot(in_each, "i");
    try expectNot(in_each, "inner");

    // a closure parameter inside the closure only
    const in_closure = try at(a, fx, after("item.len", 0, -4));
    try expectHas(in_closure, "item", "Str");
    // inside the `{...}` of a string: code (in the string text itself nothing is offered)
    const after_closure = try at(a, fx, after("print(\"{first}", 0, -1));
    try expectNot(after_closure, "item");
    try expectHas(after_closure, "first", "Int");
    try expectHas(after_closure, "keys", "Str");
    // in the text of a string: nothing, also right after a `{...}`
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, after("print(\"{first} ", 0, 0))).len);
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, after("print(\"{first}", 0, 0))).len);

    // a match binding inside its arm; params; a method's params
    const in_arm = try at(a, fx, after("radius * ", 0, 0));
    try expectHas(in_arm, "radius", "Float");
    try expectHas(in_arm, "s", "Shape");
    try expectNot(in_arm, "first");
    const in_method = try at(a, fx, after("self.x * ", 0, 0));
    try expectHas(in_method, "k", "Int");
    try expectNot(in_method, "s");

    // before a `let`, and inside its own value: not yet in scope
    const before_let = try at(a, fx, after("let first = ", 0, 0));
    try expectNot(before_let, "first");
    try expectNot(before_let, "names");
}

test "completion: top-level names, built-ins and keywords; members after `.`; nothing in a comment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fx = try load(a);
    const top = try at(a, fx, after("let first = 1", 0, 0));
    try expectHas(top, "area", "fn area(s: Shape) -> Float");
    try expectHas(top, "main", "fn main()!");
    try expectHas(top, "LIMIT", "Int");
    try expectHas(top, "Point", "struct");
    try expectHas(top, "Shape", "enum");
    try expectHas(top, "geo", "./geo.rite");
    try expectHas(top, "fs", "built-in module");
    try expectHas(top, "print", null);
    try expectHas(top, "fail", null);
    try expectHas(top, "Str", null);
    try expectHas(top, "ErrorKind", null);
    try expectHas(top, "for", null);
    try expectHas(top, "match", null);
    try expectNot(top, "while");
    try expectNot(top, "_");
    // methods are not top-level names
    try expectNot(top, "twice");
    // each label once
    for (top, 0..) |x, i| for (top[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x.label, y.label));

    // after `names.`: List methods, not names in scope (members_test.zig has more)
    const dot = try at(a, fx, after("names.sort", 0, -4));
    try expectHas(dot, "push", "List[Str].push(Str)");
    try expectNot(dot, "first_");
    try expectNot(dot, "main");
    try std.testing.expectEqual(@as(usize, 0), (try at(a, fx, after("# a com", 0, 0))).len);
    // past the end of the text: clamped, still answers
    try expectHas(try at(a, fx, 1 << 30), "main", null);
}

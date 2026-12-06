//! Interpreter tests: run small checked programs and look at what they print, how they stop, and
//! (where the language can't show it) what a function call returns.
const std = @import("std");
const parser = @import("parser.zig");
const check = @import("check.zig");
const diag = @import("diag.zig");
const interp = @import("interp.zig");
const rc = @import("rc.zig");

test {
    _ = @import("builtins.zig");
}

const Run = struct {
    out: []const u8,
    result: interp.Error!void,
    it: interp.Interp,
};

/// Parse, check (no diagnostics allowed) and run `src`. Everything lives in `arena`.
fn runSrc(arena: std.mem.Allocator, out: *std.Io.Writer.Allocating, src: []const u8) !Run {
    const prog = try checked(arena, src);
    var it: interp.Interp = .{ .a = arena, .heap = arena, .tmp = arena, .prog = prog, .out = &out.writer };
    const result = it.run();
    return .{ .out = out.written(), .result = result, .it = it };
}

fn checked(arena: std.mem.Allocator, src: []const u8) !*check.Checked {
    var diags: diag.List = .{ .gpa = arena };
    const ast_prog = try parser.parse(arena, src, &diags);
    const prog = try arena.create(check.Checked);
    prog.* = (try check.check(arena, src, ast_prog, &diags)) orelse return error.CheckFailed;
    if (diags.items.items.len > 0) {
        for (diags.items.items) |d| std.debug.print("unexpected {s}: {s}\n", .{ d.code, d.message });
        return error.CheckFailed;
    }
    return prog;
}

fn funcId(prog: *const check.Checked, name: []const u8) u32 {
    for (prog.funcs, 0..) |f, i| if (std.mem.eql(u8, f.decl.name, name)) return @intCast(i);
    unreachable;
}

test "a no-value function returns nothing, not a nested call's value" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const prog = try checked(arena,
        \\fn answer() -> Int {
        \\    return 42
        \\}
        \\fn do_work()! {
        \\    let x = answer()
        \\}
        \\fn quiet() {
        \\    let y = answer()
        \\}
        \\fn early(n: Int) {
        \\    if n > 0 {
        \\        return
        \\    }
        \\    let z = answer()
        \\}
        \\fn main()! {
        \\    do_work()?
        \\    quiet()
        \\    early(1)
        \\}
    );
    var out: std.Io.Writer.Allocating = .init(arena);
    var it: interp.Interp = .{ .a = arena, .heap = arena, .tmp = arena, .prog = prog, .out = &out.writer };
    const sp: diag.Span = .{ .start = 0, .end = 0 };
    try std.testing.expectEqual(.unit, std.meta.activeTag(try it.callFn(funcId(prog, "do_work"), &.{}, null, sp)));
    try std.testing.expectEqual(.unit, std.meta.activeTag(try it.callFn(funcId(prog, "quiet"), &.{}, null, sp)));
    try std.testing.expectEqual(.unit, std.meta.activeTag(try it.callFn(funcId(prog, "early"), &.{.{ .int = 0 }}, null, sp)));
    try std.testing.expectEqual(.unit, std.meta.activeTag(try it.callFn(funcId(prog, "early"), &.{.{ .int = 1 }}, null, sp)));
    try std.testing.expectEqual(@as(i64, 42), (try it.callFn(funcId(prog, "answer"), &.{}, null, sp)).int);
}

test "`?` inside `??` or a match subject hands the error up" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var out: std.Io.Writer.Allocating = .init(a.allocator());
    const r = try runSrc(a.allocator(), &out,
        \\fn bad() -> Int! {
        \\    fail("inner")
        \\}
        \\fn outer(x: Int) -> Int! {
        \\    return x
        \\}
        \\fn via_default() -> Int! {
        \\    return outer(bad()?) ?? 42
        \\}
        \\fn via_match() -> Int! {
        \\    match outer(bad()?) {
        \\        ok(v) => return v
        \\        err(e) => return 43
        \\    }
        \\}
        \\fn main() {
        \\    print(via_default() ?? 1)
        \\    match via_match() {
        \\        ok(v) => print(v)
        \\        err(e) => print(e.message)
        \\    }
        \\    print(outer(5) ?? 0)
        \\}
    );
    try r.result;
    try std.testing.expectEqualStrings("1\ninner\n5\n", r.out);
}

test "an error that reaches main is Fail, never HandUp" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var out: std.Io.Writer.Allocating = .init(a.allocator());
    const r = try runSrc(a.allocator(), &out,
        \\fn main()! {
        \\    fail("top")
        \\}
    );
    try std.testing.expectError(error.Fail, r.result);
    try std.testing.expectEqualStrings("top", r.it.fail_msg);
}

test "a sort key that changes the list is a rite panic" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var out: std.Io.Writer.Allocating = .init(a.allocator());
    const r = try runSrc(a.allocator(), &out,
        \\fn main() {
        \\    var xs = [3, 1, 2]
        \\    xs.sort_by_key(|x| xs.pop() ?? 0)
        \\}
    );
    try std.testing.expectError(error.Panic, r.result);
    try std.testing.expect(std.mem.indexOf(u8, r.it.panic_msg, "the list changed while sort_by_key") != null);
}

test "copies: a right side, argument or slice bound that changes the left side" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var out: std.Io.Writer.Allocating = .init(a.allocator());
    const r = try runSrc(a.allocator(), &out,
        \\fn main() {
        \\    var xs = [1, 2]
        \\    print(xs == [1, (xs.pop() ?? 0)])
        \\    var ys = [1, 2]
        \\    print(ys + [ys.pop() ?? 0])
        \\    var zs = [1, 2]
        \\    print(zs.contains(zs.pop() ?? 0))
        \\    var ws = [10, 20, 30]
        \\    print(ws[0..(ws.pop() ?? 0) - 27])
        \\}
    );
    try r.result;
    try std.testing.expectEqualStrings("true\n[1, 2, 2]\ntrue\n[10, 20, 30]\n", r.out);
}

fn runOnSmallStack(it: *interp.Interp, result: *interp.Error!void, stack_size: usize) void {
    // as `rite run` does: deep walks stop this far above the end of the stack
    rc.stack_floor = @frameAddress() - stack_size + stack_size / 2;
    defer rc.stack_floor = 0;
    result.* = it.run();
}

test "a value too deep to print, then a real write error: each is reported as itself" {
    var a = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer a.deinit();
    const arena = a.allocator();
    // 1: printing a chain 100k levels deep stops with the "too deep" panic
    const deep = try checked(arena,
        \\enum Chain {
        \\    end
        \\    link(next: Chain)
        \\}
        \\fn main() {
        \\    var c = Chain.end
        \\    for i in 0..100000 {
        \\        c = Chain.link(c)
        \\    }
        \\    print(c)
        \\}
    );
    var out1: std.Io.Writer.Allocating = .init(arena);
    var it1: interp.Interp = .{ .a = arena, .heap = arena, .tmp = arena, .prog = deep, .out = &out1.writer };
    var r1: interp.Error!void = {};
    const stack_size = 8 << 20;
    const th = try std.Thread.spawn(.{ .stack_size = stack_size }, runOnSmallStack, .{ &it1, &r1, stack_size });
    th.join();
    try std.testing.expectError(error.Panic, r1);
    try std.testing.expect(std.mem.indexOf(u8, it1.panic_msg, "nested too deeply to print") != null);
    // 2: later in the same process, output that can't be written is a write error, not "too deep"
    const hello = try checked(arena,
        \\fn main() {
        \\    print("hello")
        \\}
    );
    var buf: [2]u8 = undefined;
    var full: std.Io.Writer = .fixed(&buf);
    var it2: interp.Interp = .{ .a = arena, .heap = arena, .tmp = arena, .prog = hello, .out = &full };
    try std.testing.expectError(error.WriteFailed, it2.run());
}

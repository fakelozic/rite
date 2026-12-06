//! The parsed tree (`syntax.zig`) -> a flat program (`prog.zig`), Thompson style, with Go's
//! priority rules:
//!   - `x|y`: `split x, y` (the left branch first);
//!   - `x*`: a loop that tries `x` first (`x*?`: one that tries to leave first). When `x` can
//!     match the empty text, `x*` becomes `(x+)?`, as in Go (golang.org/issue/46123): the plain
//!     loop would give an empty iteration the wrong priority;
//!   - `x{n,m}`: `n` copies of `x`, then `m-n` nested optional copies `(x(x)?)?`; `x{n,}`: `n-1`
//!     copies then `x+` (Go's simplify.go).
//! The size of the program is computed (saturating) before anything is expanded, so `(a{1000}){1000}`
//! is refused at once, pointing at the repeat that is too big.

const std = @import("std");
const syn = @import("syntax.zig");
const prog = @import("prog.zig");

const Allocator = std.mem.Allocator;
const Inst = prog.Inst;
const Tree = syn.Tree;
const limits = prog.limits;

pub const Error = syn.Error;

pub const Result = union(enum) {
    ok: *prog.Program,
    err: Error,
};

/// Compile `pattern`. The program (and an error's text) live in their own arena, made from
/// `gpa`: `prog.deinit()` frees a program; an error's text is in `err_arena`.
pub fn compile(gpa: Allocator, err_arena: Allocator, pattern: []const u8) Allocator.Error!Result {
    var parse_arena = std.heap.ArenaAllocator.init(gpa);
    defer parse_arena.deinit();
    var p: syn.Parser = .{ .a = parse_arena.allocator(), .src = pattern };
    const tree = syn.parse(&p) catch |e| switch (e) {
        error.Syntax => return .{ .err = try copyErr(err_arena, p.err.?) },
        error.OutOfMemory => return error.OutOfMemory,
    };
    var c: Compiler = .{ .t = &tree, .a = parse_arena.allocator() };
    try c.measure();
    if (c.too_big) |n| return .{ .err = try copyErr(err_arena, c.sizeError(pattern, n)) };

    const pr = try gpa.create(prog.Program);
    pr.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .insts = &.{}, .classes = &.{}, .ngroups = tree.ngroups, .names = &.{} };
    errdefer destroy(gpa, pr);
    const a = pr.arena.allocator();
    c.insts = try std.ArrayList(Inst).initCapacity(a, c.sizes[tree.root] + 3);
    c.out_a = a;
    try c.emit(.{ .op = .save, .a = 0 });
    try c.node(tree.root);
    try c.emit(.{ .op = .save, .a = 1 });
    try c.emit(.{ .op = .match });

    const classes = try a.alloc(prog.Class, tree.classes.len);
    for (tree.classes, classes) |ranges, *cl| cl.* = try toClass(a, ranges);
    const names = try a.alloc(?[]const u8, tree.names.len);
    for (tree.names, names) |n, *d| d.* = if (n) |x| try a.dupe(u8, x) else null;

    pr.insts = c.insts.items;
    pr.classes = classes;
    pr.names = names;
    @import("literal.zig").analyze(pr);
    pr.filters = try @import("filter.zig").analyze(&tree, parse_arena.allocator(), a);
    pr.dfa = try @import("dfa.zig").analyze(pr, parse_arena.allocator());
    pr.id = prog.newId();
    return .{ .ok = pr };
}

/// Free a program made by `compile` (the struct is allocated from `gpa`, its parts in its arena).
pub fn destroy(gpa: Allocator, pr: *prog.Program) void {
    pr.deinit();
    gpa.destroy(pr);
}

fn copyErr(a: Allocator, e: Error) Allocator.Error!Error {
    return .{ .start = e.start, .end = e.end, .msg = try a.dupe(u8, e.msg), .fix = e.fix };
}

fn toClass(a: Allocator, ranges: []const syn.Range) Allocator.Error!prog.Class {
    var c: prog.Class = .{};
    var high: std.ArrayList(prog.Range) = .empty;
    for (ranges) |r| {
        var lo: u32 = r.lo;
        while (lo <= r.hi and lo < 128) : (lo += 1) c.ascii[lo >> 6] |= @as(u64, 1) << @intCast(lo & 63);
        if (r.hi >= 128) try high.append(a, .{ .lo = @intCast(@max(lo, 128)), .hi = r.hi });
    }
    c.high = high.items;
    return c;
}

const Compiler = struct {
    t: *const Tree,
    a: Allocator,
    out_a: Allocator = undefined,
    sizes: []u64 = &.{},
    nullable: []bool = &.{},
    /// the node whose size went over the limit first (the innermost)
    too_big: ?u32 = null,
    insts: std.ArrayList(Inst) = .empty,

    /// Size and nullability of every node. Children come before their parents in `nodes`.
    fn measure(c: *Compiler) Allocator.Error!void {
        const nodes = c.t.nodes;
        c.sizes = try c.a.alloc(u64, nodes.len);
        c.nullable = try c.a.alloc(bool, nodes.len);
        for (nodes, 0..) |n, i| {
            var size: u64 = 0;
            var nul = false;
            switch (n.kind) {
                .empty => nul = true,
                .char, .class, .any, .any_not_nl => size = 1,
                .assert => {
                    size = 1;
                    nul = true;
                },
                .group => |g| {
                    size = c.sizes[g.sub] + if (g.cap > 0) @as(u64, 2) else 0;
                    nul = c.nullable[g.sub];
                },
                .concat => |l| {
                    nul = true;
                    for (c.t.kids[l.first..][0..l.len]) |k| {
                        size +|= c.sizes[k];
                        nul = nul and c.nullable[k];
                    }
                },
                .alt => |l| {
                    for (c.t.kids[l.first..][0..l.len]) |k| {
                        size +|= c.sizes[k];
                        nul = nul or c.nullable[k];
                    }
                    size +|= 2 * (@as(u64, l.len) - 1);
                },
                .repeat => |r| {
                    const s = c.sizes[r.sub];
                    nul = r.min == 0 or c.nullable[r.sub];
                    size = repeatSize(s, c.nullable[r.sub], r.min, r.max);
                },
            }
            c.sizes[i] = size;
            c.nullable[i] = nul;
            if (c.too_big == null and size + 3 > limits.insts) c.too_big = @intCast(i);
        }
    }

    fn sizeError(c: *const Compiler, pattern: []const u8, n: u32) Error {
        const nd = c.t.nodes[n];
        const msg = std.fmt.allocPrint(c.a, "`{s}` makes the pattern {d} instructions, over the limit of {d}", .{ short(pattern[nd.start..nd.end]), @min(c.sizes[c.t.root] +| 3, std.math.maxInt(u32)), limits.insts }) catch "the pattern is too big";
        return .{ .start = nd.start, .end = nd.end, .msg = msg, .fix = "use smaller repeat counts, or match a simpler pattern and check the details in rite" };
    }

    fn emit(c: *Compiler, i: Inst) Allocator.Error!void {
        try c.insts.append(c.out_a, i);
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn node(c: *Compiler, n: u32) Allocator.Error!void {
        switch (c.t.nodes[n].kind) {
            .empty => {},
            .char => |cp| try c.emit(.{ .op = .char, .a = cp }),
            .class => |k| try c.emit(.{ .op = .class, .a = k }),
            .any => try c.emit(.{ .op = .any }),
            .any_not_nl => try c.emit(.{ .op = .any_not_nl }),
            .assert => |as| try c.emit(.{ .op = .assert, .a = @backingInt(as) }),
            .group => |g| {
                if (g.cap > 0) try c.emit(.{ .op = .save, .a = 2 * g.cap });
                try c.node(g.sub);
                if (g.cap > 0) try c.emit(.{ .op = .save, .a = 2 * g.cap + 1 });
            },
            .concat => |l| for (c.t.kids[l.first..][0..l.len]) |k| try c.node(k),
            .alt => |l| {
                const kids = c.t.kids[l.first..][0..l.len];
                // split L1, next; L1: x; jmp END; next: split L2, next2; ... last: z; END
                var jumps: std.ArrayList(u32) = .empty;
                for (kids, 0..) |k, i| {
                    if (i + 1 < kids.len) {
                        const sp = c.here();
                        try c.emit(.{ .op = .split, .a = sp + 1 });
                        try c.node(k);
                        try jumps.append(c.a, c.here());
                        try c.emit(.{ .op = .jmp });
                        c.insts.items[sp].b = c.here();
                    } else try c.node(k);
                }
                for (jumps.items) |j| c.insts.items[j].a = c.here();
            },
            .repeat => |r| try c.repeat(r.sub, r.min, r.max, r.greedy),
        }
    }

    fn repeat(c: *Compiler, sub: u32, min: u32, max: u32, greedy: bool) Allocator.Error!void {
        if (max == syn.inf) {
            if (min == 0) return c.star(sub, greedy);
            for (1..min) |_| try c.node(sub);
            return c.plus(sub, greedy);
        }
        for (0..min) |_| try c.node(sub);
        // (x(x(x)?)?)?: each optional copy holds the next
        var splits: std.ArrayList(u32) = .empty;
        for (min..max) |_| {
            try splits.append(c.a, c.here());
            try c.emit(.{ .op = .split });
            try c.node(sub);
        }
        const end = c.here();
        for (splits.items) |sp| c.setSplit(sp, sp + 1, end, greedy);
    }

    /// `split` at `sp`: `x` is the way into the repeated part, `out` the way past it.
    fn setSplit(c: *Compiler, sp: u32, x: u32, out: u32, greedy: bool) void {
        c.insts.items[sp] = if (greedy) .{ .op = .split, .a = x, .b = out } else .{ .op = .split, .a = out, .b = x };
    }

    fn star(c: *Compiler, sub: u32, greedy: bool) Allocator.Error!void {
        if (c.nullable[sub]) {
            // (x+)?
            const sp = c.here();
            try c.emit(.{ .op = .split });
            try c.plus(sub, greedy);
            c.setSplit(sp, sp + 1, c.here(), greedy);
            return;
        }
        // L: split body, out; body: x; jmp L; out:
        const sp = c.here();
        try c.emit(.{ .op = .split });
        try c.node(sub);
        try c.emit(.{ .op = .jmp, .a = sp });
        c.setSplit(sp, sp + 1, c.here(), greedy);
    }

    fn plus(c: *Compiler, sub: u32, greedy: bool) Allocator.Error!void {
        // L: x; split L, out
        const top = c.here();
        try c.node(sub);
        const sp = c.here();
        try c.emit(.{ .op = .split });
        c.setSplit(sp, top, sp + 1, greedy);
    }
};

/// Instructions `x{min,max}` takes when `x` takes `s`; must match what `repeat` emits.
fn repeatSize(s: u64, nullable: bool, min: u32, max: u32) u64 {
    if (max == syn.inf) {
        if (min == 0) return if (nullable) s +| 2 else s +| 2;
        return (s *| (min - 1)) +| s +| 1;
    }
    return (s *| min) +| ((s +| 1) *| (max - min));
}

fn short(s: []const u8) []const u8 {
    if (s.len <= 40) return s;
    var e: usize = 37;
    while (e > 0 and s[e] & 0xC0 == 0x80) e -= 1;
    return s[0..e];
}

test "repeatSize agrees with what is emitted" {
    const gpa = std.testing.allocator;
    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    const cases = [_][]const u8{ "a*", "a+", "a?", "a{3}", "a{2,5}", "a{2,}", "(?:a|)*", "(a*)*", "(?:ab|c){0,3}?", "x{0}", "(a){1,1}", "a|b|c" };
    for (cases) |pat| {
        var p: syn.Parser = .{ .a = ea.allocator(), .src = pat };
        const tree = try syn.parse(&p);
        var c: Compiler = .{ .t = &tree, .a = ea.allocator() };
        try c.measure();
        const r = try compile(gpa, ea.allocator(), pat);
        const pr = r.ok;
        defer destroy(gpa, pr);
        try std.testing.expectEqual(c.sizes[tree.root] + 3, pr.insts.len);
    }
}

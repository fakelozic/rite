const std = @import("std");
const common = @import("common.zig");
const now = common.now;
const Allocator = std.mem.Allocator;

const Layout = enum { sparse, ordered, set };
const large_n = 10_000_000;

fn keyFor(comptime K: type, id: usize) K {
    if (K == u64) return id * 4096 + 1;
    var key = "key/00000000".*;
    const hex = "0123456789abcdef";
    for (0..8) |j| key[11 - j] = hex[(id >> @as(u6, @intCast(j * 4))) & 15];
    return key;
}

fn keyEql(a: anytype, b: @TypeOf(a)) bool {
    return if (@TypeOf(a) == u64) a == b else std.mem.eql(u8, &a, &b);
}

fn Table(comptime K: type, comptime layout: Layout) type {
    const Ctx = struct {
        pub fn hash(_: @This(), key: K) u32 {
            return @truncate(common.tableHash(key));
        }
        pub fn eql(_: @This(), a: K, b: K, index: usize) bool {
            _ = index;
            return keyEql(a, b);
        }
    };
    const SparseCtx = struct {
        pub fn hash(_: @This(), key: K) u64 {
            return common.tableHash(key);
        }
        pub fn eql(_: @This(), a: K, b: K) bool {
            return keyEql(a, b);
        }
    };
    return if (layout == .sparse)
        std.HashMapUnmanaged(K, u64, SparseCtx, 87)
    else
        std.array_hash_map.Custom(K, if (layout == .set) void else u64, Ctx, true);
}

fn sumEntries(comptime layout: Layout, m: anytype) u64 {
    var sum: u64 = 0;
    switch (layout) {
        .sparse => {
            var iter = m.valueIterator();
            while (iter.next()) |value| sum += value.*;
        },
        .ordered => for (m.values()) |v| {
            sum += v;
        },
        .set => for (m.keys()) |k| {
            std.mem.doNotOptimizeAway(k);
            sum += 1;
        },
    }
    return sum;
}

fn bench(comptime K: type, comptime layout: Layout, n: usize, copy: bool, stdout: *std.Io.Writer) !void {
    const deletes: usize = if (n == large_n) 8 else 128;
    const allocator = std.heap.smp_allocator;
    const T = Table(K, layout);
    var m: T = .empty;
    defer m.deinit(allocator);

    var t = now();
    try m.ensureTotalCapacity(allocator, @intCast(n));
    for (0..n) |i| m.putAssumeCapacity(keyFor(K, i * 53 % n), if (layout == .set) {} else i + 1);
    const insert = now() - t;
    t = now();
    var hit: u64 = 0;
    for (0..n) |i| {
        const v = m.get(keyFor(K, i * 31 % n));
        hit += if (layout == .set) @intFromBool(v != null) else v orelse 0;
    }
    const ht = now() - t;
    t = now();
    var miss: u64 = 0;
    for (0..n) |i| {
        const v = m.get(keyFor(K, n + i * 31 % n));
        miss += if (layout == .set) @intFromBool(v != null) else v orelse 0;
    }
    const mt = now() - t;
    t = now();
    const walk = sumEntries(layout, &m);
    const it = now() - t;

    if (layout == .ordered and copy) {
        t = now();
        var cloned = try m.clone(allocator);
        const clone_ns = now() - t;
        if (sumEntries(layout, &cloned) != walk) return error.BadClone;
        cloned.deinit(allocator);
        t = now();
        var reinserted: T = .empty;
        defer reinserted.deinit(allocator);
        try reinserted.ensureTotalCapacity(allocator, n);
        for (m.keys(), m.values()) |k, v| reinserted.putAssumeCapacity(k, v);
        const reinsert_ns = now() - t;
        if (sumEntries(layout, &reinserted) != walk) return error.BadClone;
        try stdout.print("clone={d} reinsert={d}\n", .{ clone_ns, reinsert_ns });
    }

    t = now();
    for (0..deletes) |i| {
        const key = keyFor(K, (i * n / deletes) * 53 % n);
        const ok = if (layout == .sparse) m.remove(key) else m.orderedRemove(key);
        if (!ok) return error.BadDelete;
    }
    const dt = now() - t;
    t = now();
    const after = sumEntries(layout, &m);
    const at = now() - t;
    var expected = if (layout == .set) n else n * (n + 1) / 2;
    if (hit != expected or miss != 0 or walk != expected or m.count() != n - deletes)
        return error.BadChecksum;
    for (0..deletes) |i| expected -= if (layout == .set) 1 else i * n / deletes + 1;
    if (after != expected) return error.BadChecksum;
    if (layout == .ordered) {
        for (m.values()[1..], m.values()[0 .. m.count() - 1]) |v, prev| {
            if (prev >= v) return error.BadOrder;
        }
    }
    try stdout.print("insert={d} hit={d} miss={d} iterate={d} delete={d} after={d} sum={d}\n", .{
        insert, ht, mt, it, dt, at, after,
    });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) return error.Usage;
    const layout = std.meta.stringToEnum(Layout, args[1]) orelse return error.Usage;
    const is_string = std.mem.eql(u8, args[2], "str");
    const n = try std.fmt.parseInt(usize, args[3], 10);
    if (n < 128 or n > large_n) return error.Usage;
    var buf: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &writer.interface;
    switch (layout) {
        inline else => |l| if (is_string)
            try bench([12]u8, l, n, args.len == 5, out)
        else
            try bench(u64, l, n, args.len == 5, out),
    }
    try out.flush();
}

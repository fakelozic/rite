const std = @import("std");
const common = @import("common.zig");

pub const Hash = enum { zig_wyhash, zig_wy_stream, zig_xxh3, zig_xxh64, zig_city64, zig_sip13, zig_int };
const lengths = [_]usize{ 4, 8, 12, 16, 24, 32, 64, 256, 4096 };
const families = [_][]const u8{ "seq", "stride4096", "upper32", "shared_prefix" };

pub fn digest(comptime which: Hash, seed: u64, bytes: []const u8) u64 {
    return switch (which) {
        .zig_wyhash => std.hash.Wyhash.hash(seed, bytes),
        .zig_wy_stream => blk: {
            var h = std.hash.Wyhash.init(seed);
            h.update("s");
            h.update(bytes);
            break :blk @as(u32, @truncate(h.final()));
        },
        .zig_xxh3 => std.hash.XxHash3.hash(seed, bytes),
        .zig_xxh64 => std.hash.XxHash64.hash(seed, bytes),
        .zig_city64 => std.hash.CityHash64.hashWithSeed(bytes, seed),
        .zig_sip13 => blk: {
            var key: [16]u8 = undefined;
            std.mem.writeInt(u64, key[0..8], seed, .little);
            std.mem.writeInt(u64, key[8..16], if (seed == 0) 0 else ~seed, .little);
            break :blk std.hash.SipHash64(1, 3).toInt(bytes, &key);
        },
        .zig_int => if (bytes.len == 8)
            std.hash.int(std.mem.readInt(u64, bytes[0..8], .little) ^ seed)
        else
            std.hash.Wyhash.hash(seed, bytes),
    };
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &writer.interface;
    var data: [65536]u8 = undefined;
    var rng: u64 = 177;
    for (&data) |*b| {
        rng = rng *% 6364136223846793005 +% 1;
        b.* = @truncate(rng >> 56);
    }
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    const which = std.meta.stringToEnum(Hash, args[1]) orelse return error.Usage;
    switch (which) {
        inline else => |h| {
            for ([_]u64{ 0, common.seed }) |s| {
                var seed = s;
                std.mem.doNotOptimizeAway(&seed);
                for (lengths) |len| {
                    if (h == .zig_int and len != 8) continue;
                    const count = 3_000_000 / (1 + len / 32);
                    var sum: u64 = 0;
                    const start = common.now();
                    for (0..count) |i| {
                        const offset = (i * 173) & (32768 - 1);
                        const input = data[offset..][0..len];
                        std.mem.doNotOptimizeAway(input.ptr);
                        sum +%= digest(h, seed, input);
                    }
                    try out.print("hash={s} seeded={d} len={d} count={d} ns={d} sum={d}\n", .{
                        args[1], @intFromBool(s != 0), len, count, common.now() - start, sum,
                    });
                }
            }
            try quality(h, common.seed, init.arena.allocator(), out);
        },
    }
    try out.flush();
}

fn quality(comptime h: Hash, seed: u64, a: std.mem.Allocator, out: *std.Io.Writer) !void {
    const n = 100_000;
    const b = 1 << 17;
    const full = try a.alloc(u64, n);
    const trunc = try a.alloc(u32, n);
    const low = try a.alloc(u32, b);
    const high = try a.alloc(u32, b);
    for (families, 0..) |family, j| {
        if (h == .zig_int and j == 3) continue;
        @memset(low, 0);
        @memset(high, 0);
        for (0..n) |i| {
            var key: [12]u8 = undefined;
            const input: []const u8 = if (j == 3) blk: {
                @memcpy(key[0..8], "root/xx/");
                std.mem.writeInt(u32, key[8..12], @intCast(i), .big);
                break :blk key[0..12];
            } else blk: {
                const v: u64 = i;
                std.mem.writeInt(u64, key[0..8], switch (j) {
                    0 => v,
                    1 => v << 12,
                    else => v << 32,
                }, .little);
                break :blk key[0..8];
            };
            const hash = digest(h, seed, input);
            full[i] = hash;
            trunc[i] = @truncate(hash);
            low[hash & (b - 1)] += 1;
            high[hash >> (if (h == .zig_wy_stream) 32 - 17 else 64 - 17)] += 1;
        }
        const low_extra, const low_max = bucketStats(low);
        const high_extra, const high_max = bucketStats(high);
        try out.print(
            "quality={s} family={s} count={d} buckets={d} low_extra={d} low_max={d} high_extra={d} high_max={d} repeat64={d} repeat32={d}\n",
            .{ @tagName(h), family, n, b, low_extra, low_max, high_extra, high_max,
                repeats(u64, full), repeats(u32, trunc) },
        );
    }
}

fn bucketStats(bins: []const u32) struct { usize, u32 } {
    var extra: usize = 0;
    var max: u32 = 0;
    for (bins) |count| {
        extra += count -| 1;
        max = @max(max, count);
    }
    return .{ extra, max };
}

fn repeats(comptime T: type, hashes: []T) usize {
    std.mem.sort(T, hashes, {}, std.sort.asc(T));
    var count: usize = 0;
    for (hashes[1..], hashes[0 .. hashes.len - 1]) |a, b| count += @intFromBool(a == b);
    return count;
}

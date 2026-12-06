const std = @import("std");
const linux = std.os.linux;

pub fn now() u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) @panic("clock_gettime");
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const seed: u64 = 0x34ffa3d756e11c94;

fn mulMix(a: u64, b: u64) u64 {
    const p = @as(u128, a) * b;
    return @as(u64, @truncate(p)) ^ @as(u64, @truncate(p >> 64));
}

pub fn tableHash(key: anytype) u64 {
    const a, const b = if (@TypeOf(key) == u64)
        .{ key, key }
    else
        .{ std.mem.readInt(u64, key[0..8], .little), @as(u64, std.mem.readInt(u32, key[8..12], .little)) };
    const h = mulMix(a ^ 0xa0761d6478bd642f, b ^ seed);
    const result = mulMix(h ^ 0xe7037ed1a0b428db, h ^ seed);
    return if (result == 0) 1 else result;
}

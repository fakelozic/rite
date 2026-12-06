//! Where a child's output is collected: blocks up to 64 KiB come from the call's scratch arena
//! (no system call; most programs print little), bigger ones straight from the kernel, so they
//! grow with `mremap` (no copy, no old block left behind) and go back with `munmap`.
//!
//! - Measured (research/spawn/README.md): 8 MiB captured in 9.2 ms with a 26.5 MiB peak when it
//!   all grew in the arena (each growth copies, and old blocks stay until the call ends); 4.1 ms
//!   and 8.5 MiB this way.
//! - Not rite's heap (`smp_allocator`): freeing 4-64 KiB blocks there after every run strands
//!   them in per-CPU free lists (when a size class runs dry, the thread moves to the next CPU's
//!   slot for good), so memory grew without bound over thousands of runs.
//! - A block's home follows from its length alone: `len <= limit` is the arena's. Moving across
//!   the line is never done in place, so `std.ArrayList` copies it once (at most 64 KiB).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const limit = 64 * 1024;
const page = std.heap.page_allocator;

/// An allocator for `spawn.run`: small blocks from `small` (an arena), big ones from the kernel.
pub fn allocator(small: *const Allocator) Allocator {
    return .{ .ptr = @constCast(small), .vtable = &vtable };
}

/// Give back a block `spawn.run` returned: big ones to the kernel; small ones go with the arena.
pub fn free(b: []u8) void {
    if (b.len > limit) page.free(b);
}

const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = rawFree };

fn home(ctx: *anyopaque, len: usize) Allocator {
    if (len > limit) return page;
    const small: *const Allocator = @ptrCast(@alignCast(ctx));
    return small.*;
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return home(ctx, len).rawAlloc(len, alignment, ra);
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    if ((memory.len > limit) != (new_len > limit)) return false;
    return home(ctx, memory.len).rawResize(memory, alignment, new_len, ra);
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    if ((memory.len > limit) != (new_len > limit)) return null;
    return home(ctx, memory.len).rawRemap(memory, alignment, new_len, ra);
}

fn rawFree(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    home(ctx, memory.len).rawFree(memory, alignment, ra);
}

test "out_buf: small blocks in the arena, big ones mapped, growth across the line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const small = arena.allocator();
    const a = allocator(&small);
    var list: std.ArrayList(u8) = .empty;
    try list.appendNTimes(a, 'x', 1000);
    try std.testing.expect(list.capacity <= limit);
    // past the line: one copy into a mapped block, which then grows in place or by mremap
    try list.appendNTimes(a, 'y', 3 << 20);
    try std.testing.expect(list.capacity > limit);
    try std.testing.expectEqual(@as(u8, 'x'), list.items[999]);
    try std.testing.expectEqual(@as(u8, 'y'), list.items[list.items.len - 1]);
    const owned = try list.toOwnedSlice(a);
    try std.testing.expectEqual(@as(usize, 1000 + (3 << 20)), owned.len);
    free(owned);
    // shrinking below the line lands back in the arena
    var l2: std.ArrayList(u8) = .empty;
    try l2.appendNTimes(a, 'z', 200 * 1024);
    l2.items.len = 10;
    const s = try l2.toOwnedSlice(a);
    try std.testing.expectEqual(@as(usize, 10), s.len);
    free(s);
}

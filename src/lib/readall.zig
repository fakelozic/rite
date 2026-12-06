//! Reading the rest of a descriptor into one buffer, sized once: the size `statx` reports (plus
//! nothing), so a 50 MB file costs 50 MB, not the 2-2.5x of a buffer that regrows (and, in an
//! arena, keeps every old copy). The buffer can keep `prefix` bytes free in front, room for a
//! header, so the caller can turn it into its final value without copying the data (`fs.read`
//! makes it a Str). Plain Zig: no interpreter values here.
//!
//! The size is a hint, not a promise: a file that grows while it is read is read to its end
//! (one small probe read finds out, so a file of exactly the reported size never regrows), one
//! that shrinks ends early, and one whose size the system doesn't know (`/proc`, a pipe, size 0)
//! grows from a small start. Spare room at the end is given back (`remap`: the same pages,
//! shortened, for a big buffer).

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// Allocation alignment of every buffer (that of a Str header, rc.zig).
pub const alignment: std.mem.Alignment = .@"8";
pub const List = std.array_list.Aligned(u8, alignment);

pub const Error = error{
    /// a system call failed; `errno` says which
    Sys,
    /// more than `max` bytes
    TooBig,
} || Allocator.Error;

/// What was read: `mem` is the whole allocation, the data is `mem[prefix..][0..len]`.
pub const Buf = struct {
    mem: []align(alignment.toByteUnits()) u8,
    len: usize,

    pub fn data(b: Buf, prefix: usize) []u8 {
        return b.mem[prefix..][0..b.len];
    }
};

/// Start for a descriptor whose size the system doesn't report.
const unknown_start = 4096;

/// The size `statx` reports for `fd` (0 when it doesn't know, or can't say).
pub fn sizeHint(fd: linux.fd_t) u64 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return 0;
    if (!st.mask.SIZE) return 0;
    return st.size;
}

/// The rest of `fd`, after `prefix` free bytes, in memory from `a`; `hint` is the expected size
/// (`sizeHint`, 0 for unknown). More than `max` bytes fail with `error.TooBig`, a failed read
/// with `error.Sys` and its errno in `errno`.
pub fn readAll(a: Allocator, fd: linux.fd_t, prefix: usize, hint: u64, max: u64, errno: *linux.E) Error!Buf {
    if (hint > max) return error.TooBig;
    var list: List = .empty;
    errdefer list.deinit(a);
    const start: usize = if (hint > 0) @intCast(hint) else unknown_start;
    try list.ensureTotalCapacityPrecise(a, prefix + start);
    list.items.len = prefix;
    while (true) {
        var probe: [512]u8 = undefined;
        // full: a small read decides between "the end, exactly at the size" and "it grew"
        const full = list.items.len == list.capacity;
        const dest = if (full) probe[0..] else list.unusedCapacitySlice();
        const rc = linux.read(fd, dest.ptr, dest.len);
        const en = linux.errno(rc);
        if (en == .INTR) continue;
        if (en != .SUCCESS) {
            errno.* = en;
            return error.Sys;
        }
        if (rc == 0) break;
        if (full) {
            try list.appendSlice(a, probe[0..rc]);
        } else list.items.len += rc;
        if (list.items.len - prefix > max) return error.TooBig;
    }
    if (list.items.len < list.capacity) list.shrinkAndFree(a, list.items.len);
    return .{ .mem = list.allocatedSlice(), .len = list.items.len - prefix };
}

fn pipeWith(bytes: []const u8) ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
    var off: usize = 0;
    while (off < bytes.len) off += linux.write(fds[1], bytes.ptr + off, bytes.len - off);
    _ = linux.close(fds[1]);
    return fds;
}

test "readAll: exact, smaller, bigger and unknown size hints all read every byte; no spare room kept" {
    const t = std.testing;
    var text: [10000]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate(i * 7);
    // (the pipe holds 64 KiB, so it is written in full before reading)
    for ([_]u64{ text.len, 100, 1 << 20, 0, 1 }) |hint| {
        for ([_]usize{ 0, 16 }) |prefix| {
            const fds = try pipeWith(&text);
            defer _ = linux.close(fds[0]);
            var en: linux.E = .SUCCESS;
            const b = try readAll(t.allocator, fds[0], prefix, hint, 1 << 30, &en);
            defer t.allocator.free(b.mem);
            try t.expectEqualSlices(u8, &text, b.data(prefix));
            try t.expectEqual(prefix + text.len, b.mem.len);
        }
    }
}

test "readAll: empty input, the size limit, a bad descriptor, and no leak when the allocator fails" {
    const t = std.testing;
    var en: linux.E = .SUCCESS;
    const empty = try pipeWith("");
    defer _ = linux.close(empty[0]);
    const b = try readAll(t.allocator, empty[0], 16, 0, 1 << 30, &en);
    defer t.allocator.free(b.mem);
    try t.expectEqual(@as(usize, 0), b.len);
    try t.expectEqual(@as(usize, 16), b.mem.len);

    const big = try pipeWith("0123456789");
    defer _ = linux.close(big[0]);
    try t.expectError(error.TooBig, readAll(t.allocator, big[0], 0, 0, 9, &en));
    try t.expectError(error.TooBig, readAll(t.allocator, big[0], 0, 10, 9, &en));

    try t.expectError(error.Sys, readAll(t.allocator, -1, 0, 0, 100, &en));
    try t.expectEqual(linux.E.BADF, en);

    // each allocation (the first, the growth after the probe, the final shrink) failing in turn:
    // the read fails with OutOfMemory and frees what it had, or (a failed shrink) keeps its room
    for ([_]u64{ 0, 1, 31, 64 }) |hint| {
        for (0..8) |fail_index| {
            var failing: std.testing.FailingAllocator = .init(t.allocator, .{ .fail_index = fail_index });
            const fds = try pipeWith("some text that is read in full\n");
            defer _ = linux.close(fds[0]);
            if (readAll(failing.allocator(), fds[0], 16, hint, 1 << 30, &en)) |got| {
                try t.expectEqualStrings("some text that is read in full\n", got.data(16));
                failing.allocator().free(got.mem);
            } else |err| try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

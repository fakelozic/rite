"""Patch spawn's capture buffers in cache copies, leaving launch and poll intact."""
from pathlib import Path
import shutil
import sys

from prototypes import edit

scratch = Path(sys.argv[1])
research = Path(__file__).resolve().parent
modes = {"cap-base": 0, "cap-free": 1, "cap-owned": 2, "cap-hint": 3, "cap-exact": 4}
for name, mode in modes.items():
    src = scratch / "source" / name
    shutil.copytree(scratch / "source/clean/src", src, dirs_exist_ok=True)
    shutil.copyfile(research / "capture.zig", src / "capture_main.zig")
    (src / "capture_mode.zig").write_text(f"pub const mode = {mode};\n")
    spawn = src / "lib/spawn.zig"
    text = spawn.read_text().replace("std.ArrayList(u8)", "CaptureList")
    spawn.write_text(text)
    edit(spawn, 'const E = linux.E;', '''const E = linux.E;
const mode = @import("../capture_mode.zig").mode;
const header = @import("../rc.zig").StrHdr;
const CaptureList = if (mode == 0) std.ArrayList(u8) else std.array_list.Aligned(u8, .of(header));
const prefix = if (mode >= 2) @sizeOf(header) else 0;
pub var dead_used: usize = 0;
pub var dead_cap: usize = 0;
pub var measure = false;''')
    edit(spawn, '    err: []u8,', '''    err: []u8,
    out_buf: CaptureList = .empty,
    err_buf: CaptureList = .empty,''')
    edit(spawn, '    var err: CaptureList = .empty;', '''    var err: CaptureList = .empty;
    errdefer out.deinit(a);
    errdefer err.deinit(a);''')
    edit(spawn, '    done.out = out.items;\n    done.err = err.items;', '''    done.out = if (out.items.len == 0) &.{} else out.items[prefix..];
    done.err = if (err.items.len == 0) &.{} else err.items[prefix..];
    done.out_buf = out;
    done.err_buf = err;''')
    edit(spawn, '        try buf.ensureUnusedCapacity(a, 64 * 1024);\n        const dest = buf.unusedCapacitySlice();', '''        var overflow: [1]u8 = undefined;
        const at_cap = mode != 0 and buf.items.len != 0 and buf.items.len - prefix == max;
        if (!at_cap) {
            const old_ptr = buf.items.ptr;
            const old_len = buf.items.len;
            const old_cap = buf.capacity;
            if (mode == 0) {
                try buf.ensureUnusedCapacity(a, 64 * 1024);
            } else if (buf.capacity == 0) {
                const quantum = if (mode == 3) blk: {
                    const res = linux.fcntl(fd.*, linux.F.GETPIPE_SZ, 0);
                    break :blk if (linux.errno(res) == .SUCCESS) res else 64 * 1024;
                } else 64 * 1024;
                try buf.ensureTotalCapacityPrecise(a, prefix + if (mode == 4) max else @min(max, quantum));
                buf.items.len = prefix;
            } else if (buf.items.len == buf.capacity) {
                const next = @min(prefix + max, CaptureList.growCapacity(buf.items.len + 1));
                try buf.ensureTotalCapacityPrecise(a, next);
            }
            if (measure and old_cap != 0 and old_ptr != buf.items.ptr) {
                dead_cap += old_cap;
                dead_used += old_len;
            }
        }
        const dest = if (at_cap) &overflow else buf.unusedCapacitySlice();''')
    edit(spawn, '''        buf.items.len += rc;
        if (buf.items.len > max) {
            buf.items.len = max;''', '''        if (at_cap) return true;
        buf.items.len += rc;
        if (buf.items.len - prefix > max) {
            buf.items.len = prefix + max;''')
    if mode >= 2:
        file = src / "rc.zig"
        edit(file, 'pub fn newStr(heap:', '''pub fn adoptCapacity(heap: Allocator, buf: []align(@alignOf(StrHdr)) u8, len: usize) !Value {
    if (len == 0) {
        heap.free(buf);
        return .{ .str = emptyStr() };
    }
    const h: *StrHdr = @ptrCast(buf.ptr);
    h.* = .{ .rc = 1, .tag = .str, .cap = buf.len - @sizeOf(StrHdr) };
    live += 1;
    return .{ .str = buf[@sizeOf(StrHdr)..][0..len] };
}

pub fn newStr(heap:''')

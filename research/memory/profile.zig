//! Allocation and stage observations for the instrumentation-only CLI.
const std = @import("std");
const cx = @import("lib/ctx.zig");
const rc = @import("rc.zig");
const V = @import("value.zig");
const I = @import("interp.zig");
const Allocator = std.mem.Allocator;
const Linux = std.os.linux;
const inner = std.heap.smp_allocator;

var requested: usize = 0;
var reserved: usize = 0;
pub var escaped: usize = 0;
var dummy: u8 = 0;
pub const allocator: Allocator = .{ .ptr = &dummy, .vtable = &.{ .alloc = alloc, .free = free, .resize = resize, .remap = remap } };

fn slot(len: usize, alignment: std.mem.Alignment) usize {
    if (@max(len, alignment.toByteUnits()) > 32768) return std.mem.alignForward(usize, len, 4096);
    return std.math.ceilPowerOfTwoAssert(usize, @max(len, alignment.toByteUnits(), 8));
}

fn charge(len: usize, alignment: std.mem.Alignment) void {
    requested += len;
    reserved += slot(len, alignment);
}

fn uncharge(len: usize, alignment: std.mem.Alignment) void {
    requested -= len;
    reserved -= slot(len, alignment);
}

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const ptr = inner.rawAlloc(len, alignment, ra) orelse return null;
    charge(len, alignment);
    return ptr;
}

fn free(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
    inner.rawFree(mem, alignment, ra);
    uncharge(mem.len, alignment);
}

fn resize(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
    if (!inner.rawResize(mem, alignment, len, ra)) return false;
    uncharge(mem.len, alignment);
    charge(len, alignment);
    return true;
}

fn remap(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
    const ptr = inner.rawRemap(mem, alignment, len, ra) orelse return null;
    uncharge(mem.len, alignment);
    charge(len, alignment);
    return ptr;
}

pub const WriterTracker = struct {
    inner: Allocator,
    end: *const usize = undefined,
    abandoned: usize = 0,
    copied: usize = 0,

    pub fn allocator(self: *WriterTracker) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = trackAlloc, .free = trackFree, .resize = trackResize, .remap = trackRemap } };
    }

    fn trackAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *WriterTracker = @ptrCast(@alignCast(ctx));
        return self.inner.rawAlloc(len, alignment, ra);
    }

    fn trackFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *WriterTracker = @ptrCast(@alignCast(ctx));
        self.abandoned += mem.len;
        self.copied += self.end.*;
        self.inner.rawFree(mem, alignment, ra);
    }

    fn trackResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *WriterTracker = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(mem, alignment, len, ra);
    }

    fn trackRemap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *WriterTracker = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(mem, alignment, len, ra);
    }
};

pub fn rss(key: []const u8) usize {
    const fd = Linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (Linux.errno(fd) != .SUCCESS) unreachable;
    defer _ = Linux.close(@intCast(fd));
    var buf: [4096]u8 = undefined;
    const n = Linux.read(@intCast(fd), &buf, buf.len);
    if (Linux.errno(n) != .SUCCESS) unreachable;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        return std.fmt.parseInt(usize, fields.next().?, 10) catch unreachable;
    }
    unreachable;
}

pub fn report(stage: []const u8, arena: *std.heap.ArenaAllocator, data: [4]usize) void {
    std.debug.print("stage={s} heap_bytes={d} heap_slots={d} arena_capacity={d} rss_kib={d} high_kib={d} data={d},{d},{d},{d}\n", .{
        stage, requested, reserved, arena.queryCapacity(), rss("VmRSS:"), rss("VmHWM:"), data[0], data[1], data[2], data[3],
    });
}

const Shape = struct {
    list_boxes: usize = 0,
    list_items: usize = 0,
    list_cap: usize = 0,
    obj_boxes: usize = 0,
    fields: usize = 0,
    strings: usize = 0,
    text: usize = 0,
    maps: usize = 0,
    map_entries: usize = 0,

    fn walk(s: *Shape, v: V.Value) void {
        switch (v) {
            .str => |str| if (str.len > 0) {
                s.strings += 1;
                s.text += str.len;
            },
            .list => |l| {
                s.list_boxes += 1;
                s.list_items += l.items.len;
                s.list_cap += l.capacity;
                for (l.items) |item| s.walk(item);
            },
            .struct_ => |o| {
                s.obj_boxes += 1;
                s.fields += o.fields.len;
                for (o.fields) |field| s.walk(field);
            },
            .map => |m| {
                s.maps += 1;
                s.map_entries += m.count();
                for (m.keys(), m.values()) |key, val| {
                    s.walk(V.Value.fromKey(key));
                    s.walk(val);
                }
            },
            else => {},
        }
    }
};

pub fn after(c: *cx.Ctx, result: I.EvalError!V.Value) void {
    const arena = c.it.tmp_arena orelse return;
    const value = result catch return;
    switch (c.id) {
        .fs_read => report("read-after-copy", arena, .{ value.str.len, 0, 0, 0 }),
        .json_decode => {
            report("decode-end", arena, .{ escaped, 0, 0, 0 });
            var shape: Shape = .{};
            shape.walk(value);
            std.debug.print("shape value_bytes={d} str_header={d} list_box={d} obj_box={d} map_box={d} {any}\n", .{
                @sizeOf(V.Value), @sizeOf(rc.StrHdr), @sizeOf(rc.Box(V.ListData)), @sizeOf(rc.Box(V.Obj)), @sizeOf(rc.Box(V.MapData)), shape,
            });
            escaped = 0;
        },
        .json_encode => report("encode-after-copy", arena, .{ value.str.len, 0, 0, 0 }),
        else => {},
    }
}

//! Memory for runtime values: reference counts and copy-on-write (PLAN §5 "Memory").
//!
//! - Every Str, List, Map, struct, enum value and error lives in a box with a count of the
//!   places holding it. Copying a value (`let b = a`, passing it, putting it in a list) adds one;
//!   dropping it takes one away; at zero it is freed, and so are its parts.
//! - Values are still values: before anything changes a box through a place (`xs.push(1)`,
//!   `p.x = 2`, `m[k] = v`), the place makes its box its own (`uniqueList` and friends): a box
//!   held anywhere else is copied first, one level deep, its parts shared.
//! - A Str is its bytes with a 16-byte header in front, so a Str value stays a plain slice. It
//!   starts at the first byte after its header, always (a slice of a Str is a new Str). The
//!   bytes after `len` up to `cap` are spare room: `s += t` writes there when nothing else
//!   holds `s`, so building a string piece by piece is linear, not quadratic.
//! - Value semantics means no cycles, so counting frees everything. Freeing walks a work list,
//!   not the native stack, so a value nested a million levels deep is freed without overflow.
//! - With runtime safety on (Debug, ReleaseSafe), every box has a tag that is checked on each
//!   count change, so a value made without a box (a raw slice where a Str should be) or used
//!   after it was freed stops the program at once instead of corrupting memory.

const std = @import("std");
const V = @import("value.zig");
const cow = @import("rc_cow.zig");
const Allocator = std.mem.Allocator;
const Value = V.Value;

/// The count of a value that is never freed (string literals, the empty string).
pub const immortal: u32 = std.math.maxInt(u32);

const Tag = enum(u32) { str = 0x52545352, list = 0x52544c49, map = 0x52544d41, obj = 0x52544f42, enum_ = 0x5254454e, err = 0x52544552, dead = 0xdeaddead };

pub const StrHdr = extern struct { rc: u32, tag: Tag, cap: u64 };

pub fn Box(comptime T: type) type {
    return struct { rc: u32, tag: Tag, val: T };
}

/// Boxes alive now; `rite` checks it is 0 at the end when RITE_LEAKCHECK is set.
pub var live: isize = 0;

/// The lowest stack address the interpreter may use; below it a deep walk stops with a panic
/// instead of overflowing. 0: not checked (unit tests run on the test runner's stack).
pub var stack_floor: usize = 0;

pub fn stackLow() bool {
    return stack_floor != 0 and @frameAddress() < stack_floor;
}

fn check(tag: Tag, want: Tag) void {
    if (std.debug.runtime_safety and tag != want) {
        if (tag == .dead) @panic("rite bug: a value was used after it was freed");
        @panic("rite bug: a value without its box (made without rc.new*)");
    }
}

// ---------- strings ----------

var empty_hdr: extern struct { h: StrHdr, b: [8]u8 } = .{ .h = .{ .rc = immortal, .tag = .str, .cap = 0 }, .b = undefined };

/// The empty Str (never freed).
pub fn emptyStr() []const u8 {
    return @as([*]const u8, @ptrCast(&empty_hdr.b))[0..0];
}

pub fn strHdr(s: []const u8) *StrHdr {
    const h: *StrHdr = @ptrCast(@alignCast(@constCast(s.ptr) - @sizeOf(StrHdr)));
    check(h.tag, .str);
    return h;
}

/// A new Str of `len` bytes (to be filled in by the caller) with room for `cap`.
pub fn allocStr(heap: Allocator, len: usize, cap: usize) Allocator.Error![]u8 {
    if (cap == 0) return @constCast(emptyStr());
    const mem = try heap.alignedAlloc(u8, .of(StrHdr), @sizeOf(StrHdr) + cap);
    const h: *StrHdr = @ptrCast(mem.ptr);
    h.* = .{ .rc = 1, .tag = .str, .cap = cap };
    live += 1;
    return (mem.ptr + @sizeOf(StrHdr))[0..len];
}

/// A Str made from `buf` without copying the text: `buf` was allocated from `heap` with the
/// alignment of `StrHdr`, its first `@sizeOf(StrHdr)` bytes are room for the header, and the
/// text follows. The Str takes `buf` over.
pub fn adoptStr(heap: Allocator, buf: []align(@alignOf(StrHdr)) u8) []const u8 {
    std.debug.assert(buf.len >= @sizeOf(StrHdr));
    return adoptStrLen(heap, buf, buf.len - @sizeOf(StrHdr));
}

/// `adoptStr` for a buffer whose text is shorter than its room: the text is the first `len`
/// bytes after the header, the rest is the Str's spare room (`concat` may use it).
pub fn adoptStrLen(heap: Allocator, buf: []align(@alignOf(StrHdr)) u8, len: usize) []const u8 {
    std.debug.assert(buf.len >= @sizeOf(StrHdr) + len);
    if (len == 0) {
        heap.free(buf);
        return emptyStr();
    }
    const h: *StrHdr = @ptrCast(buf.ptr);
    h.* = .{ .rc = 1, .tag = .str, .cap = buf.len - @sizeOf(StrHdr) };
    live += 1;
    return (buf.ptr + @sizeOf(StrHdr))[0..len];
}

/// A new Str holding a copy of `bytes`.
pub fn newStr(heap: Allocator, bytes: []const u8) Allocator.Error!Value {
    return .{ .str = try dupeStr(heap, bytes) };
}

pub fn dupeStr(heap: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const s = try allocStr(heap, bytes.len, bytes.len);
    @memcpy(s, bytes);
    return s;
}

/// A Str that is never freed: for string literals, made once each.
pub fn immortalStr(heap: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const s = try dupeStr(heap, bytes);
    if (s.len > 0) {
        strHdr(s).rc = immortal;
        live -= 1;
    }
    return s;
}

/// `a + b`, taking over `a` (the caller's reference to it is used up). When nothing else holds
/// `a` its spare room is used, and a new one gets twice the room it needs, so appending in a
/// loop is linear. `b` is only read.
pub fn concat(heap: Allocator, a: []const u8, b: []const u8) Allocator.Error![]const u8 {
    const len = a.len + b.len;
    if (a.ptr != emptyStr().ptr) {
        const h = strHdr(a);
        if (h.rc == 1 and h.cap >= len) {
            const buf = @constCast(a.ptr)[0..len];
            @memcpy(buf[a.len..], b);
            return buf;
        }
        const grow = h.rc == 1;
        const out = try allocStr(heap, len, if (grow) @max(len * 2, 32) else len);
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        release(heap, .{ .str = a });
        return out;
    }
    return dupeStr(heap, b);
}

fn freeStr(heap: Allocator, s: []const u8) void {
    const h = strHdr(s);
    h.tag = .dead;
    const base: [*]align(@alignOf(StrHdr)) u8 = @ptrCast(h);
    heap.free(base[0 .. @sizeOf(StrHdr) + h.cap]);
    live -= 1;
}

// ---------- boxes ----------

fn boxOf(comptime T: type, p: *const T) *Box(T) {
    return @constCast(@as(*const Box(T), @fieldParentPtr("val", p)));
}

fn newBox(comptime T: type, heap: Allocator, tag: Tag, val: T) Allocator.Error!*T {
    const b = try heap.create(Box(T));
    b.* = .{ .rc = 1, .tag = tag, .val = val };
    live += 1;
    return &b.val;
}

pub fn newList(heap: Allocator) Allocator.Error!Value {
    return .{ .list = try newBox(V.ListData, heap, .list, .empty) };
}

pub fn newListCap(heap: Allocator, n: usize) Allocator.Error!Value {
    const v = try newList(heap);
    errdefer release(heap, v);
    try v.list.ensureTotalCapacityPrecise(heap, n);
    return v;
}

pub fn newMap(heap: Allocator) Allocator.Error!Value {
    return .{ .map = try newBox(V.MapData, heap, .map, .empty) };
}

/// A struct value of type `ty` with `n` fields, all `.unit` until the caller sets them. The
/// fields live right after the box, in one allocation, when that takes no more room
/// (`fieldsInBox`): a 4-field struct takes 128 bytes, where a box and a separate field array
/// took 32 + 128.
pub fn newObj(heap: Allocator, ty: u32, n: usize) Allocator.Error!*V.Obj {
    if (!fieldsInBox(n)) {
        const fields = try heap.alloc(Value, n);
        errdefer heap.free(fields);
        @memset(fields, .unit);
        return newBox(V.Obj, heap, .obj, .{ .ty = ty, .visible = @intCast(n), .fields = fields });
    }
    const B = Box(V.Obj);
    const mem = try heap.alignedAlloc(u8, .of(B), objBytes(n));
    const b: *B = @ptrCast(mem.ptr);
    const fields: [*]Value = @ptrCast(@alignCast(mem.ptr + @sizeOf(B)));
    @memset(fields[0..n], .unit);
    b.* = .{ .rc = 1, .tag = .obj, .val = .{ .ty = ty, .visible = @intCast(n), .fields = fields[0..n] } };
    live += 1;
    return &b.val;
}

fn objBytes(n: usize) usize {
    comptime std.debug.assert(@sizeOf(Box(V.Obj)) % @alignOf(Value) == 0);
    return @sizeOf(Box(V.Obj)) + n * @sizeOf(Value);
}

/// Whether a struct of `n` fields keeps them in its box's block: when that block's slot is no
/// bigger than the box's and the fields' apart. The heap (std's SmpAllocator) rounds a block up
/// to a power of two up to 64 KiB and maps bigger ones by the page, so it depends on `n`: 4
/// fields fit in 128 bytes together (32 + 128 apart), 5 fit better apart (32 + 128, not 256).
pub fn fieldsInBox(n: usize) bool {
    return slotSize(objBytes(n)) <= slotSize(@sizeOf(Box(V.Obj))) + slotSize(n * @sizeOf(Value));
}

fn slotSize(len: usize) usize {
    if (len == 0) return 0;
    if (len > 64 * 1024) return std.mem.alignForward(usize, len, 4096);
    return @max(8, std.math.ceilPowerOfTwoAssert(usize, len));
}

/// An enum value; it takes over `fields` (allocated from `heap`, or empty), also when it fails.
pub fn newEnum(heap: Allocator, ty: u32, tag: u32, fields: []Value) Allocator.Error!Value {
    errdefer {
        for (fields) |f| release(heap, f);
        heap.free(fields);
    }
    return .{ .enum_ = try newBox(V.EnumVal, heap, .enum_, .{ .ty = ty, .tag = tag, .fields = fields }) };
}

/// The `e` of `err(e)`; it takes over `message` (a Str), also when it fails.
pub fn newErr(heap: Allocator, message: []const u8, kind: u8) Allocator.Error!Value {
    errdefer release(heap, .{ .str = message });
    return .{ .err = try newBox(V.Err, heap, .err, .{ .message = message, .kind = kind }) };
}

/// How many hold `v` (a box; immortal values give `immortal`, unboxed ones 1).
pub fn refCount(v: Value) u32 {
    return if (countOf(v)) |c| c.* else 1;
}

fn countOf(v: Value) ?*u32 {
    return switch (v) {
        .str => |s| if (s.ptr == emptyStr().ptr) null else &strHdr(s).rc,
        .list => |l| blk: {
            const b = boxOf(V.ListData, l);
            check(b.tag, .list);
            break :blk &b.rc;
        },
        .map => |m| blk: {
            const b = boxOf(V.MapData, m);
            check(b.tag, .map);
            break :blk &b.rc;
        },
        .struct_ => |o| blk: {
            const b = boxOf(V.Obj, o);
            check(b.tag, .obj);
            break :blk &b.rc;
        },
        .enum_ => |e| blk: {
            const b = boxOf(V.EnumVal, e);
            check(b.tag, .enum_);
            break :blk &b.rc;
        },
        .err => |e| blk: {
            const b = boxOf(V.Err, e);
            check(b.tag, .err);
            break :blk &b.rc;
        },
        else => null,
    };
}

/// `v` (just made) is never freed: for values made once and kept for good.
pub fn makeImmortal(v: Value) void {
    if (countOf(v)) |c| {
        if (c.* != immortal) {
            c.* = immortal;
            live -= 1;
        }
    }
}

/// One more place holds `v`; gives `v` back.
pub fn retain(v: Value) Value {
    if (countOf(v)) |rc| {
        if (rc.* != immortal) rc.* += 1;
    }
    return v;
}

/// True when `v` is held by one place only, so it may be changed in place.
pub fn unique(v: Value) bool {
    const rc = countOf(v) orelse return true;
    return rc.* == 1;
}

/// One place less holds `v`; frees it (and whatever only it held) at zero.
pub fn release(heap: Allocator, v: Value) void {
    if (!drop(v)) return;
    // boxes whose count reached zero, still to be freed: a list, not recursion
    var todo: std.ArrayList(Value) = .empty;
    defer todo.deinit(heap);
    var cur: ?Value = v;
    while (cur) |x| {
        freeOne(heap, x, &todo);
        cur = todo.pop();
    }
}

/// Take one away; true when it reached zero.
fn drop(v: Value) bool {
    const rc = countOf(v) orelse return false;
    if (rc.* == immortal) return false;
    rc.* -= 1;
    return rc.* == 0;
}

fn dropChild(heap: Allocator, c: Value, todo: *std.ArrayList(Value)) void {
    if (!drop(c)) return;
    // a Str has no parts: free it now; anything else waits its turn (out of memory: it leaks)
    if (c == .str) return freeStr(heap, c.str);
    todo.append(heap, c) catch {};
}

fn freeOne(heap: Allocator, v: Value, todo: *std.ArrayList(Value)) void {
    switch (v) {
        .str => |s| freeStr(heap, s),
        .list => |l| {
            for (l.items) |c| dropChild(heap, c, todo);
            l.deinit(heap);
            destroy(V.ListData, heap, l);
        },
        .map => |m| {
            for (m.keys(), m.values()) |k, c| {
                if (k == .str) dropChild(heap, .{ .str = k.str }, todo);
                dropChild(heap, c, todo);
            }
            m.deinit(heap);
            destroy(V.MapData, heap, m);
        },
        .struct_ => |o| {
            for (o.fields) |c| dropChild(heap, c, todo);
            if (!fieldsInBox(o.fields.len)) {
                heap.free(o.fields);
                return destroy(V.Obj, heap, o);
            }
            const b = boxOf(V.Obj, o);
            b.tag = .dead;
            const mem: [*]align(@alignOf(Box(V.Obj))) u8 = @ptrCast(b);
            heap.free(mem[0..objBytes(o.fields.len)]);
            live -= 1;
        },
        .enum_ => |e| {
            for (e.fields) |c| dropChild(heap, c, todo);
            if (e.fields.len > 0) heap.free(e.fields);
            destroy(V.EnumVal, heap, e);
        },
        .err => |e| {
            dropChild(heap, .{ .str = e.message }, todo);
            destroy(V.Err, heap, e);
        },
        else => {},
    }
}

fn destroy(comptime T: type, heap: Allocator, p: *const T) void {
    const b = boxOf(T, p);
    b.tag = .dead;
    heap.destroy(b);
    live -= 1;
}

// ---------- copy-on-write ----------

/// While `sort_by_key` computes its keys it watches the boxes on the way to the list it sorts:
/// making one of them its place's own (`unique*`, the first step of every change) marks it in
/// `watched_hit`. A held box has one more count meanwhile, so it can't be freed and a change
/// copies it instead of touching it. Sorts inside a key stack their boxes on top.
pub const max_watched = 256;
pub var watched: [max_watched]Value = undefined;
pub var watched_hit: [max_watched]bool = undefined;
var watched_held: [max_watched]bool = undefined;
pub var watched_len: usize = 0;

/// Watch `v` (held: one more count until `unwatch`); false when the list is full.
pub fn watch(v: Value, hold: bool) bool {
    if (watched_len == max_watched) return false;
    watched[watched_len] = if (hold) retain(v) else v;
    watched_held[watched_len] = hold;
    watched_hit[watched_len] = false;
    watched_len += 1;
    return true;
}

/// Stop watching the boxes from `base` on; true if any of them was changed meanwhile.
pub fn unwatch(heap: Allocator, base: usize) bool {
    var hit = false;
    while (watched_len > base) {
        watched_len -= 1;
        hit = hit or watched_hit[watched_len];
        if (watched_held[watched_len]) release(heap, watched[watched_len]);
    }
    return hit;
}

// making a place's box its own before a change: rc_cow.zig
pub const uniqueList = cow.uniqueList;
pub const uniqueMap = cow.uniqueMap;
pub const uniqueObj = cow.uniqueObj;

"""Source edits applied only to cache copies of the pinned tree."""
from pathlib import Path
import shutil


def edit(file, before, after):
    text = file.read_text()
    assert text.count(before) == 1, (file.name, before)
    file.write_text(text.replace(before, after))


def prepend(file, text):
    source = file.read_text()
    at = source.index('const std = ')
    file.write_text(source[:at] + text + source[at:])


def own_strings(src):
    rc = src / "rc.zig"
    prepend(rc, '''pub fn adoptCapacity(heap: Allocator, bytes: []align(@alignOf(StrHdr)) u8, len: usize) []const u8 {
    if (len == 0) {
        heap.free(bytes);
        return emptyStr();
    }
    const h: *StrHdr = @ptrCast(bytes.ptr);
    h.* = .{ .rc = 1, .tag = .str, .cap = @intCast(bytes.len - @sizeOf(StrHdr)) };
    live += 1;
    return bytes[@sizeOf(StrHdr)..][0..len];
}

''')
    enc = src / "lib/json_encode.zig"
    edit(enc, '    var aw: Writer.Allocating = .init(c.it.tmp);', '''    var aw: Writer.Allocating = .initAligned(c.it.heap, .of(box.StrHdr));
    defer aw.deinit();
    try aw.ensureTotalCapacity(64);
    aw.writer.end = @sizeOf(box.StrHdr);''')
    edit(enc, '    return c.text(aw.written());', '''    var owned = aw.toArrayListAligned(.of(box.StrHdr));
    const len = owned.items.len - @sizeOf(box.StrHdr);
    const mem = owned.allocatedSlice();
    return .{ .str = box.adoptCapacity(c.it.heap, mem, len) };''')


def read_owned(src):
    file = src / "lib/fs.zig"
    edit(file, '        .fs_read => return c.text(try readText(c, c.str(0), false)),',
         '        .fs_read => return readOwned(c, c.str(0)),')
    prepend(file, '''fn readOwned(c: *Ctx, path: []const u8) RunError!Value {
    const fd = try openRead(c, path);
    defer _ = linux.close(fd);
    const heap = c.it.heap;
    const prefix = @sizeOf(box.StrHdr);
    const limit = 1 << 30;
    var buf: std.array_list.Aligned(u8, .of(box.StrHdr)) = .empty;
    errdefer buf.deinit(heap);
    var st: linux.Statx = undefined;
    const known = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) == .SUCCESS and st.mask.SIZE;
    if (known and st.size > limit) return cx.tooBig(c);
    const cap: usize = if (known and st.size > 0) @intCast(st.size + 1) else 16 * 1024;
    try buf.ensureTotalCapacityPrecise(heap, prefix + cap);
    buf.items.len = prefix;
    while (true) {
        try buf.ensureUnusedCapacity(heap, 1);
        const dest = buf.unusedCapacitySlice();
        const result = linux.read(fd, dest.ptr, @min(dest.len, limit + prefix + 1 - buf.items.len));
        if (linux.errno(result) == .INTR) continue;
        const n = try c.sys(result);
        if (n == 0) break;
        buf.items.len += n;
        if (buf.items.len - prefix > limit) return cx.tooBig(c);
    }
    const bytes = buf.items[prefix..];
    if (firstBadUtf8(bytes)) |at| {
        return c.fail(.invalid, "the file isn't valid UTF-8 text (bad byte at offset {d}); `fs.read_lossy` reads it anyway", .{at});
    }
    return .{ .str = box.adoptCapacity(heap, buf.allocatedSlice(), bytes.len) };
}

''')


def scoped_strings(src):
    file = src / "lib/json.zig"
    edit(file, '    // one byte-order', '    defer d.deinit();\n    // one byte-order')
    edit(file, '    fn tmp(d: *Dec) Allocator {', '''    // The key at an ancestor depth may still be in its duplicate set or in the error path.
    const KeyScratch = struct {
        seen: std.StringHashMapUnmanaged(void) = .empty,
        text: std.heap.ArenaAllocator,
    };

    fn deinit(d: *Dec) void {
        d.escaped_value.deinit(d.heap());
        for (d.keys.items) |*depth| depth.text.deinit();
    }

    fn tmp(d: *Dec) Allocator {''')
    edit(file, '    keys: std.ArrayList(std.StringHashMapUnmanaged(void)) = .empty,',
         '    keys: std.ArrayList(KeyScratch) = .empty,\n    escaped_value: std.ArrayList(u8) = .empty,')
    edit(file, 'fn string(d: *Dec) EvalError![]const u8 {', '''fn string(d: *Dec, comptime key: bool) EvalError![]const u8 {
        const a = if (key) d.keys.items[d.depth - 1].text.allocator() else d.heap();''')
    edit(file, '        var out: std.ArrayList(u8) = .empty;', '''        var key_bytes: std.ArrayList(u8) = .empty;
        const out = if (key) &key_bytes else &d.escaped_value;
        out.clearRetainingCapacity();''')
    edit(file, 'try out.appendSlice(d.tmp(), d.s[run_start..d.i]);\n            try d.escape(&out);',
         'try out.appendSlice(a, d.s[run_start..d.i]);\n            try d.escape(a, out);')
    edit(file, 'try out.appendSlice(d.tmp(), d.s[run_start..end]);',
         'try out.appendSlice(a, d.s[run_start..end]);')
    edit(file, 'fn escape(d: *Dec, out:', 'fn escape(d: *Dec, a: Allocator, out:')
    edit(file, 'out.append(d.tmp(), b)', 'out.append(a, b)')
    edit(file, 'out.appendSlice(d.tmp(), buf[0..n])', 'out.appendSlice(a, buf[0..n])')
    edit(file, '''        if (d.keys.items.len < d.depth) try d.keys.append(d.tmp(), .empty);
        d.keys.items[d.depth - 1].clearRetainingCapacity();''', '''        if (d.keys.items.len < d.depth) try d.keys.append(d.tmp(), .{ .text = .init(d.heap()) });
        const depth = &d.keys.items[d.depth - 1];
        depth.seen.clearRetainingCapacity();
        _ = depth.text.reset(.{ .retain_with_limit = 4096 });''')
    edit(file, 'const k = try d.string();', 'const k = try d.string(true);')
    file.write_text(file.read_text().replace('d.string()', 'd.string(false)').replace(
        'd.keys.items[d.depth - 1].getOrPut(', 'd.keys.items[d.depth - 1].seen.getOrPut('))


def share_keys(src):
    file = src / "lib/json.zig"
    edit(file, '    // one byte-order', '''    defer for (d.map_keys) |s| if (s) |str| {
        c.it.release(.{ .str = str });
    };
    // one byte-order''')
    edit(file, '    keys: std.ArrayList(std.StringHashMapUnmanaged(void)) = .empty,',
         '    map_keys: [64]?[]const u8 = @splat(null),\n    keys: std.ArrayList(std.StringHashMapUnmanaged(void)) = .empty,')
    edit(file, '    fn tmp(d: *Dec) Allocator {', '''    fn shareMapKey(d: *Dec, text: []const u8) Allocator.Error![]const u8 {
        if (text.len > 32) return box.dupeStr(d.heap(), text);
        const index = std.hash.Wyhash.hash(0, text) & (d.map_keys.len - 1);
        const slot = &d.map_keys[index];
        if (slot.*) |old| {
            if (std.mem.eql(u8, old, text)) return box.retain(.{ .str = old }).str;
        }
        const owned = try box.dupeStr(d.heap(), text);
        if (slot.*) |old| d.c.it.release(.{ .str = old });
        slot.* = box.retain(.{ .str = owned }).str;
        return owned;
    }

    fn tmp(d: *Dec) Allocator {''')
    edit(file, '.str => .{ .str = try box.dupeStr(d.heap(), k.text) },',
         '.str => .{ .str = try d.shareMapKey(k.text) },')
    edit(file, '''        const gop = try d.keys.items[d.depth - 1].getOrPut(d.tmp(), k);
        if (gop.found_existing) return d.wrong(at, "", "duplicate key {f}", .{Quoted{ .s = k }});
        return .{ .text = k, .at = at };
    }''', '''        return .{ .text = k, .at = at };
    }

    fn checkKey(d: *Dec, k: Key) EvalError!void {
        const gop = try d.keys.items[d.depth - 1].getOrPut(d.tmp(), k.text);
        if (gop.found_existing) return d.duplicate(k);
    }

    fn duplicate(d: *Dec, k: Key) EvalError {
        return d.wrong(k.at, "", "duplicate key {f}", .{Quoted{ .s = k.text }});
    }''')
    edit(file, '            if (fi) |i| {', '            if (fi) |i| {\n                if (obj.fields[i] != .unit) return d.duplicate(k);')
    edit(file, '                // a key nothing reads', '                try d.checkKey(k);\n                // a key nothing reads')
    edit(file, '            const key: V.Key', '            try d.checkKey(k);\n            const key: V.Key')
    edit(file, '''                while (try d.nextKey(first)) |k| : (first = false) {
                    try d.path''', '''                while (try d.nextKey(first)) |k| : (first = false) {
                    try d.checkKey(k);
                    try d.path''')
    edit(src / "lib/json_encode.zig", '.{ .key = try e.c.it.tmp.dupe(u8, name) }', '.{ .key = name }')


def compact_lists(src):
    file = src / "lib/json.zig"
    edit(file, '''        var n: usize = 0;
        while (try d.nextItem(n == 0)) : (n += 1) {
            try d.path.append(d.tmp(), .{ .index = n });
            const item = try d.value(et);
            _ = d.path.pop();
            v.list.append(d.heap(), item) catch |err| {
                d.c.it.release(item);
                return err;
            };
        }
        return v;''', '''        var small: [8]Value = undefined;
        var n: usize = 0;
        errdefer if (v.list.items.len == 0) {
            for (small[0..@min(n, small.len)]) |item| d.c.it.release(item);
        };
        while (try d.nextItem(n == 0)) : (n += 1) {
            try d.path.append(d.tmp(), .{ .index = n });
            const item = try d.value(et);
            _ = d.path.pop();
            errdefer d.c.it.release(item);
            if (n < small.len) {
                small[n] = item;
            } else {
                if (n == small.len) try v.list.appendSlice(d.heap(), &small);
                try v.list.append(d.heap(), item);
            }
        }
        if (n <= small.len) {
            try v.list.ensureTotalCapacityPrecise(d.heap(), n);
            v.list.appendSliceAssumeCapacity(small[0..n]);
        }
        return v;''')


def compact_boxes(src):
    rc = src / "rc.zig"
    edit(rc, '''    const fields = try heap.alloc(Value, n);
    @memset(fields, .unit);
    return newBox(V.Obj, heap, .obj, .{ .ty = ty, .fields = fields });''', '''    const B = Box(V.Obj);
    const mem = try heap.alignedAlloc(u8, .of(B), @sizeOf(B) + n * @sizeOf(Value));
    const b: *B = @ptrCast(mem.ptr);
    const fields: [*]Value = @ptrCast(mem.ptr + @sizeOf(B));
    @memset(fields[0..n], .unit);
    b.* = .{ .rc = 1, .tag = .obj, .val = .{ .ty = ty, .fields = fields[0..n] } };
    live += 1;
    return &b.val;''')
    edit(rc, '''            heap.free(o.fields);
            destroy(V.Obj, heap, o);''', '''            const B = Box(V.Obj);
            const b = boxOf(V.Obj, o);
            b.tag = .dead;
            const base: [*]align(@alignOf(B)) u8 = @ptrCast(b);
            heap.free(base[0 .. @sizeOf(B) + o.fields.len * @sizeOf(Value)]);
            live -= 1;''')
    file = src / "lib/json.zig"
    edit(file, '            const gop = try v.map.getOrPut(d.heap(), key);', '''            if (v.map.count() == 0) try v.map.entries.setCapacity(d.heap(), 1);
            const gop = try v.map.getOrPut(d.heap(), key);''')


def small_header(src):
    file = src / "rc.zig"
    edit(file, 'pub const StrHdr = extern struct { rc: u32, tag: Tag, cap: u64 };', '''pub const StrHdr = if (std.debug.runtime_safety)
    extern struct { rc: u32, tag: Tag, cap: u64 }
else
    extern struct { rc: u32, cap: u32 };

fn strHeader(cap: usize, refs: u32) StrHdr {
    if (std.debug.runtime_safety) return .{ .rc = refs, .tag = .str, .cap = cap };
    return .{ .rc = refs, .cap = @intCast(cap) };
}''')
    text = file.read_text().replace('.{ .rc = immortal, .tag = .str, .cap = 0 }', 'strHeader(0, immortal)')
    text = text.replace('    check(h.tag, .str);', '    if (std.debug.runtime_safety) check(h.tag, .str);')
    text = text.replace('    h.tag = .dead;', '    if (std.debug.runtime_safety) h.tag = .dead;')
    text = text.replace('    if (cap == 0)', '    if (cap > std.math.maxInt(u32)) return error.OutOfMemory;\n    if (cap == 0)')
    text = text.replace('.{ .rc = 1, .tag = .str, .cap = cap }', 'strHeader(cap, 1)')
    text = text.replace('.{ .rc = 1, .tag = .str, .cap = @intCast(bytes.len - @sizeOf(StrHdr)) }',
                        'strHeader(bytes.len - @sizeOf(StrHdr), 1)')
    file.write_text(text)


def profile(src, research):
    shutil.copyfile(research / "profile.zig", src / "mem_profile.zig")
    edit(src / "main.zig", '        .heap = std.heap.smp_allocator,',
         '        .heap = @import("mem_profile.zig").allocator,')
    edit(src / "stdlib_run.zig", '    return run(&c) catch', '''    const result = run(&c) catch''')
    edit(src / "stdlib_run.zig", '''        else => |x| x,
    };
}''', '''        else => |x| x,
    };
    @import("mem_profile.zig").after(&c, result);
    return result;
}''')
    edit(src / "lib/json_encode.zig", '    var aw: Writer.Allocating = .init(c.it.tmp);', '''    const p = @import("../mem_profile.zig");
    var tracker: p.WriterTracker = .{ .inner = c.it.tmp };
    var aw: Writer.Allocating = .init(tracker.allocator());
    tracker.end = &aw.writer.end;''')
    edit(src / "lib/json_encode.zig", '    return c.text(aw.written());', '''    p.report("encode-before-copy", c.it.tmp_arena.?, .{ aw.writer.end, aw.writer.buffer.len, tracker.abandoned, tracker.copied });
    return c.text(aw.written());''')
    edit(src / "lib/ctx.zig", '    return list.items;\n}', '''    @import("../mem_profile.zig").report("read-before-copy", c.it.tmp_arena.?, .{ list.items.len, list.capacity, 0, 0 });
    return list.items;
}''')
    file = src / "lib/json.zig"
    edit(file, '        try out.appendSlice(d.tmp(), d.s[run_start..end]);\n        return out.items;',
         '        try out.appendSlice(d.tmp(), d.s[run_start..end]);\n        @import("../mem_profile.zig").escaped += out.capacity;\n        return out.items;')


def patch(src: Path, variant, research):
    if variant in {"owned", "statx", "all"}:
        own_strings(src)
    if variant in {"statx", "all"}:
        read_owned(src)
    if variant in {"keys", "all", "profile-keys"}:
        share_keys(src)
    if variant in {"scoped", "all"}:
        scoped_strings(src)
    if variant in {"lists", "all"}:
        compact_lists(src)
    if variant in {"boxes", "all"}:
        compact_boxes(src)
    if variant in {"header", "all"}:
        small_header(src)
    if variant in {"profile", "profile-keys"}:
        profile(src, research)

//! `regex`: the library side of rite's regular expressions (the engine is `src/regex/`).
//!
//! - `regex.compile(p)` checks and compiles the pattern (kind `invalid` with the byte, what is
//!   wrong and the fix) and gives a `regex.Pattern { source }`; its program is kept in the
//!   interpreter's cache (`regex_cache.zig`), found again by each method by the source.
//! - A `regex.Match` holds `start`, `end`, `text` (what `==` compares and printing shows), and
//!   two hidden fields: the groups' offsets and the pattern's source (for `named`). Groups
//!   never reach outside the match (rite has no lookaround), so their offsets are kept relative
//!   to `start`, as 4-byte numbers in one small Str, and their text is cut from `text`.
//! - Every call has a work budget (kind `limit` past it, `regex.zig` `budget`); `find_all` and
//!   `split` give back at most 1 GiB of values, `replace` and `replace_expand` at most 1 GiB of
//!   text (also `limit`).
//! - `m.group(i)` / `m.span(i)` with a group the pattern doesn't have, or `m.named(n)` with a name
//!   it doesn't have, is a bug in the program (it stops), not an empty result.

const std = @import("std");
const V = @import("../value.zig");
const box = @import("../rc.zig");
const cx = @import("ctx.zig");
const rx = @import("../regex/regex.zig");
const ops = @import("../regex/ops.zig");
const Cache = @import("regex_cache.zig").Cache;

const Value = V.Value;
const Ctx = cx.Ctx;
const RunError = cx.RunError;

/// Hidden fields of a `regex.Match`, after the three a program sees.
const f_caps = 3;
const f_source = 4;
const match_fields = 5;
const visible_fields = 3;
/// a group that took no part, in the offsets Str
const no_group = std.math.maxInt(u32);

/// Run `regex` function or `regex.Pattern` / `regex.Match` method `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    // the VM's scratch memory over the cache's limit goes back after each call
    defer if (c.it.regex_cache) |r| r.trim();
    return call(c);
}

fn call(c: *Ctx) RunError!Value {
    switch (c.id) {
        .regex_compile => {
            _ = try program(c, c.str(0));
            const obj = try box.newObj(c.it.heap, c.it.prog.lib.regex_pattern_struct, 1);
            obj.fields[0] = box.retain(c.args[0]);
            return .{ .struct_ = obj };
        },
        .regex_escape => return c.text(try rx.escape(c.it.tmp, c.str(0))),
        .re_is_match => {
            const r = try pattern(c);
            return .{ .bool_ = r.isMatch(c.str(1)) catch return limitAt(c, r) };
        },
        .re_find => {
            const r = try pattern(c);
            const m = (r.findOnce(c.str(1), true) catch return limitAt(c, r)) orelse return .none;
            return newMatch(c, m, r.ngroups());
        },
        .re_find_all => {
            const r = try pattern(c);
            const heap = c.it.heap;
            const out = try box.newList(heap);
            errdefer box.release(heap, out);
            var used: usize = 0;
            var it = r.iter(c.str(1), true);
            while (it.next() catch return limitAt(c, r)) |m| {
                used +|= matchBytes(m, r.ngroups());
                if (used > ops.max_result_bytes) return tooBig(c, "matches");
                const v = try newMatch(c, m, r.ngroups());
                out.list.append(heap, v) catch |e| {
                    box.release(heap, v);
                    return e;
                };
            }
            return out;
        },
        .re_replace, .re_replace_expand => {
            const r = try pattern(c);
            const heap = c.it.heap;
            // the result Str's header goes in front, so the buffer becomes the Str as it is
            var out: ops.Out = .empty;
            defer out.deinit(heap);
            try out.appendNTimes(heap, 0, @sizeOf(box.StrHdr));
            if (c.id == .re_replace) {
                ops.replace(heap, &out, r, c.str(1), c.str(2), ops.max_output) catch |e| return opError(c, r, e);
            } else {
                const t = switch (try ops.Template.parse(c.it.tmp, r.p, c.str(2))) {
                    .ok => |t| t,
                    .bad => |b| return c.fail(.invalid, "{s} (template byte {d}); {s}", .{ b.msg, b.start, b.fix }),
                };
                ops.replaceExpand(heap, &out, r, c.str(1), t, ops.max_output) catch |e| return opError(c, r, e);
            }
            return .{ .str = box.adoptStr(heap, try out.toOwnedSlice(heap)) };
        },
        .re_split => {
            const r = try pattern(c);
            const heap = c.it.heap;
            const out = try box.newList(heap);
            errdefer box.release(heap, out);
            var used: usize = 0;
            var sp: ops.Split = .init(r, c.str(1));
            while (sp.next() catch return limitAt(c, r)) |f| {
                used +|= @sizeOf(Value) + strBytes(f.len);
                if (used > ops.max_result_bytes) return tooBig(c, "fields");
                const v = try c.text(f);
                out.list.append(heap, v) catch |e| {
                    box.release(heap, v);
                    return e;
                };
            }
            return out;
        },
        .match_group, .match_span => {
            const o = c.args[0].struct_;
            const g = try groupArg(c, o);
            const s, const e = groupAt(o, g) orelse return .none;
            if (c.id == .match_group) {
                const text = o.fields[2].str;
                if (s == 0 and e == text.len) return box.retain(o.fields[2]);
                return c.text(text[s..e]);
            }
            const start: usize = @intCast(o.fields[0].int);
            const sp = try box.newObj(c.it.heap, c.it.prog.lib.regex_span_struct, 2);
            sp.fields[0] = .{ .int = @intCast(start + s) };
            sp.fields[1] = .{ .int = @intCast(start + e) };
            return .{ .struct_ = sp };
        },
        .match_named => {
            const o = c.args[0].struct_;
            const r = try program(c, o.fields[f_source].str);
            const name = c.str(1);
            const g = r.p.groupIndex(name) orelse {
                var names: std.ArrayList(u8) = .empty;
                for (r.p.names) |n| if (n) |x| names.print(c.it.tmp, "{s}`{s}`", .{ if (names.items.len > 0) ", " else "", x }) catch {};
                if (names.items.len == 0) return c.panic("the pattern has no named groups; name one with `(?P<{s}>...)`, or use `group(i)`", .{name});
                return c.panic("the pattern has no group named `{s}`; its names are {s}", .{ name, names.items });
            };
            const s, const e = groupAt(o, g) orelse return .none;
            return c.text(o.fields[2].str[s..e]);
        },
        else => unreachable,
    }
}

fn cache(c: *Ctx) std.mem.Allocator.Error!*Cache {
    if (c.it.regex_cache) |r| return r;
    const r = try c.it.a.create(Cache);
    r.* = Cache.init(c.it.heap);
    c.it.regex_cache = r;
    return r;
}

/// The compiled `source` (a pattern's): a bad one fails `regex.compile` with kind `invalid`.
fn program(c: *Ctx, source: []const u8) RunError!*rx.Regex {
    return switch (try (try cache(c)).get(source, c.it.tmp)) {
        .ok => |r| r,
        .err => |e| c.fail(.invalid, "{s} (pattern byte {d}); {s}", .{ e.msg, e.start, e.fix }),
    };
}

/// The receiver's compiled program.
fn pattern(c: *Ctx) RunError!*rx.Regex {
    return program(c, c.args[0].struct_.fields[0].str);
}

/// About what a Str of `n` bytes takes: its header, rounded up to the allocator's size class
/// (powers of two up to 64 KiB, then pages).
fn strBytes(n: usize) usize {
    if (n == 0) return 0;
    return allocBytes(@sizeOf(box.StrHdr) + n);
}

fn allocBytes(n: usize) usize {
    return if (n <= 64 << 10) std.math.ceilPowerOfTwoAssert(usize, @max(n, 16)) else std.mem.alignForward(usize, n, 4096);
}

/// About what one match in a `find_all` result takes: its box and fields, its text, its group
/// offsets, and its place in the list.
fn matchBytes(m: []const usize, ngroups: u32) usize {
    const caps: usize = if (ngroups > 0) strBytes(8 * @as(usize, ngroups)) else 0;
    return allocBytes(@sizeOf(box.Box(V.Obj))) + allocBytes(match_fields * @sizeOf(Value)) + strBytes(m[1] - m[0]) + caps + @sizeOf(Value);
}

fn newMatch(c: *Ctx, m: []const usize, ngroups: u32) RunError!Value {
    const heap = c.it.heap;
    const hay = c.args[1].str;
    const o = try box.newObj(heap, c.it.prog.lib.regex_match_struct, match_fields);
    o.visible = visible_fields;
    const v: Value = .{ .struct_ = o };
    errdefer box.release(heap, v);
    o.fields[0] = .{ .int = @intCast(m[0]) };
    o.fields[1] = .{ .int = @intCast(m[1]) };
    o.fields[2] = try c.text(hay[m[0]..m[1]]);
    o.fields[f_source] = box.retain(c.args[0].struct_.fields[0]);
    o.fields[f_caps] = .none;
    if (ngroups > 0 and m.len > 2) {
        if (m[1] - m[0] >= no_group) return c.fail(.limit, "a match with groups can be at most {d} bytes long", .{no_group - 1});
        const caps = try box.allocStr(heap, 8 * @as(usize, ngroups), 8 * @as(usize, ngroups));
        for (m[2..], 0..) |s, i| std.mem.writeInt(u32, caps[4 * i ..][0..4], if (s == rx.none) no_group else @intCast(s - m[0]), .little);
        o.fields[f_caps] = .{ .str = caps };
    }
    return v;
}

fn ngroupsOf(o: *const V.Obj) usize {
    return if (o.fields[f_caps] == .none) 0 else o.fields[f_caps].str.len / 8;
}

/// The group index argument, checked against the pattern's groups.
fn groupArg(c: *Ctx, o: *const V.Obj) RunError!usize {
    const i = c.args[1].int;
    const n = ngroupsOf(o);
    if (i < 0 or i > n) {
        if (n == 0) return c.panic("the pattern has no groups; `{s}(0)` is the whole match", .{if (c.id == .match_group) "group" else "span"});
        return c.panic("the pattern has {d} group(s): use 1 to {d}, or 0 for the whole match", .{ n, n });
    }
    return @intCast(i);
}

/// Byte offsets of group `g` (0: the whole match) inside the match's text, or null when it
/// took no part.
fn groupAt(o: *const V.Obj, g: usize) ?struct { usize, usize } {
    if (g == 0) return .{ 0, o.fields[2].str.len };
    const caps = o.fields[f_caps].str;
    const s = std.mem.readInt(u32, caps[8 * (g - 1) ..][0..4], .little);
    if (s == no_group) return null;
    return .{ s, std.mem.readInt(u32, caps[8 * (g - 1) + 4 ..][0..4], .little) };
}

fn opError(c: *Ctx, r: *rx.Regex, e: ops.Error) RunError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Limit => limitAt(c, r),
        error.TooLong => c.fail(.limit, "the result would be over {d} bytes (1 GiB)", .{ops.max_output}),
    };
}

fn limitAt(c: *Ctx, r: *const rx.Regex) RunError {
    const len = c.str(1).len;
    return c.fail(.limit, "the search took {d} steps, over its budget of {d} for {d} bytes ({d} instructions): " ++
        "the pattern is too big for this text, or each search rescans the rest of the text; bound the part that runs on (`[^\\n]{{0,200}}` instead of `.*`), use a smaller pattern, or search each line on its own", .{ r.vm.work, r.vm.limit, len, r.p.insts.len });
}

fn tooBig(c: *Ctx, what: []const u8) RunError {
    return c.fail(.limit, "the {s} would take more than {d} bytes (1 GiB); split the text into parts first", .{ what, ops.max_result_bytes });
}

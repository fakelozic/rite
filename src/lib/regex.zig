//! `regex`: the library side of rite's regular expressions (the engine is `src/regex/`).
//!
//! - `regex.compile(p)` checks and compiles the pattern (kind `invalid` with the byte, what is
//!   wrong and the fix) and gives a `regex.Pattern { source }`; its program is kept in the
//!   interpreter's cache (`regex_cache.zig`), found again by each method by the source.
//! - A `regex.Match` holds `start`, `end`, `text`, and three hidden fields: the text searched
//!   (shared, not copied), each group's offsets (an Int list, -1 when a group took no part;
//!   `none` when the pattern has no groups) and the pattern's source (for `named`).
//! - `find_all`, `replace`, `replace_expand` and `split` walk every match under one work budget
//!   (kind `limit` past it), at most 2^24 results and 1 GiB of new text (also `limit`).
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
const f_hay = 3;
const f_caps = 4;
const f_source = 5;
const match_fields = 6;

/// Run `regex` function or `regex.Pattern` / `regex.Match` method `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    switch (c.id) {
        .regex_compile => {
            _ = try program(c, c.str(0));
            const obj = try box.newObj(c.it.heap, c.it.prog.lib.regex_pattern_struct, 1);
            obj.fields[0] = box.retain(c.args[0]);
            return .{ .struct_ = obj };
        },
        .regex_escape => return c.text(try rx.escape(c.it.tmp, c.str(0))),
        .re_is_match => return .{ .bool_ = (try pattern(c)).isMatch(c.str(1)) },
        .re_find => {
            const r = try pattern(c);
            const m = r.findOnce(c.str(1), true) orelse return .none;
            return newMatch(c, m, r.ngroups());
        },
        .re_find_all => {
            const r = try pattern(c);
            const out = try box.newList(c.it.heap);
            errdefer box.release(c.it.heap, out);
            var it = r.iter(c.str(1), true);
            while (it.next() catch return limit(c, &it)) |m| {
                if (out.list.items.len >= ops.max_results) return tooMany(c, "matches");
                const v = try newMatch(c, m, r.ngroups());
                out.list.append(c.it.heap, v) catch |e| {
                    box.release(c.it.heap, v);
                    return e;
                };
            }
            return out;
        },
        .re_replace, .re_replace_expand => {
            const r = try pattern(c);
            var out: std.ArrayList(u8) = .empty;
            if (c.id == .re_replace) {
                ops.replace(c.it.tmp, &out, r, c.str(1), c.str(2)) catch |e| return opError(c, r, e);
            } else {
                const t = switch (try ops.Template.parse(c.it.tmp, r.p, c.str(2))) {
                    .ok => |t| t,
                    .bad => |b| return c.fail(.invalid, "{s} (template byte {d}); {s}", .{ b.msg, b.start, b.fix }),
                };
                ops.replaceExpand(c.it.tmp, &out, r, c.str(1), t) catch |e| return opError(c, r, e);
            }
            return c.text(out.items);
        },
        .re_split => {
            const r = try pattern(c);
            var fields: std.ArrayList([]const u8) = .empty;
            ops.split(c.it.tmp, &fields, r, c.str(1)) catch |e| return opError(c, r, e);
            return cx.newStrList(c, fields.items);
        },
        .match_group, .match_span => {
            const o = c.args[0].struct_;
            const g = try groupArg(c, o);
            const s, const e = groupAt(o, g) orelse return .none;
            if (c.id == .match_group) return c.text(o.fields[f_hay].str[s..e]);
            const sp = try box.newObj(c.it.heap, c.it.prog.lib.regex_span_struct, 2);
            sp.fields[0] = .{ .int = @intCast(s) };
            sp.fields[1] = .{ .int = @intCast(e) };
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
            return c.text(o.fields[f_hay].str[s..e]);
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

fn newMatch(c: *Ctx, m: []const usize, ngroups: u32) RunError!Value {
    const heap = c.it.heap;
    const hay = c.args[1].str;
    const o = try box.newObj(heap, c.it.prog.lib.regex_match_struct, match_fields);
    const v: Value = .{ .struct_ = o };
    errdefer box.release(heap, v);
    o.fields[0] = .{ .int = @intCast(m[0]) };
    o.fields[1] = .{ .int = @intCast(m[1]) };
    o.fields[2] = try c.text(hay[m[0]..m[1]]);
    o.fields[f_hay] = box.retain(c.args[1]);
    o.fields[f_source] = box.retain(c.args[0].struct_.fields[0]);
    if (ngroups > 0 and m.len > 2) {
        const caps = try box.newListCap(heap, 2 * ngroups);
        o.fields[f_caps] = caps;
        for (m[2..]) |s| caps.list.appendAssumeCapacity(.{ .int = if (s == rx.none) -1 else @intCast(s) });
    } else o.fields[f_caps] = .none;
    return v;
}

fn ngroupsOf(o: *const V.Obj) usize {
    return if (o.fields[f_caps] == .none) 0 else o.fields[f_caps].list.items.len / 2;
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

/// Byte offsets of group `g` (0: the whole match), or null when it took no part.
fn groupAt(o: *const V.Obj, g: usize) ?struct { usize, usize } {
    if (g == 0) return .{ @intCast(o.fields[0].int), @intCast(o.fields[1].int) };
    const caps = o.fields[f_caps].list.items;
    const s = caps[2 * (g - 1)].int;
    if (s < 0) return null;
    return .{ @intCast(s), @intCast(caps[2 * (g - 1) + 1].int) };
}

fn opError(c: *Ctx, r: *rx.Regex, e: ops.Error) RunError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Limit => limitAt(c, r),
        error.TooMany => tooMany(c, if (c.id == .re_split) "fields" else "matches"),
        error.TooLong => c.fail(.limit, "the result would be over {d} bytes (1 GiB)", .{ops.max_output}),
    };
}

fn limit(c: *Ctx, it: *const rx.Iter) RunError {
    return limitAt(c, it.r);
}

fn limitAt(c: *Ctx, r: *const rx.Regex) RunError {
    const len = c.str(1).len;
    return c.fail(.limit, "the search took {d} steps, over its budget of {d} ({d} x ({d} instructions + 1) x ({d} bytes + 1) + {d}): " ++
        "this pattern makes each search rescan the rest of the text; bound the part that runs on (`[^\\n]{{0,200}}` instead of `.*`), or search each line on its own", .{ r.vm.work, r.vm.limit, rx.budget_factor, r.p.insts.len, len, rx.budget_floor });
}

fn tooMany(c: *Ctx, what: []const u8) RunError {
    return c.fail(.limit, "more than {d} {s}; split the text into parts first", .{ ops.max_results, what });
}

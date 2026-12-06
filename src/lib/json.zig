//! `json`: `json.decode(text)` reads JSON into the type the program declared (`let c: Config =
//! json.decode(s)?`), strictly (RFC 8259); `json.encode(v)` and `json.pretty(v)` write a value
//! (json_encode.zig). The rules and why: PLAN §7. Every failure is kind `invalid` and names the
//! first problem only: where it is in the data (`.items[3].size`) and in the text (line, column;
//! json_msg.zig). The words of JSON (strings, numbers) are read by json_scan.zig.
//!
//! Memory (research/memory/README.md, "Built"): values are made straight in their declared type;
//! a string without escapes is read in place and copied once, into its Str; escaped text goes
//! through one buffer reused for the whole call; a struct finds a repeated key in its own fields
//! and a map in itself, so only keys nothing reads are kept in a set; short lists get exactly
//! their room and every empty list is one shared list; short strings that repeat (`"x"` in each
//! of 300,000 maps) share one Str.

const std = @import("std");
const T = @import("../types.zig");
const V = @import("../value.zig");
const box = @import("../rc.zig");
const lib = @import("ctx.zig");
const I = @import("../interp.zig");
const scan = @import("json_scan.zig");
const msg = @import("json_msg.zig");

const Value = V.Value;
const Ctx = lib.Ctx;
const Allocator = std.mem.Allocator;
const EvalError = I.EvalError;
const Quoted = msg.Quoted;

/// Arrays and objects nested deeper than this fail (`invalid`) instead of filling the stack.
pub const max_depth = 512;

pub fn run(c: *Ctx) lib.RunError!Value {
    const enc = @import("json_encode.zig");
    return switch (c.id) {
        .json_decode => decode(c),
        .json_encode => enc.encode(c, false),
        .json_pretty => enc.encode(c, true),
        else => unreachable,
    };
}

/// For the checker (lives in json_types.zig, which the checker and the language server can
/// import without the interpreter).
pub const unsupported = @import("json_types.zig").unsupported;

pub const Seg = msg.Seg;
pub const writePath = msg.writePath;

fn decode(c: *Ctx) EvalError!Value {
    const types = &c.it.prog.types;
    var d: Dec = .{ .c = c, .types = types, .s = c.str(0) };
    defer d.deinit();
    // one byte-order mark is skipped (Windows tools write them)
    if (std.mem.startsWith(u8, d.s, "\xEF\xBB\xBF")) d.i = 3;
    const v = try d.value(types.get(c.e.ty).fallible);
    errdefer c.it.release(v);
    d.ws();
    if (d.i < d.s.len) return d.syntax(d.i, "expected the end of the text, got {f}", .{d.got(d.i)});
    return v;
}

/// Lists up to this long are collected on the stack first, then given exactly their room.
const short_list = 8;
/// Strings up to this long are shared (`Dec.shareStr`).
const short_str = 32;

pub const Dec = struct {
    c: *Ctx,
    types: *const T.Table,
    s: []const u8,
    i: usize = 0,
    depth: u32 = 0,
    path: std.ArrayList(Seg) = .empty,
    /// one per open object, by depth
    levels: std.ArrayList(Level) = .empty,
    /// the text of the last escaped string (json_scan.zig `string`)
    esc: std.ArrayList(u8) = .empty,
    /// recent short Strs (values and map keys), by hash; each holds a count (`shareStr`)
    short_strs: [64]?[]const u8 = @splat(null),
    /// the one empty list every `[]` of the call shares (copied on its first change, rc.zig)
    empty_list: ?Value = null,

    /// An open object: the text of its escaped keys (a message or a duplicate check may still
    /// need it while the object is read), and the keys of it that nothing reads, to refuse a
    /// duplicate (a struct's fields and a map catch their own).
    const Level = struct {
        keys: std.heap.ArenaAllocator,
        used: bool = false,
        unread: std.StringHashMapUnmanaged(void) = .empty,
    };

    pub const ws = scan.ws;
    pub const string = scan.string;
    const number = scan.number;
    const word = scan.word;
    const skip = scan.skip;
    pub const syntax = msg.syntax;
    pub const wrong = msg.wrong;
    const mismatch = msg.mismatch;

    fn deinit(d: *Dec) void {
        const a = d.heap();
        d.esc.deinit(a);
        for (d.levels.items) |*l| {
            l.keys.deinit();
            l.unread.deinit(a);
        }
        d.levels.deinit(a);
        for (d.short_strs) |k| if (k) |s| d.c.it.release(.{ .str = s });
        if (d.empty_list) |v| d.c.it.release(v);
    }

    pub fn tmp(d: *Dec) Allocator {
        return d.c.it.tmp;
    }

    pub fn heap(d: *Dec) Allocator {
        return d.c.it.heap;
    }

    /// An escaped key's text, copied to where it lasts while its object is read.
    pub fn keyText(d: *Dec, text: []const u8) Allocator.Error![]const u8 {
        const l = &d.levels.items[d.depth - 1];
        l.used = true;
        return l.keys.allocator().dupe(u8, text);
    }

    /// A Str holding `text` (a string value or a map key): a short one that came up recently
    /// (`"x"` in each of 300,000 maps, a tag like `"ok"`) is shared, not made again. Strs never
    /// change in place while shared (rc.zig), so sharing is invisible to the program.
    fn shareStr(d: *Dec, text: []const u8) Allocator.Error![]const u8 {
        if (text.len > short_str) return box.dupeStr(d.heap(), text);
        const slot = &d.short_strs[std.hash.Wyhash.hash(0, text) & (d.short_strs.len - 1)];
        if (slot.*) |old| if (std.mem.eql(u8, old, text)) return box.retain(.{ .str = old }).str;
        const s = try box.dupeStr(d.heap(), text);
        if (slot.*) |old| d.c.it.release(.{ .str = old });
        slot.* = box.retain(.{ .str = s }).str;
        return s;
    }

    pub fn got(d: *Dec, at: usize) msg.Got {
        return .{ .s = d.s, .i = at };
    }

    pub fn duplicate(d: *Dec, k: Key) EvalError {
        return d.wrong(k.at, "", "duplicate key {f}", .{Quoted{ .s = k.text }});
    }

    fn value(d: *Dec, t: T.Id) EvalError!Value {
        d.ws();
        const at = d.i;
        if (at >= d.s.len) return d.syntax(at, "expected a value, got the end of the text", .{});
        const ty = d.types.get(t);
        if (ty == .optional) {
            if (msg.isWord(d.s[at..], "null")) {
                d.i += 4;
                return .none;
            }
            return d.value(ty.optional);
        }
        switch (d.s[at]) {
            '{' => return switch (ty) {
                .struct_ => |si| d.object(si),
                .map => |m| d.map(m.k, m.v),
                else => d.mismatch(at, t, ""),
            },
            '[' => return switch (ty) {
                .list => |e| d.list(e),
                else => d.mismatch(at, t, ""),
            },
            '"' => {
                const str = try d.string(false);
                switch (ty) {
                    .str => return .{ .str = try d.shareStr(str) },
                    .enum_ => |ei| {
                        for (d.types.enums.items[ei].variants, 0..) |vr, tag| {
                            if (std.mem.eql(u8, vr.name, str)) return d.c.it.makeVariant(t, @intCast(tag), &.{});
                        }
                        return d.mismatch(at, t, "");
                    },
                    .int => return d.mismatch(at, t, "declare it Str and convert it with `to_int()`"),
                    .float => return d.mismatch(at, t, "declare it Str and convert it with `to_float()`"),
                    else => return d.mismatch(at, t, ""),
                }
            },
            '-', '0'...'9' => {
                const n = try d.number();
                switch (ty) {
                    .int => {
                        if (n.frac) return d.mismatch(at, t, "declare it Float, and convert it with `Int(x)` where an Int is needed");
                        return .{ .int = std.fmt.parseInt(i64, n.text, 10) catch
                            return d.wrong(at, "declare it Float", "number {s} doesn't fit in Int", .{n.text}) };
                    },
                    .float => {
                        const x = std.fmt.parseFloat(f64, n.text) catch unreachable;
                        if (std.math.isInf(x)) return d.wrong(at, "", "number {s} is too big for Float", .{n.text});
                        return .{ .float = x };
                    },
                    else => return d.mismatch(at, t, ""),
                }
            },
            else => {
                const wd = try d.word();
                d.i += wd.len();
                if (wd != .null_ and ty == .bool_) return .{ .bool_ = wd == .true_ };
                return d.mismatch(at, t, if (wd == .null_) "declare it optional (`T?`) if it may be null" else "");
            },
        }
    }

    /// Step into the array or object at `d.i`.
    pub fn open(d: *Dec, comptime keyed: bool) EvalError!void {
        if (d.depth >= max_depth) return d.syntax(d.i, "nested deeper than {d} arrays and objects", .{max_depth});
        d.depth += 1;
        d.i += 1;
        if (!keyed) return;
        // (an array's depth has a level too, unused: they are indexed by depth)
        while (d.levels.items.len < d.depth) try d.levels.append(d.heap(), .{ .keys = .init(d.heap()) });
        const l = &d.levels.items[d.depth - 1];
        l.unread.clearRetainingCapacity();
        if (l.used) {
            _ = l.keys.reset(.{ .retain_with_limit = 4096 });
            l.used = false;
        }
    }

    pub const Key = struct { text: []const u8, at: usize };

    /// The next key of the object being read, its `:` consumed, or null at its `}`.
    pub fn nextKey(d: *Dec, first: bool) EvalError!?Key {
        d.ws();
        if (d.i >= d.s.len) return d.syntax(d.i, "this object never ends (no closing `}}`)", .{});
        if (d.s[d.i] == '}') {
            d.i += 1;
            d.depth -= 1;
            return null;
        }
        if (!first) {
            if (d.s[d.i] != ',') return d.syntax(d.i, "expected `,` or `}}`, got {f}", .{d.got(d.i)});
            d.i += 1;
            d.ws();
            if (d.i < d.s.len and d.s[d.i] == '}') return d.syntax(d.i, "JSON allows no comma before `}}`", .{});
        }
        if (d.i >= d.s.len or d.s[d.i] != '"') return d.syntax(d.i, "expected a key (a string in double quotes), got {f}", .{d.got(d.i)});
        const at = d.i;
        const k = try d.string(true);
        d.ws();
        if (d.i >= d.s.len or d.s[d.i] != ':') return d.syntax(d.i, "expected `:` after the key, got {f}", .{d.got(d.i)});
        d.i += 1;
        return .{ .text = k, .at = at };
    }

    /// A key nothing reads: a second one in the same object fails (last-wins would hide a
    /// mistake).
    pub fn unreadKey(d: *Dec, k: Key) EvalError!void {
        const gop = try d.levels.items[d.depth - 1].unread.getOrPut(d.heap(), k.text);
        if (gop.found_existing) return d.duplicate(k);
    }

    /// Whether the array being read has another item (false at its `]`, consumed).
    pub fn nextItem(d: *Dec, first: bool) EvalError!bool {
        d.ws();
        if (d.i >= d.s.len) return d.syntax(d.i, "this array never ends (no closing `]`)", .{});
        if (d.s[d.i] == ']') {
            d.i += 1;
            d.depth -= 1;
            return false;
        }
        if (!first) {
            if (d.s[d.i] != ',') return d.syntax(d.i, "expected `,` or `]`, got {f}", .{d.got(d.i)});
            d.i += 1;
            d.ws();
            if (d.i < d.s.len and d.s[d.i] == ']') return d.syntax(d.i, "JSON allows no comma before `]`", .{});
        }
        return true;
    }

    /// The first `short_list` items wait on the stack: a list that ends by then gets exactly
    /// its room (5 Floats: 120 bytes, not the 144 that growth gives, which the allocator rounds
    /// to 256); a longer one grows as usual.
    fn list(d: *Dec, et: T.Id) EvalError!Value {
        try d.open(false);
        // (asking again in the loop below changes nothing: only `]` is consumed)
        if (!try d.nextItem(true)) {
            if (d.empty_list == null) d.empty_list = try box.newList(d.heap());
            return box.retain(d.empty_list.?);
        }
        const v = try box.newList(d.heap());
        errdefer d.c.it.release(v);
        var first: [short_list]Value = undefined;
        // items in `first` that the list doesn't hold yet
        var held: usize = 0;
        errdefer for (first[0..held]) |item| d.c.it.release(item);
        var n: usize = 0;
        while (try d.nextItem(n == 0)) : (n += 1) {
            try d.path.append(d.tmp(), .{ .index = n });
            const item = try d.value(et);
            _ = d.path.pop();
            if (n < short_list) {
                first[n] = item;
                held = n + 1;
                continue;
            }
            errdefer d.c.it.release(item);
            if (n == short_list) {
                try v.list.ensureTotalCapacity(d.heap(), 2 * short_list);
                v.list.appendSliceAssumeCapacity(&first);
                held = 0;
            }
            try v.list.append(d.heap(), item);
        }
        if (n <= short_list) {
            try v.list.ensureTotalCapacityPrecise(d.heap(), n);
            v.list.appendSliceAssumeCapacity(first[0..n]);
            held = 0;
        }
        return v;
    }

    /// An object into struct `si`: fields by exact name, other keys skipped, a missing `T?`
    /// field is `none`, a missing other field fails.
    fn object(d: *Dec, si: u32) EvalError!Value {
        const info = &d.types.structs.items[si];
        const start = d.i;
        try d.open(true);
        const obj = try box.newObj(d.heap(), si, info.field_names.len);
        const v: Value = .{ .struct_ = obj };
        errdefer d.c.it.release(v);
        var first = true;
        while (try d.nextKey(first)) |k| : (first = false) {
            const fi = for (info.field_names, 0..) |n, i| {
                if (std.mem.eql(u8, n, k.text)) break i;
            } else null;
            if (fi) |i| {
                // no field is `.unit` once read
                if (obj.fields[i] != .unit) return d.duplicate(k);
                try d.path.append(d.tmp(), .{ .key = info.field_names[i] });
                obj.fields[i] = try d.value(info.field_types[i]);
                _ = d.path.pop();
            } else {
                try d.unreadKey(k);
                // a key nothing reads still names its place in a message
                try d.path.append(d.tmp(), .{ .key = k.text });
                try d.skip();
                _ = d.path.pop();
            }
        }
        for (obj.fields, info.field_names, info.field_types) |*f, name, ft| {
            if (f.* != .unit) continue;
            if (d.types.get(ft) == .optional) {
                f.* = .none;
                continue;
            }
            const fix = std.fmt.allocPrint(d.tmp(), "declare it `{s}: {s}?` if it may be missing", .{ name, d.types.name(d.tmp(), ft) }) catch "";
            return d.wrong(start, fix, "missing field `{s}` of {s}", .{ name, info.name });
        }
        return v;
    }

    /// An object into a map; keys become Int or Bool when the map's keys are, spelled one way
    /// only (`"1"`, never `"01"`, `"+1"` or `"-0"`; `"true"`), so a repeated key is one the map
    /// already has. The map starts with room for one entry (most small maps have one or two).
    fn map(d: *Dec, kt: T.Id, vt: T.Id) EvalError!Value {
        try d.open(true);
        const v = try box.newMap(d.heap());
        errdefer d.c.it.release(v);
        var first = true;
        while (try d.nextKey(first)) |k| : (first = false) {
            const key: V.Key = switch (d.types.get(kt)) {
                .str => .{ .str = try d.shareStr(k.text) },
                .int => .{ .int = scan.strictInt(k.text) orelse return d.wrong(k.at, "", "expected an Int key, got {f}", .{Quoted{ .s = k.text }}) },
                .bool_ => .{ .bool_ = if (std.mem.eql(u8, k.text, "true")) true else if (std.mem.eql(u8, k.text, "false")) false else return d.wrong(k.at, "", "expected a Bool key (\"true\" or \"false\"), got {f}", .{Quoted{ .s = k.text }}) },
                else => unreachable, // the checker allows only Int, Str and Bool keys
            };
            const index = put: {
                // until the map holds the key
                errdefer if (key == .str) d.c.it.release(.{ .str = key.str });
                if (v.map.count() == 0) try v.map.entries.setCapacity(d.heap(), 1);
                const gop = try v.map.getOrPut(d.heap(), key);
                if (gop.found_existing) return d.duplicate(k);
                // its value is `.unit` until read (and when reading it fails)
                gop.value_ptr.* = .unit;
                break :put gop.index;
            };
            try d.path.append(d.tmp(), .{ .key = if (key == .str) key.str else k.text });
            const item = try d.value(vt);
            _ = d.path.pop();
            v.map.values()[index] = item;
        }
        return v;
    }
};

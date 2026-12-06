//! `json`: `json.decode(text)` reads JSON into the type the program declared (`let c: Config =
//! json.decode(s)?`), strictly (RFC 8259); `json.encode(v)` and `json.pretty(v)` write a value
//! (json_encode.zig). The rules and why: PLAN §7. Every failure is kind `invalid` and names the
//! first problem only: where it is in the data (`.items[3].size`) and in the text (line, column).

const std = @import("std");
const T = @import("../types.zig");
const V = @import("../value.zig");
const box = @import("../rc.zig");
const lib = @import("ctx.zig");
const I = @import("../interp.zig");

const Value = V.Value;
const Ctx = lib.Ctx;
const Allocator = std.mem.Allocator;
const EvalError = I.EvalError;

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

/// For the checker: the part of type `t` that JSON can't hold (a closure, an enum with fields,
/// an error, nothing), or null when every part of it can be read and written.
pub fn unsupported(types: *const T.Table, t: T.Id, seen: *std.ArrayList(u32), a: Allocator) ?T.Id {
    switch (types.get(t)) {
        // `never` (`fail(...)`) gives no value, so it fits anywhere
        .invalid, .never, .int, .float, .bool_, .str => return null,
        .list => |e| return unsupported(types, e, seen, a),
        .optional => |o| return unsupported(types, o, seen, a),
        // keys are Int, Str or Bool, the only map keys there are
        .map => |m| return unsupported(types, m.v, seen, a),
        .struct_ => |si| {
            for (seen.items) |s| if (s == si) return null;
            seen.append(a, si) catch return null;
            for (types.structs.items[si].field_types) |ft| if (unsupported(types, ft, seen, a)) |bad| return bad;
            return null;
        },
        .enum_ => |ei| {
            for (types.enums.items[ei].variants) |v| if (v.field_names.len > 0) return t;
            return null;
        },
        else => return t,
    }
}

/// A step of the way to a value: a key of an object or an index of an array.
pub const Seg = union(enum) { key: []const u8, index: usize };

/// `.items[3].size`; a key that isn't a name is written `["Content-Type"]`.
pub fn writePath(w: *std.Io.Writer, path: []const Seg) !void {
    for (path) |s| switch (s) {
        .index => |i| try w.print("[{d}]", .{i}),
        .key => |k| if (isName(k)) try w.print(".{s}", .{k}) else {
            try w.writeByte('[');
            try V.writeQuoted(w, k);
            try w.writeByte(']');
        },
    };
}

fn isName(k: []const u8) bool {
    if (k.len == 0 or std.ascii.isDigit(k[0])) return false;
    for (k) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn decode(c: *Ctx) EvalError!Value {
    const types = &c.it.prog.types;
    var d: Dec = .{ .c = c, .types = types, .s = c.str(0) };
    // one byte-order mark is skipped (Windows tools write them)
    if (std.mem.startsWith(u8, d.s, "\xEF\xBB\xBF")) d.i = 3;
    const v = try d.value(types.get(c.e.ty).fallible);
    errdefer c.it.release(v);
    d.ws();
    if (d.i < d.s.len) return d.syntax(d.i, "expected the end of the text, got {f}", .{d.got(d.i)});
    return v;
}

const Dec = struct {
    c: *Ctx,
    types: *const T.Table,
    s: []const u8,
    i: usize = 0,
    depth: u32 = 0,
    path: std.ArrayList(Seg) = .empty,
    /// the keys of the open object at each depth, to refuse a duplicate
    keys: std.ArrayList(std.StringHashMapUnmanaged(void)) = .empty,

    fn tmp(d: *Dec) Allocator {
        return d.c.it.tmp;
    }

    fn heap(d: *Dec) Allocator {
        return d.c.it.heap;
    }

    fn ws(d: *Dec) void {
        while (d.i < d.s.len) : (d.i += 1) switch (d.s[d.i]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    /// `json: line 3, column 9: <what>`: the text isn't JSON.
    fn syntax(d: *Dec, at: usize, comptime fmt: []const u8, args: anytype) EvalError {
        var aw: std.Io.Writer.Allocating = .init(d.tmp());
        const lc = lineCol(d.s, at);
        aw.writer.print("json: line {d}, column {d}: " ++ fmt, .{ lc[0], lc[1] } ++ args) catch {};
        return d.c.it.failAt(d.c.e.span, .invalid, aw.written());
    }

    /// `json: .items[3].size: <what> (line 4, column 17)`: the JSON doesn't fit the type; `fix`
    /// (may be empty) follows after `; `.
    fn wrong(d: *Dec, at: usize, fix: []const u8, comptime fmt: []const u8, args: anytype) EvalError {
        var aw: std.Io.Writer.Allocating = .init(d.tmp());
        const w = &aw.writer;
        const lc = lineCol(d.s, at);
        w.writeAll("json: ") catch {};
        if (d.path.items.len > 0) {
            writePath(w, d.path.items) catch {};
            w.writeAll(": ") catch {};
        }
        w.print(fmt, args) catch {};
        w.print(" (line {d}, column {d})", .{ lc[0], lc[1] }) catch {};
        if (fix.len > 0) w.print("; {s}", .{fix}) catch {};
        return d.c.it.failAt(d.c.e.span, .invalid, aw.written());
    }

    /// `expected Config (an object), got an array`
    fn mismatch(d: *Dec, at: usize, t: T.Id, fix: []const u8) EvalError {
        return d.wrong(at, fix, "expected {f}, got {f}", .{ Want{ .d = d, .t = t }, d.got(at) });
    }

    fn got(d: *Dec, at: usize) Got {
        return .{ .s = d.s, .i = at };
    }

    fn value(d: *Dec, t: T.Id) EvalError!Value {
        d.ws();
        const at = d.i;
        if (at >= d.s.len) return d.syntax(at, "expected a value, got the end of the text", .{});
        const ty = d.types.get(t);
        if (ty == .optional) {
            if (isWord(d.s[at..], "null")) {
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
                const str = try d.string();
                switch (ty) {
                    .str => return box.newStr(d.heap(), str),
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

    const Word = enum {
        true_,
        false_,
        null_,
        fn len(w: Word) usize {
            return if (w == .false_) 5 else 4;
        }
    };

    /// `true`, `false` or `null` at `d.i` (not consumed); anything else is a syntax error.
    fn word(d: *Dec) EvalError!Word {
        const rest = d.s[d.i..];
        inline for (.{ "true", "false", "null" }, .{ Word.true_, Word.false_, Word.null_ }) |lit, wd| {
            if (isWord(rest, lit)) return wd;
        }
        var n: usize = 0;
        while (n < rest.len and n < 20 and std.ascii.isAlphabetic(rest[n])) n += 1;
        const fix = if (n > 0 and (std.mem.eql(u8, rest[0..n], "NaN") or std.mem.eql(u8, rest[0..n], "Infinity")))
            "; JSON has no NaN or Infinity"
        else if (n > 0 and (std.mem.eql(u8, rest[0..n], "True") or std.mem.eql(u8, rest[0..n], "False") or std.mem.eql(u8, rest[0..n], "None")))
            "; JSON writes `true`, `false` and `null`"
        else
            "";
        return d.syntax(d.i, "expected a value, got {f}{s}", .{ d.got(d.i), fix });
    }

    const Num = struct { text: []const u8, frac: bool };

    /// A number at `d.i` (consumed): `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
    fn number(d: *Dec) EvalError!Num {
        const start = d.i;
        var frac = false;
        if (d.s[d.i] == '-') d.i += 1;
        if (d.i < d.s.len and d.s[d.i] == '0') {
            d.i += 1;
            if (d.i < d.s.len and std.ascii.isDigit(d.s[d.i])) return d.syntax(start, "a number can't start with 0 (`{s}`)", .{d.s[start .. d.i + 1]});
        } else if (!try d.digits()) return d.syntax(start, "expected a number, got `-`", .{});
        if (d.i < d.s.len and d.s[d.i] == '.') {
            d.i += 1;
            frac = true;
            if (!try d.digits()) return d.syntax(d.i, "expected digits after the `.` of a number", .{});
        }
        if (d.i < d.s.len and (d.s[d.i] == 'e' or d.s[d.i] == 'E')) {
            d.i += 1;
            frac = true;
            if (d.i < d.s.len and (d.s[d.i] == '+' or d.s[d.i] == '-')) d.i += 1;
            if (!try d.digits()) return d.syntax(d.i, "expected digits after the `e` of a number", .{});
        }
        return .{ .text = d.s[start..d.i], .frac = frac };
    }

    fn digits(d: *Dec) EvalError!bool {
        const start = d.i;
        while (d.i < d.s.len and std.ascii.isDigit(d.s[d.i])) d.i += 1;
        return d.i > start;
    }

    /// The string at `d.i` (consumed), its escapes decoded: a slice of the text when it has none,
    /// else scratch memory.
    fn string(d: *Dec) EvalError![]const u8 {
        const start = d.i;
        d.i += 1;
        var out: std.ArrayList(u8) = .empty;
        var plain = true;
        var run_start = d.i;
        while (true) {
            if (d.i >= d.s.len) return d.syntax(start, "this string never ends (no closing `\"`)", .{});
            const ch = d.s[d.i];
            if (ch == '"') break;
            if (ch < 0x20) return d.syntax(d.i, "a string can't hold a raw control character (byte 0x{x:0>2}); write it escaped, like `\\n`", .{ch});
            if (ch != '\\') {
                d.i += 1;
                continue;
            }
            plain = false;
            try out.appendSlice(d.tmp(), d.s[run_start..d.i]);
            try d.escape(&out);
            run_start = d.i;
        }
        const end = d.i;
        d.i += 1;
        if (plain) return d.s[start + 1 .. end];
        try out.appendSlice(d.tmp(), d.s[run_start..end]);
        return out.items;
    }

    /// The escape at `d.i` (a `\`), consumed, its character added to `out`.
    fn escape(d: *Dec, out: *std.ArrayList(u8)) EvalError!void {
        const at = d.i;
        if (d.i + 1 >= d.s.len) return d.syntax(at, "this string never ends (no closing `\"`)", .{});
        const e = d.s[d.i + 1];
        d.i += 2;
        const simple: ?u8 = switch (e) {
            '"' => '"',
            '\\' => '\\',
            '/' => '/',
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => null,
            else => {
                const n = std.unicode.utf8ByteSequenceLength(e) catch 1;
                return d.syntax(at, "unknown escape `\\{f}`; JSON has \\\" \\\\ \\/ \\b \\f \\n \\r \\t \\uXXXX", .{Raw{ .s = d.s[at + 1 .. @min(d.s.len, at + 1 + n)] }});
            },
        };
        if (simple) |b| return out.append(d.tmp(), b);
        var cp: u21 = try d.hex4(at);
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            // a high surrogate must be followed by a low one: `😀`
            if (d.i + 1 < d.s.len and d.s[d.i] == '\\' and d.s[d.i + 1] == 'u') {
                const save = d.i;
                d.i += 2;
                const lo = try d.hex4(save);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                } else return d.syntax(at, "lone surrogate `{s}` (a \\uD800-\\uDBFF escape must be followed by \\uDC00-\\uDFFF)", .{d.s[at .. at + 6]});
            } else return d.syntax(at, "lone surrogate `{s}` (a \\uD800-\\uDBFF escape must be followed by \\uDC00-\\uDFFF)", .{d.s[at .. at + 6]});
        } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
            return d.syntax(at, "lone surrogate `{s}` (a \\uDC00-\\uDFFF escape must follow \\uD800-\\uDBFF)", .{d.s[at .. at + 6]});
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(d.tmp(), buf[0..n]);
    }

    fn hex4(d: *Dec, at: usize) EvalError!u21 {
        var v: u21 = 0;
        for (0..4) |k| {
            const ch = if (d.i + k < d.s.len) d.s[d.i + k] else 0;
            const h = std.fmt.charToDigit(ch, 16) catch return d.syntax(at, "`\\u` needs 4 hex digits", .{});
            v = v * 16 + h;
        }
        d.i += 4;
        return v;
    }

    /// Step into the array or object at `d.i`.
    fn open(d: *Dec) EvalError!void {
        if (d.depth >= max_depth) return d.syntax(d.i, "nested deeper than {d} arrays and objects", .{max_depth});
        d.depth += 1;
        d.i += 1;
        if (d.keys.items.len < d.depth) try d.keys.append(d.tmp(), .empty);
        d.keys.items[d.depth - 1].clearRetainingCapacity();
    }

    const Key = struct { text: []const u8, at: usize };

    /// The next key of the object being read, its `:` consumed, or null at its `}`. A key
    /// already seen in this object fails: last-wins would hide a mistake.
    fn nextKey(d: *Dec, first: bool) EvalError!?Key {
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
        const k = try d.string();
        d.ws();
        if (d.i >= d.s.len or d.s[d.i] != ':') return d.syntax(d.i, "expected `:` after the key, got {f}", .{d.got(d.i)});
        d.i += 1;
        const gop = try d.keys.items[d.depth - 1].getOrPut(d.tmp(), k);
        if (gop.found_existing) return d.wrong(at, "", "duplicate key {f}", .{Quoted{ .s = k }});
        return .{ .text = k, .at = at };
    }

    /// Whether the array being read has another item (false at its `]`, consumed).
    fn nextItem(d: *Dec, first: bool) EvalError!bool {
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

    fn list(d: *Dec, et: T.Id) EvalError!Value {
        try d.open();
        const v = try box.newList(d.heap());
        errdefer d.c.it.release(v);
        var n: usize = 0;
        while (try d.nextItem(n == 0)) : (n += 1) {
            try d.path.append(d.tmp(), .{ .index = n });
            const item = try d.value(et);
            _ = d.path.pop();
            v.list.append(d.heap(), item) catch |err| {
                d.c.it.release(item);
                return err;
            };
        }
        return v;
    }

    /// An object into struct `si`: fields by exact name, other keys skipped, a missing `T?`
    /// field is `none`, a missing other field fails.
    fn object(d: *Dec, si: u32) EvalError!Value {
        const info = &d.types.structs.items[si];
        const start = d.i;
        try d.open();
        const obj = try box.newObj(d.heap(), si, info.field_names.len);
        const v: Value = .{ .struct_ = obj };
        errdefer d.c.it.release(v);
        var first = true;
        while (try d.nextKey(first)) |k| : (first = false) {
            const fi = for (info.field_names, 0..) |n, i| {
                if (std.mem.eql(u8, n, k.text)) break i;
            } else null;
            if (fi) |i| {
                try d.path.append(d.tmp(), .{ .key = k.text });
                obj.fields[i] = try d.value(info.field_types[i]);
                _ = d.path.pop();
            } else {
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
    /// only (`"1"`, never `"01"`, `"+1"` or `"-0"`; `"true"`).
    fn map(d: *Dec, kt: T.Id, vt: T.Id) EvalError!Value {
        try d.open();
        const v = try box.newMap(d.heap());
        errdefer d.c.it.release(v);
        var first = true;
        while (try d.nextKey(first)) |k| : (first = false) {
            const key: V.Key = switch (d.types.get(kt)) {
                .str => .{ .str = try box.dupeStr(d.heap(), k.text) },
                .int => .{ .int = strictInt(k.text) orelse return d.wrong(k.at, "", "expected an Int key, got {f}", .{Quoted{ .s = k.text }}) },
                .bool_ => .{ .bool_ = if (std.mem.eql(u8, k.text, "true")) true else if (std.mem.eql(u8, k.text, "false")) false else return d.wrong(k.at, "", "expected a Bool key (\"true\" or \"false\"), got {f}", .{Quoted{ .s = k.text }}) },
                else => unreachable, // the checker allows only Int, Str and Bool keys
            };
            errdefer if (key == .str) d.c.it.release(.{ .str = key.str });
            try d.path.append(d.tmp(), .{ .key = k.text });
            const item = try d.value(vt);
            _ = d.path.pop();
            errdefer d.c.it.release(item);
            const gop = try v.map.getOrPut(d.heap(), key);
            // a duplicate already failed in nextKey; one spelling per Int/Bool key keeps it so
            if (gop.found_existing) unreachable;
            gop.value_ptr.* = item;
        }
        return v;
    }

    /// Read past the value at `d.i` (a key nothing reads), checking that it is JSON.
    fn skip(d: *Dec) EvalError!void {
        d.ws();
        if (d.i >= d.s.len) return d.syntax(d.i, "expected a value, got the end of the text", .{});
        switch (d.s[d.i]) {
            '{' => {
                try d.open();
                var first = true;
                while (try d.nextKey(first)) |k| : (first = false) {
                    try d.path.append(d.tmp(), .{ .key = k.text });
                    try d.skip();
                    _ = d.path.pop();
                }
            },
            '[' => {
                try d.open();
                var n: usize = 0;
                while (try d.nextItem(n == 0)) : (n += 1) {
                    try d.path.append(d.tmp(), .{ .index = n });
                    try d.skip();
                    _ = d.path.pop();
                }
            },
            '"' => _ = try d.string(),
            '-', '0'...'9' => _ = try d.number(),
            else => d.i += (try d.word()).len(),
        }
    }
};

/// `lit` (`null`, `true`, `false`) as a whole word at the start of `rest`: `nullify` isn't `null`.
fn isWord(rest: []const u8, lit: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, lit)) return false;
    return rest.len == lit.len or !(std.ascii.isAlphanumeric(rest[lit.len]) or rest[lit.len] == '_');
}

/// `-?(0|[1-9][0-9]*)` that fits in an Int, `-0` excluded: the one spelling of an Int key.
fn strictInt(s: []const u8) ?i64 {
    const digits = if (std.mem.startsWith(u8, s, "-")) s[1..] else s;
    if (digits.len == 0 or (digits[0] == '0' and (digits.len > 1 or s.len > 1))) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// Line and column (in characters) of byte `at`, from 1; a byte-order mark at the start takes
/// no column.
fn lineCol(s: []const u8, at: usize) [2]usize {
    var line: usize = 1;
    var col: usize = 1;
    const from: usize = if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) @min(3, at) else 0;
    for (s[from..@min(at, s.len)]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else if (ch & 0xC0 != 0x80) col += 1;
    }
    return .{ line, col };
}

const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try V.writeQuoted(w, cut(q.s));
    }
};

/// At most 40 characters of `s`, `...` after a cut.
fn cut(s: []const u8) []const u8 {
    var n: usize = 0;
    for (s, 0..) |ch, i| {
        if (ch & 0xC0 == 0x80) continue;
        if (n == 40) return s[0..i];
        n += 1;
    }
    return s;
}

/// Text of the JSON as written, for a message: control characters (a raw line break inside an
/// unfinished string) become `\n` / `\u0001`, so a message stays on one line.
const Raw = struct {
    s: []const u8,
    pub fn format(r: Raw, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (r.s) |ch| switch (ch) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{ch}),
            else => try w.writeByte(ch),
        };
    }
};

/// What the text has at `i`, for messages: `string "12"`, `number 1.5`, `an object`, `` `]` ``.
const Got = struct {
    s: []const u8,
    i: usize,
    pub fn format(g: Got, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (g.i >= g.s.len) return w.writeAll("the end of the text");
        const rest = g.s[g.i..];
        switch (rest[0]) {
            '{' => try w.writeAll("an object"),
            '[' => try w.writeAll("an array"),
            '"' => {
                var j: usize = 1;
                while (j < rest.len and rest[j] != '"') j += if (rest[j] == '\\') 2 else 1;
                const body = rest[1..@min(j, rest.len)];
                const c = cut(body);
                try w.print("string \"{f}{s}\"", .{ Raw{ .s = c }, if (c.len < body.len) "..." else "" });
            },
            '-', '0'...'9' => {
                var j: usize = 0;
                while (j < rest.len and (std.ascii.isDigit(rest[j]) or std.mem.indexOfScalar(u8, ".eE+-", rest[j]) != null)) j += 1;
                try w.print("number {f}", .{Raw{ .s = cut(rest[0..j]) }});
            },
            else => {
                for ([_][]const u8{ "true", "false", "null" }) |lit| if (isWord(rest, lit)) return w.writeAll(lit);
                var n: usize = 0;
                while (n < rest.len and n < 20 and std.ascii.isAlphabetic(rest[n])) n += 1;
                if (n == 0) n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
                try w.print("`{f}`", .{Raw{ .s = rest[0..@min(n, rest.len)] }});
            },
        }
    }
};

/// The type a value should have, with its JSON shape: `Config (an object)`.
const Want = struct {
    d: *Dec,
    t: T.Id,
    pub fn format(x: Want, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const types = x.d.types;
        try w.writeAll(types.name(x.d.tmp(), x.t));
        switch (types.get(x.t)) {
            .struct_, .map => try w.writeAll(" (an object)"),
            .list => try w.writeAll(" (an array)"),
            .enum_ => |ei| {
                try w.writeAll(" (one of ");
                for (types.enums.items[ei].variants, 0..) |v, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("\"{s}\"", .{v.name});
                }
                try w.writeByte(')');
            },
            else => {},
        }
    }
};

test "Int keys have one spelling; line and column count characters; cuts at 40 characters" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 12), strictInt("12"));
    try t.expectEqual(@as(?i64, -3), strictInt("-3"));
    try t.expectEqual(@as(?i64, 0), strictInt("0"));
    for ([_][]const u8{ "01", "-0", "+1", "", "-", "1.0", "1e2", " 1", "99999999999999999999" }) |s| try t.expectEqual(@as(?i64, null), strictInt(s));
    try t.expectEqual([2]usize{ 1, 1 }, lineCol("abc", 0));
    try t.expectEqual([2]usize{ 2, 3 }, lineCol("a\néé", 5));
    try t.expectEqual([2]usize{ 1, 2 }, lineCol("\xEF\xBB\xBF{x", 4));
    const xs: [50]u8 = @splat('x');
    try t.expectEqual(@as(usize, 40), cut(&xs).len);
    var es: [100]u8 = undefined;
    for (0..50) |k| @memcpy(es[2 * k ..][0..2], "é");
    try t.expectEqual(@as(usize, 80), cut(&es).len);
    try t.expect(isName("port_2") and !isName("Content-Type") and !isName("2x") and !isName(""));
}

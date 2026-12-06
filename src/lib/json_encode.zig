//! `json.encode(v)` and `json.pretty(v)`: a value as JSON text. Struct fields in declaration
//! order, maps in insertion order (Int and Bool keys as strings), `none` as `null`, enums
//! without fields as their variant's name. Strings escape only `"`, `\` and control characters.
//! A NaN or infinite Float can't be written: the call fails (kind `invalid`) with its path.

const std = @import("std");
const V = @import("../value.zig");
const box = @import("../rc.zig");
const lib = @import("ctx.zig");
const I = @import("../interp.zig");
const json = @import("json.zig");

const Value = V.Value;
const Ctx = lib.Ctx;
const Writer = std.Io.Writer;

/// The text is written on the heap after room for a Str header, and that buffer becomes the
/// result: no copy, and growing it never leaves old copies behind (as growing in the call's
/// scratch arena did: 2-2.5x the output).
pub fn encode(c: *Ctx, pretty: bool) lib.RunError!Value {
    const heap = c.it.heap;
    const hdr = @sizeOf(box.StrHdr);
    var aw: Writer.Allocating = .initAligned(heap, .of(box.StrHdr));
    defer aw.deinit();
    try aw.ensureTotalCapacityPrecise(hdr + 48);
    aw.writer.end = hdr;
    var e: Enc = .{ .c = c, .w = &aw.writer, .pretty = pretty };
    e.value(c.args[0], 0) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |x| x,
    };
    var out = aw.toArrayListAligned(.of(box.StrHdr));
    // spare room goes back when the allocator can shorten the block in place (a big one: the
    // same pages, unmapped at the end); else the Str keeps it as room to grow
    if (heap.remap(out.allocatedSlice(), out.items.len)) |m| out = .{ .items = m, .capacity = m.len, .pointer_stability = .{} };
    return .{ .str = box.adoptStrLen(heap, out.allocatedSlice(), out.items.len - hdr) };
}

const Enc = struct {
    c: *Ctx,
    w: *Writer,
    pretty: bool,
    path: std.ArrayList(json.Seg) = .empty,

    const Error = I.EvalError || Writer.Error;

    fn value(e: *Enc, v: Value, indent: usize) Error!void {
        if (box.stackLow()) return e.c.it.tooDeep(e.c.e.span, "write as JSON");
        const w = e.w;
        const types = &e.c.it.prog.types;
        switch (v) {
            .none => try w.writeAll("null"),
            .int => |n| try w.print("{d}", .{n}),
            .float => |x| try e.float(x),
            .bool_ => |b| try w.writeAll(if (b) "true" else "false"),
            .str => |s| try writeString(w, s),
            .enum_ => |ev| try writeString(w, types.enums.items[ev.ty].variants[ev.tag].name),
            .list => |l| {
                if (l.items.len == 0) return w.writeAll("[]");
                try w.writeByte('[');
                for (l.items, 0..) |item, i| {
                    try e.sep(i, indent + 1);
                    try e.path.append(e.c.it.tmp, .{ .index = i });
                    try e.value(item, indent + 1);
                    _ = e.path.pop();
                }
                try e.newline(indent);
                try w.writeByte(']');
            },
            .map => |m| {
                if (m.count() == 0) return w.writeAll("{}");
                try w.writeByte('{');
                for (m.keys(), m.values(), 0..) |k, item, i| {
                    try e.sep(i, indent + 1);
                    var buf: [24]u8 = undefined;
                    const name = switch (k) {
                        .str => |s| s,
                        .int => |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable,
                        .bool_ => |b| if (b) "true" else "false",
                    };
                    try e.key(name);
                    // `name` (a key of the map, or `buf`) lives until the item is written
                    try e.path.append(e.c.it.tmp, .{ .key = name });
                    try e.value(item, indent + 1);
                    _ = e.path.pop();
                }
                try e.newline(indent);
                try w.writeByte('}');
            },
            .struct_ => |o| {
                const info = &types.structs.items[o.ty];
                if (o.fields.len == 0) return w.writeAll("{}");
                try w.writeByte('{');
                for (o.fields[0..info.field_names.len], info.field_names, 0..) |f, name, i| {
                    try e.sep(i, indent + 1);
                    try e.key(name);
                    try e.path.append(e.c.it.tmp, .{ .key = name });
                    try e.value(f, indent + 1);
                    _ = e.path.pop();
                }
                try e.newline(indent);
                try w.writeByte('}');
            },
            // the checker lets only JSON-shaped types reach `json.encode`
            .unit, .err => unreachable,
        }
    }

    /// Before item `i` of an array or object: a comma after the first, and in `pretty` a new
    /// line indented to `indent` levels.
    fn sep(e: *Enc, i: usize, indent: usize) Writer.Error!void {
        if (i > 0) try e.w.writeByte(',');
        try e.newline(indent);
    }

    fn newline(e: *Enc, indent: usize) Writer.Error!void {
        if (!e.pretty) return;
        try e.w.writeByte('\n');
        try e.w.splatByteAll(' ', 2 * indent);
    }

    fn key(e: *Enc, name: []const u8) Writer.Error!void {
        try writeString(e.w, name);
        try e.w.writeAll(if (e.pretty) ": " else ":");
    }

    /// Shortest digits that read back the same; plain between 1e-6 and 1e21 (an integral one
    /// keeps `.0`, so a reader sees a Float), else `1.5e-7` / `1e+21`, as JavaScript writes them.
    fn float(e: *Enc, x: f64) Error!void {
        if (std.math.isNan(x) or std.math.isInf(x)) {
            var aw: Writer.Allocating = .init(e.c.it.tmp);
            aw.writer.writeAll("json: ") catch {};
            if (e.path.items.len > 0) {
                json.writePath(&aw.writer, e.path.items) catch {};
                aw.writer.writeAll(": ") catch {};
            }
            aw.writer.print("{s} can't be written as JSON (JSON has no NaN or infinity)", .{if (std.math.isNan(x)) "NaN" else if (x > 0) "inf" else "-inf"}) catch {};
            return e.c.it.failAt(e.c.e.span, .invalid, aw.written());
        }
        var buf: [400]u8 = undefined;
        const ax = @abs(x);
        if (ax != 0 and (ax < 1e-6 or ax >= 1e21)) {
            const s = std.fmt.bufPrint(&buf, "{e}", .{x}) catch unreachable;
            const at = std.mem.indexOfScalar(u8, s, 'e').?;
            try e.w.writeAll(s[0 .. at + 1]);
            if (s[at + 1] != '-') try e.w.writeByte('+');
            return e.w.writeAll(s[at + 1 ..]);
        }
        const s = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable;
        try e.w.writeAll(s);
        if (std.mem.indexOfAny(u8, s, ".e") == null) try e.w.writeAll(".0");
    }
};

/// `"..."` with `"`, `\` and control characters escaped; everything else as UTF-8.
pub fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |ch, i| {
        const esc: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            8 => "\\b",
            12 => "\\f",
            0...7, 11, 14...0x1f => "",
            else => null,
        };
        const x = esc orelse continue;
        try w.writeAll(s[start..i]);
        if (x.len > 0) try w.writeAll(x) else try w.print("\\u{x:0>4}", .{ch});
        start = i + 1;
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

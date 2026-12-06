//! The server's answers as LSP JSON: diagnostics, hover, definition, document symbols and
//! completion, each written from a document's last analysis (`workspace.Result`). Byte spans
//! become ranges through the line table in the negotiated position encoding. Every text value
//! goes out through `utf8.writeText`, so bytes that aren't UTF-8 (a path, a file's text) can't
//! turn a string into an array.

const std = @import("std");
const diag = @import("../diag.zig");
const index = @import("index.zig");
const complete = @import("complete.zig");
const position = @import("position.zig");
const uri_mod = @import("uri.zig");
const utf8 = @import("utf8.zig");
const Result = @import("workspace.zig").Result;

const Span = diag.Span;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Encoding = position.Encoding;
pub const Error = std.Io.Writer.Error || Allocator.Error;

fn writePos(js: *Stringify, p: position.Position) Error!void {
    try js.beginObject();
    try js.objectField("line");
    try js.write(p.line);
    try js.objectField("character");
    try js.write(p.character);
    try js.endObject();
}

pub fn writeRange(js: *Stringify, lines: position.Lines, s: Span, enc: Encoding) Error!void {
    const start = lines.position(s.start, enc);
    var end = lines.position(@max(s.start, s.end), enc);
    if (end.line < start.line or (end.line == start.line and end.character < start.character)) end = start;
    try js.beginObject();
    try js.objectField("start");
    try writePos(js, start);
    try js.objectField("end");
    try writePos(js, end);
    try js.endObject();
}

/// `textDocument/publishDiagnostics` params: the document's own problems (`[]` when it is
/// clean, or when `r` is null because it was closed).
pub fn diagnostics(js: *Stringify, arena: Allocator, uri: []const u8, version: ?i64, r: ?*Result, enc: Encoding) Error!void {
    try js.beginObject();
    try js.objectField("uri");
    try utf8.writeText(js, uri);
    if (version) |v| {
        try js.objectField("version");
        try js.write(v);
    }
    try js.objectField("diagnostics");
    try js.beginArray();
    // "no `main`" is right for a script, but not for a file other files `use`
    if (r) |res| _ = try diagList(js, arena, res, 0, res.lines, isModule(res), enc);
    try js.endArray();
    try js.endObject();
}

/// `textDocument/publishDiagnostics` params for `r.g.files[file]`, a file the document uses,
/// under that file's own URI (no version: it isn't open). Returns how many there are.
pub fn usedFileDiagnostics(js: *Stringify, arena: Allocator, uri: []const u8, r: *Result, file: u32, enc: Encoding) Error!usize {
    try js.beginObject();
    try js.objectField("uri");
    try utf8.writeText(js, uri);
    try js.objectField("diagnostics");
    try js.beginArray();
    const lines = try position.Lines.init(arena, r.g.files[file].src);
    const n = try diagList(js, arena, r, file, lines, true, enc);
    try js.endArray();
    try js.endObject();
    return n;
}

/// The diagnostics of file `file` as array items; `module`: leave out "no `main`".
fn diagList(js: *Stringify, arena: Allocator, r: *Result, file: u32, lines: position.Lines, module: bool, enc: Encoding) Error!usize {
    var n: usize = 0;
    for (r.an.diags) |d| {
        if (d.file != file) continue;
        if (module and std.mem.eql(u8, d.code, "E107")) continue;
        n += 1;
        try js.beginObject();
        try js.objectField("range");
        try writeRange(js, lines, d.span, enc);
        try js.objectField("severity");
        try js.write(1);
        try js.objectField("code");
        try utf8.writeText(js, d.code);
        try js.objectField("source");
        try js.write("rite");
        try js.objectField("message");
        try utf8.writeText(js, if (d.hint) |h| try std.fmt.allocPrint(arena, "{s}\nfix: {s}", .{ d.message, h }) else d.message);
        try js.endObject();
    }
    return n;
}

/// The document declares something `pub`: it is a module for other files, not a script.
fn isModule(r: *Result) bool {
    const prog = r.g.files[0].prog orelse return false;
    for (prog.decls) |d| switch (d) {
        .func => |f| if (f.public) return true,
        .struct_ => |x| if (x.public) return true,
        .enum_ => |x| if (x.public) return true,
        .const_ => |x| if (x.public) return true,
        else => {},
    };
    return false;
}

/// A `Hover` with the rite code in a fenced block, or null.
pub fn hover(js: *Stringify, arena: Allocator, r: *Result, off: u32, enc: Encoding) Error!void {
    const h = try index.hover(arena, r.world(), 0, off) orelse return js.write(null);
    try js.beginObject();
    try js.objectField("contents");
    try js.beginObject();
    try js.objectField("kind");
    try js.write("markdown");
    try js.objectField("value");
    try utf8.writeText(js, try std.fmt.allocPrint(arena, "```rite\n{s}\n```", .{h.code}));
    try js.endObject();
    try js.objectField("range");
    try writeRange(js, r.lines, h.span, enc);
    try js.endObject();
}

/// A `Location` (maybe in another file), or null.
pub fn definition(js: *Stringify, arena: Allocator, r: *Result, uri: []const u8, off: u32, enc: Encoding) Error!void {
    const loc = index.definition(r.world(), 0, off) orelse return js.write(null);
    if (loc.file >= r.g.files.len) return js.write(null);
    var lines = r.lines;
    var target = uri;
    if (loc.file != 0) {
        const f = r.g.files[loc.file];
        lines = try position.Lines.init(arena, f.src);
        target = try uri_mod.fromPath(arena, try std.fs.path.resolvePosix(arena, &.{f.path}));
    }
    try js.beginObject();
    try js.objectField("uri");
    try utf8.writeText(js, target);
    try js.objectField("range");
    try writeRange(js, lines, loc.span, enc);
    try js.endObject();
}

/// The file's outline as `DocumentSymbol[]`.
pub fn documentSymbols(js: *Stringify, arena: Allocator, r: *Result, enc: Encoding) Error!void {
    const prog = r.g.files[0].prog orelse {
        try js.beginArray();
        return js.endArray();
    };
    const syms = try index.symbols(arena, r.g.files[0].src, prog);
    try symbolList(js, r.lines, syms, enc);
}

fn symbolList(js: *Stringify, lines: position.Lines, syms: []const index.Symbol, enc: Encoding) Error!void {
    try js.beginArray();
    for (syms) |s| {
        // VS Code rejects an empty name, and a selection outside the range
        if (s.name.len == 0) continue;
        // both spans forwards first (recovery can leave one backwards), then the range grown to
        // hold the selection
        const sel = ordered(s.selection);
        const whole = ordered(s.range);
        const range: Span = .{ .start = @min(whole.start, sel.start), .end = @max(whole.end, sel.end) };
        try js.beginObject();
        try js.objectField("name");
        try utf8.writeText(js, s.name);
        if (s.detail.len > 0) {
            try js.objectField("detail");
            try utf8.writeText(js, s.detail);
        }
        try js.objectField("kind");
        try js.write(@as(u8, switch (s.kind) {
            .function => 12,
            .method => 6,
            .struct_ => 23,
            .field => 8,
            .enum_ => 10,
            .variant => 22,
            .constant => 14,
        }));
        try js.objectField("range");
        try writeRange(js, lines, range, enc);
        try js.objectField("selectionRange");
        try writeRange(js, lines, sel, enc);
        try js.objectField("children");
        try symbolList(js, lines, s.children, enc);
        try js.endObject();
    }
    try js.endArray();
}

fn ordered(s: Span) Span {
    return .{ .start = @min(s.start, s.end), .end = @max(s.start, s.end) };
}

/// `CompletionItem[]`.
pub fn completion(js: *Stringify, arena: Allocator, r: *Result, off: u32) Error!void {
    const items = try complete.items(arena, r.world(), 0, off);
    try js.beginArray();
    for (items) |it| {
        try js.beginObject();
        try js.objectField("label");
        try utf8.writeText(js, it.label);
        try js.objectField("kind");
        try js.write(@as(u8, switch (it.kind) {
            .keyword => 14,
            .function => 3,
            .variable => 6,
            .constant => 21,
            .struct_ => 22,
            .enum_ => 13,
            .module => 9,
            .type_ => 7,
        }));
        if (it.detail.len > 0) {
            try js.objectField("detail");
            try utf8.writeText(js, it.detail);
        }
        try js.endObject();
    }
    try js.endArray();
}

const testing = std.testing;

test "symbolList: an inverted name span still gives a selection inside the range" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src = "abcdefghij\nklmnopqrst\n";
    const lines = try position.Lines.init(a, src);
    // what broken code can leave behind: the name's span runs backwards, past the range's end
    const syms = [_]index.Symbol{.{ .name = "f", .detail = "", .kind = .function, .range = .{ .start = 0, .end = 5 }, .selection = .{ .start = 15, .end = 3 } }};
    var aw: std.Io.Writer.Allocating = .init(a);
    var js: Stringify = .{ .writer = &aw.writer };
    try symbolList(&js, lines, &syms, .utf16);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, aw.written(), .{});
    const sym = v.array.items[0].object;
    const key = struct {
        fn of(r: std.json.Value, end: []const u8) i64 {
            const p = r.object.get(end).?.object;
            return p.get("line").?.integer * 1000 + p.get("character").?.integer;
        }
    }.of;
    const range = sym.get("range").?;
    const sel = sym.get("selectionRange").?;
    try testing.expect(key(range, "start") <= key(sel, "start"));
    try testing.expect(key(sel, "start") <= key(sel, "end"));
    try testing.expect(key(sel, "end") <= key(range, "end"));
}

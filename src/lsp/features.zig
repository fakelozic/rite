//! The server's answers as LSP JSON: diagnostics, hover, definition, document symbols and
//! completion, each written from a document's last analysis (`workspace.Result`). Byte spans
//! become ranges through the line table in the negotiated position encoding.

const std = @import("std");
const diag = @import("../diag.zig");
const index = @import("index.zig");
const complete = @import("complete.zig");
const position = @import("position.zig");
const uri_mod = @import("uri.zig");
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
    try js.write(uri);
    if (version) |v| {
        try js.objectField("version");
        try js.write(v);
    }
    try js.objectField("diagnostics");
    try js.beginArray();
    const module = if (r) |res| isModule(res) else false;
    if (r) |res| for (res.an.diags) |d| {
        if (d.file != 0) continue;
        // "no `main`" is right for a script, but not for a file other files `use`
        if (module and std.mem.eql(u8, d.code, "E107")) continue;
        try js.beginObject();
        try js.objectField("range");
        try writeRange(js, res.lines, d.span, enc);
        try js.objectField("severity");
        try js.write(1);
        try js.objectField("code");
        try js.write(d.code);
        try js.objectField("source");
        try js.write("rite");
        try js.objectField("message");
        if (d.hint) |h| try js.write(try std.fmt.allocPrint(arena, "{s}\nfix: {s}", .{ d.message, h })) else try js.write(d.message);
        try js.endObject();
    };
    try js.endArray();
    try js.endObject();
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
    try js.write(try std.fmt.allocPrint(arena, "```rite\n{s}\n```", .{h.code}));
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
    try js.write(target);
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
        const range: Span = .{ .start = @min(s.range.start, s.selection.start), .end = @max(s.range.end, s.selection.end) };
        try js.beginObject();
        try js.objectField("name");
        try js.write(s.name);
        if (s.detail.len > 0) {
            try js.objectField("detail");
            try js.write(s.detail);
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
        try writeRange(js, lines, s.selection, enc);
        try js.objectField("children");
        try symbolList(js, lines, s.children, enc);
        try js.endObject();
    }
    try js.endArray();
}

/// `CompletionItem[]`.
pub fn completion(js: *Stringify, arena: Allocator, r: *Result, off: u32) Error!void {
    const items = try complete.items(arena, r.world(), 0, off);
    try js.beginArray();
    for (items) |it| {
        try js.beginObject();
        try js.objectField("label");
        try js.write(it.label);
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
            try js.write(it.detail);
        }
        try js.endObject();
    }
    try js.endArray();
}

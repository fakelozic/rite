//! In-process `rite lsp` sessions about several files on disk: errors in a used file that isn't
//! open, a used file that is open, and a missing used file that appears. The session helpers are
//! in `server_test.zig`.

const std = @import("std");
const protocol = @import("protocol.zig");
const uri_mod = @import("uri.zig");
const session = @import("server_test.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const run = session.run;
const frames = session.frames;
const req = session.req;
const note = session.note;
const open = session.open;
const change = session.change;
const range = session.range;
const init_utf16 = session.init_utf16;
const geo_text = session.geo_text;

/// A temporary folder on disk (under .zig-cache) and its absolute path.
const Tmp = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,

    fn init(a: Allocator) !Tmp {
        var t = std.testing.tmpDir(.{});
        return .{ .tmp = t, .dir = try t.dir.realPathFileAlloc(testing.io, ".", a) };
    }

    fn uri(t: Tmp, a: Allocator, rel: []const u8) ![]const u8 {
        return uri_mod.fromPath(a, try std.fs.path.join(a, &.{ t.dir, rel }));
    }
};

fn watched(a: Allocator, uri: []const u8, kind: u8) ![]const u8 {
    return note(a, "workspace/didChangeWatchedFiles", try std.fmt.allocPrint(a, "{{\"changes\":[{{\"uri\":\"{s}\",\"type\":{d}}}]}}", .{ uri, kind }));
}

const uses_geo = "use \"./geo.rite\"\n\nfn main() {\n    print(\"{geo.double(2)}\")\n}\n";
const geo_bad = "pub fn double(n: Int) -> Int {\n    return n * \"2\"\n}\n";

test "errors in a used file that isn't open are published under that file's URI" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try Tmp.init(a);
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "geo.rite", .data = geo_bad });
    const main = try t.uri(a, "main.rite");
    const geo = try t.uri(a, "geo.rite");
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, main, uses_geo),
        try req(a, 2, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        // main stops using geo: geo's errors go away
        try change(a, main, 2, "fn main() {}\n"),
        try req(a, 3, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        // and come back with the `use`; then main closes: they go away again
        try change(a, main, 3, uses_geo),
        try req(a, 4, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try note(a, "textDocument/didClose", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try req(a, 5, "textDocument/documentSymbol", "{\"textDocument\":{\"uri\":\"untitled:x\"}}"),
        try req(a, 6, "shutdown", "null"),
    }), 0);
    // main itself is clean each time
    for (try s.published(a, main)) |p| try testing.expectEqual(@as(usize, 0), p.len);
    const pubs = try s.published(a, geo);
    try testing.expectEqual(@as(usize, 4), pubs.len);
    try testing.expectEqual(@as(usize, 1), pubs[0].len);
    try testing.expectEqualStrings("E261", protocol.str(pubs[0][0].object.get("code")).?);
    try testing.expectEqual([4]i64{ 1, 11, 1, 18 }, range(pubs[0][0]));
    try testing.expectEqual(@as(usize, 0), pubs[1].len);
    try testing.expectEqual(@as(usize, 1), pubs[2].len);
    try testing.expectEqual(@as(usize, 0), pubs[3].len);
}

test "a used file that is open speaks for itself: no second, unversioned report for it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try Tmp.init(a);
    defer t.tmp.cleanup();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "geo.rite", .data = geo_bad });
    const main = try t.uri(a, "main.rite");
    const geo = try t.uri(a, "geo.rite");
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, main, uses_geo),
        try req(a, 2, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try open(a, geo, geo_bad),
        try req(a, 3, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{geo})),
        try note(a, "textDocument/didClose", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try req(a, 4, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{geo})),
        try req(a, 5, "shutdown", "null"),
    }), 0);
    // from main's analysis (1 error), then geo's own (1 error, versioned); closing main doesn't wipe it
    const pubs = try s.published(a, geo);
    try testing.expectEqual(@as(usize, 2), pubs.len);
    for (pubs) |p| try testing.expectEqual(@as(usize, 1), p.len);
    var versioned: usize = 0;
    for (s.msgs) |m| if (protocol.path(m, &.{ "params", "version" }) != null) {
        if (std.mem.eql(u8, protocol.str(protocol.path(m, &.{ "params", "uri" })).?, geo)) versioned += 1;
    };
    try testing.expectEqual(@as(usize, 1), versioned);
}

test "a missing used file that appears (opened in the editor, or on disk) clears the error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var t = try Tmp.init(a);
    defer t.tmp.cleanup();
    const main = try t.uri(a, "main.rite");
    const geo = try t.uri(a, "geo.rite");
    // opened in the editor
    const s1 = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, main, uses_geo),
        try req(a, 2, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try open(a, geo, geo_text),
        try req(a, 3, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try req(a, 4, "shutdown", "null"),
    }), 0);
    const p1 = try s1.published(a, main);
    try testing.expectEqual(@as(usize, 2), p1.len);
    try testing.expectEqualStrings("E301", protocol.str(p1[0][0].object.get("code")).?);
    try testing.expectEqual(@as(usize, 0), p1[1].len);
    // a watched-file event for a used file checks main again (`run` reads the whole input up
    // front, so the file is on disk from the start; workspace_test.zig covers the file
    // appearing between two checks)
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "geo.rite", .data = geo_bad });
    const s2 = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, main, uses_geo),
        try req(a, 2, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try watched(a, geo, 2),
        try req(a, 3, "textDocument/documentSymbol", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{main})),
        try req(a, 4, "shutdown", "null"),
    }), 0);
    // main published once at the start and again after the event
    try testing.expectEqual(@as(usize, 2), (try s2.published(a, main)).len);
}

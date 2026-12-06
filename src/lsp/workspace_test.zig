//! Tests of the open documents and their analyses (`workspace.zig`): memory kept between
//! analyses, paths as clients write them, and which documents must be checked again when a
//! file appears, changes or goes away.

const std = @import("std");
const workspace = @import("workspace.zig");

const testing = std.testing;
const Workspace = workspace.Workspace;

test "a huge version's analysis memory isn't kept after the document shrinks" {
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..20_000) |i| try big.print(testing.allocator, "fn f{d}(a: Int) -> Int {{\n    return a + {d}\n}}\n", .{ i, i });
    try big.appendSlice(testing.allocator, "fn main() {}\n");
    const d = try ws.open("untitled:big", 1, big.items);
    try ws.analyze(d);
    try testing.expect(d.an_arena.queryCapacity() > 8 << 20);
    try ws.change(d, 2, "fn main() {}\n");
    try ws.analyze(d);
    try testing.expect(d.an_arena.queryCapacity() < 2 << 20);
}

const uri_mod = @import("uri.zig");

fn absTmp(a: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return tmp.dir.realPathFileAlloc(testing.io, ".", a);
}

fn fileUri(a: std.mem.Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    return uri_mod.fromPath(a, try std.fs.path.join(a, &.{ dir, rel }));
}

fn codes(d: *workspace.Document) usize {
    var n: usize = 0;
    for (d.result.?.an.diags) |x| if (x.file == 0) {
        n += 1;
    };
    return n;
}

const uses_geo = "use \"./geo.rite\"\n\nfn main() {\n    print(\"{geo.double(2)}\")\n}\n";
const geo_int = "pub fn double(n: Int) -> Int {\n    return n * 2\n}\n";
const geo_str = "pub fn double(n: Int) -> Str {\n    return \"x\"\n}\n";

test "a URI with `.`, `..` or `//` in its path still finds the open buffers it uses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    // neither file is on disk: both live only in the editor
    _ = try ws.open("file:///lsp-test/app/geo.rite", 1, geo_int);
    const main = try ws.open("file:///lsp-test/app/./sub/..//main.rite", 1, uses_geo);
    try ws.analyze(main);
    try testing.expectEqualStrings("/lsp-test/app/main.rite", main.path.?);
    try testing.expect(main.result.?.g.complete);
    try testing.expectEqual(@as(usize, 2), main.result.?.g.files.len);
    try testing.expectEqual(@as(usize, 0), codes(main));
}

test "a used file that doesn't exist yet: opening it checks its users again" {
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    const main = try ws.open("file:///lsp-test/new/main.rite", 1, uses_geo);
    try ws.analyze(main);
    try testing.expectEqual(@as(usize, 1), codes(main)); // E301: can't find
    try testing.expectEqualStrings("E301", main.result.?.an.diags[0].code);
    _ = try ws.open("file:///lsp-test/new/geo.rite", 1, geo_int);
    try testing.expect(main.dirty);
    try ws.analyze(main);
    try testing.expectEqual(@as(usize, 0), codes(main));
    // and closing it again brings the error back
    try testing.expect(ws.close("file:///lsp-test/new/geo.rite"));
    try testing.expect(main.dirty);
    try ws.analyze(main);
    try testing.expectEqual(@as(usize, 1), codes(main));
}

test "a used file that appears or changes on disk (a watched-file event) checks its users again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try absTmp(a, &tmp);
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    const main = try ws.open(try fileUri(a, dir, "main.rite"), 1, uses_geo);
    try ws.analyze(main);
    try testing.expectEqual(@as(usize, 1), codes(main));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "geo.rite", .data = geo_int });
    const geo_path = try std.fs.path.join(a, &.{ dir, "geo.rite" });
    // an event for a file nobody uses changes nothing
    ws.diskChanged(try std.fs.path.join(a, &.{ dir, "other.rite" }));
    try testing.expect(!main.dirty);
    ws.diskChanged(geo_path);
    try testing.expect(main.dirty);
    try ws.analyze(main);
    try testing.expectEqual(@as(usize, 0), codes(main));
    // changed on disk: checked again
    ws.diskChanged(geo_path);
    try testing.expect(main.dirty);
}

test "an entry that is a symlink into another folder: absolute paths, and open buffers are seen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try absTmp(a, &tmp);
    try tmp.dir.createDirPath(testing.io, "lib");
    try tmp.dir.createDirPath(testing.io, "app");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/main.rite", .data = uses_geo });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/geo.rite", .data = geo_int });
    try tmp.dir.symLink(testing.io, "../lib/main.rite", "app/main.rite", .{});
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    const main = try ws.open(try fileUri(a, dir, "app/main.rite"), 1, uses_geo);
    // the used file is open with unsaved changes
    const geo = try ws.open(try fileUri(a, dir, "lib/geo.rite"), 1, geo_str);
    try ws.analyze(main);
    const files = main.result.?.g.files;
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ dir, "lib/geo.rite" }), files[1].path);
    try testing.expectEqualStrings(geo_str, files[1].src);
    try ws.change(geo, 2, geo_int);
    try testing.expect(main.dirty);
}

test "a folder opened through a symlink: the buffer of a used file opened by its real path is seen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try absTmp(a, &tmp);
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/main.rite", .data = uses_geo });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/geo.rite", .data = geo_int });
    try tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    var ws: Workspace = .{ .gpa = testing.allocator, .io = testing.io };
    defer ws.deinit();
    const main = try ws.open(try fileUri(a, dir, "link/main.rite"), 1, uses_geo);
    const geo = try ws.open(try fileUri(a, dir, "real/geo.rite"), 1, geo_str);
    try ws.analyze(main);
    try testing.expectEqualStrings(geo_str, main.result.?.g.files[1].src);
    try ws.change(geo, 2, geo_int);
    try testing.expect(main.dirty);
}

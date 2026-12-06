//! `file://` URIs and paths, both ways. Only local files (`file:///p` or `file://localhost/p`)
//! become paths; any other URI (`untitled:Untitled-1`, a remote host) gives null, and the
//! server then checks that document's text on its own.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The absolute path a `file://` URI names (percent-decoded), or null.
pub fn toPath(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    var rest = cutPrefixIgnoreCase(uri, "file://") orelse return null;
    if (cutPrefixIgnoreCase(rest, "localhost")) |r| rest = r;
    if (rest.len == 0 or rest[0] != '/') return null;
    // a query or fragment is not part of the path
    if (std.mem.findAny(u8, rest, "?#")) |i| rest = rest[0..i];
    const out = try arena.alloc(u8, rest.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (c == '%' and i + 2 < rest.len) {
            const hi = std.fmt.charToDigit(rest[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(rest[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                out[n] = hi.? * 16 + lo.?;
                n += 1;
                i += 2;
                continue;
            }
        }
        out[n] = c;
        n += 1;
    }
    const path = out[0..n];
    if (std.mem.findScalar(u8, path, 0) != null) return null;
    return path;
}

/// A `file://` URI for an absolute path: every byte but `A-Z a-z 0-9 - . _ ~ /` is
/// percent-encoded (as VS Code writes them).
pub fn fromPath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "file://");
    if (path.len == 0 or path[0] != '/') try out.append(arena, '/');
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~/", c) != null) {
            try out.append(arena, c);
        } else {
            try out.print(arena, "%{X:0>2}", .{c});
        }
    }
    return out.items;
}

fn cutPrefixIgnoreCase(s: []const u8, prefix: []const u8) ?[]const u8 {
    if (s.len < prefix.len or !std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix)) return null;
    return s[prefix.len..];
}

const testing = std.testing;

test "file URIs to paths and back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("/home/u/a b/x.rite", (try toPath(a, "file:///home/u/a%20b/x.rite")).?);
    try testing.expectEqualStrings("/p/é.rite", (try toPath(a, "file:///p/%C3%A9.rite")).?);
    try testing.expectEqualStrings("/p/x.rite", (try toPath(a, "file://localhost/p/x.rite")).?);
    try testing.expectEqualStrings("/p/100%", (try toPath(a, "file:///p/100%")).?);
    try testing.expectEqualStrings("/p/%zz", (try toPath(a, "file:///p/%zz")).?);
    try testing.expectEqualStrings("/p/x.rite", (try toPath(a, "FILE:///p/x.rite?q#f")).?);
    try testing.expect((try toPath(a, "untitled:Untitled-1")) == null);
    try testing.expect((try toPath(a, "file://server/share/x.rite")) == null);
    try testing.expect((try toPath(a, "file:///p/%00x")) == null);
    try testing.expectEqualStrings("file:///home/u/a%20b/%C3%A9%3A.rite", try fromPath(a, "/home/u/a b/é:.rite"));
    const back = try fromPath(a, "/x/a b#c%.rite");
    try testing.expectEqualStrings("/x/a b#c%.rite", (try toPath(a, back)).?);
}

//! Problems in files that open documents `use` but that aren't open themselves. `rite check`
//! reports them (and `rite run` refuses to start), so the editor shows them too: each under its
//! own file's URI, which VS Code lists in the Problems panel. A file that is open publishes its
//! own problems from its own analysis instead. Only what changed is sent. A file that drops out
//! (its last user closed, its `use` removed) gets `[]`, unless it is open now: its own analysis
//! owns that URI then.

const std = @import("std");
const features = @import("features.zig");
const position = @import("position.zig");
const uri_mod = @import("uri.zig");
const workspace = @import("workspace.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const protocol = @import("protocol.zig");

pub const UsedFiles = struct {
    gpa: Allocator,
    /// URI -> the `publishDiagnostics` body last sent for it (keys and values in gpa)
    sent: std.array_hash_map.String([]const u8) = .empty,

    pub fn deinit(u: *UsedFiles) void {
        for (u.sent.keys(), u.sent.values()) |k, v| {
            u.gpa.free(k);
            u.gpa.free(v);
        }
        u.sent.deinit(u.gpa);
    }

    /// The notifications to send now (bodies in `arena`), from the open documents' latest
    /// analyses. The first document that uses a file speaks for it.
    pub fn sync(u: *UsedFiles, arena: Allocator, ws: *workspace.Workspace, enc: position.Encoding) Allocator.Error![]const []const u8 {
        const Now = struct { body: []const u8, count: usize };
        var now: std.array_hash_map.String(Now) = .empty;
        for (ws.docs.items) |d| {
            const r = if (d.result) |*x| x else continue;
            for (r.g.files[1..], 1..) |f, fi| {
                if (ws.openAt(f.path, f.canonical) != null) continue;
                const uri = try uri_mod.fromPath(arena, f.path);
                if (now.contains(uri)) continue;
                var aw: std.Io.Writer.Allocating = .init(arena);
                var js: Stringify = .{ .writer = &aw.writer };
                const n = notify(&js, arena, uri, r, @intCast(fi), enc) catch return error.OutOfMemory;
                try now.put(arena, uri, .{ .body = aw.written(), .count = n });
            }
        }

        var out: std.ArrayList([]const u8) = .empty;
        // files no open document uses any more (or that are open now)
        var i: usize = 0;
        while (i < u.sent.count()) {
            const uri = u.sent.keys()[i];
            if (now.contains(uri)) {
                i += 1;
                continue;
            }
            const path = try uri_mod.toPath(arena, uri);
            const open = if (path) |p| ws.openAt(p, null) != null else false;
            if (!open) try out.append(arena, try emptyBody(arena, uri));
            u.gpa.free(uri);
            u.gpa.free(u.sent.values()[i]);
            u.sent.orderedRemoveAt(i);
        }
        // files whose problems are new or changed
        for (now.keys(), now.values()) |uri, x| {
            if (u.sent.getPtr(uri)) |old| {
                if (std.mem.eql(u8, old.*, x.body)) continue;
                const copy = try u.gpa.dupe(u8, x.body);
                u.gpa.free(old.*);
                old.* = copy;
            } else {
                if (x.count == 0) continue; // never reported, still clean: nothing to say
                const key = try u.gpa.dupe(u8, uri);
                errdefer u.gpa.free(key);
                const copy = try u.gpa.dupe(u8, x.body);
                errdefer u.gpa.free(copy);
                try u.sent.put(u.gpa, key, copy);
            }
            try out.append(arena, x.body);
        }
        return out.items;
    }
};

fn notify(js: *Stringify, arena: Allocator, uri: []const u8, r: *workspace.Result, file: u32, enc: position.Encoding) features.Error!usize {
    try protocol.beginNotification(js, "textDocument/publishDiagnostics");
    const n = try features.usedFileDiagnostics(js, arena, uri, r, file, enc);
    try js.endObject();
    return n;
}

fn emptyBody(arena: Allocator, uri: []const u8) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var js: Stringify = .{ .writer = &aw.writer };
    protocol.beginNotification(&js, "textDocument/publishDiagnostics") catch return error.OutOfMemory;
    features.diagnostics(&js, arena, uri, null, null, .utf16) catch return error.OutOfMemory;
    js.endObject() catch return error.OutOfMemory;
    return aw.written();
}

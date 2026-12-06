//! The open documents and their analyses. Each document keeps one arena per version (its
//! text) and one per analysis (the loaded files, the checker's tables, the line table). A
//! document with a `file://` URI is loaded through `Overlay`: open buffers first, disk second,
//! so `use "./x.rite"` sees unsaved edits. Any other URI is checked as a text on its own.
//! Nothing here runs a program: only the loader, the parser and the checker.

const std = @import("std");
const diag = @import("../diag.zig");
const loader = @import("../loader.zig");
const parser = @import("../parser.zig");
const check = @import("../check.zig");
const find = @import("find.zig");
const position = @import("position.zig");
const uri_mod = @import("uri.zig");

const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

pub const Result = struct {
    g: loader.Graph,
    an: check.GraphAnalysis,
    /// of `g.files[0].src`, the document's text
    lines: position.Lines,

    pub fn world(r: *Result) find.World {
        return .{ .g = &r.g, .an = &r.an };
    }
};

pub const Document = struct {
    /// as the client sent it (gpa)
    uri: []const u8,
    /// the absolute path of a `file://` URI (gpa), null for any other URI
    path: ?[]const u8,
    version: i64,
    /// this version's text
    text_arena: ArenaAllocator,
    text: []const u8,
    /// the text (or a file it uses) changed since the last analysis
    dirty: bool = true,
    /// the last analysis, in `an_arena`
    an_arena: ArenaAllocator,
    result: ?Result = null,

    fn deinit(d: *Document, gpa: Allocator) void {
        d.text_arena.deinit();
        d.an_arena.deinit();
        gpa.free(d.uri);
        if (d.path) |p| gpa.free(p);
        gpa.destroy(d);
    }
};

pub const Workspace = struct {
    gpa: Allocator,
    io: std.Io,
    docs: std.ArrayList(*Document) = .empty,

    pub fn deinit(ws: *Workspace) void {
        for (ws.docs.items) |d| d.deinit(ws.gpa);
        ws.docs.deinit(ws.gpa);
    }

    pub fn get(ws: *Workspace, uri: []const u8) ?*Document {
        for (ws.docs.items) |d| if (std.mem.eql(u8, d.uri, uri)) return d;
        return null;
    }

    /// Opens a document (or replaces one already open under that URI).
    pub fn open(ws: *Workspace, uri: []const u8, version: i64, text: []const u8) Allocator.Error!*Document {
        if (ws.get(uri)) |d| {
            try ws.change(d, version, text);
            return d;
        }
        const d = try ws.gpa.create(Document);
        d.* = .{
            .uri = &.{},
            .path = null,
            .version = version,
            .text_arena = ArenaAllocator.init(ws.gpa),
            .text = "",
            .an_arena = ArenaAllocator.init(ws.gpa),
        };
        errdefer d.deinit(ws.gpa);
        d.uri = try ws.gpa.dupe(u8, uri);
        if (try uri_mod.toPath(d.an_arena.allocator(), uri)) |p| d.path = try ws.gpa.dupe(u8, p);
        try ws.change(d, version, text);
        try ws.docs.append(ws.gpa, d);
        return d;
    }

    /// The document's new text (full sync): a new arena for the new version.
    pub fn change(ws: *Workspace, d: *Document, version: i64, text: []const u8) Allocator.Error!void {
        var next = ArenaAllocator.init(ws.gpa);
        errdefer next.deinit();
        const copy = try next.allocator().dupe(u8, text);
        d.text_arena.deinit();
        d.text_arena = next;
        d.text = copy;
        d.version = version;
        d.dirty = true;
        ws.touched(d);
    }

    /// Closes a document. Files that use it read it from disk from now on.
    pub fn close(ws: *Workspace, uri: []const u8) bool {
        for (ws.docs.items, 0..) |d, i| if (std.mem.eql(u8, d.uri, uri)) {
            _ = ws.docs.orderedRemove(i);
            ws.touched(d);
            d.deinit(ws.gpa);
            return true;
        };
        return false;
    }

    /// Every other open document whose last analysis loaded `d`'s file must be checked again.
    fn touched(ws: *Workspace, d: *const Document) void {
        const path = d.path orelse return;
        for (ws.docs.items) |o| {
            if (o == d or o.dirty) continue;
            const r = o.result orelse continue;
            for (r.g.files) |f| if (std.mem.eql(u8, f.path, path) or std.mem.eql(u8, f.canonical, path)) {
                o.dirty = true;
                break;
            };
        }
    }

    /// Checks the document's current text (parse with recovery, load what it uses, analyze).
    pub fn analyze(ws: *Workspace, d: *Document) Allocator.Error!void {
        d.result = null;
        _ = d.an_arena.reset(.retain_capacity);
        const a = d.an_arena.allocator();
        var diags: diag.List = .{ .gpa = a };
        var g: loader.Graph = undefined;
        loaded: {
            if (d.path) |p| {
                var ov: Overlay = .{ .ws = ws };
                if (loader.load(a, ov.provider(), p, &diags, .{ .recover = true })) |x| {
                    g = x;
                    break :loaded;
                } else |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // can't happen (the overlay has the text), but then check it alone
                    error.EntryUnreadable => {},
                }
            }
            const text = try a.dupe(u8, d.text);
            const prog = try parser.parseRecover(a, text, &diags);
            g = try loader.single(a, d.path orelse "untitled.rite", text, prog);
        }
        const an = check.analyzeGraph(a, &g, &diags) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        d.result = .{ .g = g, .an = an, .lines = try position.Lines.init(a, g.files[0].src) };
        d.dirty = false;
    }
};

/// A `loader.Provider` that answers from the open documents first, then from the disk.
const Overlay = struct {
    ws: *Workspace,
    disk: loader.Disk = undefined,

    fn provider(o: *Overlay) loader.Provider {
        o.disk = .{ .io = o.ws.io };
        return .{ .ctx = o, .vtable = &.{ .canonical = canonical, .read = read, .list = list } };
    }

    fn openDoc(o: *Overlay, arena: Allocator, path: []const u8) ?*Document {
        const abs = std.fs.path.resolvePosix(arena, &.{path}) catch return null;
        for (o.ws.docs.items) |d| if (d.path) |p| if (std.mem.eql(u8, p, abs)) return d;
        return null;
    }

    fn canonical(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const o: *Overlay = @ptrCast(@alignCast(ctx));
        const dp = o.disk.provider();
        if (dp.vtable.canonical(dp.ctx, arena, path)) |c| return c;
        // an open document that isn't saved yet is a file too
        const d = o.openDoc(arena, path) orelse return null;
        return arena.dupe(u8, d.path.?) catch null;
    }

    fn read(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const o: *Overlay = @ptrCast(@alignCast(ctx));
        // a copy: the analysis must not point into another document's arena
        if (o.openDoc(arena, path)) |d| return arena.dupe(u8, d.text) catch null;
        const dp = o.disk.provider();
        return dp.vtable.read(dp.ctx, arena, path);
    }

    fn list(ctx: *anyopaque, arena: Allocator, dir: []const u8) []const []const u8 {
        const o: *Overlay = @ptrCast(@alignCast(ctx));
        const dp = o.disk.provider();
        return dp.vtable.list(dp.ctx, arena, dir);
    }
};

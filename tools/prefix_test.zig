//! The editor's crash guard (PLAN.md §5c): an editor checks whatever is in the buffer, which is
//! mostly half-typed code. For every example program (tests/cases/*.rite and every ```rite block
//! in docs/*.md and docs/errors/*.md) this runs `parser.parseRecover` + `check.analyze` on every
//! prefix, byte by byte, each in its own arena on the leak-checking test allocator. A Zig panic
//! fails the run. It also checks what the editor relies on:
//!   - recovery reports exactly the diagnostic `parser.parse` (the CLI) reports, or none;
//!   - every diagnostic has a fix and a span inside the text.
//! A second test does the same for every example with one line deleted or doubled, and with one
//! byte deleted.
//! A third test loads each program of several files (tests/modules) with every prefix of each of
//! its files, and analyzes the whole graph.
//! Runs from the repo root (`zig build test` sets the working directory).

const std = @import("std");
const rite = @import("rite");
const parser = rite.parser;
const check = rite.check;
const diag = rite.diag;
const index = rite.lsp_index;
const complete = rite.lsp_complete;

/// Definition, hover and completion at `off` of file 0: no crash, and every answer inside its file.
fn askIndex(arena: std.mem.Allocator, w: index.find.World, off: usize) !void {
    const o: u32 = @intCast(off);
    if (index.definition(w, 0, o)) |loc| {
        try std.testing.expect(loc.file < w.g.files.len);
        try std.testing.expect(loc.span.start <= loc.span.end and loc.span.end <= w.g.files[loc.file].src.len);
    }
    if (try index.hover(arena, w, 0, o)) |h| {
        try std.testing.expect(h.span.start <= o and o <= h.span.end and h.span.end <= w.g.files[0].src.len);
        try std.testing.expect(h.code.len > 0);
    }
    for (try complete.items(arena, w, 0, o)) |it| try std.testing.expect(it.label.len > 0);
}

const Sources = struct {
    gpa: std.mem.Allocator,
    texts: std.ArrayList([]const u8) = .empty,
    /// file contents the texts point into
    files: std.ArrayList([]u8) = .empty,

    fn deinit(s: *Sources) void {
        for (s.files.items) |f| s.gpa.free(f);
        s.files.deinit(s.gpa);
        s.texts.deinit(s.gpa);
    }

    fn read(s: *Sources, io: std.Io, dir_path: []const u8, ext: []const u8) !usize {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ext)) continue;
            const data = try dir.readFileAlloc(io, e.name, s.gpa, .limited(1 << 20));
            try s.files.append(s.gpa, data);
            if (std.mem.eql(u8, ext, ".rite")) {
                try s.texts.append(s.gpa, data);
                n += 1;
            } else n += try s.blocks(data);
        }
        return n;
    }

    /// The body of every ```rite block (fence lines may carry `error=E123`).
    fn blocks(s: *Sources, md: []const u8) !usize {
        var n: usize = 0;
        var pos: usize = 0;
        var body_start: ?usize = null;
        while (pos < md.len) {
            const end = std.mem.findScalarPos(u8, md, pos, '\n') orelse md.len;
            const line = md[pos..end];
            if (body_start) |b| {
                if (std.mem.startsWith(u8, line, "```")) {
                    try s.texts.append(s.gpa, md[b..pos]);
                    n += 1;
                    body_start = null;
                }
            } else if (std.mem.startsWith(u8, line, "```rite")) {
                body_start = @min(end + 1, md.len);
            }
            pos = end + 1;
        }
        return n;
    }
};

fn onePrefix(gpa: std.mem.Allocator, src: []const u8, full: bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diags: diag.List = .{ .gpa = arena };
    const prog = try parser.parseRecover(arena, src, &diags);
    const g = try rite.loader.single(arena, "", src, prog);
    var an = try check.analyzeGraph(arena, &g, &diags);
    // what the editor asks while this is being typed: at the cursor (the end) and, once the
    // whole example is there, at every byte
    const w: index.find.World = .{ .g = &g, .an = &an };
    try askIndex(arena, w, src.len);
    if (full) for (0..src.len) |off| try askIndex(arena, w, off);
    _ = try index.symbols(arena, src, prog);

    var cli_diags: diag.List = .{ .gpa = arena };
    if (parser.parse(arena, src, &cli_diags)) |cli_prog| {
        // no syntax error: the same declarations, none of them a stub
        try std.testing.expectEqual(cli_prog.decls.len, prog.decls.len);
        for (prog.decls) |d| switch (d) {
            .broken => return error.StubWithoutSyntaxError,
            .func => |f| if (f.broken) return error.StubWithoutSyntaxError,
            else => {},
        };
    } else |e| {
        if (e != error.Syntax) return e;
        try std.testing.expectEqual(@as(usize, 1), cli_diags.items.items.len);
        try std.testing.expect(an.diags.len >= 1);
        const want = cli_diags.items.items[0];
        const got = an.diags[0];
        try std.testing.expectEqualStrings(want.code, got.code);
        try std.testing.expectEqualStrings(want.message, got.message);
        try std.testing.expectEqual(want.span, got.span);
        // only one syntax error, however many declarations broke
        for (an.diags[1..]) |d| try std.testing.expect(d.code[1] != '0');
    }
    for (an.diags) |d| {
        if (d.hint == null) {
            std.debug.print("{s} has no fix: {s}\n", .{ d.code, d.message });
            return error.DiagnosticWithoutFix;
        }
        try std.testing.expect(d.span.start <= d.span.end and d.span.end <= src.len);
    }
}

test "every prefix of every example: editor parse + analyze, no crash, no leak" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var srcs: Sources = .{ .gpa = gpa };
    defer srcs.deinit();
    const cases = try srcs.read(io, "tests/cases", ".rite");
    const docs = try srcs.read(io, "docs", ".md") + try srcs.read(io, "docs/errors", ".md");
    // guard against a wrong working directory turning this into a test of nothing
    try std.testing.expect(cases >= 15 and docs >= 150);

    for (srcs.texts.items) |s| {
        var i: usize = 0;
        while (i <= s.len) : (i += 1) {
            onePrefix(gpa, s[0..i], i == s.len) catch |e| {
                std.debug.print("failed on this prefix ({d} of {d} bytes):\n{s}\n", .{ i, s.len, s[0..i] });
                return e;
            };
        }
    }
}

test "every example with a line deleted or doubled, or a byte deleted: recovery goes on after the break" {
    // a prefix only breaks the end of a file; these break the middle, so the declarations after
    // the broken one go through recovery's skip-and-continue
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var srcs: Sources = .{ .gpa = gpa };
    defer srcs.deinit();
    _ = try srcs.read(io, "tests/cases", ".rite");
    _ = try srcs.read(io, "docs", ".md");
    _ = try srcs.read(io, "docs/errors", ".md");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (srcs.texts.items) |s| {
        var line_start: usize = 0;
        while (line_start < s.len) {
            const line_end = if (std.mem.findScalarPos(u8, s, line_start, '\n')) |nl| nl + 1 else s.len;
            for ([_]bool{ false, true }) |double| {
                buf.clearRetainingCapacity();
                try buf.appendSlice(gpa, s[0..line_start]);
                if (double) try buf.appendSlice(gpa, s[line_start..line_end]); // else the line is gone
                if (double) try buf.appendSlice(gpa, s[line_start..line_end]);
                try buf.appendSlice(gpa, s[line_end..]);
                onePrefix(gpa, buf.items, false) catch |e| {
                    std.debug.print("failed on this text:\n{s}\n", .{buf.items});
                    return e;
                };
            }
            line_start = line_end;
        }
        for (0..s.len) |i| {
            buf.clearRetainingCapacity();
            try buf.appendSlice(gpa, s[0..i]);
            try buf.appendSlice(gpa, s[i + 1 ..]);
            onePrefix(gpa, buf.items, false) catch |e| {
                std.debug.print("failed on this text:\n{s}\n", .{buf.items});
                return e;
            };
        }
    }
}

/// Every `.rite` file under `dir` (a symlink is read as the file it points to), with its path
/// relative to `dir`.
fn treeFiles(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, prefix: []const u8, out: *std.ArrayList([2][]const u8)) !void {
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const path = if (prefix.len == 0) try gpa.dupe(u8, e.name) else try std.fs.path.join(gpa, &.{ prefix, e.name });
        if (e.kind == .directory) {
            defer gpa.free(path);
            var sub = try dir.openDir(io, e.name, .{ .iterate = true });
            defer sub.close(io);
            try treeFiles(gpa, io, sub, path, out);
        } else if ((e.kind == .file or e.kind == .sym_link) and std.mem.endsWith(u8, e.name, ".rite")) {
            const data = try dir.readFileAlloc(io, e.name, gpa, .limited(1 << 20));
            try out.append(gpa, .{ path, data });
        } else gpa.free(path);
    }
}

test "programs of several files (tests/modules): every prefix of every file, loaded and analyzed together" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var top = try std.Io.Dir.cwd().openDir(io, "tests/modules", .{ .iterate = true });
    defer top.close(io);
    var programs: usize = 0;
    var it = top.iterate();
    while (try it.next(io)) |prog_dir| {
        if (prog_dir.kind != .directory) continue;
        programs += 1;
        var dir = try top.openDir(io, prog_dir.name, .{ .iterate = true });
        defer dir.close(io);
        var files: std.ArrayList([2][]const u8) = .empty;
        defer {
            for (files.items) |f| {
                gpa.free(f[0]);
                gpa.free(f[1]);
            }
            files.deinit(gpa);
        }
        try treeFiles(gpa, io, dir, "", &files);
        for (files.items, 0..) |cut, k| {
            var i: usize = 0;
            while (i <= cut[1].len) : (i += 1) {
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var mem: rite.loader.Memory = .{};
                for (files.items, 0..) |f, j| try mem.put(arena, f[0], if (j == k) f[1][0..i] else f[1]);
                var diags: diag.List = .{ .gpa = arena };
                const g = rite.loader.load(arena, mem.provider(), "main.rite", &diags, .{ .recover = true }) catch |e| {
                    std.debug.print("{s}/{s}, {d} bytes: {s}\n", .{ prog_dir.name, cut[0], i, @errorName(e) });
                    return e;
                };
                var an = try check.analyzeGraph(arena, &g, &diags);
                const w: index.find.World = .{ .g = &g, .an = &an };
                try askIndex(arena, w, @min(i, g.files[0].src.len));
                for (an.diags) |d| {
                    if (d.hint == null) {
                        std.debug.print("{s}/{s}, {d} bytes: {s} has no fix: {s}\n", .{ prog_dir.name, cut[0], i, d.code, d.message });
                        return error.DiagnosticWithoutFix;
                    }
                    try std.testing.expect(d.span.start <= d.span.end and d.span.end <= g.files[d.file].src.len);
                }
            }
        }
    }
    try std.testing.expect(programs >= 10);
}

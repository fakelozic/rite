//! Loads a program's files: the entry file, then every file it `use`s (`use "./util.rite"`),
//! and so on, each parsed once. The result is a `Graph` the checker takes as a whole.
//!
//! - A `use` path starts with `./` or `../`, ends in `.rite`, and is relative to the directory of
//!   the file that contains it: never the working directory, no search path, no config file.
//! - Two paths that reach the same file (after symlinks) load it once.
//! - A cycle (a.rite uses b.rite, which uses a.rite) is an error that lists the files.
//!
//! Files come from a `Provider`: `Disk` for the command line; an editor can give its own, which
//! answers from the text in its open buffers. Nothing here runs a program, so a language server
//! can use this as it is.

const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");

const Allocator = std.mem.Allocator;

/// `path` (symlinks followed) is a regular file.
pub fn isRegular(arena: Allocator, path: []const u8) bool {
    const linux = std.os.linux;
    const z = arena.dupeSentinel(u8, path, 0) catch return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return false;
    return linux.S.ISREG(st.mode);
}
const Span = ast.Span;

/// Where file contents come from. Paths given to it are what the loader built: the entry path as
/// given, joined with each `use` path (relative to the working directory, or absolute).
pub const Provider = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The file's path with symlinks resolved, or null if there is no such file. Two paths
        /// that give the same answer are the same file.
        canonical: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8,
        /// The file's text, or null if it can't be read (a directory, no permission, ...).
        read: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8,
        /// The names of the entries in a directory, for "did you mean" fixes (may be empty).
        list: *const fn (ctx: *anyopaque, arena: Allocator, dir: []const u8) []const []const u8,
    };
};

/// Files on disk, for the command line.
pub const Disk = struct {
    io: std.Io,

    pub fn provider(d: *Disk) Provider {
        return .{ .ctx = d, .vtable = &.{ .canonical = canonical, .read = read, .list = list } };
    }

    fn canonical(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        return std.Io.Dir.cwd().realPathFileAlloc(d.io, path, arena) catch null;
    }

    fn read(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        // only a regular file: reading a fifo would wait for a writer forever
        if (!isRegular(arena, path)) return null;
        return std.Io.Dir.cwd().readFileAlloc(d.io, path, arena, .limited(64 << 20)) catch null;
    }

    fn list(ctx: *anyopaque, arena: Allocator, dir_path: []const u8) []const []const u8 {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        var dir = std.Io.Dir.cwd().openDir(d.io, dir_path, .{ .iterate = true }) catch return &.{};
        defer dir.close(d.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(d.io) catch null) |e| {
            if (names.items.len >= 1000) break;
            names.append(arena, arena.dupe(u8, e.name) catch break) catch break;
        }
        return names.items;
    }
};

/// Files held in memory, by path: tests, the docs generator, and an editor's open buffers.
/// Paths are compared after `.`/`..` are resolved; there are no symlinks.
pub const Memory = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn put(m: *Memory, arena: Allocator, path: []const u8, text: []const u8) Allocator.Error!void {
        try m.files.put(arena, try std.fs.path.resolvePosix(arena, &.{path}), text);
    }

    pub fn provider(m: *Memory) Provider {
        return .{ .ctx = m, .vtable = &.{ .canonical = canonical, .read = read, .list = list } };
    }

    fn canonical(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        const p = std.fs.path.resolvePosix(arena, &.{path}) catch return null;
        return if (m.files.contains(p)) p else null;
    }

    fn read(ctx: *anyopaque, arena: Allocator, path: []const u8) ?[]const u8 {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        return m.files.get(std.fs.path.resolvePosix(arena, &.{path}) catch return null);
    }

    fn list(ctx: *anyopaque, arena: Allocator, dir: []const u8) []const []const u8 {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        const d = std.fs.path.resolvePosix(arena, &.{dir}) catch return &.{};
        var names: std.ArrayList([]const u8) = .empty;
        var it = m.files.keyIterator();
        while (it.next()) |k| {
            const kd = std.fs.path.dirname(k.*) orelse ".";
            if (std.mem.eql(u8, kd, d)) names.append(arena, std.fs.path.basename(k.*)) catch break;
        }
        return names.items;
    }
};

/// One `use "..."` line of a file and the file it loaded.
pub const Import = struct {
    /// index of the `use` in the file's `prog.decls`
    decl: u32,
    /// index in `Graph.files`; null when the path is bad or the file couldn't be loaded (that
    /// was reported, so the checker treats the module as unknown and says nothing more)
    file: ?u32,
};

pub const File = struct {
    /// as shown in messages: the entry path as given, joined with each `use` path on the way
    path: []const u8,
    /// with symlinks resolved; the key that makes two paths to one file load it once
    canonical: []const u8,
    src: []const u8,
    /// null when the file has a syntax error (not in editor mode, which always gives a program)
    prog: ?ast.Program,
    imports: []Import,
};

pub const Graph = struct {
    /// `files[0]` is the entry
    files: []File,
    /// every file index, each after the files it uses (a cycle is cut where it closes)
    order: []u32,
    /// false for a one-file graph made by `single`: its `use` lines were never loaded
    complete: bool = true,
};

pub const Options = struct {
    /// parse with `parser.parseRecover` (editors), so every file gives a program
    recover: bool = false,
    /// keep every path absolute when the entry's is (editors turn paths into URIs and match them
    /// with open documents); otherwise a folder reached through a symlink is shortened relative
    /// to the working folder, for messages
    keep_absolute: bool = false,
};

const State = enum { loading, done };

const Loader = struct {
    arena: Allocator,
    provider: Provider,
    diags: *diag.List,
    opts: Options,
    files: std.ArrayList(File) = .empty,
    state: std.ArrayList(State) = .empty,
    by_canonical: std.StringHashMapUnmanaged(u32) = .empty,
    order: std.ArrayList(u32) = .empty,
    /// the files being loaded, outermost first (a `use` of one of these closes a cycle)
    stack: std.ArrayList(u32) = .empty,

    fn err(l: *Loader, file: u32, code: []const u8, s: Span, fix: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        l.diags.file = file;
        l.diags.addHint(code, s, fix, fmt, args);
    }

    /// `dir` (absolute) relative to the working folder when it is inside it, for messages.
    fn shortDir(l: *Loader, dir: []const u8) []const u8 {
        if (l.opts.keep_absolute) return dir;
        const cwd = l.provider.vtable.canonical(l.provider.ctx, l.arena, ".") orelse return dir;
        if (std.mem.eql(u8, dir, cwd)) return ".";
        if (std.mem.startsWith(u8, dir, cwd) and dir.len > cwd.len and dir[cwd.len] == '/') return dir[cwd.len + 1 ..];
        return dir;
    }

    fn add(l: *Loader, path: []const u8, canonical: []const u8, src: []const u8) !u32 {
        const idx: u32 = @intCast(l.files.items.len);
        const prev = l.diags.file;
        defer l.diags.file = prev;
        l.diags.file = idx;
        var prog: ?ast.Program = null;
        if (l.opts.recover) {
            prog = try parser.parseRecover(l.arena, src, l.diags);
        } else {
            prog = parser.parse(l.arena, src, l.diags) catch |e| switch (e) {
                error.Syntax => null,
                else => |x| return x,
            };
        }
        try l.files.append(l.arena, .{ .path = path, .canonical = canonical, .src = src, .prog = prog, .imports = &.{} });
        try l.state.append(l.arena, .loading);
        try l.by_canonical.put(l.arena, canonical, idx);
        return idx;
    }

    /// Load every file `idx` uses (depth first), then list `idx` in `order`.
    fn visit(l: *Loader, idx: u32) Allocator.Error!void {
        try l.stack.append(l.arena, idx);
        defer _ = l.stack.pop();
        var imports: std.ArrayList(Import) = .empty;
        const prog = l.files.items[idx].prog orelse ast.Program{ .decls = &.{} };
        for (prog.decls, 0..) |d, di| {
            if (d != .use) continue;
            const u = d.use;
            const rel = u.path orelse continue;
            const target = try l.resolve(idx, u, rel);
            try imports.append(l.arena, .{ .decl = @intCast(di), .file = target });
        }
        l.files.items[idx].imports = try imports.toOwnedSlice(l.arena);
        l.state.items[idx] = .done;
        try l.order.append(l.arena, idx);
    }

    /// The file a `use` in file `from` names, loading it if it's new; null (and a diagnostic)
    /// when it can't be loaded.
    fn resolve(l: *Loader, from: u32, u: ast.Use, rel: []const u8) Allocator.Error!?u32 {
        const s = u.path_span;
        const base = std.fs.path.basename(rel);
        if (std.mem.findAny(u8, rel, "\\{}") != null) {
            l.err(from, "E300", s, "write the path as plain text, without `\\` or `{...}`", "a `use` path can't have escapes or `{{...}}`", .{});
            return null;
        }
        if (std.fs.path.isAbsolute(rel)) {
            l.err(from, "E300", s, try l.format("write it relative to this file, e.g. `\"./{s}\"` or `\"../lib/{s}\"`", .{ base, base }), "a `use` path can't be absolute", .{});
            return null;
        }
        if (!std.mem.startsWith(u8, rel, "./") and !std.mem.startsWith(u8, rel, "../")) {
            const fixed = if (std.mem.endsWith(u8, rel, ".rite")) rel else try l.format("{s}.rite", .{rel});
            l.err(from, "E300", s, try l.format("write `\"./{s}\"` (the path is relative to this file); a built-in module is written without quotes: `use fs`", .{fixed}), "a `use` path starts with `./` or `../`", .{});
            return null;
        }
        if (!std.mem.endsWith(u8, rel, ".rite") or base.len <= ".rite".len) {
            l.err(from, "E300", s, try l.format("write the file's full name: `\"{s}.rite\"`", .{std.mem.trimEnd(u8, rel, "/")}), "a `use` path names a `.rite` file", .{});
            return null;
        }
        const f = l.files.items[from];
        var dir = std.fs.path.dirname(f.path) orelse ".";
        // a file reached through a symlink: its `use` paths are relative to where it really is
        // (the folder as written stays when it is the same, so messages keep the short path)
        if (std.fs.path.dirname(f.canonical)) |real_dir| {
            const here = l.provider.vtable.canonical(l.provider.ctx, l.arena, dir);
            if (here == null or !std.mem.eql(u8, here.?, real_dir)) dir = l.shortDir(real_dir);
        }
        const joined = try std.fs.path.resolvePosix(l.arena, &.{ dir, rel });
        const canonical = l.provider.vtable.canonical(l.provider.ctx, l.arena, joined) orelse {
            const near = l.nearFile(std.fs.path.dirname(joined) orelse ".", base);
            const fix = if (near) |n|
                try l.format("did you mean `\"{s}{s}\"`? (looked for {s})", .{ rel[0 .. rel.len - base.len], n, joined })
            else
                try l.format("create {s}, or fix the path (it is relative to this file)", .{joined});
            l.err(from, "E301", s, fix, "can't find `{s}`", .{rel});
            return null;
        };
        if (l.by_canonical.get(canonical)) |j| {
            if (l.state.items[j] == .loading) l.cycle(from, s, j);
            return j;
        }
        const src = l.provider.vtable.read(l.provider.ctx, l.arena, joined) orelse {
            l.err(from, "E301", s, try l.format("check that {s} is a file you can read", .{joined}), "can't read `{s}`", .{rel});
            return null;
        };
        const j = try l.add(joined, canonical, src);
        try l.visit(j);
        return j;
    }

    /// `from` uses `target`, which is still loading: report the files that use each other.
    fn cycle(l: *Loader, from: u32, s: Span, target: u32) void {
        var chain: std.ArrayList(u8) = .empty;
        const at = std.mem.findScalar(u32, l.stack.items, target) orelse 0;
        for (l.stack.items[at..]) |f| {
            chain.print(l.arena, "{s} -> ", .{l.files.items[f].path}) catch return;
        }
        chain.appendSlice(l.arena, l.files.items[target].path) catch return;
        l.err(from, "E302", s, "move what these files share into a new file that each of them uses, so no file uses itself through the others", "files can't use each other in a circle: {s}", .{chain.items});
    }

    /// A `.rite` file in `dir` whose name is close to `name`.
    fn nearFile(l: *Loader, dir: []const u8, name: []const u8) ?[]const u8 {
        const names = l.provider.vtable.list(l.provider.ctx, l.arena, dir);
        var ritefiles: std.ArrayList([]const u8) = .empty;
        for (names) |n| if (std.mem.endsWith(u8, n, ".rite")) ritefiles.append(l.arena, n) catch return null;
        return diag.closest(name, ritefiles.items);
    }

    fn format(l: *Loader, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(l.arena, f, args);
    }
};

pub const LoadError = error{ OutOfMemory, EntryUnreadable };

/// Load `entry` and every file it uses. Problems (syntax errors, bad paths, missing files,
/// cycles) go into `diags`, each with its file index; loading goes on past them, so one run
/// reports every file's problems. `error.EntryUnreadable` when the entry itself can't be read.
pub fn load(arena: Allocator, provider: Provider, entry: []const u8, diags: *diag.List, opts: Options) LoadError!Graph {
    var l: Loader = .{ .arena = arena, .provider = provider, .diags = diags, .opts = opts };
    const src = provider.vtable.read(provider.ctx, arena, entry) orelse return error.EntryUnreadable;
    const canonical = provider.vtable.canonical(provider.ctx, arena, entry) orelse entry;
    const prev = diags.file;
    defer diags.file = prev;
    const idx = try l.add(entry, canonical, src);
    try l.visit(idx);
    return .{ .files = l.files.items, .order = l.order.items };
}

/// A graph of one file whose `use` lines aren't loaded (`complete` is false): for checking one
/// text on its own (`check.check`, `check.analyze`).
pub fn single(arena: Allocator, path: []const u8, src: []const u8, prog: ast.Program) Allocator.Error!Graph {
    var imports: std.ArrayList(Import) = .empty;
    for (prog.decls, 0..) |d, di| if (d == .use and d.use.path != null) {
        try imports.append(arena, .{ .decl = @intCast(di), .file = null });
    };
    const files = try arena.alloc(File, 1);
    files[0] = .{ .path = path, .canonical = path, .src = src, .prog = prog, .imports = imports.items };
    const order = try arena.alloc(u32, 1);
    order[0] = 0;
    return .{ .files = files, .order = order, .complete = false };
}

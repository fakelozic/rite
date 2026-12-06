//! Runs the functions of the built-in modules (`stdlib.zig` has their signatures). Files are
//! reached with Linux system calls directly (rite targets Linux only, without libc), so every
//! failure keeps its errno, which becomes the error's kind (`e.kind`). Every message starts with
//! the call and its paths: `fs.read("notes.txt"): no such file or directory`.
//!
//! - `fs.write` and `fs.copy` write a temporary file next to the target, `fsync` it, rename it
//!   over the target and `fsync` the folder, so a reader (or a crash) sees the old file or the
//!   new one, never half of one. A file that is replaced keeps its permission bits; a symlink is
//!   followed, so the file it points to changes. The temporary file is removed on every error.
//! - `fs.info`, `fs.list` and `fs.walk` never follow a symlink inside a folder: it is reported as
//!   kind `link`. The folder given to `list` and `walk` itself may be a symlink. `walk` and
//!   `remove_tree` open each folder relative to its parent's descriptor with `O_NOFOLLOW`, so a
//!   folder swapped for a symlink mid-walk is never entered and no path gets too long.

const std = @import("std");
const linux = std.os.linux;
const ast = @import("ast.zig");
const V = @import("value.zig");
const I = @import("interp.zig");
const stdlib = @import("stdlib.zig");
const builtins = @import("builtins.zig");

const Interp = I.Interp;
const Value = V.Value;
const Allocator = std.mem.Allocator;
const Kind = stdlib.ErrorKind;
const AT_FDCWD = linux.AT.FDCWD;

/// A failed system call (`Ctx.errno` says which errno), or out of memory.
const SysError = error{Sys} || Allocator.Error;
/// Anything a library function can end with.
const RunError = SysError || I.EvalError;

const stat_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true, .INO = true, .NLINK = true };

/// The most `fs.read` and its kin read: a bigger file fails (kind `io`) instead of filling memory.
const max_read: u64 = 1 << 30;
/// How deep `fs.walk` goes (each level holds one open folder). `fs.remove_tree` has no limit of
/// its own: it stops at the open-file limit ("too many open files"), about 1000 levels.
const max_depth = 256;

/// One call of a library function.
const Ctx = struct {
    it: *Interp,
    e: *ast.Expr,
    id: stdlib.Id,
    args: []const Value,
    errno: linux.E = .SUCCESS,
    /// the path a failure is about, when it isn't plain from the call (a parent folder, one of
    /// two paths)
    at: ?[]const u8 = null,
    /// a reason that says more than the errno's text
    why: ?[]const u8 = null,

    fn sys(c: *Ctx, rc: usize) SysError!usize {
        const en = linux.errno(rc);
        if (en == .SUCCESS) return rc;
        c.errno = en;
        return error.Sys;
    }

    fn failErrno(c: *Ctx, en: linux.E) SysError {
        c.errno = en;
        return error.Sys;
    }

    fn z(c: *Ctx, p: []const u8) Allocator.Error![:0]u8 {
        return c.it.a.dupeSentinel(u8, p, 0);
    }

    fn str(c: *Ctx, i: usize) []const u8 {
        return c.args[i].str;
    }

    /// `fs.read("x"): <what>`, as an ordinary error of kind `kind`.
    fn fail(c: *Ctx, kind: Kind, comptime fmt: []const u8, args: anytype) I.EvalError {
        var aw: std.Io.Writer.Allocating = .init(c.it.a);
        c.head(&aw.writer) catch {};
        aw.writer.print(": " ++ fmt, args) catch {};
        return c.it.failAt(c.e.span, kind, aw.written());
    }

    fn head(c: *Ctx, w: *std.Io.Writer) !void {
        const f = stdlib.fns[@intFromEnum(c.id)];
        try w.print("{s}.{s}(", .{ @tagName(f.module), f.name });
        for (c.args, 0..) |a, i| {
            if (i > 0) try w.writeAll(", ");
            switch (a) {
                .str => |s| try V.writeQuoted(w, s),
                .int => |n| if (c.id == .fs_chmod) try w.print("0o{o}", .{n}) else try w.print("{d}", .{n}),
                else => try w.writeAll("..."),
            }
        }
        try w.writeByte(')');
    }

    fn failSys(c: *Ctx) I.EvalError {
        const kind = kindOf(c.errno);
        const why = c.why orelse reason(c.errno);
        if (c.at) |at| return c.fail(kind, "{s} (at {f})", .{ why, quoted(at) });
        return c.fail(kind, "{s}", .{why});
    }
};

const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try V.writeQuoted(w, q.s);
    }
};

fn quoted(s: []const u8) Quoted {
    return .{ .s = s };
}

/// A file name that may not be UTF-8: each bad byte is shown as `\xff`.
const QuotedBytes = struct {
    s: []const u8,
    pub fn format(q: QuotedBytes, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var out: [4096]u8 = undefined;
        var b: std.Io.Writer = .fixed(&out);
        var i: usize = 0;
        while (i < q.s.len) {
            const n = std.unicode.utf8ByteSequenceLength(q.s[i]) catch 0;
            if (n > 0 and i + n <= q.s.len and std.meta.isError(std.unicode.utf8Decode(q.s[i .. i + n])) == false) {
                b.writeAll(q.s[i .. i + n]) catch break;
                i += n;
            } else {
                b.print("\\x{x:0>2}", .{q.s[i]}) catch break;
                i += 1;
            }
        }
        // the escapes are already in place; quote the rest the usual way
        try w.writeByte('"');
        for (b.buffered()) |ch| switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            else => try w.writeByte(ch),
        };
        try w.writeByte('"');
    }
};

/// What kind of error an errno is.
pub fn kindOf(en: linux.E) Kind {
    return switch (en) {
        .NOENT => .not_found,
        .ACCES, .PERM, .ROFS => .permission,
        .EXIST => .exists,
        .NOTEMPTY => .not_empty,
        .NOTDIR => .not_dir,
        .ISDIR => .is_dir,
        .LOOP => .loop,
        .BUSY, .TXTBSY => .busy,
        .NOSPC, .DQUOT => .no_space,
        .INVAL, .NAMETOOLONG, .ILSEQ, .XDEV => .invalid,
        .TIMEDOUT => .timeout,
        else => .io,
    };
}

/// The errno in plain words.
fn reason(en: linux.E) []const u8 {
    return switch (en) {
        .NOENT => "no such file or directory",
        .ACCES, .PERM => "permission denied",
        .ROFS => "the file system is read-only",
        .EXIST => "it already exists",
        .NOTEMPTY => "the folder isn't empty",
        .NOTDIR => "a part of the path is not a folder",
        .ISDIR => "it is a folder",
        .INVAL => "invalid argument",
        .NAMETOOLONG => "the name is too long",
        .LOOP => "too many levels of symbolic links",
        .NOSPC => "no space left on the device",
        .DQUOT => "the disk quota is used up",
        .XDEV => "the two paths are on different file systems",
        .IO => "input/output error",
        .MFILE, .NFILE => "too many open files",
        .BUSY => "the file is busy",
        .TXTBSY => "the file is a running program",
        .FBIG => "the file is too big",
        .NOMEM => "out of memory",
        else => std.enums.tagName(linux.E, en) orelse "unknown error",
    };
}

fn retryOpen(c: *Ctx, dirfd: linux.fd_t, path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) SysError!linux.fd_t {
    while (true) {
        const rc = linux.openat(dirfd, path, flags, mode);
        if (linux.errno(rc) == .INTR) continue;
        return @intCast(try c.sys(rc));
    }
}

fn openRead(c: *Ctx, path: []const u8) SysError!linux.fd_t {
    return retryOpen(c, AT_FDCWD, try c.z(path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
}

fn fsync(fd: linux.fd_t) linux.E {
    while (true) {
        const en = linux.errno(linux.fsync(fd));
        if (en != .INTR) return en;
    }
}

fn tooBig(c: *Ctx) I.EvalError {
    return c.fail(.io, "the file is bigger than 1 GiB, the most `fs.{s}` reads at once", .{stdlib.fns[@intFromEnum(c.id)].name});
}

/// The whole file, from its start; more than `max_read` bytes fail.
fn readFd(c: *Ctx, fd: linux.fd_t) RunError![]u8 {
    const heap = c.it.heap;
    var list: std.ArrayList(u8) = .empty;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) == .SUCCESS) {
        if (st.size > max_read) return tooBig(c);
        try list.ensureTotalCapacity(heap, @intCast(st.size + 1));
    }
    while (true) {
        try list.ensureUnusedCapacity(heap, 16 * 1024);
        const dest = list.unusedCapacitySlice();
        const rc = linux.read(fd, dest.ptr, dest.len);
        if (linux.errno(rc) == .INTR) continue;
        const n = try c.sys(rc);
        if (n == 0) break;
        list.items.len += n;
        // a file that grows, or one whose size the system doesn't know (`/proc`, a pipe)
        if (list.items.len > max_read) return tooBig(c);
    }
    return list.items;
}

fn writeAll(c: *Ctx, fd: linux.fd_t, data: []const u8) SysError!void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, @min(data.len - off, 1 << 30));
        if (linux.errno(rc) == .INTR) continue;
        off += try c.sys(rc);
    }
}

/// The file's text. `lossy`: bytes that aren't UTF-8 become U+FFFD instead of failing.
fn readText(c: *Ctx, path: []const u8, lossy: bool) RunError![]const u8 {
    const fd = try openRead(c, path);
    defer _ = linux.close(fd);
    const data = try readFd(c, fd);
    if (lossy) return toValidUtf8(c.it.heap, data);
    if (firstBadUtf8(data)) |at| {
        return c.fail(.invalid, "the file isn't valid UTF-8 text (bad byte at offset {d}); `fs.read_lossy` reads it anyway", .{at});
    }
    return data;
}

/// `s` with each byte that doesn't start a valid UTF-8 sequence replaced by U+FFFD.
fn toValidUtf8(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len + 16);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + n])) |_| {
                try out.appendSlice(a, s[i .. i + n]);
                i += n;
                continue;
            } else |_| {}
        }
        try out.appendSlice(a, "\u{FFFD}");
        i += 1;
    }
    return out.items;
}

/// The offset of the first byte that isn't valid UTF-8, or null.
fn firstBadUtf8(s: []const u8) ?usize {
    if (std.unicode.utf8ValidateSlice(s)) return null;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return i;
        if (i + n > s.len) return i;
        _ = std.unicode.utf8Decode(s[i .. i + n]) catch return i;
        i += n;
    }
    return null;
}

fn isDirMode(mode: u16) bool {
    return mode & linux.S.IFMT == linux.S.IFDIR;
}

fn fsKind(mode: u16) stdlib.FsKind {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .dir,
        linux.S.IFLNK => .link,
        else => .other,
    };
}

/// Where the symlink `name` (in `dirfd`) points, for showing it (bytes that aren't UTF-8 become
/// U+FFFD); null if it isn't a symlink.
fn linkTarget(c: *Ctx, dirfd: linux.fd_t, name: [*:0]const u8, st: *const linux.Statx) Allocator.Error!?[]const u8 {
    if (fsKind(st.mode) != .link) return null;
    var buf: [4096]u8 = undefined;
    const rc = linux.readlinkat(dirfd, name, &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    return try toValidUtf8(c.it.a, try c.it.a.dupe(u8, buf[0..rc]));
}

fn infoValue(c: *Ctx, path: []const u8, name: []const u8, st: *const linux.Statx, target: ?[]const u8) Allocator.Error!Value {
    const it = c.it;
    const lib = it.prog.lib;
    const kv = try it.a.create(V.EnumVal);
    kv.* = .{ .ty = lib.fs_kind_enum, .tag = @intFromEnum(fsKind(st.mode)), .fields = &.{} };
    const fields = try it.heap.alloc(Value, @typeInfo(stdlib.InfoField).@"enum".field_names.len);
    fields[@intFromEnum(stdlib.InfoField.path)] = .{ .str = path };
    fields[@intFromEnum(stdlib.InfoField.name)] = .{ .str = name };
    fields[@intFromEnum(stdlib.InfoField.kind)] = .{ .enum_ = kv };
    fields[@intFromEnum(stdlib.InfoField.size)] = .{ .int = @intCast(@min(st.size, std.math.maxInt(i64))) };
    fields[@intFromEnum(stdlib.InfoField.mtime)] = .{ .int = st.mtime.sec };
    fields[@intFromEnum(stdlib.InfoField.mode)] = .{ .int = st.mode & 0o7777 };
    fields[@intFromEnum(stdlib.InfoField.inode)] = .{ .int = @bitCast(st.ino) };
    fields[@intFromEnum(stdlib.InfoField.links)] = .{ .int = st.nlink };
    fields[@intFromEnum(stdlib.InfoField.target)] = if (target) |t| .{ .str = t } else .none;
    const obj = try it.heap.create(V.Obj);
    obj.* = .{ .ty = lib.fs_info_struct, .fields = fields };
    return .{ .struct_ = obj };
}

/// `dir` and `name` joined; entries of "." are just their names.
fn childPath(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return name;
    return join(a, dir, name);
}

/// `fs.join`: `b` if it is absolute, else `a/b` with one `/` between them.
pub fn join(a: Allocator, x: []const u8, y: []const u8) Allocator.Error![]const u8 {
    if (y.len > 0 and y[0] == '/') return y;
    if (x.len == 0) return y;
    if (y.len == 0) return x;
    if (x[x.len - 1] == '/') return std.mem.concat(a, u8, &.{ x, y });
    return std.mem.concat(a, u8, &.{ x, "/", y });
}

/// `fs.dir`: the folder part; `.` for a bare name, `/` for the root.
pub fn dirOf(p: []const u8) []const u8 {
    if (std.fs.path.dirnamePosix(p)) |d| return d;
    return if (p.len > 0 and p[0] == '/') "/" else ".";
}

const Entry = struct { name: [:0]const u8, path: []const u8, st: linux.Statx, target: ?[]const u8 };

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Open the folder `path` (relative to `dirfd`). `follow`: it may be a symlink to a folder.
fn openDir(c: *Ctx, dirfd: linux.fd_t, path: [*:0]const u8, follow: bool) SysError!linux.fd_t {
    return retryOpen(c, dirfd, path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = !follow }, 0);
}

/// The names in the open folder `fd`, without `.` and `..`, in the order the system gives them.
fn dirNames(c: *Ctx, fd: linux.fd_t) SysError![][:0]const u8 {
    var names: std.ArrayList([:0]const u8) = .empty;
    var buf: [32 * 1024]u8 align(8) = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(rc) == .INTR) continue;
        const n = try c.sys(rc);
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
            const name_z: [*:0]const u8 = @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")]);
            off += d.reclen;
            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try names.append(c.it.heap, try c.it.a.dupeSentinel(u8, name, 0));
        }
    }
    return names.items;
}

/// The entries of the open folder `fd` (whose path is `dir`), sorted by name, each looked at
/// without following symlinks. A name that isn't UTF-8 fails: rite's paths are text.
fn readDir(c: *Ctx, fd: linux.fd_t, dir: []const u8) RunError![]Entry {
    const it = c.it;
    var entries: std.ArrayList(Entry) = .empty;
    for (try dirNames(c, fd)) |nm| {
        if (!std.unicode.utf8ValidateSlice(nm)) {
            return c.fail(.invalid, "the name {f} in {f} isn't UTF-8 text, and rite's paths are text; rename it, e.g. with `mv`", .{ QuotedBytes{ .s = nm }, quoted(dir) });
        }
        var st: linux.Statx = undefined;
        switch (linux.errno(linux.statx(fd, nm, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st))) {
            .SUCCESS => {},
            .NOENT => continue, // removed since the folder was read
            else => |en| {
                c.at = try childPath(it.a, dir, nm);
                return c.failErrno(en);
            },
        }
        try entries.append(it.heap, .{ .name = nm, .path = try childPath(it.a, dir, nm), .st = st, .target = try linkTarget(c, fd, nm, &st) });
    }
    std.mem.sort(Entry, entries.items, {}, entryLess);
    return entries.items;
}

fn tooDeep(c: *Ctx, at: []const u8) I.EvalError {
    return c.fail(.invalid, "the folders go more than {d} levels deep (at {f})", .{ max_depth, quoted(at) });
}

/// Add every entry below the open folder `fd` (path `dir`, `depth` levels below the start).
fn walkInto(c: *Ctx, fd: linux.fd_t, dir: []const u8, depth: u32, out: *V.ListData) RunError!void {
    const entries = readDir(c, fd, dir) catch |err| {
        if (depth > 0 and c.at == null) c.at = dir;
        return err;
    };
    for (entries) |en| {
        try out.append(c.it.heap, try infoValue(c, en.path, en.name, &en.st, en.target));
        if (!isDirMode(en.st.mode)) continue;
        if (depth + 1 >= max_depth) return tooDeep(c, en.path);
        const sub = openDir(c, fd, en.name, false) catch |err| {
            if (c.at == null) c.at = en.path;
            return err;
        };
        defer _ = linux.close(sub);
        try walkInto(c, sub, en.path, depth + 1, out);
    }
}

/// `fs.list("notes.txt")`: say plainly that the path itself is a file, not a folder.
fn notAFolder(c: *Ctx, err: RunError) RunError {
    if (err == error.Sys and c.errno == .NOTDIR and c.at == null) {
        var st: linux.Statx = undefined;
        const zp = c.z(c.str(0)) catch return err;
        if (linux.errno(linux.statx(AT_FDCWD, zp, 0, .{ .TYPE = true }, &st)) == .SUCCESS and !isDirMode(st.mode)) {
            c.why = "it isn't a folder (`fs.info` looks at one file)";
        }
    }
    return err;
}

fn mkdirAll(c: *Ctx, p: []const u8) SysError!void {
    const orig = c.str(0);
    const zp = try c.z(p);
    switch (linux.errno(linux.mkdirat(AT_FDCWD, zp, 0o777))) {
        .SUCCESS => return,
        .EXIST => {},
        .NOENT => {
            const parent = std.fs.path.dirnamePosix(p) orelse return c.failErrno(.NOENT);
            try mkdirAll(c, parent);
            const en = linux.errno(linux.mkdirat(AT_FDCWD, zp, 0o777));
            if (en == .SUCCESS) return;
            if (en != .EXIST) {
                if (p.len != orig.len) c.at = p;
                return c.failErrno(en);
            }
        },
        else => |en| {
            if (p.len != orig.len) c.at = p;
            return c.failErrno(en);
        },
    }
    // something is there already: fine if it is a folder
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(AT_FDCWD, zp, 0, .{ .TYPE = true }, &st)) == .SUCCESS and isDirMode(st.mode)) return;
    if (p.len != orig.len) c.at = p;
    c.why = "it exists and isn't a folder";
    return c.failErrno(.EXIST);
}

/// Follow `path` while it is a symlink: `fs.write` changes the file a link points to.
fn resolveLinks(c: *Ctx, path: []const u8) Allocator.Error![]const u8 {
    var cur = path;
    var buf: [4096]u8 = undefined;
    for (0..40) |_| {
        const rc = linux.readlinkat(AT_FDCWD, try c.z(cur), &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return cur;
        const target = buf[0..rc];
        cur = if (target[0] == '/') try c.it.a.dupe(u8, target) else try join(c.it.a, dirOf(cur), target);
    }
    return cur;
}

threadlocal var tmp_counter: u32 = 0;

/// A new file being written next to its target, renamed over it by `commit`.
const Atomic = struct { tmp: [:0]const u8, target: [:0]const u8, fd: linux.fd_t };

/// Start writing `path` (after symlinks). The new file gets `mode`, or else the permission bits
/// of the file it replaces, or else the usual ones for a new file.
fn atomicBegin(c: *Ctx, path: []const u8, mode: ?u32) SysError!Atomic {
    const a = c.it.a;
    const target = try resolveLinks(c, path);
    const zt = try c.z(target);
    var keep = mode;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(AT_FDCWD, zt, 0, .{ .TYPE = true, .MODE = true }, &st)) == .SUCCESS) {
        if (isDirMode(st.mode)) {
            if (!std.mem.eql(u8, target, path)) c.at = target;
            return c.failErrno(.ISDIR);
        }
        if (keep == null) keep = st.mode & 0o7777;
    }
    const dir = dirOf(target);
    const base = std.fs.path.basenamePosix(target);
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        tmp_counter +%= 1;
        const tmp = try a.printSentinel("{s}/.{s}.rite-tmp-{d}-{d}", .{ if (std.mem.eql(u8, dir, "/")) "" else dir, base[0..@min(base.len, 160)], linux.getpid(), tmp_counter }, 0);
        const rc = linux.openat(AT_FDCWD, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o666);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const fd: linux.fd_t = @intCast(rc);
                if (keep) |m| {
                    const en = linux.errno(linux.fchmod(fd, m));
                    if (en != .SUCCESS) {
                        _ = linux.close(fd);
                        _ = linux.unlinkat(AT_FDCWD, tmp, 0);
                        return c.failErrno(en);
                    }
                }
                return .{ .tmp = tmp, .target = zt, .fd = fd };
            },
            .INTR => continue,
            .EXIST => if (tries < 100) continue else return c.failErrno(.EXIST),
            .NOENT => {
                c.why = try a.print("the folder {f} doesn't exist; make it first with `fs.mkdir`", .{quoted(dir)});
                return c.failErrno(.NOENT);
            },
            else => |en| {
                c.at = dir;
                return c.failErrno(en);
            },
        }
    }
}

fn atomicAbort(at: Atomic) void {
    _ = linux.close(at.fd);
    _ = linux.unlinkat(AT_FDCWD, at.tmp, 0);
}

/// `fsync` the new file, rename it over the target, and `fsync` the folder so the rename itself
/// survives a crash. The temporary file is gone after any failure.
fn atomicCommit(c: *Ctx, at: Atomic) SysError!void {
    var en = fsync(at.fd);
    if (en != .SUCCESS) {
        atomicAbort(at);
        return c.failErrno(en);
    }
    en = linux.errno(linux.close(at.fd));
    if (en != .SUCCESS) {
        _ = linux.unlinkat(AT_FDCWD, at.tmp, 0);
        return c.failErrno(en);
    }
    const rc = linux.renameat(AT_FDCWD, at.tmp, AT_FDCWD, at.target);
    if (linux.errno(rc) != .SUCCESS) _ = linux.unlinkat(AT_FDCWD, at.tmp, 0);
    _ = try c.sys(rc);
    const dir = try c.z(dirOf(at.target));
    const dfd = linux.openat(AT_FDCWD, dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd) != .SUCCESS) return; // the new file is in place; the folder can't be opened to sync
    defer _ = linux.close(@intCast(dfd));
    // some file systems can't sync a folder (EINVAL); only a real I/O error is reported
    if (fsync(@intCast(dfd)) == .IO) {
        c.at = dir;
        return c.failErrno(.IO);
    }
}

fn intoFolderWhy(c: *Ctx) Allocator.Error![]const u8 {
    return c.it.a.print("it is a folder; fs.{s} doesn't put things into a folder: give the full new path, e.g. `fs.join(to, fs.base(from))`", .{stdlib.fns[@intFromEnum(c.id)].name});
}

fn sameFile(a: *const linux.Statx, b: *const linux.Statx) bool {
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

/// `fs.copy`: a regular file (a symlink to one is followed), with its permission bits, written
/// like `fs.write`. Never the file onto itself, never into a folder.
fn copyFile(c: *Ctx, from: []const u8, to: []const u8) RunError!void {
    c.at = from;
    // O_NONBLOCK: opening a fifo must not wait for a writer (it is refused just below)
    const fd = try retryOpen(c, AT_FDCWD, try c.z(from), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    _ = try c.sys(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .INO = true }, &st));
    if (isDirMode(st.mode)) return c.failErrno(.ISDIR);
    if (fsKind(st.mode) != .file) {
        return c.fail(.invalid, "{f} isn't a regular file (a fifo, socket or device); fs.copy copies files only", .{quoted(from)});
    }
    c.at = to;
    var tst: linux.Statx = undefined;
    if (linux.errno(linux.statx(AT_FDCWD, try c.z(to), 0, .{ .TYPE = true, .INO = true }, &tst)) == .SUCCESS) {
        if (isDirMode(tst.mode)) {
            c.why = try intoFolderWhy(c);
            return c.failErrno(.ISDIR);
        }
        if (sameFile(&st, &tst)) return c.fail(.invalid, "the two paths are the same file, so copying would empty it", .{});
    }
    const at = try atomicBegin(c, to, st.mode & 0o7777);
    var copied: usize = 0;
    var fallback = false;
    while (true) {
        const rc = linux.copy_file_range(fd, null, at.fd, null, 1 << 30, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                copied += rc;
            },
            .INTR => {},
            .XDEV, .INVAL, .NOSYS, .OPNOTSUPP => if (copied == 0) {
                fallback = true;
                break;
            } else {
                atomicAbort(at);
                return c.failErrno(linux.errno(rc));
            },
            else => |en| {
                atomicAbort(at);
                c.at = from;
                return c.failErrno(en);
            },
        }
    }
    if (fallback) {
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const rc = linux.read(fd, &buf, buf.len);
            if (linux.errno(rc) == .INTR) continue;
            const n = c.sys(rc) catch |err| {
                atomicAbort(at);
                c.at = from;
                return err;
            };
            if (n == 0) break;
            writeAll(c, at.fd, buf[0..n]) catch |err| {
                atomicAbort(at);
                return err;
            };
        }
    }
    try atomicCommit(c, at);
}

/// Empty the open folder `fd` (path `dir`): unlink each entry, and empty and remove each
/// folder. A folder is opened with O_NOFOLLOW relative to its parent, so one swapped for a
/// symlink while this runs is unlinked as a link, and what it points to is never touched.
fn emptyDir(c: *Ctx, fd: linux.fd_t, dir: []const u8) RunError!void {
    const names = dirNames(c, fd) catch |err| {
        if (c.at == null) c.at = dir;
        return err;
    };
    for (names) |nm| {
        var en = linux.errno(linux.unlinkat(fd, nm, 0));
        if (en == .ISDIR) {
            const path = try childPath(c.it.a, dir, nm);
            const rc = linux.openat(fd, nm, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    const sub: linux.fd_t = @intCast(rc);
                    defer _ = linux.close(sub);
                    try emptyDir(c, sub, path);
                    en = linux.errno(linux.unlinkat(fd, nm, linux.AT.REMOVEDIR));
                },
                // swapped for a symlink or a file since: unlink that
                .LOOP, .NOTDIR => en = linux.errno(linux.unlinkat(fd, nm, 0)),
                else => |e2| en = e2,
            }
        }
        switch (en) {
            .SUCCESS, .NOENT => {},
            else => {
                c.at = try childPath(c.it.a, dir, nm);
                return c.failErrno(en);
            },
        }
    }
}

fn refuseTree(c: *Ctx, comptime why: []const u8, args: anytype) I.EvalError {
    return c.fail(.invalid, "refusing to remove " ++ why, args);
}

/// `fs.remove_tree`: a folder and everything in it, or a file. Fine if nothing is there.
fn removeTree(c: *Ctx, path: []const u8) RunError!void {
    if (path.len == 0) return refuseTree(c, "an empty path", .{});
    const p = std.mem.trimEnd(u8, path, "/");
    if (p.len == 0) return refuseTree(c, "the root folder", .{});
    const base = std.fs.path.basenamePosix(p);
    if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        return refuseTree(c, "a path ending in `{s}`: name the folder itself", .{base});
    }
    const zp = try c.z(p);
    var st: linux.Statx = undefined;
    switch (linux.errno(linux.statx(AT_FDCWD, zp, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .INO = true }, &st))) {
        .SUCCESS => {},
        .NOENT => return,
        else => |en| return c.failErrno(en),
    }
    switch (fsKind(st.mode)) {
        .link => return refuseTree(c, "a symbolic link (and what it points to); `fs.remove` removes the link itself", .{}),
        .dir => {},
        else => {
            _ = try c.sys(linux.unlinkat(AT_FDCWD, zp, 0));
            return;
        },
    }
    var other: linux.Statx = undefined;
    if (linux.errno(linux.statx(AT_FDCWD, "/", 0, .{ .INO = true }, &other)) == .SUCCESS and sameFile(&st, &other)) {
        return refuseTree(c, "the root folder", .{});
    }
    if (homeDir(c)) |h| {
        if (linux.errno(linux.statx(AT_FDCWD, try c.z(h), 0, .{ .INO = true }, &other)) == .SUCCESS and sameFile(&st, &other)) {
            return refuseTree(c, "the home folder ({f})", .{quoted(h)});
        }
    }
    const parent = try openDir(c, AT_FDCWD, try c.z(dirOf(p)), true);
    defer _ = linux.close(parent);
    const zb = try c.z(base);
    const fd = try openDir(c, parent, zb, false);
    {
        defer _ = linux.close(fd);
        try emptyDir(c, fd, p);
    }
    _ = try c.sys(linux.unlinkat(parent, zb, linux.AT.REMOVEDIR));
}

/// $HOME, else the home folder in /etc/passwd for this user.
fn homeDir(c: *Ctx) ?[]const u8 {
    if (c.it.environ) |m| if (m.get("HOME")) |h| if (h.len > 0) return h;
    const fd = openRead(c, "/etc/passwd") catch return null;
    defer _ = linux.close(fd);
    const data = readFd(c, fd) catch return null;
    var uid_buf: [16]u8 = undefined;
    const uid = std.fmt.bufPrint(&uid_buf, "{d}", .{linux.getuid()}) catch return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        var cols: [7][]const u8 = undefined;
        var n: usize = 0;
        while (f.next()) |col| : (n += 1) {
            if (n == cols.len) break;
            cols[n] = col;
        }
        if (n >= 6 and std.mem.eql(u8, cols[2], uid) and cols[5].len > 0) return cols[5];
    }
    return null;
}

fn sha256Hex(a: Allocator, h: *std.crypto.hash.sha2.Sha256) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn newStrList(c: *Ctx, items: []const []const u8) Allocator.Error!Value {
    const out = try V.newList(c.it.heap);
    try out.list.ensureTotalCapacityPrecise(c.it.heap, items.len);
    for (items) |s| out.list.appendAssumeCapacity(.{ .str = s });
    return out;
}

/// Run library function `id` on already evaluated arguments, called at `e`.
pub fn call(it: *Interp, e: *ast.Expr, id: stdlib.Id, args: []const Value) I.EvalError!Value {
    var c: Ctx = .{ .it = it, .e = e, .id = id, .args = args };
    // a path with a NUL byte can't reach the system: a function that can fail says so (the
    // others only work on the text)
    const f = stdlib.fns[@intFromEnum(id)];
    for (f.params, args) |pa, a| {
        if (!pa.path or std.mem.indexOfScalar(u8, a.str, 0) == null) continue;
        if (f.fallible) return c.fail(.invalid, "a path can't contain a NUL byte (\\0)", .{});
    }
    return run(&c) catch |err| switch (err) {
        error.Sys => c.failSys(),
        else => |x| x,
    };
}

fn run(c: *Ctx) RunError!Value {
    const it = c.it;
    const a = it.a;
    switch (c.id) {
        .fs_read => return .{ .str = try readText(c, c.str(0), false) },
        .fs_lines => return builtins.splitLines(it.heap, try readText(c, c.str(0), false)),
        .fs_read_lossy => return .{ .str = try readText(c, c.str(0), true) },
        .fs_lines_lossy => return builtins.splitLines(it.heap, try readText(c, c.str(0), true)),
        .fs_write => {
            const at = try atomicBegin(c, c.str(0), null);
            writeAll(c, at.fd, c.str(1)) catch |err| {
                atomicAbort(at);
                return err;
            };
            try atomicCommit(c, at);
            return .unit;
        },
        .fs_append => {
            const fd = try retryOpen(c, AT_FDCWD, try c.z(c.str(0)), .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, 0o666);
            writeAll(c, fd, c.str(1)) catch |err| {
                _ = linux.close(fd);
                return err;
            };
            _ = try c.sys(linux.close(fd));
            return .unit;
        },
        .fs_exists => {
            // only "nothing there" is false: a folder that can't be searched or a symlink loop
            // is an error, not a silent "no"
            var st: linux.Statx = undefined;
            const rc = linux.statx(AT_FDCWD, try c.z(c.str(0)), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
            return switch (linux.errno(rc)) {
                .SUCCESS => .{ .bool_ = true },
                .NOENT, .NOTDIR => .{ .bool_ = false },
                else => |en| c.failErrno(en),
            };
        },
        .fs_info => {
            const p = c.str(0);
            const zp = try c.z(p);
            var st: linux.Statx = undefined;
            _ = try c.sys(linux.statx(AT_FDCWD, zp, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st));
            return infoValue(c, p, std.fs.path.basenamePosix(p), &st, try linkTarget(c, AT_FDCWD, zp, &st));
        },
        .fs_list => {
            const p = c.str(0);
            const fd = openDir(c, AT_FDCWD, try c.z(p), true) catch |err| return notAFolder(c, err);
            defer _ = linux.close(fd);
            const entries = try readDir(c, fd, p);
            const out = try V.newList(it.heap);
            for (entries) |en| try out.list.append(it.heap, try infoValue(c, en.path, en.name, &en.st, en.target));
            return out;
        },
        .fs_walk => {
            const p = c.str(0);
            const fd = openDir(c, AT_FDCWD, try c.z(p), true) catch |err| return notAFolder(c, err);
            defer _ = linux.close(fd);
            const out = try V.newList(it.heap);
            try walkInto(c, fd, p, 0, out.list);
            return out;
        },
        .fs_mkdir => {
            try mkdirAll(c, c.str(0));
            return .unit;
        },
        .fs_remove => {
            const zp = try c.z(c.str(0));
            var rc = linux.unlinkat(AT_FDCWD, zp, 0);
            if (linux.errno(rc) == .ISDIR) rc = linux.unlinkat(AT_FDCWD, zp, linux.AT.REMOVEDIR);
            if (linux.errno(rc) == .NOTEMPTY) c.why = "the folder isn't empty (fs.remove takes a file or an empty folder; `fs.remove_tree` removes everything in it)";
            _ = try c.sys(rc);
            return .unit;
        },
        .fs_remove_tree => {
            try removeTree(c, c.str(0));
            return .unit;
        },
        .fs_rename => {
            const from = c.str(0);
            const to = c.str(1);
            const zf = try c.z(from);
            const zt = try c.z(to);
            // one meaning only: `to` is the new path, never a folder to move into
            var tst: linux.Statx = undefined;
            if (linux.errno(linux.statx(AT_FDCWD, zt, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &tst)) == .SUCCESS and isDirMode(tst.mode)) {
                c.at = to;
                c.why = try intoFolderWhy(c);
                return c.failErrno(.ISDIR);
            }
            const rc = linux.renameat(AT_FDCWD, zf, AT_FDCWD, zt);
            switch (linux.errno(rc)) {
                .XDEV => c.why = "the two paths are on different file systems, so the file can't just be renamed; use `fs.copy(from, to)` and then `fs.remove(from)`",
                .ISDIR => {
                    c.at = to;
                    c.why = try intoFolderWhy(c);
                },
                else => {},
            }
            if (linux.errno(rc) == .NOENT) {
                // which of the two is missing: the file, or the folder it should go to?
                var st: linux.Statx = undefined;
                const there = linux.errno(linux.statx(AT_FDCWD, zf, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS;
                c.at = if (there) dirOf(to) else from;
            }
            _ = try c.sys(rc);
            return .unit;
        },
        .fs_copy => {
            try copyFile(c, c.str(0), c.str(1));
            return .unit;
        },
        .fs_chmod => {
            const mode = c.args[1].int;
            if (mode < 0 or mode > 0o7777) return c.fail(.invalid, "a mode is 0 to 0o7777, e.g. `0o644` or `0o755`", .{});
            _ = try c.sys(linux.fchmodat(AT_FDCWD, try c.z(c.str(0)), @intCast(mode)));
            return .unit;
        },
        .fs_join => {
            const b = c.str(1);
            if (b.len > 0 and b[0] == '/') {
                var aw: std.Io.Writer.Allocating = .init(a);
                c.head(&aw.writer) catch {};
                return it.panicAt(c.e.span, "{s}: the second part is an absolute path, so it can't go under the first; check with `b.starts_with(\"/\")` first, or use it alone", .{aw.written()});
            }
            return .{ .str = try join(a, c.str(0), b) };
        },
        .fs_base => return .{ .str = std.fs.path.basenamePosix(c.str(0)) },
        .fs_dir => return .{ .str = dirOf(c.str(0)) },
        .fs_ext => {
            // `..` has no extension (std's `extension` would say ".")
            if (std.mem.eql(u8, std.fs.path.basenamePosix(c.str(0)), "..")) return .{ .str = "" };
            return .{ .str = std.fs.path.extension(c.str(0)) };
        },
        .fs_cwd => {
            var buf: [4096]u8 = undefined;
            const rc = linux.getcwd(&buf, buf.len);
            if (linux.errno(rc) != .SUCCESS) {
                return it.panicAt(c.e.span, "fs.cwd(): the working folder can't be read ({s}); was it removed?", .{reason(linux.errno(rc))});
            }
            return .{ .str = try a.dupe(u8, std.mem.sliceTo(&buf, 0)) };
        },
        .env_args => return newStrList(c, it.args),
        .env_get => {
            const m = it.environ orelse return .none;
            const v = m.get(c.str(0)) orelse return .none;
            return .{ .str = v };
        },
        .env_home => {
            const h = homeDir(c) orelse return it.panicAt(c.e.span, "env.home(): HOME isn't set and this user has no home folder in /etc/passwd", .{});
            return .{ .str = h };
        },
        .hash_sha256 => {
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            h.update(c.str(0));
            return .{ .str = try sha256Hex(a, &h) };
        },
        .hash_sha256_file => {
            const fd = try openRead(c, c.str(0));
            defer _ = linux.close(fd);
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            var buf: [64 * 1024]u8 = undefined;
            while (true) {
                const rc = linux.read(fd, &buf, buf.len);
                if (linux.errno(rc) == .INTR) continue;
                const n = try c.sys(rc);
                if (n == 0) break;
                h.update(buf[0..n]);
            }
            return .{ .str = try sha256Hex(a, &h) };
        },
    }
}

test "join, dir" {
    const a = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "a", "b", "a/b" }, .{ "a/", "b", "a/b" }, .{ "a", "/b", "/b" }, .{ "", "b", "b" }, .{ "a", "", "a" },
    };
    for (cases) |cs| {
        const got = try join(a, cs[0], cs[1]);
        defer if (got.ptr != cs[0].ptr and got.ptr != cs[1].ptr) a.free(got);
        try std.testing.expectEqualStrings(cs[2], got);
    }
    try std.testing.expectEqualStrings(".", dirOf("a.txt"));
    try std.testing.expectEqualStrings("/", dirOf("/a"));
    try std.testing.expectEqualStrings("/", dirOf("/"));
    try std.testing.expectEqualStrings("a/b", dirOf("a/b/c.txt"));
    try std.testing.expectEqual(@as(?usize, 2), firstBadUtf8("ab\xffc"));
    try std.testing.expectEqual(@as(?usize, null), firstBadUtf8("héllo"));
    try std.testing.expectEqual(@as(?usize, 1), firstBadUtf8("a\xc3"));
}

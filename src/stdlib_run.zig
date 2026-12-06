//! Runs the functions of the built-in modules (`stdlib.zig` has their signatures). Files are
//! reached with Linux system calls directly (rite targets Linux only, without libc), so every
//! failure keeps its errno, which becomes the error's kind (`e.kind`). Every message starts with
//! the call and its paths: `fs.read("notes.txt"): no such file or directory`.
//!
//! - `fs.write` and `fs.copy` write a temporary file next to the target and rename it over the
//!   target, so a reader sees the old file or the new one, never half of one. A file that is
//!   replaced keeps its permission bits; a symlink is followed, so the file it points to changes.
//! - `fs.info`, `fs.list` and `fs.walk` never follow a symlink inside a folder: it is reported as
//!   kind `link`. The folder given to `list` and `walk` itself may be a symlink.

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

const stat_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true };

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
            if (a == .str) try V.writeQuoted(w, a.str) else try w.writeAll("...");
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

/// What kind of error an errno is.
pub fn kindOf(en: linux.E) Kind {
    return switch (en) {
        .NOENT => .not_found,
        .ACCES, .PERM, .ROFS => .permission,
        .EXIST, .NOTEMPTY => .exists,
        .NOTDIR => .not_dir,
        .ISDIR => .is_dir,
        .INVAL, .NAMETOOLONG, .LOOP, .ILSEQ => .invalid,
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

/// The whole file, from its start.
fn readFd(c: *Ctx, fd: linux.fd_t) SysError![]u8 {
    const heap = c.it.heap;
    var list: std.ArrayList(u8) = .empty;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) == .SUCCESS) {
        try list.ensureTotalCapacity(heap, @intCast(@min(st.size, 1 << 40) + 1));
    }
    while (true) {
        try list.ensureUnusedCapacity(heap, 16 * 1024);
        const dest = list.unusedCapacitySlice();
        const rc = linux.read(fd, dest.ptr, dest.len);
        if (linux.errno(rc) == .INTR) continue;
        const n = try c.sys(rc);
        if (n == 0) break;
        list.items.len += n;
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

fn readText(c: *Ctx, path: []const u8) RunError![]const u8 {
    const fd = try openRead(c, path);
    defer _ = linux.close(fd);
    const data = try readFd(c, fd);
    if (firstBadUtf8(data)) |at| {
        return c.fail(.invalid, "the file isn't valid UTF-8 text (bad byte at offset {d})", .{at});
    }
    return data;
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

fn infoValue(c: *Ctx, path: []const u8, name: []const u8, st: *const linux.Statx) Allocator.Error!Value {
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

const Entry = struct { name: []const u8, path: []const u8, st: linux.Statx };

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The entries of a folder, sorted by name, without `.` and `..`, each looked at without
/// following symlinks. `top`: `dir` itself may be a symlink to a folder.
fn readDir(c: *Ctx, dir: []const u8, top: bool) SysError![]Entry {
    const it = c.it;
    const fd = try retryOpen(c, AT_FDCWD, try c.z(dir), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = !top }, 0);
    defer _ = linux.close(fd);
    var entries: std.ArrayList(Entry) = .empty;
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
            var st: linux.Statx = undefined;
            const src = linux.statx(fd, name_z, linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st);
            const nm = try it.a.dupe(u8, name);
            switch (linux.errno(src)) {
                .SUCCESS => {},
                .NOENT => continue, // removed since the folder was read
                else => |en| {
                    c.at = try childPath(it.a, dir, nm);
                    return c.failErrno(en);
                },
            }
            try entries.append(it.heap, .{ .name = nm, .path = try childPath(it.a, dir, nm), .st = st });
        }
    }
    std.mem.sort(Entry, entries.items, {}, entryLess);
    return entries.items;
}

fn walkInto(c: *Ctx, dir: []const u8, top: bool, out: *V.ListData) SysError!void {
    const entries = readDir(c, dir, top) catch |err| {
        if (!top and c.at == null) c.at = dir;
        return err;
    };
    for (entries) |en| {
        try out.append(c.it.heap, try infoValue(c, en.path, en.name, &en.st));
        if (isDirMode(en.st.mode)) try walkInto(c, en.path, false, out);
    }
}

/// `fs.list("notes.txt")`: say plainly that the path itself is a file, not a folder.
fn notAFolder(c: *Ctx, err: SysError) SysError {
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

fn atomicCommit(c: *Ctx, at: Atomic) SysError!void {
    const en = linux.errno(linux.close(at.fd));
    if (en != .SUCCESS) {
        _ = linux.unlinkat(AT_FDCWD, at.tmp, 0);
        return c.failErrno(en);
    }
    const rc = linux.renameat(AT_FDCWD, at.tmp, AT_FDCWD, at.target);
    if (linux.errno(rc) != .SUCCESS) _ = linux.unlinkat(AT_FDCWD, at.tmp, 0);
    _ = try c.sys(rc);
}

fn copyFile(c: *Ctx, from: []const u8, to: []const u8) SysError!void {
    c.at = from;
    const fd = try openRead(c, from);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    _ = try c.sys(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true }, &st));
    if (isDirMode(st.mode)) return c.failErrno(.ISDIR);
    c.at = to;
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
    // a path with a NUL byte can't reach the system: a function that can fail says so, `exists`
    // says false (other functions only work on the text)
    const f = stdlib.fns[@intFromEnum(id)];
    for (f.params, args) |pa, a| {
        if (!pa.path or std.mem.indexOfScalar(u8, a.str, 0) == null) continue;
        if (f.fallible) return c.fail(.invalid, "a path can't contain a NUL byte (\\0)", .{});
        if (id == .fs_exists) return .{ .bool_ = false };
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
        .fs_read => return .{ .str = try readText(c, c.str(0)) },
        .fs_lines => return builtins.splitLines(it.heap, try readText(c, c.str(0))),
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
            var st: linux.Statx = undefined;
            const rc = linux.statx(AT_FDCWD, try c.z(c.str(0)), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
            return .{ .bool_ = linux.errno(rc) == .SUCCESS };
        },
        .fs_info => {
            const p = c.str(0);
            var st: linux.Statx = undefined;
            _ = try c.sys(linux.statx(AT_FDCWD, try c.z(p), linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st));
            return infoValue(c, p, std.fs.path.basenamePosix(p), &st);
        },
        .fs_list => {
            const entries = readDir(c, c.str(0), true) catch |err| return notAFolder(c, err);
            const out = try V.newList(it.heap);
            for (entries) |en| try out.list.append(it.heap, try infoValue(c, en.path, en.name, &en.st));
            return out;
        },
        .fs_walk => {
            const out = try V.newList(it.heap);
            walkInto(c, c.str(0), true, out.list) catch |err| return notAFolder(c, err);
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
            if (linux.errno(rc) == .NOTEMPTY) c.why = "the folder isn't empty (fs.remove takes a file or an empty folder)";
            _ = try c.sys(rc);
            return .unit;
        },
        .fs_rename => {
            const from = c.str(0);
            const to = c.str(1);
            const zf = try c.z(from);
            const rc = linux.renameat(AT_FDCWD, zf, AT_FDCWD, try c.z(to));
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
        .fs_join => return .{ .str = try join(a, c.str(0), c.str(1)) },
        .fs_base => return .{ .str = std.fs.path.basenamePosix(c.str(0)) },
        .fs_dir => return .{ .str = dirOf(c.str(0)) },
        .fs_ext => return .{ .str = std.fs.path.extension(c.str(0)) },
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

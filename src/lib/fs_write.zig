//! `fs.write` and `fs.copy`: a new file is written next to the target and renamed over it.
//!
//! - The target's folder is opened once, and the temporary file is made, renamed and the
//!   folder synced through that one descriptor, so a folder swapped mid-write can't split the
//!   steps between two folders.
//! - The order: write, `fsync` the file, rename, `fsync` the folder. A reader (or a crash) sees
//!   the old file or the new one, never half of one. Each sync must work: a failure before the
//!   rename removes the temporary file and leaves the old file; a failure of the folder sync
//!   after it is an error that says the new file is in place but may not survive a crash. A
//!   file system that has no sync for folders (`fsync` gives EINVAL) is not an error: nothing
//!   failed, and no stronger promise is possible there.
//!   A folder that can be written but not read (opened) is refused before anything is written:
//!   its sync can't be done.
//! - A file that is replaced keeps its permission bits; a symlink is followed, so the file it
//!   points to changes.
//! - `fs.copy` copies in the kernel with `copy_file_range` (on Btrfs and XFS that shares the
//!   blocks: 100 MiB in about 1 ms), and falls back to read/write only when the kernel refuses
//!   before the first byte (e.g. some file systems across devices).

const std = @import("std");
const linux = std.os.linux;
const cx = @import("ctx.zig");
const fs = @import("fs.zig");

const Allocator = std.mem.Allocator;
const Ctx = cx.Ctx;
const SysError = cx.SysError;
const RunError = cx.RunError;
const AT_FDCWD = cx.AT_FDCWD;
const quoted = cx.quoted;

fn fsync(fd: linux.fd_t) linux.E {
    while (true) {
        const en = linux.errno(linux.fsync(fd));
        if (en != .INTR) return en;
    }
}

/// Follow `path` while it is a symlink: `fs.write` changes the file a link points to.
/// Like the kernel, it follows at most 40 links: more (a loop) fails with `LOOP`, so the write
/// never lands on a link itself.
fn resolveLinks(c: *Ctx, path: []const u8) SysError![]const u8 {
    const max_links = 40; // the kernel's MAXSYMLINKS
    var cur = path;
    var buf: [4096]u8 = undefined;
    var hops: u32 = 0;
    while (true) : (hops += 1) {
        const rc = linux.readlinkat(AT_FDCWD, try c.z(cur), &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return cur,
            // a folder on the way loops: no file can be written there
            .LOOP => return c.failErrno(.LOOP),
            // not a link, or missing (a new file), or an error the write itself reports
            else => return cur,
        }
        if (hops == max_links) return c.failErrno(.LOOP);
        const target = buf[0..rc];
        cur = if (target[0] == '/') try c.it.tmp.dupe(u8, target) else try fs.join(c.it.tmp, fs.dirOf(cur), target);
    }
}

/// faccessat2's AT_EACCESS: check with the effective ids, as `openat` does (std has no name for it)
const at_eaccess: u32 = 0x200;

threadlocal var tmp_counter: u32 = 0;

/// A new file being written in folder `dfd`, renamed over `base` by `commit`.
const Atomic = struct {
    dfd: linux.fd_t,
    /// the folder's path, for messages
    dir: []const u8,
    tmp: [:0]const u8,
    base: [:0]const u8,
    fd: linux.fd_t,
};

/// Start writing `path` (after symlinks). The new file gets `mode`, or else the permission bits
/// of the file it replaces, or else the usual ones for a new file.
fn begin(c: *Ctx, path: []const u8, mode: ?u32) SysError!Atomic {
    const a = c.it.tmp;
    const target = try resolveLinks(c, path);
    const dir = fs.dirOf(target);
    const base = try c.z(std.fs.path.basenamePosix(target));
    // only "/" (and "") has no last name: "/" is a folder
    if (base.len == 0) return c.failErrno(if (target.len == 0) .NOENT else .ISDIR);
    const drc = linux.openat(AT_FDCWD, try c.z(dir), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    switch (linux.errno(drc)) {
        .SUCCESS => {},
        .INTR => return begin(c, path, mode),
        .NOENT => {
            c.why = try a.print("the folder {f} doesn't exist; make it first with `fs.mkdir`", .{quoted(dir)});
            return c.failErrno(.NOENT);
        },
        .ACCES => {
            c.at = dir;
            // the special case only when the folder itself lacks the read bit; when a folder on the
            // way can't be searched, plain "permission denied" at `dir` is the right advice
            if (linux.errno(linux.faccessat(AT_FDCWD, try c.z(dir), linux.W_OK | linux.X_OK, at_eaccess)) == .SUCCESS)
                c.why = "the folder can't be opened for reading, and the write needs that to sync the folder after the rename";
            return c.failErrno(.ACCES);
        },
        else => |en| {
            c.at = dir;
            return c.failErrno(en);
        },
    }
    const dfd: linux.fd_t = @intCast(drc);
    errdefer _ = linux.close(dfd);
    var keep = mode;
    var st: linux.Statx = undefined;
    switch (linux.errno(linux.statx(dfd, base, 0, .{ .TYPE = true, .MODE = true }, &st))) {
        .SUCCESS => {
            if (fs.isDirMode(st.mode)) {
                if (!std.mem.eql(u8, target, path)) c.at = target;
                return c.failErrno(.ISDIR);
            }
            if (keep == null) keep = st.mode & 0o7777;
        },
        // the target became a link loop after `resolveLinks`: never rename over it
        .LOOP => return c.failErrno(.LOOP),
        else => {},
    }
    // "x/" names a folder, and the new file can't be one
    if (target[target.len - 1] == '/') return c.failErrno(.NOTDIR);
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        tmp_counter +%= 1;
        const tmp = try a.printSentinel(".{s}.rite-tmp-{d}-{d}", .{ base[0..@min(base.len, 160)], linux.getpid(), tmp_counter }, 0);
        const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o666);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const fd: linux.fd_t = @intCast(rc);
                if (keep) |m| {
                    const en = linux.errno(linux.fchmod(fd, m));
                    if (en != .SUCCESS) {
                        _ = linux.close(fd);
                        _ = linux.unlinkat(dfd, tmp, 0);
                        return c.failErrno(en);
                    }
                }
                return .{ .dfd = dfd, .dir = dir, .tmp = tmp, .base = base, .fd = fd };
            },
            .INTR => continue,
            .EXIST => if (tries < 100) continue else return c.failErrno(.EXIST),
            .NOENT => {
                // the folder is there (it is open): this file system makes no files (/proc)
                c.why = try a.print("no file can be made in the folder {f}", .{quoted(dir)});
                return c.failErrno(.NOENT);
            },
            else => |en| {
                c.at = dir;
                return c.failErrno(en);
            },
        }
    }
}

fn abort(at: Atomic) void {
    _ = linux.close(at.fd);
    _ = linux.unlinkat(at.dfd, at.tmp, 0);
    _ = linux.close(at.dfd);
}

/// `fsync` the new file, rename it over the target, and `fsync` the folder so the rename itself
/// survives a crash. The temporary file is gone after any failure.
fn commit(c: *Ctx, at: Atomic) SysError!void {
    var en = fsync(at.fd);
    if (en != .SUCCESS) {
        abort(at);
        return c.failErrno(en);
    }
    defer _ = linux.close(at.dfd);
    en = linux.errno(linux.close(at.fd));
    if (en == .SUCCESS) en = linux.errno(linux.renameat(at.dfd, at.tmp, at.dfd, at.base));
    if (en != .SUCCESS) {
        _ = linux.unlinkat(at.dfd, at.tmp, 0);
        return c.failErrno(en);
    }
    en = fsync(at.dfd);
    // EINVAL (or EOPNOTSUPP): this file system can't sync a folder at all, so nothing failed
    if (en != .SUCCESS and en != .INVAL and en != .OPNOTSUPP) {
        c.at = at.dir;
        c.why = try c.it.tmp.print("the new file is in place, but the folder couldn't be synced ({s}), so after a crash the old file may be back", .{cx.reason(en)});
        return c.failErrno(en);
    }
}

/// `fs.write`.
pub fn write(c: *Ctx, path: []const u8, data: []const u8) RunError!void {
    const at = try begin(c, path, null);
    cx.writeAll(c, at.fd, data) catch |err| {
        abort(at);
        return err;
    };
    try commit(c, at);
}

/// `fs.copy`: a regular file (a symlink to one is followed), with its permission bits, written
/// like `fs.write`. Never the file onto itself, never into a folder.
pub fn copy(c: *Ctx, from: []const u8, to: []const u8) RunError!void {
    c.at = from;
    // O_NONBLOCK: opening a fifo must not wait for a writer (it is refused just below)
    const fd = try cx.retryOpen(c, AT_FDCWD, try c.z(from), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    _ = try c.sys(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .INO = true }, &st));
    if (fs.isDirMode(st.mode)) return c.failErrno(.ISDIR);
    if (fs.fsKind(st.mode) != .file) {
        return c.fail(.invalid, "{f} isn't a regular file (a fifo, socket or device); fs.copy copies files only", .{quoted(from)});
    }
    c.at = to;
    var tst: linux.Statx = undefined;
    if (linux.errno(linux.statx(AT_FDCWD, try c.z(to), 0, .{ .TYPE = true, .INO = true }, &tst)) == .SUCCESS) {
        if (fs.isDirMode(tst.mode)) {
            c.why = try fs.intoFolderWhy(c);
            return c.failErrno(.ISDIR);
        }
        if (fs.sameFile(&st, &tst)) return c.fail(.invalid, "the two paths are the same file, so copying would empty it", .{});
    }
    const at = try begin(c, to, st.mode & 0o7777);
    copyData(c, fd, at.fd, from) catch |err| {
        abort(at);
        return err;
    };
    try commit(c, at);
}

/// All of `src` (from its start) into `dst`: in the kernel, else through a buffer.
fn copyData(c: *Ctx, src: linux.fd_t, dst: linux.fd_t, from: []const u8) SysError!void {
    var copied: usize = 0;
    while (true) {
        const rc = linux.copy_file_range(src, null, dst, null, 1 << 30, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                copied += rc;
            },
            .INTR => {},
            .XDEV, .INVAL, .NOSYS, .OPNOTSUPP => if (copied == 0) break else return c.failErrno(linux.errno(rc)),
            else => |en| {
                c.at = from;
                return c.failErrno(en);
            },
        }
    }
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(src, &buf, buf.len);
        if (linux.errno(rc) == .INTR) continue;
        const n = c.sys(rc) catch |err| {
            c.at = from;
            return err;
        };
        if (n == 0) return;
        try cx.writeAll(c, dst, buf[0..n]);
    }
}

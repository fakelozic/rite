//! What every built-in module shares: the call context `Ctx` (arguments, the errno of a failed
//! system call, the message head `fs.read("x"): ...`), errno -> error kind and text, reading and
//! writing a descriptor, UTF-8 checks.

const std = @import("std");
const linux = std.os.linux;
const V = @import("../value.zig");
const box = @import("../rc.zig");
const I = @import("../interp.zig");
const stdlib = @import("../stdlib.zig");
const readall = @import("readall.zig");

const ast = @import("../ast.zig");
const Interp = I.Interp;
const Value = V.Value;
const Allocator = std.mem.Allocator;
const Kind = stdlib.ErrorKind;
pub const AT_FDCWD = linux.AT.FDCWD;

/// A failed system call (`Ctx.errno` says which errno), or out of memory.
pub const SysError = error{Sys} || Allocator.Error;
/// Anything a library function can end with.
pub const RunError = SysError || I.EvalError;

/// The most `fs.read` and its kin read: a bigger file fails (kind `io`) instead of filling memory.
pub const max_read: u64 = 1 << 30;

comptime {
    // readall's buffers become Strs
    std.debug.assert(readall.alignment.toByteUnits() == @alignOf(box.StrHdr));
}

/// One call of a library function.
pub const Ctx = struct {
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

    pub fn sys(c: *Ctx, rc: usize) SysError!usize {
        const en = linux.errno(rc);
        if (en == .SUCCESS) return rc;
        c.errno = en;
        return error.Sys;
    }

    pub fn failErrno(c: *Ctx, en: linux.E) SysError {
        c.errno = en;
        return error.Sys;
    }

    pub fn z(c: *Ctx, p: []const u8) Allocator.Error![:0]u8 {
        return c.it.tmp.dupeSentinel(u8, p, 0);
    }

    pub fn str(c: *Ctx, i: usize) []const u8 {
        return c.args[i].str;
    }

    /// A new Str (owned, for giving back) holding a copy of `bytes`.
    pub fn text(c: *Ctx, bytes: []const u8) Allocator.Error!Value {
        return box.newStr(c.it.heap, bytes);
    }

    /// `fs.read("x"): <what>`, as an ordinary error of kind `kind`.
    pub fn fail(c: *Ctx, kind: Kind, comptime fmt: []const u8, args: anytype) I.EvalError {
        var aw: std.Io.Writer.Allocating = .init(c.it.tmp);
        c.head(&aw.writer) catch {};
        aw.writer.print(": " ++ fmt, args) catch {};
        return c.it.failAt(c.e.span, kind, aw.written());
    }

    pub fn head(c: *Ctx, w: *std.Io.Writer) !void {
        const f = stdlib.fns[@backingInt(c.id)];
        var args = c.args;
        if (f.recv) |r| {
            // a method of a builder shows how the builder started: `proc.cmd(["make"]).run()`
            switch (r) {
                .proc_cmd => {
                    try w.writeAll("proc.cmd(");
                    try c.arg(w, args[0].struct_.fields[0]);
                    try w.writeByte(')');
                },
                // `regex.compile("[0-9]+").find_all("...")`
                .regex_pattern => {
                    try w.writeAll("regex.compile(");
                    try c.arg(w, args[0].struct_.fields[0]);
                    try w.writeByte(')');
                },
                .regex_match => try w.writeAll("m"),
                else => unreachable,
            }
            try w.print(".{s}(", .{f.name});
            args = args[1..];
        } else try w.print("{s}.{s}(", .{ @tagName(f.module), f.name });
        for (args, 0..) |a, i| {
            if (i > 0) try w.writeAll(", ");
            try c.arg(w, a);
        }
        try w.writeByte(')');
    }

    fn arg(c: *Ctx, w: *std.Io.Writer, a: Value) !void {
        switch (a) {
            .str => |s| try writeShort(w, s),
            .int => |n| if (c.id == .fs_chmod) try w.print("0o{o}", .{n}) else try w.print("{d}", .{n}),
            .list => |l| {
                try w.writeByte('[');
                for (l.items, 0..) |x, i| {
                    if (i > 0) try w.writeAll(", ");
                    if (i == 8) {
                        try w.writeAll("...");
                        break;
                    }
                    try c.arg(w, x);
                }
                try w.writeByte(']');
            },
            else => try w.writeAll("..."),
        }
    }

    /// `fs.join("a", "/b"): <what>`, as a panic (a mistake in the program, not in the world).
    pub fn panic(c: *Ctx, comptime fmt: []const u8, args: anytype) I.EvalError {
        var aw: std.Io.Writer.Allocating = .init(c.it.tmp);
        c.head(&aw.writer) catch {};
        aw.writer.print(": " ++ fmt, args) catch {};
        return c.it.panicAt(c.e.span, "{s}", .{aw.written()});
    }

    pub fn failSys(c: *Ctx) I.EvalError {
        const kind = kindOf(c.errno);
        const why = c.why orelse reason(c.errno);
        if (c.at) |at| return c.fail(kind, "{s} (at {f})", .{ why, quoted(at) });
        return c.fail(kind, "{s}", .{why});
    }
};

pub const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeShort(w, q.s);
    }
};

/// Longest text a message quotes whole; longer text shows its start and end.
const max_quoted = 200;

/// `s` quoted; a long one as `"start...end" (N bytes)`, so a message stays readable.
pub fn writeShort(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    if (s.len <= max_quoted) return V.writeQuoted(w, s);
    const a = charStart(s, 120);
    const b = charStart(s, s.len - 60);
    // quoted whole into a small buffer each, then joined without the inner quotes
    var buf: [2 * 120 + 8]u8 = undefined;
    var bw: std.Io.Writer = .fixed(&buf);
    V.writeQuoted(&bw, s[0..a]) catch {};
    try w.writeAll(bw.buffered()[0 .. bw.buffered().len - 1]);
    try w.writeAll("...");
    bw = .fixed(&buf);
    V.writeQuoted(&bw, s[b..]) catch {};
    try w.writeAll(bw.buffered()[1..]);
    try w.print(" ({d} bytes)", .{s.len});
}

fn charStart(s: []const u8, i: usize) usize {
    var j = i;
    while (j > 0 and j < s.len and s[j] & 0xC0 == 0x80) j -= 1;
    return j;
}

pub fn quoted(s: []const u8) Quoted {
    return .{ .s = s };
}

/// A file name that may not be UTF-8: each bad byte is shown as `\xff`.
pub const QuotedBytes = struct {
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
pub fn reason(en: linux.E) []const u8 {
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

pub fn retryOpen(c: *Ctx, dirfd: linux.fd_t, path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) SysError!linux.fd_t {
    while (true) {
        const rc = linux.openat(dirfd, path, flags, mode);
        if (linux.errno(rc) == .INTR) continue;
        return @intCast(try c.sys(rc));
    }
}

/// Open for reading. A fifo opens at once even with no writer (O_NONBLOCK), and reads as empty
/// then, instead of waiting forever; reads block as usual afterwards (a pipe on stdin, a terminal).
pub fn openRead(c: *Ctx, path: []const u8) SysError!linux.fd_t {
    const fd = try retryOpen(c, AT_FDCWD, try c.z(path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(fl) == .SUCCESS) _ = linux.fcntl(fd, linux.F.SETFL, fl & ~@as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
    return fd;
}

pub fn tooBig(c: *Ctx) I.EvalError {
    return c.fail(.io, "the file is bigger than 1 GiB, the most `fs.{s}` reads at once", .{stdlib.fns[@backingInt(c.id)].name});
}

/// The rest of `fd`, in the call's scratch memory (`it.tmp`); more than `max_read` bytes fail.
pub fn readFd(c: *Ctx, fd: linux.fd_t) RunError![]u8 {
    return (try readBuf(c, c.it.tmp, fd, 0)).data(0);
}

/// The rest of `fd` in one buffer from `a`, sized from `statx` (readall.zig), with `prefix`
/// bytes free in front; more than `max_read` bytes fail.
pub fn readBuf(c: *Ctx, a: Allocator, fd: linux.fd_t, prefix: usize) RunError!readall.Buf {
    return readall.readAll(a, fd, prefix, readall.sizeHint(fd), max_read, &c.errno) catch |err| switch (err) {
        error.TooBig => tooBig(c),
        error.Sys, error.OutOfMemory => |x| x,
    };
}

/// The rest of `fd` as a new Str (owned): the buffer it is read into becomes the Str, no copy.
/// Text that isn't UTF-8 fails (kind `invalid`), or with `lossy` has its bad bytes replaced.
pub fn readStr(c: *Ctx, fd: linux.fd_t, lossy: bool) RunError!Value {
    const heap = c.it.heap;
    const hdr = @sizeOf(box.StrHdr);
    const b = try readBuf(c, heap, fd, hdr);
    const data = b.data(hdr);
    if (firstBadUtf8(data)) |at| {
        defer heap.free(b.mem);
        if (lossy) return c.text(try toValidUtf8(c.it.tmp, data));
        return c.fail(.invalid, "the file isn't valid UTF-8 text (bad byte at offset {d}); `fs.read_lossy` reads it anyway", .{at});
    }
    return .{ .str = box.adoptStrLen(heap, b.mem, b.len) };
}

pub fn writeAll(c: *Ctx, fd: linux.fd_t, data: []const u8) SysError!void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, @min(data.len - off, 1 << 30));
        if (linux.errno(rc) == .INTR) continue;
        off += try c.sys(rc);
    }
}

/// `s` with each byte that doesn't start a valid UTF-8 sequence replaced by U+FFFD.
pub fn toValidUtf8(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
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
pub fn firstBadUtf8(s: []const u8) ?usize {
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

pub fn newStrList(c: *Ctx, items: []const []const u8) Allocator.Error!Value {
    const out = try box.newListCap(c.it.heap, items.len);
    errdefer box.release(c.it.heap, out);
    for (items) |s| out.list.appendAssumeCapacity(try c.text(s));
    return out;
}

/// $HOME, else the home folder in /etc/passwd for this user.
pub fn homeDir(c: *Ctx) ?[]const u8 {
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

/// `fs.join`: `b` if it is absolute, else `a/b` with one `/` between them.
pub fn join(a: Allocator, x: []const u8, y: []const u8) Allocator.Error![]const u8 {
    if (y.len > 0 and y[0] == '/') return y;
    if (x.len == 0) return y;
    if (y.len == 0) return x;
    if (x[x.len - 1] == '/') return std.mem.concat(a, u8, &.{ x, y });
    return std.mem.concat(a, u8, &.{ x, "/", y });
}

//! Getting a command ready to start, and explaining why one didn't.
//!
//! - The environment is rite's, plus the command's `.env(k, v)` (the last one for a name wins);
//!   with `.dir(p)`, PWD is set to that folder too, as Go does.
//! - A program name without `/` is looked up on PATH here, in rite, not by the system: empty and
//!   relative PATH entries are skipped (they would mean "the current folder"), folders are skipped,
//!   and a match that isn't executable is reported as such instead of "not found". PATH is the
//!   command's own PATH if `.env` sets it, else rite's, else `/usr/local/bin:/usr/bin:/bin`.
//! - A name with `/` that is relative is relative to `.dir(p)` when one is given.
//! - The folder is checked before starting, so "folder missing" never looks like "program missing".

const std = @import("std");
const linux = std.os.linux;
const V = @import("../value.zig");
const I = @import("../interp.zig");
const cx = @import("ctx.zig");
const spawn = @import("spawn.zig");

const Allocator = std.mem.Allocator;
const Ctx = cx.Ctx;
const RunError = cx.RunError;
const quoted = cx.quoted;

pub const default_path = "/usr/local/bin:/usr/bin:/bin";

/// A `proc.Cmd`, read out of its value.
pub const Cmd = struct {
    argv: []const V.Value,
    dir: ?[]const u8 = null,
    timeout_ms: i64 = 0,
    input: ?[]const u8 = null,
    /// "NAME=value" texts
    env: []const V.Value = &.{},
};

const ZList = [:null]?[*:0]const u8;

/// The `Spec` for `cmd`, or a failure (kind `invalid`, `not_found`, `permission`, `not_dir`).
pub fn prepare(c: *Ctx, cmd: Cmd) RunError!spawn.Spec {
    const a = c.it.a;
    if (cmd.argv.len == 0) return c.fail(.invalid, "the command is empty; the list starts with the program, e.g. `[\"ls\", \"-l\"]`", .{});
    const argv = try a.allocSentinel(?[*:0]const u8, cmd.argv.len, null);
    for (cmd.argv, argv, 0..) |v, *z, i| {
        if (std.mem.indexOfScalar(u8, v.str, 0) != null) return c.fail(.invalid, "argument {d} contains a NUL byte (\\0), which a program can't receive", .{i});
        z.* = try c.z(v.str);
    }
    const name = cmd.argv[0].str;
    if (name.len == 0) return c.fail(.invalid, "the program name (the first item) is empty", .{});

    var dir_abs: ?[]const u8 = null;
    var dir_z: ?[*:0]const u8 = null;
    if (cmd.dir) |d| {
        if (std.mem.indexOfScalar(u8, d, 0) != null) return c.fail(.invalid, "the folder name contains a NUL byte (\\0)", .{});
        dir_abs = try checkDir(c, d);
        dir_z = try c.z(d);
    }
    const envp = try environment(c, cmd, dir_abs);
    const path_var = lookup(c, cmd, "PATH") orelse default_path;
    return .{
        .path = try findProgram(c, name, path_var, dir_abs),
        .argv = argv,
        .envp = envp,
        .dir = dir_z,
        .input = cmd.input,
        .timeout_ms = @intCast(cmd.timeout_ms),
    };
}

/// The folder as an absolute path, after checking it is one.
fn checkDir(c: *Ctx, d: []const u8) RunError![]const u8 {
    const rc = linux.open(try c.z(d), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => _ = linux.close(@intCast(rc)),
        .NOENT => return c.fail(.not_found, "the folder {f} given to `.dir` doesn't exist", .{quoted(d)}),
        .NOTDIR => return c.fail(.not_dir, "{f}, given to `.dir`, isn't a folder", .{quoted(d)}),
        else => |en| return c.fail(cx.kindOf(en), "the folder {f} given to `.dir` can't be used: {s}", .{ quoted(d), cx.reason(en) }),
    }
    if (d[0] == '/') return d;
    var buf: [4096]u8 = undefined;
    const g = linux.getcwd(&buf, buf.len);
    if (linux.errno(g) != .SUCCESS) return d;
    return cx.join(c.it.a, std.mem.sliceTo(&buf, 0), d);
}

/// The value of variable `name` the program will see.
fn lookup(c: *Ctx, cmd: Cmd, name: []const u8) ?[]const u8 {
    var i = cmd.env.len;
    while (i > 0) {
        i -= 1;
        const kv = cmd.env[i].str;
        const eq = std.mem.indexOfScalar(u8, kv, '=').?;
        if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
    }
    const m = c.it.environ orelse return null;
    return m.get(name);
}

fn overridden(cmd: Cmd, name: []const u8, from: usize) bool {
    for (cmd.env[from..]) |v| {
        const kv = v.str;
        if (kv.len > name.len and kv[name.len] == '=' and std.mem.startsWith(u8, kv, name)) return true;
    }
    return false;
}

fn environment(c: *Ctx, cmd: Cmd, dir_abs: ?[]const u8) RunError!ZList {
    const a = c.it.a;
    var out: std.ArrayList(?[*:0]const u8) = .empty;
    const set_pwd = dir_abs != null and !overridden(cmd, "PWD", 0);
    if (c.it.environ) |m| {
        var iter = m.iterator();
        while (iter.next()) |kv| {
            const k = kv.key_ptr.*;
            if (overridden(cmd, k, 0) or (set_pwd and std.mem.eql(u8, k, "PWD"))) continue;
            // a value with a NUL byte can't be passed on (it can't come from the system either)
            if (std.mem.indexOfScalar(u8, kv.value_ptr.*, 0) != null) continue;
            try out.append(a, (try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ k, kv.value_ptr.* }, 0)).ptr);
        }
    }
    for (cmd.env, 0..) |v, i| {
        const kv = v.str;
        if (overridden(cmd, kv[0..std.mem.indexOfScalar(u8, kv, '=').?], i + 1)) continue;
        try out.append(a, (try c.z(kv)).ptr);
    }
    if (set_pwd) try out.append(a, (try std.fmt.allocPrintSentinel(a, "PWD={s}", .{dir_abs.?}, 0)).ptr);
    try out.append(a, null);
    return out.items[0 .. out.items.len - 1 :null];
}

fn findProgram(c: *Ctx, name: []const u8, path_var: []const u8, dir_abs: ?[]const u8) RunError![*:0]const u8 {
    const a = c.it.a;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (name[0] == '/' or dir_abs == null) return (try c.z(name)).ptr;
        return (try c.z(try cx.join(a, dir_abs.?, name))).ptr;
    }
    var denied: ?[]const u8 = null;
    var entries = std.mem.splitScalar(u8, path_var, ':');
    while (entries.next()) |entry| {
        if (entry.len == 0 or entry[0] != '/') continue;
        const cand = try c.z(try cx.join(a, entry, name));
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(cx.AT_FDCWD, cand, 0, .{ .TYPE = true }, &st)) != .SUCCESS) continue;
        if (st.mode & linux.S.IFMT == linux.S.IFDIR) continue;
        if (linux.errno(linux.faccessat(cx.AT_FDCWD, cand, linux.X_OK, 0)) == .SUCCESS) return cand;
        if (denied == null) denied = cand;
    }
    if (denied) |d| return c.fail(.permission, "found {f} on PATH, but it isn't executable; `chmod +x` it, or give the full path of another one", .{quoted(d)});
    return c.fail(.not_found, "no program {f} on PATH ({s}); is it installed? give its full path if it lives elsewhere", .{ quoted(name), path_var });
}

/// The failure for a program that didn't start.
pub fn explain(c: *Ctx, cmd: Cmd, spec: spawn.Spec, why: @FieldType(spawn.Outcome, "no_start")) I.EvalError {
    const path = std.mem.span(spec.path);
    const en = why.errno;
    switch (why.step) {
        .setup => return c.fail(cx.kindOf(en), "can't start a process: {s}", .{cx.reason(en)}),
        .dir => return c.fail(cx.kindOf(en), "can't enter the folder {f}: {s}", .{ quoted(cmd.dir orelse "."), cx.reason(en) }),
        .exec => {},
    }
    return switch (en) {
        .NOENT => if (interpreter(c, spec.path)) |interp|
            c.fail(.not_found, "{f} starts with `#!{s}`, and that program doesn't exist", .{ quoted(path), interp })
        else if (exists(spec.path))
            c.fail(.not_found, "{f} exists, but the loader it needs doesn't (a program built for another system?)", .{quoted(path)})
        else
            c.fail(.not_found, "{f} doesn't exist", .{quoted(path)}),
        .NOEXEC => c.fail(.invalid, "{f} isn't a program Linux can start; a script needs a `#!` first line, e.g. `#!/bin/sh`", .{quoted(path)}),
        .ACCES => c.fail(.permission, "{f} can't be run: it isn't executable (`chmod +x` it), it's a folder, or a folder on its path can't be entered", .{quoted(path)}),
        .TXTBSY => c.fail(.busy, "{f} is open for writing right now, so it can't be started", .{quoted(path)}),
        .@"2BIG" => c.fail(.invalid, "the arguments and environment are too big to start a program (Linux allows about 2 MiB, and 128 KiB per item)", .{}),
        else => c.fail(cx.kindOf(en), "{f} can't be started: {s}", .{ quoted(path), cx.reason(en) }),
    };
}

fn exists(path: [*:0]const u8) bool {
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(cx.AT_FDCWD, path, 0, .{ .TYPE = true }, &st)) == .SUCCESS;
}

/// The program named on the file's `#!` line, if it has one.
fn interpreter(c: *Ctx, path: [*:0]const u8) ?[]const u8 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [256]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n < 3 or !std.mem.startsWith(u8, buf[0..n], "#!")) return null;
    const line = std.mem.sliceTo(buf[2..n], '\n');
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    const first = words.next() orelse return null;
    return c.it.a.dupe(u8, first) catch null;
}

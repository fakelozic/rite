//! Tests for `spawn.zig` / `spawn_child.zig` below the interpreter. Each runs on both launch
//! paths: `clone3`, and the legacy `clone` used when seccomp refuses clone3 (Docker).
//! Not here: parent death and signals sent to rite (they need rite itself as a process;
//! scripts/proc_test.sh), the error messages (tests/cases/lib_proc_traps.rite).

const std = @import("std");
const linux = std.os.linux;
const spawn = @import("spawn.zig");
const child = @import("spawn_child.zig");
const testing = std.testing;

const Argv = [:null]const ?[*:0]const u8;
const no_env: [:null]const ?[*:0]const u8 = &.{"PATH=/usr/bin:/bin"};

fn spec(path: [*:0]const u8, argv: Argv) spawn.Spec {
    return .{ .path = path, .argv = argv.ptr, .envp = no_env.ptr };
}

fn sh(script: [*:0]const u8) spawn.Spec {
    const argv = std.heap.page_allocator.dupeSentinel(?[*:0]const u8, &.{ "/bin/sh", "-c", script }, null) catch unreachable;
    return spec("/bin/sh", argv);
}

/// Run `s` on both launch paths; `check` gets each outcome.
fn bothPaths(s: spawn.Spec, comptime check: fn (spawn.Outcome) anyerror!void) !void {
    defer child.force_legacy = false;
    for ([_]bool{ false, true }) |legacy| {
        child.force_legacy = legacy;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const o = try spawn.run(arena.allocator(), s);
        defer if (o == .done) {
            spawn.freeOutput(o.done.out);
            spawn.freeOutput(o.done.err);
        };
        check(o) catch |err| {
            std.debug.print("failed on the {s} path\n", .{if (legacy) "legacy clone" else "clone3"});
            return err;
        };
    }
}

fn done(o: spawn.Outcome) !spawn.Done {
    return switch (o) {
        .done => |d| d,
        .no_start => |w| {
            std.debug.print("didn't start: {s} {s}\n", .{ @tagName(w.step), @tagName(w.errno) });
            return error.NoStart;
        },
        .lost => |en| {
            std.debug.print("exit status lost: {s}\n", .{@tagName(en)});
            return error.Lost;
        },
    };
}

test "spawn: output, exit code, signal" {
    try bothPaths(sh("echo out; echo err >&2; exit 3"), struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expectEqualStrings("out\n", d.out);
            try testing.expectEqualStrings("err\n", d.err);
            try testing.expectEqual(@as(i64, 3), d.code);
            try testing.expectEqual(@as(i64, 0), d.signal);
        }
    }.f);
    try bothPaths(sh("kill -9 $$"), struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expectEqual(@as(i64, 9), d.signal);
            try testing.expectEqual(@as(i64, 137), d.code);
        }
    }.f);
}

fn expectNoStart(o: spawn.Outcome, step: spawn.Step, en: linux.E) !void {
    switch (o) {
        .done, .lost => return error.Started,
        .no_start => |w| {
            try testing.expectEqual(step, w.step);
            try testing.expectEqual(en, w.errno);
        },
    }
}

test "spawn: a failed execve or chdir comes back with its step and errno" {
    try bothPaths(spec("/nonexistent/prog", &.{"prog"}), struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .exec, .NOENT);
        }
    }.f);
    // a folder can't be run
    try bothPaths(spec("/usr", &.{"usr"}), struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .exec, .ACCES);
        }
    }.f);
    var s = spec("/bin/true", &.{"true"});
    s.dir = "/nonexistent-folder";
    try bothPaths(s, struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .dir, .NOENT);
        }
    }.f);
    s.dir = "/etc/passwd";
    try bothPaths(s, struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .dir, .NOTDIR);
        }
    }.f);
}

test "spawn: a file without #! is NOEXEC, a file without x is ACCES" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const noshebang = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/noshebang", .{tmp.sub_path}, 0);
    try writeFile(noshebang, "echo hi\n", 0o755);
    try bothPaths(spec(noshebang, &.{"noshebang"}), struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .exec, .NOEXEC);
        }
    }.f);
    var buf2: [256]u8 = undefined;
    const noexec = try std.fmt.bufPrintSentinel(&buf2, ".zig-cache/tmp/{s}/noexec", .{tmp.sub_path}, 0);
    try writeFile(noexec, "#!/bin/sh\necho hi\n", 0o644);
    try bothPaths(spec(noexec, &.{"noexec"}), struct {
        fn f(o: spawn.Outcome) !void {
            try expectNoStart(o, .exec, .ACCES);
        }
    }.f);
}

fn writeFile(path: [*:0]const u8, data: []const u8, mode: linux.mode_t) !void {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, mode);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    if (linux.write(fd, data.ptr, data.len) != data.len) return error.Write;
}

test "spawn: the child keeps only fds 0, 1 and 2, even ones rite opened without CLOEXEC" {
    var p: [2]linux.fd_t = undefined;
    try testing.expectEqual(@as(usize, 0), linux.pipe2(&p, .{}));
    defer for (p) |x| {
        _ = linux.close(x);
    };
    // /bin/ls's own fd 3 is the folder it lists
    try bothPaths(spec("/bin/ls", &.{ "ls", "/proc/self/fd" }), struct {
        fn f(o: spawn.Outcome) !void {
            try testing.expectEqualStrings("0\n1\n2\n3\n", (try done(o)).out);
        }
    }.f);
}

test "spawn: empty signal mask, rite's handlers gone, SIGPIPE default, ignored stays ignored" {
    // block SIGUSR1, ignore SIGPIPE and SIGUSR2, handle SIGWINCH in the parent
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .USR1);
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, &old_mask);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    const h: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: [3]linux.Sigaction = undefined;
    const sigs = [_]linux.SIG{ .PIPE, .USR2, .WINCH };
    _ = linux.sigaction(.PIPE, &ign, &old[0]);
    _ = linux.sigaction(.USR2, &ign, &old[1]);
    _ = linux.sigaction(.WINCH, &h, &old[2]);
    defer for (sigs, old) |sig, o| {
        _ = linux.sigaction(sig, &o, null);
    };
    try bothPaths(sh("grep -E '^Sig(Blk|Ign|Cgt)' /proc/self/status"), struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            // USR2 is bit 12 (0x800); PIPE (0x1000) is not ignored; sh itself catches nothing
            // before `grep` (an exec resets handlers; what matters is the mask and SIG_IGN)
            try testing.expect(std.mem.indexOf(u8, d.out, "SigBlk:\t0000000000000000") != null);
            try testing.expect(std.mem.indexOf(u8, d.out, "SigIgn:\t0000000000000800") != null);
        }
    }.f);
}

fn onSignal(_: linux.SIG) callconv(.c) void {}

test "spawn: stdin, both pipes full at once, and the output cap" {
    var input: [1 << 20]u8 = undefined;
    @memset(&input, 'i');
    var s = spec("/usr/bin/wc", &.{ "wc", "-c" });
    s.input = &input;
    try bothPaths(s, struct {
        fn f(o: spawn.Outcome) !void {
            try testing.expectEqualStrings("1048576\n", (try done(o)).out);
        }
    }.f);
    // `cat` writes while it reads: rite must drain stdout while it feeds stdin
    var echo = spec("/bin/cat", &.{"cat"});
    echo.input = &input;
    try bothPaths(echo, struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expectEqual(@as(usize, 1 << 20), d.out.len);
            try testing.expect(std.mem.allEqual(u8, d.out, 'i'));
        }
    }.f);
    try bothPaths(sh("i=0; while [ $i -lt 32 ]; do head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; i=$((i+1)); done"), struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expectEqual(@as(usize, 2 << 20), d.out.len);
            try testing.expectEqual(@as(usize, 2 << 20), d.err.len);
        }
    }.f);
    var cap = sh("head -c 3000000 /dev/zero; sleep 100");
    cap.max_out = 1 << 20;
    try bothPaths(cap, struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expectEqual(@as(?spawn.Stream, .out), d.too_much);
            try testing.expectEqual(@as(usize, 1 << 20), d.out.len);
            try testing.expectEqual(@as(i64, 9), d.signal);
        }
    }.f);
}

test "spawn: a timeout stops the whole group, a grandchild too" {
    var s = sh("sleep 100 & echo $!; exec sleep 100");
    s.timeout_ms = 200;
    try bothPaths(s, struct {
        fn f(o: spawn.Outcome) !void {
            const d = try done(o);
            try testing.expect(d.timed_out);
            try testing.expectEqual(@as(i64, 15), d.signal);
            const gc = try std.fmt.parseInt(linux.pid_t, std.mem.trimEnd(u8, d.out, "\n"), 10);
            // gone (or a zombie of its new parent) within 2 s
            var tries: u32 = 0;
            while (running(gc)) : (tries += 1) {
                if (tries == 200) {
                    _ = linux.kill(gc, .KILL);
                    return error.GrandchildSurvived;
                }
                sleepMs(10);
            }
        }
    }.f);
}

fn sleepMs(ms: u32) void {
    const ts: linux.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * 1_000_000 };
    _ = linux.nanosleep(&ts, null);
}

/// The process exists and isn't a zombie.
fn running(pid: linux.pid_t) bool {
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{d}/stat", .{pid}, 0) catch return false;
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: [256]u8 = undefined;
    const n = linux.read(fd, &st, st.len);
    if (linux.errno(n) != .SUCCESS) return false;
    const close_paren = std.mem.lastIndexOfScalar(u8, st[0..n], ')') orelse return false;
    return close_paren + 2 < n and st[close_paren + 2] != 'Z';
}

fn openFds() !usize {
    const rc = linux.open("/proc/self/fd", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Open;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(8) = undefined;
    var count: usize = 0;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return error.Read;
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
            off += d.reclen;
            count += 1;
        }
    }
    return count;
}

test "spawn: no fd or zombie left behind, on every ending" {
    const before = try openFds();
    var to = sh("sleep 100");
    to.timeout_ms = 1;
    var big = sh("head -c 300000 /dev/zero");
    big.max_out = 100000;
    var bad_dir = spec("/bin/true", &.{"true"});
    bad_dir.dir = "/nonexistent";
    const cases = [_]spawn.Spec{ spec("/bin/true", &.{"true"}), spec("/nonexistent", &.{"x"}), bad_dir, to, big };
    defer child.force_legacy = false;
    for (0..200) |i| {
        child.force_legacy = i % 2 == 1;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const o = try spawn.run(arena.allocator(), cases[i % cases.len]);
        if (o == .done) {
            spawn.freeOutput(o.done.out);
            spawn.freeOutput(o.done.err);
        }
    }
    try testing.expectEqual(before, try openFds());
    // no child left to reap
    var info: linux.siginfo_t = undefined;
    const rc = linux.waitid(.ALL, 0, &info, linux.W.EXITED | linux.W.NOHANG, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(rc));
}

test "spawn: an exit status wait4 can't give is `lost`, never exit code 0" {
    // the first start sets an ignored SIGCHLD back to the default (scripts/proc_test.sh checks
    // that through rite); ignoring it afterwards makes the kernel reap the child itself
    try bothPaths(sh("exit 0"), struct {
        fn f(o: spawn.Outcome) !void {
            try testing.expectEqual(@as(i64, 0), (try done(o)).code);
        }
    }.f);
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, &ign, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);
    try bothPaths(sh("echo hi; exit 3"), struct {
        fn f(o: spawn.Outcome) !void {
            switch (o) {
                .lost => |en| try testing.expectEqual(linux.E.CHILD, en),
                else => return error.NotLost,
            }
        }
    }.f);
}

test "spawn: the child stays far inside its stack" {
    var stack: child.Stack align(16) = undefined;
    @memset(&stack, 0x5c);
    const argv: Argv = &.{"true"};
    defer child.force_legacy = false;
    for ([_]bool{ false, true }) |legacy| {
        child.force_legacy = legacy;
        var rep: [2]linux.fd_t = undefined;
        try testing.expectEqual(@as(usize, 0), linux.pipe2(&rep, .{ .CLOEXEC = true }));
        defer _ = linux.close(rep[0]);
        var plan: child.Plan = .{
            .path = "/nonexistent",
            .argv = argv.ptr,
            .envp = no_env.ptr,
            .dir = null,
            .fds = .{ 0, 1, 2 },
            .report = rep[1],
            .parent = linux.getpid(),
        };
        const started = switch (child.start(&plan, &stack)) {
            .ok => |s| s,
            .err => return error.NoStart,
        };
        _ = linux.close(started.pidfd);
        _ = linux.close(rep[1]);
        var status: i32 = 0;
        _ = linux.wait4(started.pid, &status, 0, null);
        var b: [5]u8 = undefined;
        try testing.expectEqual(@as(usize, 5), linux.read(rep[0], &b, b.len));
        try testing.expectEqual(@as(u8, 'E'), b[0]);
        // the deepest byte the child wrote, counted from the top
        const untouched = std.mem.indexOfNone(u8, &stack, &.{0x5c}) orelse stack.len;
        try testing.expect(stack.len - untouched < child.stack_size / 4);
    }
}

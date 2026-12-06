//! Starting a program and collecting what it prints, with raw Linux system calls (no libc, no
//! shell). `proc.zig` turns rite values into a `Spec`; this file knows nothing about rite values.
//!
//! - The child is started with `clone3` in rite's own memory until `execve`, with the pidfd from
//!   the same call (`spawn_child.zig`): the cost doesn't grow with rite's memory as `fork`'s does.
//!   Everything it needs (argv, envp, paths) is built before; the child only makes system calls.
//! - The child gets its own process group (so a timeout can stop everything it started), dies with
//!   rite (`PR_SET_PDEATHSIG`, tied to the thread that started it), gets every signal rite handles
//!   and SIGPIPE back to the default action and an empty signal mask, and keeps only fds 0, 1, 2.
//! - stdin is /dev/null unless `input` is given: a program waiting for a human (`git commit`, `ssh`)
//!   ends at once instead of hanging the script.
//! - A failed `chdir` or `execve` in the child is sent back on a close-on-exec pipe as a tag and the
//!   errno; end of file on that pipe means `execve` worked. A missing folder is never mistaken for
//!   a missing program.
//! - stdout, stderr, stdin and a pidfd are polled together, so a child that fills one pipe while
//!   rite waits on the other can't deadlock. Each stream stops at `max_out` bytes: the group is
//!   killed and `too_much` says which stream.
//! - Timeout: SIGTERM to the group, 2 s later SIGKILL. The clock starts once `execve` has
//!   returned in the child (the calling thread waits for that), so an `execve` stuck on a hung
//!   network file system isn't covered by the timeout. After the child ends, pipes still held open
//!   by its own children get 1 s more; then rite stops reading and returns (they keep running).
//! - The child is always reaped (`wait4`), on every path. rite sets SIGCHLD back to its default
//!   before the first start: a parent that ran rite with SIGCHLD ignored (that survives `execve`)
//!   would make the kernel reap children itself, and their exit codes would be lost. If `wait4`
//!   still can't give the status, `run` says so (`lost`); it is never read as exit code 0.
//! - SIGINT, SIGTERM, SIGHUP and SIGQUIT that reach rite while a child runs are passed on to the
//!   child's whole group (it isn't in the terminal's group, so Ctrl-C wouldn't reach it); rite then
//!   ends from the same signal, as it would have anyway. A signal rite ignores (`nohup`) stays
//!   ignored. (Bun does the same for `bun run`; `src/spawn/process.rs`.)

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const E = linux.E;
const child = @import("spawn_child.zig");
const out_buf = @import("out_buf.zig");

/// Give back `Done.out` or `Done.err`.
pub const freeOutput = out_buf.free;

pub const Spec = struct {
    /// the program, already found on PATH (absolute, or relative to `dir`/the working folder)
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    dir: ?[*:0]const u8 = null,
    input: ?[]const u8 = null,
    /// 0: no limit
    timeout_ms: u64 = 0,
    max_out: usize = 16 << 20,
};

pub const Stream = enum { out, err };

pub const Done = struct {
    /// the exit code; for a signal, 128 + the signal (like a shell)
    code: i64,
    /// the signal that ended it, or 0
    signal: i64,
    out: []u8,
    err: []u8,
    timed_out: bool = false,
    /// the stream that passed `max_out` (the child was killed)
    too_much: ?Stream = null,
};

/// The step that failed before the program ran.
pub const Step = enum { setup, dir, exec };

pub const Outcome = union(enum) {
    done: Done,
    no_start: struct { step: Step, errno: E },
    /// the program ran, but `wait4` couldn't give its exit status (the errno); its output is freed
    lost: E,
};

/// The process group of the child running now (0: none), for the signal handler.
var running_group = std.atomic.Value(linux.pid_t).init(0);
var handlers_set = false;
const forwarded = [_]linux.SIG{ .INT, .TERM, .HUP, .QUIT };

/// Pass the signal to the child's group, then end rite with it, as the default action would.
fn forward(sig: linux.SIG) callconv(.c) void {
    const g = running_group.load(.seq_cst);
    if (g > 0) _ = linux.kill(-g, sig);
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(sig, &dfl, null);
    // blocked until this handler returns, then it ends the process
    _ = linux.kill(linux.getpid(), sig);
}

/// Install `forward` for each signal whose action is still the default, and set an ignored
/// SIGCHLD back to the default so `wait4` gets every exit status (once per process).
fn setHandlers() void {
    if (handlers_set) return;
    handlers_set = true;
    var chld: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.CHLD, null, &chld)) == .SUCCESS and
        (chld.handler.handler == linux.SIG.IGN or chld.flags & linux.SA.NOCLDWAIT != 0))
    {
        const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(.CHLD, &dfl, null);
    }
    for (forwarded) |sig| {
        var old: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(sig, null, &old)) != .SUCCESS) continue;
        if (old.handler.handler != linux.SIG.DFL) continue;
        const act: linux.Sigaction = .{ .handler = .{ .handler = forward }, .mask = linux.sigemptyset(), .flags = 0 };
        _ = linux.sigaction(sig, &act, null);
    }
}

const term_grace_ms = 2000;
const pipe_grace_ms = 1000;

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn closeFd(fd: *linux.fd_t) void {
    if (fd.* >= 0) _ = linux.close(fd.*);
    fd.* = -1;
}

fn pipe(fds: *[2]linux.fd_t) E {
    return linux.errno(linux.pipe2(fds, .{ .CLOEXEC = true }));
}

fn setNonblock(fd: linux.fd_t) void {
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(fl) != .SUCCESS) return;
    const nb: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = linux.fcntl(fd, linux.F.SETFL, fl | nb);
}

/// Run `spec` to the end. Only running out of memory is an error; everything else is an `Outcome`.
/// `scratch` is an arena that lives until the caller is done with the result; output up to 64 KiB
/// is kept there, bigger output in memory of its own (`out_buf.zig`): give `Done.out` and
/// `Done.err` back with `freeOutput`.
pub fn run(scratch: Allocator, spec: Spec) Allocator.Error!Outcome {
    const a = out_buf.allocator(&scratch);
    var out_p: [2]linux.fd_t = .{ -1, -1 };
    var err_p: [2]linux.fd_t = .{ -1, -1 };
    var in_p: [2]linux.fd_t = .{ -1, -1 };
    var rep_p: [2]linux.fd_t = .{ -1, -1 };
    defer for ([_]*[2]linux.fd_t{ &out_p, &err_p, &in_p, &rep_p }) |p| {
        closeFd(&p[0]);
        closeFd(&p[1]);
    };
    inline for (.{ &out_p, &err_p, &rep_p }) |p| {
        const en = pipe(p);
        if (en != .SUCCESS) return .{ .no_start = .{ .step = .setup, .errno = en } };
    }
    if (spec.input != null) {
        const en = pipe(&in_p);
        if (en != .SUCCESS) return .{ .no_start = .{ .step = .setup, .errno = en } };
    } else {
        const rc = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return .{ .no_start = .{ .step = .setup, .errno = linux.errno(rc) } };
        in_p[0] = @intCast(rc);
    }

    setHandlers();
    var plan: child.Plan = .{
        .path = spec.path,
        .argv = spec.argv,
        .envp = spec.envp,
        .dir = spec.dir,
        .fds = .{ in_p[0], out_p[1], err_p[1] },
        .report = rep_p[1],
        .parent = linux.getpid(),
    };
    var stack: child.Stack align(16) = undefined;
    const started = switch (child.start(&plan, &stack)) {
        .ok => |s| s,
        .err => |en| return .{ .no_start = .{ .step = .setup, .errno = en } },
    };
    // the child has called execve (or failed) by now: clone waits for that
    const pid = started.pid;
    var pidfd = started.pidfd;
    defer closeFd(&pidfd);
    running_group.store(pid, .seq_cst);
    defer running_group.store(0, .seq_cst);
    closeFd(&in_p[0]);
    closeFd(&out_p[1]);
    closeFd(&err_p[1]);
    closeFd(&rep_p[1]);

    if (readReport(rep_p[0])) |r| {
        _ = reap(pid);
        return .{ .no_start = r };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var err: std.ArrayList(u8) = .empty;
    errdefer err.deinit(a);
    var done: Done = .{ .code = 0, .signal = 0, .out = &.{}, .err = &.{} };
    collect(a, spec, pid, pidfd, &out_p[0], &err_p[0], &in_p[1], &out, &err, &done) catch |e| {
        _ = linux.kill(-pid, .KILL);
        _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
        _ = reap(pid);
        return e;
    };
    const status = switch (reap(pid)) {
        .ok => |st| st,
        .err => |en| {
            out.deinit(a);
            err.deinit(a);
            return .{ .lost = en };
        },
    };
    if (linux.W.IFSIGNALED(status)) {
        done.signal = @backingInt(linux.W.TERMSIG(status));
        done.code = 128 + done.signal;
    } else {
        done.code = linux.W.EXITSTATUS(status);
    }
    done.out = try out.toOwnedSlice(a);
    errdefer a.free(done.out);
    done.err = try err.toOwnedSlice(a);
    return .{ .done = done };
}

/// What the child sent back: nothing if `execve` worked.
fn readReport(fd: linux.fd_t) ?@FieldType(Outcome, "no_start") {
    var b: [5]u8 = undefined;
    var n: usize = 0;
    while (n < b.len) {
        const rc = linux.read(fd, b[n..].ptr, b.len - n);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (rc == 0) break;
        n += rc;
    }
    if (n < b.len) return null;
    const en: E = @fromBackingInt(@intCast(std.mem.readInt(u32, b[1..5], .little)));
    return .{ .step = switch (b[0]) {
        'D' => .dir,
        'E' => .exec,
        else => .setup,
    }, .errno = en };
}

/// Wait for `pid` to end and return its status, or the errno when there is none (ECHILD: someone
/// else reaped it). Never a made-up status.
fn reap(pid: linux.pid_t) union(enum) { ok: u32, err: E } {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .ok = @bitCast(status) },
            .INTR => continue,
            else => |en| return .{ .err = en },
        }
    }
}

const Phase = enum { running, termed, killed, exited };

/// Read stdout and stderr, write stdin, and watch the pidfd, until the child has ended and both
/// pipes are closed (or their grace time is over).
fn collect(
    a: Allocator,
    spec: Spec,
    pid: linux.pid_t,
    pidfd: linux.fd_t,
    out_fd: *linux.fd_t,
    err_fd: *linux.fd_t,
    in_fd: *linux.fd_t,
    out: *std.ArrayList(u8),
    err: *std.ArrayList(u8),
    done: *Done,
) Allocator.Error!void {
    setNonblock(out_fd.*);
    setNonblock(err_fd.*);
    const input = spec.input orelse "";
    var in_off: usize = 0;
    if (in_fd.* >= 0) {
        setNonblock(in_fd.*);
        if (input.len == 0) closeFd(in_fd);
    }
    var phase: Phase = .running;
    // when the current phase runs out (null: never)
    var deadline: ?i64 = if (spec.timeout_ms > 0) nowMs() +| @as(i64, @intCast(@min(spec.timeout_ms, std.math.maxInt(i32)))) else null;
    var exited = false;

    while (!exited or out_fd.* >= 0 or err_fd.* >= 0) {
        var fds = [4]linux.pollfd{
            .{ .fd = out_fd.*, .events = linux.POLL.IN },
            .{ .fd = err_fd.*, .events = linux.POLL.IN },
            .{ .fd = in_fd.*, .events = linux.POLL.OUT },
            .{ .fd = if (exited) -1 else pidfd, .events = linux.POLL.IN },
        };
        var wait: i32 = -1;
        if (deadline) |d| wait = @intCast(std.math.clamp(d - nowMs(), 0, std.math.maxInt(i32)));
        const rc = linux.poll(&fds, fds.len, wait);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) {
            // can't happen with valid fds; stop rather than spin
            _ = linux.kill(-pid, .KILL);
            _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
            phase = .killed;
            exited = true;
            closeFd(out_fd);
            closeFd(err_fd);
            break;
        }

        const streams = [2]struct { fd: *linux.fd_t, buf: *std.ArrayList(u8), which: Stream }{
            .{ .fd = out_fd, .buf = out, .which = .out },
            .{ .fd = err_fd, .buf = err, .which = .err },
        };
        for (streams, fds[0..2]) |st, pf| {
            if (st.fd.* < 0 or pf.revents == 0) continue;
            if (!try drain(a, st.fd, st.buf, spec.max_out)) continue;
            // past the limit: stop the whole group and keep what was read
            if (done.too_much == null) done.too_much = st.which;
            _ = linux.kill(-pid, .KILL);
            _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
            closeFd(out_fd);
            closeFd(err_fd);
            if (phase != .exited) phase = .killed;
        }

        if (in_fd.* >= 0 and fds[2].revents != 0) {
            while (in_off < input.len) {
                const n = @min(input.len - in_off, 64 * 1024);
                const wrc = linux.write(in_fd.*, input.ptr + in_off, n);
                switch (linux.errno(wrc)) {
                    .SUCCESS => in_off += wrc,
                    .INTR => continue,
                    .AGAIN => break,
                    // EPIPE: the program doesn't read its input; that's its business
                    else => {
                        in_off = input.len;
                        break;
                    },
                }
            }
            if (in_off >= input.len) closeFd(in_fd);
        }

        if (!exited and fds[3].revents != 0) {
            exited = true;
            phase = .exited;
            // the child is gone; its own children may still hold the pipes
            deadline = nowMs() + pipe_grace_ms;
            closeFd(in_fd);
            continue;
        }

        if (deadline) |d| if (nowMs() >= d) switch (phase) {
            .running => {
                done.timed_out = true;
                _ = linux.kill(-pid, .TERM);
                _ = linux.pidfd_send_signal(pidfd, .TERM, null, 0);
                phase = .termed;
                deadline = nowMs() + term_grace_ms;
            },
            .termed => {
                _ = linux.kill(-pid, .KILL);
                _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
                phase = .killed;
                deadline = null;
            },
            .killed => deadline = null,
            .exited => {
                // grace over: stop reading what the leftovers write
                closeFd(out_fd);
                closeFd(err_fd);
            },
        };
    }
}

/// Read what `fd` has now. End of file closes it. True when `buf` went past `max`.
fn drain(a: Allocator, fd: *linux.fd_t, buf: *std.ArrayList(u8), max: usize) Allocator.Error!bool {
    while (true) {
        // room for what the pipe can hold (64 KiB), but start small: most programs print little
        try buf.ensureUnusedCapacity(a, std.math.clamp(buf.items.len, 4096, 64 * 1024));
        const dest = buf.unusedCapacitySlice();
        const rc = linux.read(fd.*, dest.ptr, dest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return false,
            else => {
                closeFd(fd);
                return false;
            },
        }
        if (rc == 0) {
            closeFd(fd);
            return false;
        }
        buf.items.len += rc;
        if (buf.items.len > max) {
            buf.items.len = max;
            return true;
        }
    }
}

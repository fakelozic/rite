//! Starting a program and collecting what it prints, with raw Linux system calls (no libc, no
//! shell). `proc.zig` turns rite values into a `Spec`; this file knows nothing about rite values.
//!
//! - Everything the child needs (argv, envp, paths) is built before `fork`: after it the child only
//!   makes system calls, so another thread holding the allocator's lock can't deadlock it.
//! - The child gets its own process group (so a timeout can stop everything it started), dies with
//!   rite (`PR_SET_PDEATHSIG`; rite runs scripts on one thread, the one that forks), gets SIGPIPE
//!   back to its default and an empty signal mask, and keeps only fds 0, 1 and 2.
//! - stdin is /dev/null unless `input` is given: a program waiting for a human (`git commit`, `ssh`)
//!   ends at once instead of hanging the script.
//! - A failed `chdir` or `execve` in the child is sent back on a close-on-exec pipe as a tag and the
//!   errno; end of file on that pipe means `execve` worked. A missing folder is never mistaken for
//!   a missing program.
//! - stdout, stderr, stdin and a pidfd are polled together, so a child that fills one pipe while
//!   rite waits on the other can't deadlock. Each stream stops at `max_out` bytes: the group is
//!   killed and `too_much` says which stream.
//! - Timeout: SIGTERM to the group, 2 s later SIGKILL. After the child ends, pipes still held open
//!   by its own children get 1 s more; then rite stops reading and returns (they keep running).
//! - The child is always reaped (`wait4`), on every path.
//! - SIGINT, SIGTERM, SIGHUP and SIGQUIT that reach rite while a child runs are passed on to the
//!   child's whole group (it isn't in the terminal's group, so Ctrl-C wouldn't reach it); rite then
//!   ends from the same signal, as it would have anyway. A signal rite ignores (`nohup`) stays
//!   ignored. (Bun does the same for `bun run`; `src/spawn/process.rs`.)

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const E = linux.E;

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

/// Install `forward` for each signal whose action is still the default (once per process).
fn setHandlers() void {
    if (handlers_set) return;
    handlers_set = true;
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
pub fn run(a: Allocator, spec: Spec) Allocator.Error!Outcome {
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
    const parent = linux.getpid();
    const frc = linux.fork();
    if (linux.errno(frc) != .SUCCESS) return .{ .no_start = .{ .step = .setup, .errno = linux.errno(frc) } };
    const pid: linux.pid_t = @intCast(frc);
    if (pid == 0) child(spec, .{ in_p[0], out_p[1], err_p[1] }, rep_p[1], parent);

    // both sides call setpgid, so the group exists before either goes on
    _ = linux.setpgid(pid, pid);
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
    const pidfd_rc = linux.pidfd_open(pid, 0);
    if (linux.errno(pidfd_rc) != .SUCCESS) {
        _ = linux.kill(-pid, .KILL);
        _ = reap(pid);
        return .{ .no_start = .{ .step = .setup, .errno = linux.errno(pidfd_rc) } };
    }
    var pidfd: linux.fd_t = @intCast(pidfd_rc);
    defer closeFd(&pidfd);

    var out: std.ArrayList(u8) = .empty;
    var err: std.ArrayList(u8) = .empty;
    var done: Done = .{ .code = 0, .signal = 0, .out = &.{}, .err = &.{} };
    collect(a, spec, pid, pidfd, &out_p[0], &err_p[0], &in_p[1], &out, &err, &done) catch |e| {
        _ = linux.kill(-pid, .KILL);
        _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
        _ = reap(pid);
        return e;
    };
    const status = reap(pid);
    if (linux.W.IFSIGNALED(status)) {
        done.signal = @backingInt(linux.W.TERMSIG(status));
        done.code = 128 + done.signal;
    } else {
        done.code = linux.W.EXITSTATUS(status);
    }
    done.out = out.items;
    done.err = err.items;
    return .{ .done = done };
}

/// The child's side: set up, then become the program. Only system calls from here on.
fn child(spec: Spec, std_fds: [3]linux.fd_t, report: linux.fd_t, parent: linux.pid_t) noreturn {
    _ = linux.setpgid(0, 0);
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    // rite may have died before the line above
    if (linux.getppid() != parent) linux.exit_group(127);
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &dfl, null);
    // rite's forwarding handlers would otherwise run in the child until `execve`
    for (forwarded) |sig| {
        var old: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(sig, null, &old)) == .SUCCESS and old.handler.handler == forward) _ = linux.sigaction(sig, &dfl, null);
    }
    const none = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
    // move each end above 2 first, so one can't land on another's target (rite may have been
    // started with 0, 1 or 2 closed, and then a pipe gets one of those numbers)
    var high: [3]linux.fd_t = undefined;
    for (std_fds, &high) |fd, *h| {
        const rc = linux.fcntl(fd, linux.F.DUPFD, 3);
        if (linux.errno(rc) != .SUCCESS) fail(report, 'S', linux.errno(rc));
        h.* = @intCast(rc);
    }
    for (high, 0..) |fd, target| {
        const rc = linux.dup2(fd, @intCast(target));
        if (linux.errno(rc) != .SUCCESS) fail(report, 'S', linux.errno(rc));
    }
    // everything above 2 closes at exec (the report pipe stays usable until then)
    _ = linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = true });
    if (spec.dir) |d| {
        const rc = linux.chdir(d);
        if (linux.errno(rc) != .SUCCESS) fail(report, 'D', linux.errno(rc));
    }
    const rc = linux.execve(spec.path, spec.argv, spec.envp);
    fail(report, 'E', linux.errno(rc));
}

fn fail(report: linux.fd_t, tag: u8, en: E) noreturn {
    var b: [5]u8 = undefined;
    b[0] = tag;
    std.mem.writeInt(u32, b[1..5], @backingInt(en), .little);
    _ = linux.write(report, &b, b.len);
    linux.exit_group(127);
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

/// Wait for `pid` to end and return its status.
fn reap(pid: linux.pid_t) u32 {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        if (linux.errno(rc) == .INTR) continue;
        return @bitCast(status);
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
        try buf.ensureUnusedCapacity(a, 64 * 1024);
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

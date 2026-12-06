//! Starting the child: `clone3` with a shared address space and a stack of its own, the way glibc
//! and musl start a `posix_spawn` child, and the pidfd handed back by the same call.
//!
//! - Why not `fork`: fork copies the parent's page tables, so its cost grows with rite's memory
//!   (27 ms per start with 1 GiB resident, 0.2 ms with clone3; research/spawn/README.md).
//! - `CLONE_VM | CLONE_VFORK`: the child runs in rite's memory until `execve` (or its exit), and
//!   the calling thread waits until then. Its stack is a buffer in the caller's frame (musl does
//!   the same), so there is nothing to allocate or free, and threads can't share one.
//! - Because the memory is rite's, the child code below only makes system calls: no allocator,
//!   no thread-locals, no std wrappers with asserts, no safety checks that could panic. Each call
//!   is an `inline` function around one `syscall` instruction. `scripts/proc_test.sh` checks the
//!   compiled child for any `call` instruction.
//! - `CLONE_CLEAR_SIGHAND` gives the child the default action for every signal rite handles, so a
//!   rite handler can never run in the child (signals rite ignores stay ignored, as with `fork`).
//!   All signals are also blocked across the call; the child clears its mask just before `execve`.
//! - `CLONE_PIDFD`: the pidfd comes from the same call, so there is no window in which the pid
//!   could name another process.
//! - Docker's default seccomp profile answers `clone3` with ENOSYS (so libc falls back to `clone`).
//!   rite does the same: the legacy `clone` with the same flags, minus CLEAR_SIGHAND, which the
//!   child then does itself, signal by signal. That is the only fallback.

const std = @import("std");
const linux = std.os.linux;
const E = linux.E;

/// What the child needs. It lives in the caller's frame; the child only reads it.
pub const Plan = struct {
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    dir: ?[*:0]const u8,
    /// become the child's stdin, stdout, stderr
    fds: [3]linux.fd_t,
    /// close-on-exec pipe for a setup, chdir or execve failure
    report: linux.fd_t,
    /// rite's pid: if the child's parent is another process, rite died before PDEATHSIG was set
    parent: linux.pid_t,
    /// reset every handled signal by hand (the legacy `clone` has no CLEAR_SIGHAND)
    clear_handlers: bool = false,
};

/// Plenty for the child's few small frames (it measured under 1 KiB; the spawn tests check it
/// stays under a quarter of this).
pub const stack_size = 16 * 1024;
pub const Stack = [stack_size]u8;

pub const Started = struct { pid: linux.pid_t, pidfd: linux.fd_t };

/// Tests: take the legacy `clone` path, as under Docker's seccomp profile.
pub var force_legacy = false;

/// `struct clone_args` (CLONE_ARGS_SIZE_VER2).
const CloneArgs = extern struct {
    flags: u64 = 0,
    pidfd: u64 = 0,
    child_tid: u64 = 0,
    parent_tid: u64 = 0,
    exit_signal: u64 = 0,
    stack: u64 = 0,
    stack_size: u64 = 0,
    tls: u64 = 0,
    set_tid: u64 = 0,
    set_tid_size: u64 = 0,
    cgroup: u64 = 0,
};

const sigchld: u64 = @backingInt(linux.SIG.CHLD);

/// Start the child described by `plan` on `stack`. When this returns, the child has called
/// `execve` (or failed and exited): its report pipe says which.
pub fn start(plan: *Plan, stack: *align(16) Stack) union(enum) { ok: Started, err: E } {
    const all = linux.sigfillset();
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &old);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);

    var pidfd: linux.fd_t = -1;
    var rc: usize = @bitCast(-@as(isize, @backingInt(E.NOSYS)));
    if (!force_legacy) {
        const args: CloneArgs = .{
            .flags = linux.CLONE.VM | linux.CLONE.VFORK | linux.CLONE.PIDFD | linux.CLONE.CLEAR_SIGHAND,
            .pidfd = @intFromPtr(&pidfd),
            .exit_signal = sigchld,
            .stack = @intFromPtr(stack),
            .stack_size = stack.len,
        };
        plan.clear_handlers = false;
        rc = clone3(&args, plan);
    }
    if (linux.errno(rc) == .NOSYS) {
        plan.clear_handlers = true;
        const flags: u32 = linux.CLONE.VM | linux.CLONE.VFORK | linux.CLONE.PIDFD | @as(u32, @intCast(sigchld));
        rc = linux.clone(legacyEntry, @intFromPtr(stack) + stack.len, flags, @intFromPtr(plan), &pidfd, 0, null);
    }
    if (linux.errno(rc) != .SUCCESS) return .{ .err = linux.errno(rc) };
    return .{ .ok = .{ .pid = @intCast(rc), .pidfd = pidfd } };
}

/// The `clone3` system call. The child starts at the instruction after `syscall` with its stack
/// pointer at the top of the new stack and every other register as the parent had it, so it can
/// only jump to `childMain` with `plan` (kept in r12) as its argument; it never comes back.
fn clone3(args: *const CloneArgs, plan: *Plan) usize {
    return asm volatile (
        \\ syscall
        \\ testq %%rax, %%rax
        \\ jnz 1f
        \\ xorl %%ebp, %%ebp
        \\ movq %%r12, %%rdi
        \\ callq *%%r13
        \\ ud2
        \\1:
        : [ret] "={rax}" (-> usize),
        : [number] "{rax}" (@as(usize, @backingInt(linux.SYS.clone3))),
          [args] "{rdi}" (args),
          [size] "{rsi}" (@as(usize, @sizeOf(CloneArgs))),
          [plan] "{r12}" (plan),
          [entry] "{r13}" (&childMain),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

fn legacyEntry(arg: usize) callconv(.c) u8 {
    childMain(@ptrFromInt(arg));
}

// ---- the child: system calls only, no safety checks ----

inline fn sys1(n: linux.SYS, a: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [n] "{rax}" (@as(usize, @backingInt(n))),
          [a] "{rdi}" (a),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

inline fn sys2(n: linux.SYS, a: usize, b: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [n] "{rax}" (@as(usize, @backingInt(n))),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

inline fn sys3(n: linux.SYS, a: usize, b: usize, c: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [n] "{rax}" (@as(usize, @backingInt(n))),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
          [c] "{rdx}" (c),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

inline fn sys4(n: linux.SYS, a: usize, b: usize, c: usize, d: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [n] "{rax}" (@as(usize, @backingInt(n))),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
          [c] "{rdx}" (c),
          [d] "{r10}" (d),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

inline fn sys5(n: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [n] "{rax}" (@as(usize, @backingInt(n))),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
          [c] "{rdx}" (c),
          [d] "{r10}" (d),
          [e] "{r8}" (e),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

/// A failed call returns -errno: in -4095..-1.
inline fn failed(rc: usize) bool {
    return rc > std.math.maxInt(usize) - 4095;
}

inline fn fd(x: linux.fd_t) usize {
    return @as(u32, @bitCast(x));
}

/// The kernel's `struct sigaction` on x86_64: handler, flags, restorer, mask.
const KSigaction = extern struct { handler: usize = 0, flags: usize = 0, restorer: usize = 0, mask: u64 = 0 };
const sig_ign: usize = 1;
const sigset_bytes = 8;

/// Send `tag` and the errno of `rc` to rite, then end.
inline fn fail(report: linux.fd_t, tag: u8, rc: usize) noreturn {
    const en: u32 = @truncate(0 -% rc);
    var b: [5]u8 = .{ tag, @truncate(en), @truncate(en >> 8), @truncate(en >> 16), @truncate(en >> 24) };
    _ = sys3(.write, fd(report), @intFromPtr(&b), b.len);
    _ = sys1(.exit_group, 127);
    @trap();
}

/// The child: become `plan.path`. Runs on its own stack in rite's memory.
fn childMain(plan: *const Plan) callconv(.c) noreturn {
    @setRuntimeSafety(false);
    const p = plan;
    // its own group, so a timeout or a forwarded signal reaches everything it starts
    var rc = sys2(.setpgid, 0, 0);
    if (failed(rc)) fail(p.report, 'S', rc);
    rc = sys5(.prctl, @as(u32, @bitCast(@backingInt(linux.PR.SET_PDEATHSIG))), @backingInt(linux.SIG.KILL), 0, 0, 0);
    if (failed(rc)) fail(p.report, 'S', rc);
    // rite may have died before the line above
    if (sys1(.getppid, 0) != @as(u32, @bitCast(p.parent))) {
        _ = sys1(.exit_group, 127);
        @trap();
    }
    const dfl: KSigaction = .{};
    if (p.clear_handlers) {
        // what CLONE_CLEAR_SIGHAND does: every handled signal back to its default
        var sig: usize = 1;
        while (sig < 65) : (sig += 1) {
            if (sig == @backingInt(linux.SIG.KILL) or sig == @backingInt(linux.SIG.STOP)) continue;
            var cur: KSigaction = .{};
            if (failed(sys4(.rt_sigaction, sig, 0, @intFromPtr(&cur), sigset_bytes))) continue;
            if (cur.handler > sig_ign) _ = sys4(.rt_sigaction, sig, @intFromPtr(&dfl), 0, sigset_bytes);
        }
    }
    // SIGPIPE back to its default even if rite was started with it ignored
    _ = sys4(.rt_sigaction, @backingInt(linux.SIG.PIPE), @intFromPtr(&dfl), 0, sigset_bytes);
    // move each end above 2 first, so one can't land on another's target (rite may have been
    // started with 0, 1 or 2 closed, and then a pipe gets one of those numbers)
    var high: [3]usize = undefined;
    for (p.fds, &high) |f, *h| {
        rc = sys3(.fcntl, fd(f), linux.F.DUPFD, 3);
        if (failed(rc)) fail(p.report, 'S', rc);
        h.* = rc;
    }
    for (high, 0..) |h, target| {
        rc = sys2(.dup2, h, target);
        if (failed(rc)) fail(p.report, 'S', rc);
    }
    // everything above 2 closes at exec (the report pipe stays usable until then)
    const cloexec: usize = @as(u32, @bitCast(linux.CLOSE_RANGE{ .UNSHARE = false, .CLOEXEC = true }));
    _ = sys3(.close_range, 3, std.math.maxInt(u32), cloexec);
    if (p.dir) |d| {
        rc = sys1(.chdir, @intFromPtr(d));
        if (failed(rc)) fail(p.report, 'D', rc);
    }
    const none: u64 = 0;
    _ = sys4(.rt_sigprocmask, linux.SIG.SETMASK, @intFromPtr(&none), 0, sigset_bytes);
    rc = sys3(.execve, @intFromPtr(p.path), @intFromPtr(p.argv), @intFromPtr(p.envp));
    fail(p.report, 'E', rc);
}

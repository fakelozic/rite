# Starting and collecting processes on Linux

## Question

Which libc-free launch path keeps short commands fast when rite's heap is large? How should it wait for a child and collect or stream stdout and stderr within a memory budget?

**Verified (rite 12fe3d9).** The current implementation uses raw fork, child setup and execve, a CLOEXEC errno pipe, pidfd_open, a four-slot poll loop and wait4. It prepares argv, envp and the working directory in the parent. The child creates a process group, sets a parent-death signal, resets signal state, installs its stdio and marks higher fds CLOEXEC. The parent polls both output pipes, optional stdin and the pidfd with timeout and post-exit grace. The module appends directly into two arena-backed buffers. The public API checks UTF-8, applies lossy decode to stderr as needed, copies returned strings and caps each output stream at 16 MiB. The plan describes clone3, which the current launch code has yet to use. [Spec](../../SPEC.md#proc) · [Plan §7](../../PLAN.md#7-linux-library--effects-milestone-2) · [spawn.zig](../../src/lib/spawn.zig) · [proc.zig](../../src/lib/proc.zig) · [proc_start.zig](../../src/lib/proc_start.zig) (Launch and capture superseded 2026-12-06: see [Built: clone3](#built-clone3-2026-12-06).)

## Options

| Launch path | Properties |
| --- | --- |
| fork + exec | **Documented.** Separate address spaces with copy-on-write pages. Fork still duplicates page-table state. It permits a separate child setup path and can report failures through a CLOEXEC pipe. [fork(2)](https://man7.org/linux/man-pages/man2/fork.2.html) |
| vfork + exec | **Documented.** The calling parent thread is suspended until exec or exit. The child shares writable memory and the calling thread's stack, so a tiny nonreturning trampoline is the benchmarked safe shape. [vfork(2)](https://man7.org/linux/man-pages/man2/vfork.2.html) |
| clone3 with CLONE_VM + CLONE_VFORK | **Documented.** Shares the address space until exec or exit while allowing a separate child stack. Without CLONE_VM, CLONE_VFORK alone still incurs separate address-space setup. Use an assembly entry for a child that starts on a new stack. [clone(2)](https://man7.org/linux/man-pages/man2/clone.2.html) |
| clone3 with CLONE_PIDFD in addition | **Documented.** Returns a pidfd during creation. It can be polled and used to signal or wait on the child. For a traditional fork, pidfd_open of an exited child is safe while the child remains an unreaped zombie under the documented SIGCHLD conditions. [clone(2)](https://man7.org/linux/man-pages/man2/clone.2.html) · [pidfd_open(2)](https://man7.org/linux/man-pages/man2/pidfd_open.2.html) |
| glibc posix_spawn | **Verified (upstream source).** Uses shared VM, vfork semantics and an allocated child stack. The Linux implementation uses clone3 with CLONE_CLEAR_SIGHAND where available, with a legacy clone path. Child setup and exec errors are returned through shared state to the waiting parent. [glibc spawni.c](https://codebrowser.dev/glibc/glibc/sysdeps/unix/sysv/linux/spawni.c.html) · [current upstream source](https://github.com/bminor/glibc/blob/master/sysdeps/unix/sysv/linux/spawni.c) |
| musl posix_spawn | **Verified (1.2.6 source).** Uses a separate stack, legacy clone with CLONE_VM, CLONE_VFORK and SIGCHLD, signal blocking and a CLOEXEC pipe for child errors. [musl posix_spawn.c](https://git.musl-libc.org/cgit/musl/tree/src/process/posix_spawn.c?h=v1.2.6) |

**Documented.** Waitid with P_PID blocks on one child and P_PIDFD waits on a child referred to by a pidfd. Pidfd readiness via poll or epoll can multiplex exit notification with pipes and deadlines, after which the parent still reaps. A child that redirects or inherits stdio and has no deadline has no pipe I/O to multiplex. Pipe capacity and PIPE_BUF are separate properties. Linux rounds capacity and applies per-user limits to pipe pages. Splice can move pipe data into a file or other supported sink without a trip through userspace. `io_uring` can queue a read on each stream and a poll on the pidfd. A read into a buffer still needs to transfer the bytes into that buffer. [waitid(2)](https://man7.org/linux/man-pages/man2/wait.2.html) · [pidfd_open(2)](https://man7.org/linux/man-pages/man2/pidfd_open.2.html) · [pipe(7)](https://man7.org/linux/man-pages/man7/pipe.7.html) · [F_SETPIPE_SZ](https://man7.org/linux/man-pages/man2/F_GETPIPE_SZ.2const.html) · [splice(2)](https://man7.org/linux/man-pages/man2/splice.2.html) · [io_uring_enter(2)](https://man7.org/linux/man-pages/man2/io_uring_enter.2.html)

**Documented.** Parent-death signals apply to the creating thread and can be cleared on credential changes or privileged exec. A forked descendant does not inherit its parent's parent-death signal. Process-group delivery reaches current group members. A descendant that creates its own session can leave the group. [PR_SET_PDEATHSIG](https://man7.org/linux/man-pages/man2/PR_SET_PDEATHSIG.2const.html) · [setsid(2)](https://man7.org/linux/man-pages/man2/setsid.2.html) · [kill(2)](https://man7.org/linux/man-pages/man2/kill.2.html) · [pidfd_send_signal(2)](https://man7.org/linux/man-pages/man2/pidfd_send_signal.2.html)

### Other runtimes

| Runtime | Verified in upstream source |
| --- | --- |
| Go 1.27.4 | `os/exec` uses the Linux syscall path with CLONE_VM and CLONE_VFORK for eligible calls, a pidfd when supported, and a close-on-exec error pipe. It selects clone3 when needed for options that require it. Wait can use waitid on the pidfd. Non-file stdout and stderr writers get I/O goroutines. [Linux spawn](https://github.com/golang/go/blob/go1.27.4/src/syscall/exec_linux.go) · [Pidfd wait](https://github.com/golang/go/blob/go1.27.4/src/os/pidfd_linux.go) · [os/exec](https://github.com/golang/go/blob/go1.27.4/src/os/exec/exec.go) |
| Rust 1.100.1 | `std::process` selects libc posix_spawn when the requested child setup permits it, with fork/exec and an error-report channel otherwise. The Linux pidfd option can select a pidfd-returning path and wait via the fd. Output collection drains both pipes concurrently. [Unix process](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/sys/process/unix/unix.rs) · [Process module](https://github.com/rust-lang/rust/blob/1.100.1/library/std/src/sys/process/mod.rs) |
| CPython 3.15.2 | `Popen` selects posix_spawn for suitable commands, including close_fds if POSIX_SPAWN_CLOSEFROM is available. Both feature probes succeeded here. Other cases use `_fork_exec`, which uses vfork only under restricted conditions. `communicate` multiplexes pipes and joins chunks into bytes. A timed wait can use pidfd plus poll, and an untimed wait can use blocking waitpid. [Popen](https://github.com/python/cpython/blob/v3.15.2/Lib/subprocess.py) · [Child code](https://github.com/python/cpython/blob/v3.15.2/Modules/_posixsubprocess.c) |
| Bun 1.4.5 | The Linux POSIX spawn abstraction calls Bun's own C++ path. It normally uses vfork and shared errno, with a clone3 path for atomic cgroup placement. Asynchronous spawn uses a pidfd and watches it through epoll before reaping through wait4. The benchmark drains stdout and stderr streams concurrently. [Spawn abstraction](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/spawn_sys/posix_spawn.rs) · [Linux launch](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/jsc/bindings/bun-spawn.cpp#L490) · [Process watcher](https://github.com/oven-sh/bun/blob/bun-v1.4.5/src/spawn/process.rs) |

## Method

**Verified.** Run `bash research/spawn/bench.sh` from the repo. `--quick` runs one trial with 30 children, 2 MiB nominal parent RSS and 8 MiB capture. `--bun-large` runs the isolated 1 GiB Bun retries. `--supplement` runs the Go presized capture, epoll launch/wait repeats and waits on already exited children. Builds and test processes run serially with core dumps disabled. The address-space cap is 1.5 GB (decimal), except the 1 GiB parent tests use 3 GB. The driver has a 1.5 GB soft and 3 GB hard limit so that only selected child rows raise their soft cap. Build products and any files used in timed cases live under `.zig-cache/research/spawn/`. [Build and limits](bench.sh) · [Driver](run.py)

**Verified.** Each launch trial starts and reaps 1,000 executions of the same warm, dynamically linked `/bin/true`. Width 1 immediately waits per child. Width 1,000 issues every start before invoking the wait loop, so children overlap but fast children can exit while later children are still being submitted. The native parent dirties one byte per 4 KiB anonymous page and disables THP for that mapping. Runtime rows use their own supported allocators and touch each page. `resident_kib` records actual parent VmRSS before timing, so the small runtime rows reflect their natural startup footprint. `peak_kib` is Linux VmHWM for the parent only. Reported p50/p95 values are medians of per-trial percentiles. Runtime setup and scheduling vary across APIs. Go ran with GOMAXPROCS=2. [Native benchmark](bench.c) · [Raw launch samples](results/bench.tsv)

**Verified.** The C launch microbenchmarks inherit the harness's standard fds and omit production child policies. The libc-free Zig wrapper imports the current spawn module and uses per-call arena scratch. It times that module without interpreter or PATH preprocessing. For the already-exited wait trials, `waitid(WNOWAIT)` establishes exit before the clock starts, then the timed path acquires/registers pidfds if applicable and reaps. For capture, the same child emits 50 MiB on each pipe in alternating 64 KiB writes. Timings include spawn, concurrent drain and reap. The native in-memory paths read straight into reusable growing or presized destination allocations. Ring capture submits one read per stream and polls the pidfd in the ring. Splice results go to files in the scratch directory or to `/dev/null`. The current rite module was timed both at 8 MiB total and at 100 MiB total with only the harness's cap raised. [Assembly trampolines](launch-x86_64.S) · [Native benchmark](bench.c) · [Zig wrapper](rite_bench.zig) · [Raw wait supplement](results/supplement.tsv)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64 on Intel Core i5-12400F with 6 cores and 12 logical CPUs and 15.4 GiB RAM. Scratch files were on NVMe Btrfs with zstd:1 compression. glibc 2.44, musl 1.2.6, Zig 0.17.1, Go 1.27.4, Rust 1.100.1, CPython 3.15.2 and Bun 1.4.5. Default pipe capacity was 64 KiB, and the unprivileged 4 KiB, 64 KiB, 256 KiB and 1 MiB requests all succeeded. [Raw samples](results/bench.tsv)

## Results

**Verified.** Median elapsed time for 1,000 successful launches. The two modes use the same target and differ in when the parent waits. The sequential timings contain scheduler variance, especially for the sub-millisecond cases. The fan-out times measure submission and final reaping for the whole set.

| Launch path | 2 MiB seq ms | 100 MiB seq ms | 1 GiB seq ms | 2 MiB fan-out ms | 100 MiB fan-out ms | 1 GiB fan-out ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| fork + exec + waitpid | 1,194 | 3,132 | 26,704 | 49.5 | 573 | 13,869 |
| raw vfork + exec + waitpid | 1,064 | 664 | 673 | 49.2 | 47.1 | 47.1 |
| clone3 shared VM, separate stack | 906 | 890 | 803 | 48.2 | 48.0 | 47.4 |
| clone3 shared VM + pidfd | 949 | 680 | 644 | 61.3 | 63.9 | 60.6 |
| glibc posix_spawn | 963 | 829 | 668 | 51.9 | 51.3 | 52.8 |
| musl posix_spawn | 987 | 877 | 748 | 50.5 | 51.1 | 51.2 |
| Current rite spawn module | 879 | 3,359 | 27,942 | | | |
| Go os/exec | 885 | 774 | 953 | 280 | 257 | 232 |
| Rust std::process | 708 | 590 | 931 | 59.9 | 55.7 | 58.7 |
| CPython subprocess | 585 | 349 | 808 | 66.8 | 64.5 | 66.8 |
| Bun.spawn | 861 | 560 | 872¹ | 107 | 83.9 | 83.2¹ |

**Verified.** ¹ Bun needed its JIT disabled and 16 MiB resident padding chunks to reach 1 GiB under the 3 GB address-space cap. It reached about 1,027 MiB actual RSS. Actual RSS for the nominal 2 MiB runtime rows was about 2.0 MiB for native and rite, 2.4 MiB for Rust, 2.5 MiB for Go, 12.6 MiB for Python and 28.0 MiB for Bun. Original Bun trials and the scoped retry are both retained. The current rite module handles one child at a time and has no fan-out measurement. [Full launch results](results/bench.tsv) · [Bun retry](results/bun-large.tsv)

**Verified.** For a 1 GiB resident parent, sequential fork+exec+waitpid took 26.6 ms p50 and 27.8 ms p95. The unmodified rite module took 27.8 and 29.8 ms. The clone3 pidfd variant took 0.567 and 1.24 ms. The latter benchmark supplies the pidfd but still uses waitpid in this launch matrix. In the 1 GiB fan-out runs, fork delivered about 72 launches/second and clone3 with pidfd about 16,500 launches/second. The small-parent raw variants had parent peak RSS near 2.0–2.2 MiB. Parent peak RSS omits kernel page tables and child memory. [Raw launch results](results/bench.tsv)

**Verified.** Waiting and reaping results in ms for 1,000 children on a 2 MiB parent. The first column includes fork/exec, and its pidfd variants call pidfd_open. The second includes clone3 with atomic pidfd creation. The last column isolates wait and bookkeeping after 1,000 successful exits and includes pidfd acquisition and registration where needed.

| Wait method | fork and fan-out | clone3 + pidfd and fan-out | Already exited |
| --- | ---: | ---: | ---: |
| waitpid on PID | 46.4 | 61.1 | 1.16 |
| waitid(P_PID) | 48.5 | 60.4 | 1.10 |
| waitid(P_PIDFD) without poll | | 61.2 | 2.61 |
| pidfd + poll + waitid | 54.3 | 60.1 | 2.62 |
| pidfd + epoll + waitid | 58.5 | 64.3 | 3.64 |

**Verified.** A short smoke run exposed a stale epoll event when the harness reaped and closed a watched pidfd without explicitly removing it. **Documented.** An inherited reference to the same open file description can keep epoll interest alive past a close. The epoll rows above use a repeat with explicit EPOLL_CTL_DEL before reaping. [epoll(7)](https://man7.org/linux/man-pages/man7/epoll.7.html) · [Corrected runs](results/supplement.tsv)

**Inferred.** Blocking wait is the lower-overhead fit for a known child with inherited or redirected stdio and no deadline. Pidfd wakeups let rite multiplex pipes and timeouts. Epoll may become useful when an event loop already owns many active descriptors, but registrations and ready-event delivery gave no throughput gain for these short fan-outs. [Wait samples](results/bench.tsv) · [Already-exited wait samples](results/supplement.tsv)

**Verified.** Capturing 100 MiB total, split across both streams. Each row shows the median wall time and peak parent RSS where relevant. Pipe-size rows use the native exact-buffer sink.

| Capture path | Wall ms | Peak MiB |
| --- | ---: | ---: |
| poll, grow buffer, default 64 KiB pipe | 37.9 | 102 |
| poll, exact buffer, default 64 KiB pipe | 39.1 | 102 |
| epoll, exact buffer, default 64 KiB pipe | 43.5 | 102 |
| io_uring, exact buffer, default 64 KiB pipe | 38.4 | 102 |
| poll, exact buffer with 4 KiB pipe | 122.5 | 102 |
| poll, exact buffer with 256 KiB pipe | 37.8 | 102 |
| poll, exact buffer with 1 MiB pipe | 37.1 | 102 |
| poll, splice to two files, no sync | 17.1 | 1.83 |
| poll, splice to /dev/null | 8.03 | 1.91 |
| Current Zig spawn module, raised capture cap | 111 | 293 |
| Rust output() | 48.0 | 102 |
| Go os/exec with presized bytes.Buffer | 62.0 | 103 |
| CPython subprocess.run(capture_output=True) | 80.6 | 213 |
| Bun.spawn piped streams into ArrayBuffers | 80.1 | 234 |

**Verified.** The 4 KiB poll capture used 25,602 pipe reads including EOF. The default used 1,602. The 1 MiB pipe yielded about 1,577 in the exact-buffer poll variant. Native growth uses realloc, which can resize or remap allocations with little copying on this allocator. Same-buffer exact vs grow timings do not model arena growth. At 8 MiB total output within the public cap the current Zig module took 9.8 ms and peaked at 27.2 MiB. Unbounded Go bytes.Buffer growth failed under 1.5 GB of address space, so its successful row reserves each stream up front plus the library's EOF-read headroom. [Capture samples](results/bench.tsv) · [Go retry](results/supplement.tsv)

**Verified limitations.** The fan-out tests establish 1,000 pending handles, not a synchronized barrier holding 1,000 simultaneously live children. The benchmark did not exercise a production shared-VM launcher, signals during child setup, slow exec resolution, descendant-held output, or timeout correctness. Splice files used synthetic compressible output and the timed region excluded file sync. Peak parent RSS excludes the kernel pipe buffers and the child's RSS. Runtime timings include each API's own process setup and allocations, and test flags and workloads are recorded above. [Driver](run.py) · [Native benchmark](bench.c)

## Built: clone3 (2026-12-06)

**Verified.** `spawn.zig` now starts the child with `clone3(CLONE_VM | CLONE_VFORK | CLONE_PIDFD | CLONE_CLEAR_SIGHAND)` on a 16 KiB stack inside the caller's frame, as musl does ([spawn_child.zig](../../src/lib/spawn_child.zig)). All signals are blocked across the call; the child clears its mask just before `execve`. The child code is raw `syscall` instructions only. `scripts/proc_test.sh` disassembles the built `childMain` and fails on any `call`, any `%fs:`/`%gs:` access or any jump out of the function; it measured a 1,080-byte frame in a Debug build. The pidfd comes from the same call. The errno pipe, process group, PDEATHSIG, SIGPIPE reset, fd moves, `close_range`, timeouts, grace periods and the 16 MiB cap are unchanged. Docker's default seccomp profile answers `clone3` with ENOSYS, so on ENOSYS rite uses legacy `clone` with the same flags, and the child resets every handled signal itself. That is the only fallback: fork is gone.

**Verified.** Output buffers up to 64 KiB live in the call's arena. Bigger ones come from the page allocator, which grows them with `mremap` and frees them with `munmap` ([out_buf.zig](../../src/lib/out_buf.zig)). An intermediate version used rite's `smp_allocator`. It grew without bound in a 20,000-run driver: 2.5 MB to 26 MB of RSS over 12,000 runs with stdin and small output. When a size class runs dry, SmpAllocator moves the thread to the next CPU slot for good, which strands the blocks already freed in the old slot.

**Method.** Run `bash research/spawn/bench_rite.sh LABEL 3` from the repo. It builds [rite_bench.zig](rite_bench.zig) against the current `src/lib/spawn.zig` (ReleaseFast) and does one discarded warm-up. It then runs, one at a time, 1,000 sequential launches of `/bin/true` at 2 MiB, 100 MiB and 1 GiB resident, the native clone3 + pidfd launcher from `bench.c` at the same sizes, and capture of 8 MiB and 100 MiB from `bench.c emit`. Address space is capped at 1.5 GB, 3 GB for the 1 GiB rows. The "before" binary was built from 0f100ac, the "after" one from this change, on the machine above. Medians across trials; the before row uses trials 2 and 3, since trial 1 ran before the warm-up existed (see the correction below).

| Per launch, µs | 2 MiB p50 / p95 | 100 MiB p50 / p95 | 1 GiB p50 / p95 | 1,000 launches at 1 GiB |
| --- | ---: | ---: | ---: | ---: |
| rite before (fork + pidfd_open) | 237 / 292 | 1,546 / 1,700 | 27,040 / 34,000 | 27.9 s |
| rite after (clone3 + pidfd) | 185 / 236 | 183 / 231 | 185 / 248 | 0.195 s |
| native clone3 + pidfd (`bench.c`, no child setup) | 190 / 246 | 188 / 231 | 189 / 235 | 0.195 s |

| Capture (one run) | 8 MiB ms | 8 MiB peak MiB | 100 MiB ms | 100 MiB peak MiB |
| --- | ---: | ---: | ---: | ---: |
| rite before (arena growth) | 9.3 | 26.5 | 109 | 286–297 |
| rite after (out_buf) | 3.9 | 8.6 | 49 | 100.5 |

**Verified (interpreter).** `rite run research/spawn/spawn_bench.rite MIB N` times `proc.run(["true"])` through the interpreter, PATH lookup included (ReleaseFast). Before: 306 µs per run at 2 MiB, 1.90–1.98 ms with a 128 MiB string held, 17–24 ms with 1 GiB held. After: 213–216, 217–219 and 215–225 µs.

**Verified (leaks).** `rite run research/spawn/leak_driver.rite 20000` cycles through exit 0, a failed `execve`, a missing folder, a 1 ms timeout, the 16 MiB cap and 256 KiB of stdin. Over 20,000 runs RSS went from 2,848 to 2,984 KiB, all of it in the first 4,000. Open fds stayed at 4 and zombies at 0. `scripts/stress_test.sh` gained `bigout` (100 runs × 8 MB of output in an 80 MB budget). It used 32 MB, and 787 MB with the free removed.

**Corrections to the sections above.**
- **Verified.** On this machine the first launches after idle are 4–5× slower for every launcher. In the before run's trial 1, rite took 1.17 ms p50 at 2 MiB and native clone3 0.93 ms; trials 2 and 3 gave 0.23 ms and 0.19 ms. `run.py` has no warm-up, so its sub-millisecond rows (879 µs for rite, 949 µs for clone3 + pidfd) include that ramp. The 1 GiB fork cost (27 ms) and the ranking hold.
- **Verified.** The C clone3 rows do no child setup. rite's full setup (setpgid, prctl, two sigactions, six fd calls, `close_range`, sigprocmask) costs nothing measurable next to them.
- **Not followed.** The decision to "keep the current implementation as a fallback": the cost of fork is the problem, and Linux 7+ always has clone3. Only the seccomp case falls back, and it uses legacy clone, not fork.
- **Limit.** With `CLONE_VFORK` the calling thread waits until `execve` returns, so the timeout starts after it. An `execve` stuck on a hung network file system isn't covered. posix_spawn has the same limit.

## Decision

- **Inferred.** Keep the current implementation as a fallback and prototype libc-free clone3 with CLONE_VM, CLONE_VFORK and CLONE_PIDFD on a dedicated stack. The 1 GiB result justifies the change even with pidfd overhead. Prepare all inputs before clone, block signals across the shared-VM interval, reset child dispositions before restoring the child mask, and restrict the child trampoline to raw syscalls and private stack writes. Keep tagged setup, cwd and exec errors, fd inheritance rules and process-group/PDEATHSIG semantics. CLONE_FILES and CLONE_SIGHAND would share state the child must change independently. Validate timeout behavior around the exec barrier and test failures before replacing the current path.
- **Inferred.** Keep poll for a single captured child with a handful of fds, and retain atomic pidfd acquisition where available. Wait directly for a child with redirected I/O and no deadline. Reap on every exit path and test orphaned descendants and group-signal delivery. Revisit epoll when rite has a multi-child event loop that can amortize registration.
- **Inferred.** Keep the system pipe default. Drain each output stream concurrently with bounded work per turn, and read directly into independently owned buffers that can be moved into the result. Keep the public 16 MiB per-stream cap. Offer explicit stream or file destinations for large output, using direct fd redirection when it meets the API and splice when a pipe is needed. Preserve exit and timeout semantics on those paths. The default-pipe 100 MiB ring timing gave no dependable gain over poll.

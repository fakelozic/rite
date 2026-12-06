# Structured OS-thread concurrency for rite

## Question

**Verified.** [PLAN §6 and §9](../../PLAN.md) require a real OS-thread pool before the spec-freeze
point, with `scope`, `spawn`, `parallel for`, cancellation and a deterministic test scheduler.
[The spec](../../SPEC.md) promises value semantics, and [the runtime](../../src/rc.zig) uses plain
reference counts, a uniqueness check for in-place mutation and an iterative destructor. How can
the tree-walker add parallelism while keeping these cheap local operations, small memory use,
and predictable lifetime and error behavior?

## Options

### Scope and scheduling models

| Model | Behavior |
| --- | --- |
| Trio nursery | **Documented.** Child tasks belong to a nursery and inherit its cancellation scopes. A failing task cancels siblings, and nursery exit waits for all children. Multiple errors can be represented in an exception group. [Trio core documentation](https://trio.readthedocs.io/en/latest/reference-core.html) |
| Swift structured concurrency | **Documented.** Task groups bind child lifetimes to the enclosing scope. Cancellation is cooperative, and throwing out of a group cancels and joins its remaining children. Child errors are observed through the group's result API. [Swift Evolution SE-0304](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md) |
| Java `StructuredTaskScope` | **Documented.** Java 26's preview API forks subtasks and uses a join policy. The default waits for success or fails and cancels remaining subtasks. Scope close waits for them to finish. Default execution uses virtual threads. [Java 26 structured concurrency](https://docs.oracle.com/en/java/javase/26/core/structured-concurrency.html) |
| Rayon | **Documented.** Scoped fork/join waits for every scoped job, including nested spawns. Lifetimes plus `Send` constrain borrowed data, and panics propagate after joining. Rayon documents an allocation cost for scoped jobs and recommends structured splitting for parallel iteration. [Rayon scope docs](https://docs.rs/rayon/latest/rayon/fn.scope.html) |
| Go `errgroup` | **Documented.** `WithContext` cancels a derived context on the first task error or on `Wait` returning. `Wait` joins all submitted goroutines and returns the first non-nil error. `SetLimit` bounds active goroutines. [Go errgroup docs](https://pkg.go.dev/golang.org/x/sync/errgroup) |
| Zig pool | **Verified.** The old `std.Thread.Pool` used a mutex, condition and a work list. Its `waitAndWork` path can run jobs while waiting. The installed 0.17.1 has `std.Thread.spawn` and `std.Io.Threaded`. Its I/O workers are lazily created and have their own cancellation and blocking interface. **Documented.** `std.Thread.Pool` was removed in 0.16 in favor of `std.Io`. [Old pool source](https://github.com/ziglang/zig/blob/0.15.2/lib/std/Thread/Pool.zig) · [Zig release notes](https://ziglang.org/download/0.16.0/release-notes.html) |

### Value ownership

| Option | Cost and correctness |
| --- | --- |
| Universal atomic RC and COW | **Inferred.** Keeps sharing cheap at spawn but makes ordinary retain/release atomic. Safe mutation also requires a publication protocol. Readers must own a reference before accessing a box, and uniqueness can only authorize mutation if no other actor can subsequently publish an alias. Final release needs synchronization with prior use and the allocator must support cross-thread frees. Concurrent increments on one count contend on its cache line. |
| Biased RC | **Documented.** Choi, Shull and Torrellas use a fast non-atomic owner count and an atomic count for other threads. PEP 703 adds owner identity, local/shared counts, states for merging and deallocation, immortalization, and deferred counts for selected references. Deferred roots are examined during stop-the-world cycle collection. **Inferred.** Owner exit, transitions, and COW uniqueness add complexity and header state beyond what rite currently needs. [Choi et al.](https://doi.org/10.1145/3243176.3243195) · [PEP 703](https://peps.python.org/pep-0703/#reference-counting) |
| Ownership transfer and compile-time RC | **Documented.** Perceus in Koka inserts precise RC and reuses uniquely held cells. Lobster eliminates many retains with lifetime analysis and isolates worker VMs. Nim ARC/ORC uses moves and non-atomic RC. ORC adds cycle collection. Swift ARC insertion and optimization use ownership conventions. The runtime also implements synchronized strong references. **Inferred.** Move/borrow or retain-elision passes could reduce cost in the register VM. A whole-graph transfer still needs a separate ownership proof. [Perceus paper](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/) · [Lobster memory management](https://aardappel.github.io/lobster/memory_management.html) · [Lobster spec](https://aardappel.github.io/lobster/language_reference.html) · [Nim memory management](https://nim-lang.org/docs/mm.html) · [Swift ownership model](https://github.com/swiftlang/swift/blob/main/docs/OwnershipManifesto.md) · [Swift RC source](https://github.com/swiftlang/swift/blob/main/stdlib/public/SwiftShims/swift/shims/RefCount.h) |
| Copy at publication, keep local RC | **Inferred.** Recursively copy boxed captures into a task-owned value graph at spawn and copy results at handback. Scalars travel inline. Boundary cost scales with reachable bytes and boxes. Private retains use plain counts. This gives the simplest isolation rule for the current interpreter. A top-level count of one is insufficient for a zero-copy move because COW descendants can still have local aliases. |
| Immutable sharing | **Inferred.** Program metadata and truly immutable, lifetime-pinned literal storage can be shared. An ordinary `let` or `Str` still has a mutable RC header, and a uniquely owned string can append in place. General shared immutable graphs would need a separate frozen representation and lifetime protocol. A cross-thread immutable borrow with a scope keepalive is possible later, provided every byte is immutable and worker operations never touch its ordinary RC header. [Current string representation](../../src/rc.zig) |

### Linux building blocks

- **Verified.** Installed Zig 0.17.1's no-libc Linux thread code allocates a single anonymous
  `mmap` region, leaves a guard page inaccessible, initializes its TLS area, and uses the x86-64
  `clone` trampoline with `CLONE_SETTLS`, `CLONE_PARENT_SETTID` and `CLONE_CHILD_CLEARTID`.
  Its join waits on the kernel-cleared TID with a non-private futex and unmaps the stack after exit.
  **Documented.** `clone3` exposes separate stack bounds, TID and TLS fields, and can return a
  pidfd for a process. A raw thread creation path needs a child trampoline that starts on the
  new stack and initializes TLS correctly. [clone(2)](https://man7.org/linux/man-pages/man2/clone.2.html)
- **Documented.** A futex wait atomically checks an expected word before sleeping. A private
  futex fits in-process queue synchronization. `futex_waitv` waits on multiple futex words
  and returns a woken index. Use an fd wait for pipes and pidfds. **Inferred.** A predicate and
  generation under one queue lock suffice for pool wake/shutdown. Recheck after wake, `EINTR`
  or value mismatch. [futex(2)](https://man7.org/linux/man-pages/man2/futex.2.html) ·
  [Kernel futex2 ABI](https://docs.kernel.org/userspace-api/futex2.html)
- **Documented.** Chase–Lev deques support owner-local push/pop with steals from the opposite
  end. The resize and synchronization paths require care when a thief races with an owner.
  **Inferred.** A shared queue is simpler to cap and drain, and supports contiguous batches for
  `parallel for`. Real irregular workloads are needed to judge whether stealing offsets its
  extra code and per-worker state. [Chase–Lev paper](https://doi.org/10.1145/1073970.1073974) ·
  [Weak-memory deque analysis](https://doi.org/10.1145/2442516.2442524)
- **Verified.** Current [spawn code](../../src/lib/spawn.zig) uses fork plus `pidfd_open`, a
  single global group and `poll` for stdout, stderr, stdin and the pidfd. It reaps the direct
  child and can leave background descendants alive after normal completion. **Documented.**
  A pidfd is pollable and targets a specific process for signaling. `PR_SET_PDEATHSIG` follows
  the creating thread. A process group signal only reaches members of that group. `epoll`
  multiplexes ready fds at scale. io_uring uses submission and completion rings for asynchronous
  operations. [pidfd_open(2)](https://man7.org/linux/man-pages/man2/pidfd_open.2.html) ·
  [PR_SET_PDEATHSIG](https://man7.org/linux/man-pages/man2/PR_SET_PDEATHSIG.2const.html) ·
  [kill(2)](https://man7.org/linux/man-pages/man2/kill.2.html) ·
  [epoll(7)](https://man7.org/linux/man-pages/man7/epoll.7.html) ·
  [io_uring_setup(2)](https://man7.org/linux/man-pages/man2/io_uring_setup.2.html)

## Method

**Verified.** Run `research/threads/bench.sh` from the repo root. The script runs with an
inherited 1,500,000,000-byte address-space limit, disables core dumps, builds in
`.zig-cache/research/threads/` and runs each case sequentially. It uses a discarded warm-up
round, seven samples, monotonic elapsed time, and GNU time peak RSS per sample. CPU 2 is the
single-core set, 2/4 the two-core set, and 2/4/6/8 the four-core set. These are separate physical
cores. The controlling thread uses the first and is mostly waiting in multi-core cases. Override the CPU sets through
`BENCH_CPU`, `BENCH_CPUS_TWO` and `BENCH_CPUS_FOUR`.

| Probe | Timed work (**verified**) |
| --- | --- |
| Reference count | C `volatile uint32_t` and relaxed C11 atomic fetch-add/sub. Eight million increments then eight million decrements per thread. Private counters are separately cache-line aligned. Shared atomic threads update the same word. Report elapsed wall time divided by total RMW operations as aggregate throughput. Multi-core times include a coordinated release gate and joins. Each plain counter has one writer. |
| Snapshot lower bound | C `malloc + memcpy + free` of 1 KiB, 64 KiB and 4 MiB hot contiguous inputs, copying 512 MiB total at each size. Fresh destination allocation per operation, default glibc allocator, warmed source and touched destination. It omits boxing, graph traversal, retained coexistence and release of nested members. |
| Raw futex handshake | Thirty thousand request/reply round trips with `FUTEX_WAIT_PRIVATE`/`FUTEX_WAKE_PRIVATE` and separate cache lines. Report round-trip time and completed kernel wakes, including scheduling in both directions. |
| Thread spawn | No-libc Zig `std.Thread.spawn().join()` on one CPU, 3,000 sequential create-and-join cycles each with a 256 KiB and 8 MiB stack reservation. A small TLS value is checked. The stripped executable is checked for an ELF interpreter and shared library dependencies. |
| Shared queue | A C pthread mutex/condition pool already running at measurement start. One presized batch of 262,144 tiny or 1,024 CPU-heavy items, either inline on the caller or claimed by 1 or 4 workers. Groups claim one item, 64 tiny items, or 8 heavy items each time. Measures one batch publish through join. Output slots are pre-touched and a checksum is checked. No per-task closure allocation, spawn argument copy, or interpreter dispatch in the queue timing. |
| Kernel call checks | `futex_waitv` with a deliberately mismatched expected word, and a fork-like `clone3` child that exits and is reaped. These are availability checks. |

**Verified.** GCC C probes link glibc. Reference counting and raw futex operations in them still
execute on the measured CPU and kernel, but the C pool follows pthread synchronization. Only
the thread-spawn probe uses the Zig no-libc runtime. [C probe](probe.c) · [Zig probe](spawn.zig)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores / 12 logical CPUs,
15,806 MiB RAM, btrfs, CPU governor reported as `powersave`. GCC 16.2.1, Zig 0.17.1.
[Run metadata](results/bench.txt)

## Results

**Verified.** Medians of seven samples. Reference-count time is wall ns divided by the total number of
updates across all active cores. Private counters run concurrently. A shared atomic
takes 4.6× the corresponding private atomic wall time on two cores and 9.8× on four.

| Count | 1 core (ns/op) | 2 cores (ns/op) | 4 cores (ns/op) |
| --- | ---: | ---: | ---: |
| Plain, one counter per core | 0.25 | 0.13 | 0.06 |
| Relaxed atomic, one counter per core | 4.47 | 2.27 | 1.16 |
| Relaxed atomic, one shared counter | 4.47 (uncontended) | 10.37 | 11.40 |

**Verified.** On one core a relaxed atomic update took about 18× the time of a forced plain
update. These tight loops omit interpreter dispatch, the immortal check, the final release path
and allocation, so the ratio applies to the isolated operations.

| Item | Setting | Median | Range |
| --- | --- | ---: | ---: |
| Native create + join | 256 KiB stack | 77.44 µs/thread | 74.34–79.64 µs |
| Native create + join | 8 MiB stack | 75.65 µs/thread | 73.66–77.38 µs |
| Futex request + reply | one CPU | 1.87 µs/trip | 1.83–1.94 µs |
| Futex request + reply | two physical cores | 3.21 µs/trip | 3.13–3.22 µs |
| Flat snapshot | 1 KiB | 12.10 ns/copy | 11.54–12.17 ns |
| Flat snapshot | 64 KiB | 1.25 µs/copy | 1.25–1.53 µs |
| Flat snapshot | 4 MiB | 177.99 µs/copy | 174.90–182.17 µs |

**Verified.** The futex benchmark issued 60,000 wake calls per sample, with 29,980–30,000
actually waking a waiter in each direction. `futex_waitv` returned `EAGAIN` on mismatch,
and the fork-like `clone3` child exited and was reaped. The standalone static spawn probe
peaked at a median 1,592 KiB RSS and was 1,904,004 bytes stripped, including the probe's
Zig startup and I/O code. Each measurement has only one short-lived test thread at a time.
The stack-size comparison shows overlapping ranges. The C reference probe peaked at median
1,720–1,960 KiB by CPU set. The copy probe peaked at 10,100 KiB.

| 262,144 tiny items | 1 worker/CPU (ms) | 4 workers/CPUs (ms) |
| --- | ---: | ---: |
| Direct loop (caller only) | 0.22 | 0.22 |
| Shared queue, 1 per claim | 3.60 | 20.30 |
| Shared queue, 64 per claim | 0.30 | 0.64 |

| 1,024 CPU-heavy items | 1 worker/CPU (ms) | 4 workers/CPUs (ms) |
| --- | ---: | ---: |
| Direct loop (caller only) | 21.10 | 21.08 |
| Shared queue, 1 per claim | 21.14 | 5.33 |
| Shared queue, 8 per claim | 20.74 | 5.43 |

**Verified.** The tiny one-at-a-time queue took 13.71 ns/item on one core and 77.43 ns/item
aggregate over four, versus 0.85–0.86 ns/item in the inline loop. Four cores completed
the heavy single-claim batch about 4× faster than the direct loop. The two pool runs had median
peak RSS of 4,000 KiB (one core) and 3,968 KiB (four cores), including a ~2 MiB output array.
[All samples](results/bench.txt)

**Inferred.** These results support lazy creation, keeping RC local, and batching simple parallel
iterations. Costs of isolated arithmetic and copies are lower bounds for language tasks.
Whole-graph snapshots, biased or deferred RC in a runtime, Chase–Lev, cancellation/pipe
throughput, guard-page sizing under real interpreter stacks, and linked size added to rite
remain unmeasured.

## Decision

### Runtime ownership and worker count

**Inferred.** Lazily create a bounded pool with `std.Thread.spawn` after the first concurrency
construct. Use the process affinity's available CPUs as an upper bound, allow a smaller
configured cap, and keep a serial path on one CPU. Reuse workers across scopes and join every
worker during interpreter shutdown. Use one shared ready queue, a mutex and a condition backed
by private futex waits. Keep task descriptors compact and bound queued work. Partition
`parallel for` into a bounded number of contiguous, dynamically claimed chunks, with an inline
path for small batches and one CPU. Tune chunk size with interpreter and command workloads.

**Inferred.** Use Zig's existing stack, TLS and join machinery for worker creation. Benchmark the interpreter's stack safety on an explicit 8 MiB
starting reservation per worker, increasing it only where the existing deep-call checks require
it. Bound total reserved stack space under `RLIMIT_AS` and handle partial pool initialization:
keep usable workers or run serially, with task or allocation errors going through the normal error
path. The 256 KiB probe only exercised a TLS load and store. The current driver
chooses substantially larger reservations (1 GiB, 256 MiB or 64 MiB) and a stack-floor margin
of at least 4 MiB. [Driver source](../../src/main.zig)

**Inferred.** Snapshot inputs at publication. Use an iterative, failure-safe copier with a
per-message identity map if needed to preserve existing DAG sharing: one source box maps to
one new box and repeated source edges retain only the new box. Copy map Str keys, error messages,
nested variants and other backing allocations as well as container headers. Use an explicit
queue handoff: release-publish a task-owned graph whose producer has dropped all aliases,
then an acquire dequeue gives one worker ownership. A running task owns its frames, RC graph,
scratch and failure state. Copy boxed results back through a task-owned handoff initially;
join and drop unread/failed/cancelled results. Ordinary local retains and COW remain plain.
Construction failure destroys only the unpublished copy. Worker cancellation drops already
published arguments exactly once after dequeue or queue removal.

**Inferred.** Share the checked program and input-independent read-only storage with lifetimes
covering all workers. Prebuild and freeze literal storage and audit all accesses before
exempting it from copying. Copy other constant values into private state when first needed.
An ordinary RC-managed string or box must only be retained, released or mutated on its owner
thread. Any future move optimization must prove exclusive access to the entire graph, including
descendants and auxiliary storage, or take the deep-copy path. Consider separately owned
immutable chunks for large broadcasts only if boundary-copy profiles justify them.

**Verified.** Current process-level state includes `rc.live`, `rc.stack_floor`, RC watcher
arrays and `value.too_deep`. The interpreter also owns mutable slots, caches, error frames,
scratch and buffered writers. **Inferred.** Move stack bounds to thread-local state, move
watchers and write errors into activation/interpreter state so nested helping is safe, and
aggregate leak counters on join. If a graph changes threads under a whole-graph handoff,
account allocations and frees as signed thread-local totals summed across the run.
Never share an interpreter or its bump allocator, mutable cache or output buffer between
workers. Share the thread-safe heap where final destruction may occur on the receiver.
[RC state](../../src/rc.zig) · [Output state](../../src/value.zig) · [Interpreter state](../../src/interp.zig)

### Scope, cancellation and results

**Inferred.** Proposed first syntax, with scope failure handled at the closing `?`:

```rite
scope {
    let left = spawn read_total("left.csv")
    let right = spawn read_total("right.csv")
    print((await left) + (await right))
}?

parallel for path in paths {
    check_file(path)?
}?
```

- **Inferred.** The parent evaluates arguments left to right and snapshots them before publication.
  Bare `spawn f(args)` is a statement for a unit-returning task. `let job = spawn f(args)` creates
  a scoped handle. `await job` consumes it and obtains a successful result. An unhandled worker
  error belongs to the scope, including when the parent has yet to await the job. To accept a
  per-job failure, handle it inside a named worker and return a user enum or a value that encodes
  the outcome. Require explicit consumption of non-unit results on success paths. Parent
  `return`, `break`, failure and panic all pass through join/cleanup.
- **Inferred.** First observed unhandled failure closes admission and requests sibling cancellation.
  Stop queued jobs before invoking user code. Running workers check the token at loop backedges,
  calls and bounded native chunk boundaries, and blocking calls register a wakeup. At scope exit,
  join all children and propagate through the existing fallible-call rules. Parent body errors
  outrank ordinary child errors, and a panic outranks ordinary failures. Choose the earliest
  logical spawn/iteration index among otherwise equal failures actually recorded, preserving
  locations for the others. Racing cancellations can change which failures reach that set.
  Preserve `ErrorKind`, task spawn span and worker failure span. Treat sibling cancellation
  as cleanup. No rollback of completed I/O.
- **Inferred.** Allow nested scopes. A worker waiting for a child must execute eligible descendant
  tasks itself while waiting, so occupied workers can make progress even when all enter nested
  scopes. Use work-first/inline execution when the ready queue is full and retain a checked
  call-depth bound when helping on the same OS stack. Enforce that handles can only wait down the
  lexical task tree, so peers cannot create cyclic waits. A serial scheduler for tests can use
  the same state transitions and run chosen interleavings. Test real parallel execution separately.
- **Inferred.** `parallel for` retains its iterable snapshot on the parent and copies bounded
  chunks into worker-owned batches. A worker can reuse its private captures within a batch.
  Each iteration binds its item by value. The parent joins all iterations before continuing.
  `continue` is local to an iteration.
  Provide ordered output through explicit result collection or a future parallel map/reduction;
  `parallel for` needs no shared reduction variable. Synchronize any common runtime writer at a
  complete print call. External file/process effects may interleave. For ordered output, return
  results and write them on the parent in input order.

### Child processes and pipes

**Inferred.** Give each live `proc` invocation an owner in its task scope. Replace the single
group slot with a supervisor-owned registry. Route process-wide signals through one coordinator,
using a signal fd or an async-signal-safe wakeup fd. Synchronize signal delivery with child registration. Keep the creating thread alive until the direct child finishes. A persistent spawning
supervisor can provide that lifetime for every launch.
Consider atomic pidfd acquisition with `clone3(CLONE_PIDFD)` in this process path. Continue
the current fork child discipline: prepare arguments before spawn, execute only raw syscalls
between fork and exec, and close unintended fds. Preserve any future access-policy installation
before threads start. [Process source](../../src/lib/spawn.zig) · [PLAN §7](../../PLAN.md)

**Inferred.** Initially let one `poll` wait on the task's nonblocking pipes, pidfd and cancellation
eventfd. Include the exec-report pipe during startup so cancellation can interrupt that phase.
Wake cancellation through the eventfd, signal TERM to the process group and KILL after
the configured grace period, finish bounded pipe cleanup and reap the direct child on every
path. Keep a single reaping owner and account for per-command stdout/stderr bounds across all
live tasks. For a scoped command, account for remaining members of its process group on both
normal and cancelled exit. `epoll` is the next option when a benchmark shows that many live
processes tying up workers or per-task wake fds is the dominant cost. io_uring is deferred
until a measured need.

**Documented.** A descendant can start a new session and leave its process group. Linux cgroup
v2's `cgroup.kill` can kill a contained subtree, subject to cgroup delegation and permissions.
**Inferred.** Define the portable default guarantee as joining tasks, reaping every direct child,
and terminating in-group descendants of scoped commands. Strict cleanup of commands that
detach requires containment from process birth, such as a delegated cgroup v2 subtree with `CLONE_INTO_CGROUP`, restricted migration and a
drain/reap policy. If strict descendant cleanup is a gate for all
commands, require that containment before starting such commands. Process groups cover only
their current members. A kernel-blocked child can delay joining until termination finishes. [setsid(2)](https://man7.org/linux/man-pages/man2/setsid.2.html) ·
[Kernel cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html#cgroup-kill)

### Checker and diagnostics

**Inferred.** Use value transfer as the checker invariant: every cross-thread argument, closure
capture and result is a supported value copied by the runtime, and every mutable place belongs
to one activation. Compute transferable types recursively (scalars, Str, lists, maps, structs,
enums and optionals over transferable values). Reject runtime handles, mutable references,
future capability types and by-reference receivers across tasks. A child only accesses its own
slots. A parallel iteration's external reads are entry snapshots. The checker rejects any assignment or mutating method targeting a captured place, including a deep field.
Concurrent use of OS resources still needs documented ordering. Keep process-global operations,
including `exit`, out of worker call graphs. Check named calls transitively and reject effects
that cannot be checked or synchronized.

| Invalid program | Diagnostic and fix (**inferred**) |
| --- | --- |
| `spawn index(path)` outside a scope | `spawn needs an enclosing scope. Wrap this in scope { spawn index(path) }? and mark the containing function fallible, or call index(path) directly.` |
| `parallel for x in xs { total += x }` | `A parallel iteration cannot change captured var total. Replace parallel for with for to update total in input order.` |
| `spawn state.bump()` where `bump` takes `var self` | `bump changes the caller's state. Pass state by value to a worker that returns the changed state, then assign it on the parent after await.` |
| `return job` or put a handle in a collection | `Task job belongs to this scope. Write let value = await job inside the scope and return or store value.` |
| Bare `spawn score(x)` with a result | `score returns Int. Write let job = spawn score(x) and let score_value = await job inside this scope.` |
| Unhandled scope failure | `This scope can fail. Append ? and mark the containing function with !, or handle the scope result with match.` |
| A worker calls `exit(1)` | `exit ends the whole program and is unavailable in a worker. Use fail("reason") in a fallible worker, or return a status and call exit in main after the scope joins.` |

**Inferred.** Gate on argument and result independence, deeply nested copy and OOM cleanup,
saturated nested scopes, queue backpressure, cancellation during each process startup and I/O
phase, and no live tasks or process groups after every exit path. Benchmark real small/large
rite values, program startup with zero spawns, and ordered output across mixed fast and slow
commands. Measure final executable size and peak RSS under concurrent commands and deep workers.
Revisit a selective immutable representation if snapshot cost dominates. Revisit work stealing
if chunked shared-queue throughput or tail latency limits measured applications.

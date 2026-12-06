# Closures for rite v0.1

## Question

**Verified.** The plan gives closure arguments to `map`, `filter`, `any`, `all`, `find`,
`count` and `sort_by_key`. It specifies value capture and prohibits escape. The current
spec allows a single-expression closure for `sort_by_key`. The checker already gives its
parameter a typed local slot and resolves outer identifiers to their existing slots.
The tree-walker assigns the parameter for each element and evaluates the body directly, so an
outer local currently reads through the enclosing frame. Mutating `sort_by_key` watches the
receiver and its path during key evaluation. [Plan §3 and §9](../../PLAN.md) · [Spec](../../SPEC.md) ·
[Checker](../../src/check_call.zig#L298) · [Identifier resolution](../../src/check_expr.zig#L111) ·
[Current sort](../../src/builtins.zig#L227)

**Inferred.** The design question is how to make snapshots explicit and retain the direct
evaluation path in the tree-walker and in the later typed register VM.

## Options

| Representation | Storage and tradeoff |
| --- | --- |
| Direct outer slots | **Verified.** The current interpreter has this path. **Inferred.** Direct loads can implement a snapshot where a slot remains stable for the whole operation and the referenced value stays alive. Reassignment, address exposure through a mutable argument and suspended or re-entrant evaluation must be covered by the proof. [Interpreter local reads](../../src/interp_expr.zig#L56) |
| Flat snapshot in the caller frame | **Inferred.** Copy each scalar and retain each captured box once per invocation. A body load indexes the capture directly. Capturing the same local twice uses one entry. The empty environment can consume zero slots. A heap-backed register frame can hold these slots as part of its existing allocation. |
| Flat heap environment | **Inferred.** A code pointer and a single allocation with the captured values suffice for immutable escaping closures. Repeated invocations share the cost of creating one environment. Reference counting for first-class functions also requires a rule about cycles and explicit ownership of children. |
| Linked lexical environments | **Inferred.** A child environment can share a parent with sibling closures. Access to a distant free variable follows links. Retaining a whole ancestor frame can extend the lifetimes of values the closure never reads. A compiler can link just the needed fields or flatten the environment. |
| Open and closed upvalues | **Documented.** Lua closures share an upvalue for a captured local. While open, it points into an active stack frame. Closing moves the value into the upvalue and redirects the pointer. This preserves variable identity after the frame exits. **Inferred.** The bookkeeping and per-variable indirection buy shared mutation and escaping bindings that v0.1 can omit. [Lua 5.4 source](https://www.lua.org/source/5.4/lfunc.c.html) |
| Escape analysis and direct calls | **Inferred.** Known synchronous built-ins establish the v0.1 lifetime bound during name and type checking. With first-class closures, escape analysis could recognize further cases, lift free values to explicit arguments and omit allocation or indirect dispatch when the target is known. |

### Other runtimes

| Runtime | Captures |
| --- | --- |
| Lua 5.4 | **Documented.** The parser/compiler describes each free variable as a capture of a local or of a parent's upvalue. The VM reuses open cells by stack position and closes them at scope exit. [Compiler](https://www.lua.org/source/5.4/lparser.c.html) · [Open and closed upvalues](https://www.lua.org/source/5.4/lfunc.c.html) · [Closure instruction](https://www.lua.org/source/5.4/lvm.c.html) |
| CPython | **Documented.** A function exposes a tuple of cells for free variables. `MAKE_CELL`, `LOAD_DEREF` and `STORE_DEREF` create, read and replace cell contents. `nonlocal` permits rebinding an enclosing name. [Function data model](https://docs.python.org/3/reference/datamodel.html#user-defined-functions) · [Opcodes](https://docs.python.org/3/library/dis.html#opcode-LOAD_DEREF) · [`nonlocal`](https://docs.python.org/3/reference/simple_stmts.html#the-nonlocal-statement) |
| V8 | **Documented.** Scope resolution chooses where bindings live. Vars needed through inner scopes and bindings observable through dynamic lookup can require a context slot. Contexts hold indexed slots and a link to an outer context. A function carries its lexical context. Ordinary local variables can live in frame slots or registers. [Scope allocation](https://github.com/v8/v8/blob/main/src/ast/scopes.cc) · [Context layout](https://github.com/v8/v8/blob/main/src/objects/contexts.h) · [Function layout](https://github.com/v8/v8/blob/main/src/objects/js-function.tq) |
| Go | **Documented.** The spec gives function literals shared lexical variables. The compiler can copy a capture internally if the local is small, never reassigned and its address is unexposed. Escape analysis tracks references that outlive the declaring frame. [Go spec](https://go.dev/ref/spec#Function_literals) · [Compiler escape analysis](https://go.dev/src/cmd/compile/internal/escape/escape.go) |
| Swift | **Documented.** Closure capture lists evaluate entries when the closure is created. Implicit shared mutable locals can use boxes. SIL supports a non-escaping `partial_apply [on_stack]` with borrowed captures and a heap-backed escaping context. [Swift Language Reference](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/expressions/#Capture-Lists) · [Swift SIL](https://github.com/swiftlang/swift/blob/main/docs/SIL/SIL.md) |
| OCaml | **Documented.** Closure conversion uses free variables stored in environments and can share a closure block for mutually recursive functions. Flambda can unbox captured aggregates, specialize known applications and replace provably non-escaping references with mutable locals. Ordinary bindings are immutable. Capturing a `ref` still captures access to the same mutable cell. [Closure conversion](https://ocaml.org/p/ocaml-compiler/5.5.0~beta1/doc/compiler-libs.optcomp/Flambda/index.html) · [Flambda](https://ocaml.org/manual/5.4/flambda.html) · [Core language](https://ocaml.org/manual/5.4/coreexamples.html) |

## Method

**Verified.** Run the benchmark from the repo root.

```sh
research/closures/run.sh > research/closures/results/bench.txt
```

**Verified.** The runner builds one C Release-style probe and a Go binary sequentially under a
1,500,000,000-byte address-space limit and disables core dumps. It checks the pinned Lua 5.4.9
tarball against the published SHA-256, building under the same cap when needed. Toolchains and
build products use `.zig-cache/research/`. Go's compiler exceeded the cap on two cold attempts
to build its runtime. The recorded build reused compatible standard-library artifacts from the
existing research build cache. The runner reports the build failure and runs other cases when no
compatible cache allows Go to finish. [Runner](run.sh) · [Lua release checksums](https://www.lua.org/ftp/)

**Verified.** Each process runs a map-style sum of `f(x)` and a filter-style sum of `x + 1` for
even `f(x)`, with `x = 0..n-1` and `f(x) = x + a + b + c + d`. The four captured scalars are
3, 5, 7 and 9. All runtimes verify the checksum. Each mode creates a closure per whole loop,
per 1,024 items, or per item. Constructing and disposing of the context is included. The map and
filter sums avoid output list allocation to isolate the loop. The per-item case stresses
construction. A v0.1 list built-in creates its closure once per invocation.

**Verified.** C calls through a function pointer across compiler barriers. Its direct-slot case
passes the active scalar slots as the context. Linked cases use two nodes. The open upvalue case
uses pre-reserved local slots, cells and a pointer array. The closed case allocates an array and
four cells, closes them immediately and frees them after use. The boxed case retains/releases
four existing boxes with plain volatile counts and reads through their pointers. Lua and Python
create the closure via a factory. Go uses a literal and a non-inlined consumer to preserve the
call while permitting the compiler's stack representation. The native probe compares layouts
under one calling convention. Lua's shared-cell lookup, GC and interpreter run in the Lua case.
[C](bench.c) · [Lua](bench.lua) · [Python](bench.py) · [Go](bench.go)

**Verified.** Each case runs on one logical CPU in a fresh process. Each series starts with a
discarded 100K-item run. Three samples per size rotate case order. C, Python and Go time the
bodies with monotonic wall clocks. Lua uses process CPU time from `os.clock()`. Output,
checksum checks and process startup are outside the timed region. GNU time records peak process
RSS for all six timings in a process. Go and Lua explicitly run GC between phases as shown in
their harnesses. [Raw samples](results/bench.txt)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores / 12
logical CPUs, 15,806 MiB RAM, btrfs, CPU 2 with the `powersave` governor. GCC 16.2.1,
Go 1.27.4, CPython 3.15.2 and Lua 5.4.9. C targets baseline x86-64 with `-O3` and uses
glibc. [Run metadata](results/bench.txt)

## Results

**Verified.** Median nanoseconds per item, map/filter. Each timed loop does the same arithmetic
and checks the same result. The 1K column groups up to 1,024 items per closure.

| Runtime or representation | 1M once | 1M per 1K | 1M per item | 10M once | 10M per 1K | 10M per item | 10M peak RSS KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct outer slots | 1.26/1.26 | 1.26/1.27 | 3.27/4.04 | 1.21/1.20 | 1.20/1.21 | 3.10/3.87 | 2,004 |
| Flat stack | 1.26/1.25 | 1.27/1.27 | 3.27/3.98 | 1.20/1.20 | 1.21/1.21 | 3.11/3.82 | 1,760 |
| Linked stack | 1.01/1.01 | 1.02/1.02 | 3.59/4.72 | 0.96/1.01 | 0.97/0.97 | 3.90/4.16 | 1,824 |
| Open upvalues | 1.26/1.26 | 1.27/1.27 | 4.52/5.07 | 1.21/1.20 | 1.23/1.21 | 4.29/4.97 | 1,772 |
| Flat stack, four retained boxes | 1.26/1.21 | 1.21/1.24 | 3.62/4.28 | 1.20/1.20 | 1.21/1.21 | 3.63/3.86 | 1,824 |
| Flat heap | 1.21/1.20 | 1.22/1.27 | 7.22/8.11 | 1.21/1.20 | 1.21/1.21 | 7.07/7.66 | 1,708 |
| Linked heap | 1.01/1.01 | 1.02/1.03 | 12.26/12.61 | 0.96/0.97 | 0.98/0.98 | 11.52/12.04 | 1,824 |
| Closed upvalues | 1.26/1.26 | 1.30/1.30 | 30.54/31.36 | 1.24/1.23 | 1.25/1.23 | 30.33/30.75 | 1,708 |
| Go literal | 1.11/1.20 | 1.21/1.22 | 2.97/2.75 | 1.04/1.20 | 1.23/1.26 | 2.73/2.62 | 2,536 |
| Lua closure | 22.75/25.64 | 24.13/27.26 | 219.23/223.82 | 23.09/25.62 | 22.87/26.03 | 217.35/227.87 | 2,828 |
| Python lambda | 72.96/84.37 | 72.26/80.25 | 318.41/341.32 | 72.75/80.87 | 72.75/82.08 | 316.56/341.10 | 10,164 |

**Verified.** The flat scalar environment was 32 bytes plus a 16-byte code/context pair.
Two linked nodes used 48 bytes and four closed cells plus their pointer array used 96 bytes,
before allocation overhead. The open case used 128 bytes of scratch including the local values.
The C probe had 4,616 bytes in its ELF `text` size column. Go reported that the literal and
its passed function value did not escape. Go measured zero heap allocations in 35 of 36
timed phases and one in the remaining phase. [Raw samples](results/bench.txt)

**Inferred.** These native loops are a lower bound on callback overhead in rite. At one
closure per loop the samples mainly measure hot loads, arithmetic, branches and indirect calls.
The two linked nodes stayed hot and performed best in that case. This setup gives no reason to
introduce parent links to handle snapshots. The repeated-creation cases favor flat stack
storage over heap allocation. Process RSS differences within the C cases mostly describe the
harness and allocator, since the test holds one environment at a time. Tree-walker dispatch,
typed VM invocation, large capture counts, nested closures, shared heap graphs and materialized
list outputs were outside the measurements. The ELF size is the whole C probe's text column.
Growth of the stripped no-libc rite binary remains unmeasured.

## Decision

**Inferred.** Use a compiler-known, non-escaping closure with a flat, read-only value snapshot.
Allow a `var` to be captured with the value it holds when the closure argument is evaluated.
Treat the capture as read-only, including mutation through fields, indexing, mutating methods
and a `var` argument. Provide a diagnostic on the attempted write and suggest returning a value
or using an explicit loop for an outer accumulator. A named function called from the body may
mutate its own local copy and return it under the ordinary rules. Calls, errors and effects in
callback bodies should remain subject to their existing checks.

**Inferred.** For each built-in slot that accepts a literal, type its parameter from the
receiver and the body from the built-in result rule. Collect free locals during existing
identifier resolution by comparing the binding's scope with the closure boundary. Deduplicate by
resolved slot and record type plus source slot in deterministic first-use order. Leave globals
and statically resolved functions on their existing paths. Nested closures get their own
capture lists. If an inner closure needs an enclosing free local, the enclosing closure captures
the binding so the inner literal can snapshot it at its own creation point. Reject closure
values in ordinary arguments, return positions and stored fields. Enforce the syntactic lifetime
bound in the checker, which gives permission to allocate no closure object.

**Inferred.** In the tree-walker, reserve flat slots in the caller frame and retain the boxed
captures once at activation. Bind the item in a per-invocation parameter slot and reuse the same
snapshot on every call. Clear the parameter and captures on normal exit, short-circuit, error and
panic. Preserve receiver evaluation order and evaluate each effectful receiver index once.
Capture before a mutating built-in publishes a write. If `sort_by_key` captures the receiver, its
held snapshot participates in COW and still observes the old value. Keep its current protection
against the receiver path changing while keys are evaluated until the checker can prove
exclusivity. In the register VM, pass the same capture and parameter ranges directly to the
checked body. Borrow stable slots or lift scalar values into registers when the equivalence can
be proved.

**Inferred.** A v0.1 callback cannot be the value sent to another task. A worker can create
callbacks inside its own frame after the planned task boundary deep-copies the data arguments.
For a future explicit task-closure construct, copy the flat environment's reachable value graph
into worker-owned storage before enqueueing, copy the result back and keep program metadata
lifetime-pinned. That keeps ordinary RC thread-local. Mutable shared upvalues would require a
separate synchronization and ownership model. See the [thread ownership report](../threads/README.md).

**Inferred.** Revisit heap closure layouts if user functions can return or store closures.
Validate the v0.1 choice by measuring both engines with zero, one and several boxed captures,
an early-exit built-in, a large `filter` result and a receiver-changing callback attempt.
Add semantics checks for nested captures, source-slot reassignment through any supported
effectful path, and cleanup after early exit or panic.

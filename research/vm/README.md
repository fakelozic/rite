# Typed register VM for rite

## Question

**Verified.** Sections 1–3 of the [architecture plan](../../reviews/neon-architecture-plan.md#1-value-representation--static-memory-model) propose a 32-bit typed register VM, 8-byte values and inline strings, an allocation-free call path, plain reference counts with static elision, and a later native tier. Which choices hold up on the 10M-iteration `s += i % 7` benchmark and workloads with calls, fields and strings?

## Options

- **Documented.** Zig's [labeled-switch proposal](https://github.com/ziglang/zig/issues/8220) and [0.14 release notes](https://ziglang.org/download/0.14.0/release-notes.html#Labeled-Switch) describe lowering runtime `continue :label` operands to replicated indirect branches when the backend supports it. Lua 5.4 uses 32-bit ABC-family instructions and has computed-goto dispatch for the supported compiler configuration. [Lua opcodes](https://www.lua.org/source/5.4/lopcodes.h.html) · [Lua evaluation loop](https://www.lua.org/source/5.4/lvm.c.html) · [Lua jump table](https://www.lua.org/source/5.4/ljumptab.h.html)
- **Documented.** LuaJIT's x64 interpreter uses replicated dispatch. CPython 3.14 offers an optional C tail-call interpreter. Wasm3 chains specialized handlers through its `nextOp` dispatch. These examples motivate testing the generated code for rite's specific opcode mix and ABI. [LuaJIT x64 dispatch](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/vm_x64.dasc) · [CPython ceval](https://github.com/python/cpython/blob/v3.14.0/Python/ceval.c) · [CPython 3.14 release notes](https://docs.python.org/3.14/whatsnew/3.14.html#a-new-type-of-interpreter) · [Wasm3 handlers](https://github.com/wasm3/wasm3/blob/v0.5.0/source/m3_exec.h)
- **Verified.** The tree-walker uses 24-byte `Value` and `Key` slots, a 16-byte heap string header, a struct box plus a separate field allocation, and heap slots for every user call. Its string concatenation already reuses unique buffers with capacity. The prototypes compare 8-, 16- and 24-byte registers, a 7-byte inline string, and a 32-byte inline-field record. [Values](../../src/value.zig) · [Ownership and layouts](../../src/rc.zig) · [Call frames](../../src/interp.zig)
- **Documented.** Perceus inserts precise retains and drops and enables reuse of unique cells. **Inferred.** For rite, start with local borrowing and moves, with task ownership and non-escaping callback frames matching the existing concurrency and closure studies. [Perceus paper](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/) · [Threads](../threads/README.md) · [Closures](../closures/README.md) · [Memory profiles](../memory/README.md)

## Method

**Verified.** Run `research/vm/run.sh` from the repository. It runs the timing matrix and RC census sequentially, with a shared research lock, one pinned logical CPU, `prlimit --as=1500000000`, and core dumps disabled. `dispatch` and `rc` select individual stages. `BENCH_CPU` changes affinity. The runner snapshots the worktree into `.zig-cache/research/vm/` before building. `VM_SOURCE=cached` reuses that snapshot and `VM_SOURCE=<git-ref>` archives a chosen revision. Generated sources, ELF files, LLVM assembly, copied interpreter and case fixtures live in that cache directory, including temporary files created during the runs. For Lua the runner builds the SHA-256-verified official Lua 5.4.9 release with GCC and uses the installed LuaJIT with its JIT both on and off. [Runner](run.sh) · [Lua releases](https://www.lua.org/ftp/)

**Verified.** Seven interleaved samples per variant follow one discarded pass. Each sample spawns a fresh process, checks a separately computed checksum and records monotonic wall time with startup and teardown and GNU time maximum RSS. The native references also report time for the loop body. Both Zig VM binaries are no-libc Linux x86-64 ReleaseFast builds with LLVM and native CPU features. Lua uses its standard string and table APIs and normal GC behavior. Its strings can be interned. Comparisons match outputs and inputs, while each runtime uses its own optimizations and allocation behavior. [Runner and checksums](bench.py) · [Lua kernels](kernels.lua.in) · [Assembly and ELF evidence](results/assembly.txt)

| Probe | Timed work (verified) |
| --- | --- |
| Dispatch | One shared 32-bit logical program per kernel for the plain loop, labeled switch and C-ABI tail handlers. 10M modulo/add iterations, 5M one-argument bytecode calls that compute the remainder, 10M reads/updates to a single known-unique field, and 2M byte appends with consumption and reset at eight bytes. Both integer operands and tags where applicable are loaded from the slots. |
| Handler count | A 22-opcode VM and a 64-opcode build with 42 distinct extra scaled-add handlers. The original bytecode is identical across these builds. A separate 64-opcode stress kernel executes all extra handlers with the same instruction order across dispatch styles. |
| Formats and fusion | Fixed ABC/ABx, 64-bit with 16-bit operand fields, and 1–4 packed bytes selected by opcode. Compare a hot 4-instruction modulo loop with a 12,289-instruction stream. The stream uses a 16-bit absolute jump in the prototype. Separately try compare-and-backedge, add-immediate, and range-step fusions. |
| Frames | An 8,192-slot contiguous allocation, one active callee, and a caller argument slot that overlaps the callee window. The return stores into the same slot. |
| Layouts | `build` keeps 400k results of length 4–11 after appending bytes. `split` materializes 800k tokens, with lengths 1, 3, 7 and 10 and equal frequencies. `keys` inserts and then reconstructs 200k distinct six-byte keys for reverse-order lookup. `records` keeps 400k `{Int, Int, Str}` objects with a shared literal. The two Zig map variants use the same ordered-map implementation and hash function. |
| RC probe | A hot 4,096-box array with 50M borrowed reads versus retain/read/drop pairs. Volatile count accesses keep the compiler from deleting paired updates. A second probe creates and final-releases 2M heap strings. |
| Errors | Fallible native helper and VM check on 10M iterations. A flag in VM state is compared with a System V two-word tagged return whose tag is saved separately from the payload slot. Both variants select zero on failure. The workload tries success-only and one actual failure. |
| Native reference | LLVM-compiled remainder loop with a runtime trip count, plus a checked scalar variant with an optimizer barrier on the loop index. Both compute the exact modulo kernel. |

**Verified.** The instrumented interpreter counts every `retain` and `drop` invocation, actual non-immortal increments and decrements, and decrements to zero. The Python patch counts the following static opportunities while leaving the original ownership and cleanup behavior in place. It runs the copied cases with their fixture setup, arguments, leak check and expected exit, then compares any reference output and `expect-err` text. Expected checker rejects contribute zero. [Instrumentation and rules](count_rc.py) · [Per-case counts](results/rc.tsv)

| Candidate | Proof used to mark a retain/drop pair (inferred) |
| --- | --- |
| Read | Borrow a direct local or constant for a read-only consumer. When another expression runs before consumption, require the relevant expression(s) to be call-free. Field and index results still get their own retain when owned. |
| Argument | Borrow a direct local or constant into an ordinary function's read-only parameter when later argument expressions cannot mutate it. This leaves the caller's owner live. Escaping copies inside the callee keep their separate ownership operations. Methods with a receiver are excluded. |
| Return move | Transfer a direct owned local returned at function exit. Parameters and `self` are excluded so a borrowed argument cannot also be credited as an owned return move. |
| Loop snapshot | Borrow a direct constant, or a local slot across a syntactically read-only body. Mutable or unproven sources keep the snapshot retain. Individual item loans stay outside this count. |

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores and 12 logical CPUs, 16,185,508 KiB RAM, btrfs. CPU 2 was pinned, with SMT sibling CPU 3 and the `powersave` governor. Zig 0.17.1, GCC 16.2.1, PUC Lua 5.4.9, LuaJIT 2.1.1767980792. [Machine and source fingerprints](results/metadata-all.txt)

## Results

### Dispatch and comparisons

**Verified.** Median fresh-process wall time in milliseconds. The four dispatch rows use the same bytecode across Zig styles, including runtime positive-divisor modulo for `int`. The LuaJIT column has tracing enabled. [All 770 samples, RSS and checksums](results/trials.tsv)

| Kernel | Plain | Labeled | Tail | Lua 5.4 | LuaJIT | LuaJIT off |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Modulo, 10M | 42.41 | 31.17 | 50.55 | 69.43 | 20.83 | 39.57 |
| Call, 5M | 26.69 | 23.29 | 32.65 | 84.40 | 10.29 | 40.69 |
| Field update, 10M | 48.95 | 40.89 | 57.36 | 101.78 | 5.57 | 44.25 |
| Byte append, 2M | 20.19 | 19.60 | 21.14 | 119.03 | 27.12 | 84.64 |

**Verified.** The 64-opcode build kept the labeled-switch advantage on the modulo (31.34 vs 49.28 ms for tail calls), call (24.29 vs 33.38 ms) and field (41.91 vs 58.04 ms) kernels. The all-extra-handler stream took 40.88/41.09/41.03 ms for plain/labeled/tail. Append was close across dispatch styles in either build. The larger handler set exercises a synthetic mix. [Raw timing](results/trials.tsv)

**Verified.** The fixed/raw plain switch emits one indirect branch site, with 1,442 bytes of symbol text. The labeled switch emits 28 sites using a shared jump table, with 2,029 bytes of symbol text. The 64-opcode build has one and 70 sites respectively, with 3,189 and 5,149 bytes. Tail handlers end in indirect `jmp` instructions. Some, including unchecked `add`, save and restore C-ABI registers on the hot path. The checked-add handler has an `add` and a `jo` to its overflow path. The runtime modulo contains `div`/`idiv` paths and the constant variant uses a multiply-high sequence. The tagged error helper returns in `rax` and `rdx`. [Disassembly and symbol sizes](results/assembly.txt)

### Format, fusion and arithmetic

**Verified.** Labeled dispatch, median ms, with constant-divisor modulo. The small format kernel fits in a few instructions. The large format stream executes 24.58M instructions and contains 49,156 bytes fixed, 98,312 wide and 48,962 variable. Bytecode is dispatch data. The CPU has a 48 KiB L1 data cache and a separate 32 KiB instruction cache. [Encoding and stream](dispatch.zig.in) · [Trials](results/trials.tsv)

| Kernel | Fixed 32 | Wide 64 | Variable |
| --- | ---: | ---: | ---: |
| Modulo, 10M | 32.70 | 29.56 | 25.68 |
| Large stream | 41.37 | 43.43 | 42.36 |

**Verified.** Fusing the range step reduces the modulo loop from six to three executed instructions per iteration. Compare-and-backedge reduces it to four. In this test the immediate form replaces a loop-invariant register containing one within an existing instruction. Removing the register read had little impact on the median. The `sum += i` kernel has no modulo and hits the plan's absolute VM range at about 29 ms, while Lua 5.4's numeric loop takes 32.31 ms. [Trials](results/trials.tsv)

| Kernel | Unfused | Compare + branch | Add-immediate + fused compare | Range step |
| --- | ---: | ---: | ---: | ---: |
| Modulo, 10M | 47.43 | 35.47 | 34.93 | 32.73 |
| Sum, 10M | 36.16 | 28.90 | 28.06 | 28.62 |

**Verified.** On the modulo kernel, changing the accumulator add alone to checked moved the immediate/fused-compare median from 34.93 to 35.68 ms, with overlapping observed ranges. Checking both the accumulator and range step took 33.26 ms versus 32.47 ms unchecked in the constant-divisor pair. Checked with the runtime divisor was 32.75 ms versus 31.17 ms unchecked. These medians show little overhead here and do not isolate a universal per-`jo` cost. The native compiler references took 7.46 and 7.53 ms wall (6.64 and 6.84 ms in the timed body). [Overflow opcodes and native code](results/assembly.txt) · [Trials](results/trials.tsv)

### Registers, strings and structs

**Verified.** Labeled/fixed register medians in ms. Tagging combines larger stride with runtime tag checks, so these are whole representation comparisons. The benchmarks touch few active slots. Median RSS is 544 KiB across these variants, even though storage costs 8/16/24 bytes per slot. [Slot layouts](dispatch.zig.in) · [Trials](results/trials.tsv)

| Kernel | Untagged 8 B | Tagged 16 B | Tagged 24 B |
| --- | ---: | ---: | ---: |
| Modulo, 10M | 33.80 | 40.84 | 45.14 |
| Call, 5M | 24.90 | 33.94 | 36.39 |
| Field update, 10M | 41.60 | 61.84 | 67.19 |
| Byte append, 2M | 19.70 | 19.89 | 20.73 |

**Verified.** Median ms / peak MiB. The current layout uses rite's `Value`, `Key`, string allocator and append operation. The proposed string layout keeps up to seven bytes inline and places larger strings after a header. The hash cache field is reserved, with both map variants hashing the same bytes on lookup. The 3-field record requests 104 bytes across two allocations in today's layout and 32 bytes in one allocation in the packed layout, excluding the shared literal. [Layout probes](layouts.zig.in) · [Trials](results/trials.tsv)

| Retained workload | Today's layout | Inline / packed | Lua 5.4 | LuaJIT |
| --- | ---: | ---: | ---: | ---: |
| Build 400k strings | 25.01 / 34.2 | 28.40 / 15.8 | 185.21 / 10.6 | 44.85 / 6.8 |
| Split 800k tokens | 27.46 / 43.3 | 11.94 / 12.8 | 86.69 / 18.5 | 16.86 / 11.0 |
| Insert and find 200k keys | 28.68 / 20.5 | 9.94 / 8.4 | 63.57 / 19.7 | 46.37 / 18.3 |
| Make and read 400k records | 34.51 / 64.7 | 10.32 / 15.8 | 78.97 / 77.6 | 50.62 / 73.9 |

**Inferred.** Inline strings pay off most clearly when slots and short, independently owned strings survive the operation. Incremental append needs a separate fast path. Here the inline representation repeatedly rebuilds the word before promotion, while the existing string already appends into a unique reserved buffer. Both Lua implementations use less memory for build than the inline prototype, and LuaJIT does so for split. The repeated inputs allow reuse of interned strings. [Lua string table](https://www.lua.org/source/5.4/lstring.c.html) · [LuaJIT string table](https://github.com/LuaJIT/LuaJIT/blob/v2.1/src/lj_str.c)

### Ownership and errors

**Verified.** The snapshot contains 63 cases, including three recursion cleanup cases being added in the worktree. Of these, 51 ran with counters and 12 were expected checker rejections. The timed prototype and RC census are separate runs. The counter census measured 71,512 retain calls and 118,135 drop calls, including scalar/immortal paths. Actual updates were 13,531 increments and 18,712 decrements. Of the decrements, 5,181 reached zero. The three recursion cases contribute about 81% of actual updates. [Per-case counts](results/rc.tsv)

**Inferred.** The static site rules mark 6,459 pairs (2,438 reads, 4,014 borrowed arguments, 5 return moves and 2 snapshots). That is 47.7% of increments or 40.1% of count updates with the paired decrements. Excluding the three recursion cleanup cases gives 462 pairs, or 14.8% of updates. The 26 successful cases alone give 451 pairs, also 14.8%. On the full sample, eliminating every paired increment/decrement would remove at most 83.9% of updates if object creation and final release stay the same. The corresponding ceiling without the three recursion cases is 49.2%. These estimates budget two updates per marked pair. They leave allocations, final drops and changes to COW behavior out of the savings. [Per-case counts](results/rc.tsv)

**Verified.** The 50M-pair probe took 31.99 ms, against 6.41 ms for the corresponding borrowed scan. The difference is about 0.26 ns per non-final update in the cache-hot probe. Allocation, copying 19 bytes and a final `Str` release took 32.15 ms for 2M cycles, about 16.1 ns per cycle. The latter includes allocator work and is not the isolated cost of a decrement. The earlier thread study also measured plain RC updates in isolation. [Trials](results/trials.tsv) · [Thread RC measurements](../threads/README.md#results)

**Verified.** The successful C-ABI tagged result took 32.24 ms, the VM error flag took 34.56 ms, and skipping the flag-test instruction while still setting the flag took 31.89 ms. With one handled failure they took 32.12 and 34.65 ms, respectively. Lua 5.4 took 229.19/255.05 ms for no failures/one failure and LuaJIT took 5.80/5.73 ms for the equivalent two-return Lua code. The VM timing covers call, check and local recovery. It excludes allocating a diagnostic or unwinding multiple frames. [Trials](results/trials.tsv) · [System V return assembly](results/assembly.txt)

### Plan estimates

| Claim | Assessment |
| --- | --- |
| 25–40 ms for the 10M loop and roughly 2× Lua 5.4 | **Verified for the probe.** 32.75 ms checked versus 69.43 ms Lua 5.4, 2.12×. The supplied 290 ms tree-walker baseline implies 8.8×. A production VM's frontend, safety and memory overhead remain unmeasured. |
| Tail calls win 15–30% as the switch grows | **Verified reversal on these probes.** The labeled switch led on the 22- and 64-opcode call, modulo and field loops. The mixed extra-handler stream tied within run noise. A production opcode mix or a different ABI could move this comparison. |
| 32-bit fixed for density | **Verified tradeoff.** The large-stream median favors fixed by about 2–5%. Variable and wide were faster on the tiny format case. |
| 70–85% RC elision | **Inferred from the corpus.** The conservative rules yield 40% of updates with the recursion stress cases and 15% without them. The corpus does not establish the plan's range. |
| Flag gives a zero-cost happy path | **Verified tradeoff.** The flag version ran slower than the two-word tag and the same flag call without a test dispatch. |
| 4–6 ms for a custom JIT | **Inferred.** The checked scalar native body was 6.84 ms, and the optimized native body was 6.64 ms. Both exceed 6 ms here. The plan's short add/range instruction sequence describes `sum += i`. The baseline includes modulo. A custom JIT, its code size, and its compile and warm-up times remain unmeasured. |

## Decision

1. **Inferred.** Start with LLVM labeled-switch dispatch and fixed 32-bit ABC/ABx. Reserve an extended form for oversized operands, and keep source metadata cold. Revisit dispatch and encoding with compiled application bytecode.
2. **Inferred.** Use checker-typed `u64` registers and overlapping windows in one growable contiguous value stack. Add capacity checks and explicit frame/liveness data for cleanup at return and error edges.
3. **Inferred.** Use single-allocation structs with descriptor-driven field access and destruction, plus an 8-byte string for homogeneous storage. Keep unique heap append and measure SSO promotion and growth on varied production strings.
4. **Inferred.** Keep checked arithmetic and start with compare/branch and range-step fusion. Encode an immediate add where it avoids a load or lowers instruction count. Prove bounds before removing checks.
5. **Inferred.** Implement borrow and move only where the caller or an enclosing object remains live, including all rollback and unwind edges. Retain COW checks for potentially aliased values. Use the census as a baseline for an actual HIR liveness pass.
6. **Inferred.** Use separate success and error words at call boundaries, with a fused check where applicable. Defer diagnostic construction until failure needs it. Compare the actual bytecode call/unwind paths before choosing final frame storage.
7. **Inferred.** Gate a custom JIT on the exact modulo workload. Strength reduction and register placement are worth testing before using 4–6 ms in the plan.

**Verified limitations.** This work did not implement a frontend, production VM, or JIT. It did not measure recursive VM frame growth, full cleanup and error unwinding, mixed-type containers, hash caching, error allocation, a production range overflow at `Int.max`, wide-prefix costs, JSON or log-processing end to end, instruction/cache event counters, full CLI RSS or the stripped binary-size delta. The local probes also cannot establish corpus-wide short-string frequency. [Related memory results](../memory/README.md)

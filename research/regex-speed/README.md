# Faster regex search for rite

## Question

**inferred** Beat Python `re` on the eight shared ASCII workload cases below while keeping rite's leftmost-first UTF-8 byte spans, capture behavior, linear work bound and static no-libc build. The corpus defines a performance gate. Individual inputs can favor different engines, so the gate cannot establish a speed ordering for all regexes and haystacks.

**verified** The current compiler emits scalar predicates and ordered splits for the Pike VM. The fast paths recognize an exact literal, a literal chain at the start, and a leading text or line anchor. A folded ASCII letter becomes a class, which interrupts the literal chain. The measured source also budgets single calls and caps the work of a walk. The interpreter shares VM scratch across cached programs. [Compiler](../../src/regex/compile.zig) · [Literal analysis](../../src/regex/literal.zig) · [VM](../../src/regex/pike.zig) · [Work budget](../../src/regex/regex.zig) · [Interpreter cache](../../src/lib/regex_cache.zig) · [Public semantics](../../docs/regex.md) · [Source snapshot hashes](results/rite-source-sha256.txt)

## Options

### Literal extraction and verification

| Engine | Extraction and confirmation |
| --- | --- |
| Rust `regex-syntax` and `regex-automata` | **verified** The HIR extractor builds bounded, preference-ordered sets of prefixes or suffixes. Concatenation extends exact candidates by cross product, alternation unions them, small classes and repetitions can expand, and trimming makes candidates inexact. Assertions may be ignored for extraction, so even an exact string may need confirmation. The meta engine separately considers a common suffix or the prefix of a later child in a top-level concatenation. For an inner hit, it runs the reversed left expression anchored at the hit start, then the whole pattern anchored forward from the recovered start. For a suffix hit, it runs the reversed pattern anchored at the hit end and confirms forward as needed to recover the preferred end. Recent code guards early returns with a proof that a later literal cannot reveal an earlier start and guards overlapping confirmation work with scan bounds and retry. [HIR literals](https://docs.rs/regex-syntax/latest/regex_syntax/hir/literal/index.html) · [Extractor source](https://docs.rs/regex-syntax/latest/src/regex_syntax/hir/literal.rs.html) · [Inner source](https://docs.rs/crate/regex-automata/0.4.19/source/src/meta/reverse_inner.rs) · [Suffix source](https://docs.rs/crate/regex-automata/0.4.19/source/src/meta/reverse_suffix.rs) · [Strategy](https://docs.rs/crate/regex-automata/0.4.19/source/src/meta/strategy.rs) |
| RE2 | **verified** `RequiredPrefixForAccel` looks at the leading literal or literal string, through initial captures and concatenation. It can return an ASCII-folded prefix. The compiler configures this for the forward program. The unanchored DFA can skip toward prefix candidates in its start state. `Prog` uses a one-byte search, a folded shift DFA, or front/back byte probes that can use AVX2. `RequiredPrefix` separately removes an initial anchored literal and compiles the rest. In this dispatch the reverse program recovers a start from a forward match end. There is no corresponding general required-inner/suffix extractor in the examined path. [Prefix extraction](https://github.com/google/re2/blob/2025-11-05/re2/regexp.cc) · [Prefix scan](https://github.com/google/re2/blob/2025-11-05/re2/prog.cc) · [Compilation](https://github.com/google/re2/blob/2025-11-05/re2/compile.cc) · [Dispatch](https://github.com/google/re2/blob/2025-11-05/re2/re2.cc) |
| Hyperscan | **verified** Hyperscan analyzes its NFA graph for useful literal regions and uses literal cut sets that cover the relevant paths. Its Rose graph connects anchored or floating literal events to prefix, infix and suffix automata and to reports. A hit can check preceding input/state and trigger dependent automata. This is a stateful decomposition designed to scan many patterns together. **documented** Hyperscan ordinarily reports match ends, with an optional leftmost start-of-match mode. Those reports have different semantics from rite's ordered match and capture iterator. [NSDI paper, §3–4](https://www.usenix.org/system/files/nsdi19-wang-xiang.pdf) · [Literal graph analysis](https://github.com/intel/hyperscan/blob/v5.4.2/src/nfagraph/ng_literal_analysis.cpp) · [Rose conversion](https://github.com/intel/hyperscan/blob/v5.4.2/src/rose/rose_build_convert.cpp) · [Start-of-match API](https://intel.github.io/hyperscan/dev-reference/compilation.html#start-of-match) |

**inferred** Start with a bounded AST summary for one mandatory literal or a complete set of up to four candidate strings, at most 32 bytes each and 256 bytes of metadata per program. Track nullability, exact UTF-8 byte width when provable, and whether any path consumes LF. Captures and assertions contribute zero width, while their actual behavior remains in the verifier. Concatenation can choose a mandatory child and record its cumulative fixed byte offset if known. An alternative needs a witness on every branch. A repeat with minimum zero gives no mandatory witness from its operand. A repeat with positive minimum can reuse a proven witness. Stop expansion at caps and drop the optimization if a branch is uncovered or a nullable pattern can bypass the witness. A low-frequency byte pair inside a long exact literal can filter starts, followed by a linear verifier. [Current AST](../../src/regex/syntax.zig) · [Rust literal sequence operations](https://docs.rs/regex-syntax/latest/regex_syntax/hir/literal/struct.Seq.html)

**inferred** Implement three confirmation levels in this order.

1. **Absence check.** A required inner or suffix literal missing from the remaining input proves no match. On a hit, resume from the original search cursor through the ordinary matcher. For the first version do one negative probe per operation, or cache the next verified occurrence across the walk. Never discard a start based on the position of the hit. This handles the original missing-suffix case immediately.
2. **Fixed offset.** A hit at byte `p` maps to start `p - offset`. Verify with the original input and an anchored scan. Candidate order is start order when all witnesses share the offset. With different offsets, merge starts in order or decline. Test `(?m)^` against the actual preceding byte and use a bounded verifier for fixed-width runs. Check full UTF-8 byte sequences and valid boundaries. This covers the date class, the anchored log pattern and small prefix sets.
3. **Line-local or reverse scan.** A proven LF-free expression permits a search across its whole candidate line while keeping original context. Search the line once and reuse results or advance across it when no match remains. General variable-width prefixes require an anchored reverse prefix matcher and forward confirmation. An earlier required-literal occurrence can belong to a later-starting match. For `(?:a.*b|c)d` on `a cdbd`, the first `d` confirms `cd`, but the second confirms the winning match from byte 0. A greedy suffix can also select a later end for the same start. Prove candidate order with disjoint windows or an explicit ordering argument. Fall back from the original cursor if a window overlaps previous work or proof is unavailable.

**documented** `memchr2` and `memchr3` find any of two or three bytes. Comparing shifted SIMD loads can narrow candidates further before checking full strings. Teddy uses vector shuffle lookups to build masks from short fingerprints, followed by full literal confirmation. Aho–Corasick shares prefix states and uses failure transitions for many strings. Its conventional first-reported hit is ordered by where it ends, while its leftmost-first mode is built to preserve pattern order at equal starts. [memchr API](https://docs.rs/memchr/latest/memchr/) · [Teddy design](https://github.com/BurntSushi/aho-corasick/blob/master/src/packed/teddy/README.md) · [Aho–Corasick match kinds](https://docs.rs/aho-corasick/latest/aho_corasick/enum.MatchKind.html)

**inferred** Use one-byte scanning, two-/three-byte SIMD mask union and two-offset probes for the first four alternatives. Verify full alternatives in source order at each candidate start, including overlaps such as `a|ab`. Use SSE2 or a scalar path for generic x86-64 and use AVX2 only when the target or a runtime feature check guarantees it. Fold only ASCII letters with their exact case pair. Use a bounded short-needle comparison or a linear substring method such as Two-Way for long needles. Revisit Teddy if medium-size sets with selective fingerprints dominate a measured workload. Revisit Aho–Corasick if large sets dominate and a bounded trie still pays for itself. [Prototype scanner](prototype.c) · [memchr substring implementations](https://github.com/BurntSushi/memchr#algorithms-used)

### Lazy DFA and span recovery

| Engine | State, memory and fallback |
| --- | --- |
| RE2 | **verified** A cached state contains an ordered instruction list and flags for needed empty-width conditions and acceptance. First-match priority matters in the list. Other match kinds can canonically sort subsets or preserve priority partitions. A row has one transition per byte class and an end-of-text column. The memory account includes transitions, IDs and hash overhead. The configured default budget is 8 MiB per RE2 object across programs/caches. When a cache fills, RE2 can clear it and restore the active and start states. After a reset, it can bail when fewer than about ten bytes per cached state were traversed before another reset. RE2 falls back to its capture-capable engines. For unanchored spans it runs forward to the chosen end and backward anchored for the longest reverse match. Capture extraction can then use anchored full matching in the exact range with the original text as context. [State and reset](https://github.com/google/re2/blob/2025-11-05/re2/dfa.cc) · [Options](https://github.com/google/re2/blob/2025-11-05/re2/re2.h) · [Dispatch and captures](https://github.com/google/re2/blob/2025-11-05/re2/re2.cc) |
| Rust `regex-automata` | **verified** The hybrid DFA interns encoded subsets of Thompson NFA instruction IDs with match and look flags. It stores dense byte-class transition rows and tags lazy state IDs for unknown, start, match, dead and quit cases. End-of-input is a separate symbol for delayed matches. On reset it clears table/index state and can retain the current subset under a new ID. The default budget is 2 MiB per DFA cache. The meta wrapper checks efficiency after three clears and asks for at least ten bytes per state. Construction or search can decline, including on configured quit bytes, and meta can retry through a full-span or capture-capable strategy. Forward and reverse DFAs find the full span, with one-pass, bounded backtracking or Pike used for subgroup slots as appropriate. [Hybrid config](https://docs.rs/regex-automata/latest/regex_automata/hybrid/dfa/struct.Config.html) · [State encoding](https://docs.rs/crate/regex-automata/0.4.19/source/src/util/determinize/state.rs) · [Meta wrapper](https://docs.rs/crate/regex-automata/0.4.19/source/src/meta/wrappers.rs) · [Span wrapper](https://docs.rs/regex-automata/latest/regex_automata/hybrid/regex/struct.Regex.html) · [Capture dispatch](https://docs.rs/crate/regex-automata/0.4.19/source/src/meta/strategy.rs) |

**inferred** Use a small ASCII DFA after the literal work.

1. Reuse `Program.insts`. For the first release, build ASCII equivalence classes by partitioning on each active byte predicate, LF context and a high-byte quit class. Use a dense row of `u16` IDs per state. Keep compile-time flags for supported assertions. Start with no assertions and `^/\A` and `(?m)^`, then add end/word context only with explicit boundary tests. On reaching a non-ASCII byte before the result is settled, fall back from the original cursor on the full `Str`. This supports dot and negated scalar classes while consuming ASCII and avoids a full-haystack ASCII prepass per match. A later byte-NFA lowering could cover UTF-8 directly.
2. Intern the **ordered** epsilon-closed frontier and any unresolved assertion context as the key. It also needs a current-accept flag and a flag that a provisional winner has already excluded new starts. `save` acts as epsilon. First arrival at a PC wins deduplication. Inject new starts after existing threads while no accept has been found. At an accept, save its end, discard lower-priority threads, and continue only the higher-priority frontier. Stop when that frontier dies or input ends. A sorted state set, a plain acceptance bit, or an unconditional return on the first accept loses ordered semantics. For `is_match` use earliest acceptance.
3. For spans, reverse the consuming and epsilon graph and run anchored from the chosen end down to the original cursor. Retain the farthest accepting start in reverse. An earlier accepting start ending there would have beaten any later start in the forward pass. The reverse step needs only language membership and can use an unordered canonical set. Evaluate assertion context at its original haystack position. For patterns with proven fixed byte width derive the start by subtraction.
4. Capture replay uses Pike with an anchored start and an acceptance/consumption bound at the selected end. Pass the full haystack and both range offsets instead of slicing so `^/$/\b` see the original neighbors. Search for acceptance exactly at the selected end. Keep zero-length and nonparticipating captures distinct. Reuse the same public iterator to handle UTF-8 advancement, empty-match suppression and output operations.
5. Use one 64 KiB scratch slab across both directions per active interpreter search, including rows, keys, reverse index, hash table and transition-construction scratch. Use at most 256 rows total. Initially decline over 512 NFA instructions or when the transition stride and keys cannot fit. Linear probing with equality checking suffices within the cap. On a full cache, failed allocation, unsupported assertion, high byte, or excessive cache-miss work, abandon DFA for the rest of the operation. Retry only the still-uncommitted search, at its original cursor, through Pike. This avoids eviction bookkeeping. Add a whole-cache reset at a later call boundary if measurements justify it.

**inferred** Estimate 180–300 Zig lines for shared literal metadata and SIMD search, plus 150–250 lines for bounded start verification and dispatch. A forward ASCII DFA should take roughly 250–400 lines. Reverse indexing, span recovery, capture replay and shared scratch should bring the total DFA change to 550–850 production lines, excluding tests. Set a first-pass target of at most 16 KiB stripped binary growth for either literal or DFA work separately, and measure the actual delta in the static release executable. The C binary sizes below measure only the prototype and its harness.

## Method

**verified** From the repository root, run `bash research/regex-speed/bench.sh`. It builds both C paths, a ReleaseSafe Zig driver of the current Pike engine with current accelerators, and the public Rust `regex` 1.12.2 API with pinned transitive versions. It uses the original `bench_py.py` generator for the same 131,072 lines and 15,335,488 bytes as `bench.rs`. `bash research/regex-speed/bench.sh original` executes the existing `bench_rite.sh` unmodified in a scratch snapshot with one build job. Build, download and corpus paths are under `.zig-cache/research/regex-speed/`. All builds and runs are serial, pinned to CPU 11 for the recorded run, under `prlimit --as=1500000000`. Core dumps are disabled. [Runner](bench.sh) · [Dataset generator](../regex/bench_py.py) · [Rust lockfile](Cargo.lock) · [Original run](results/original-rite.txt)

**verified** Each backend searches one in-memory input in a new process. One warm-up and seven timed walks use a precompiled pattern and any warmed cache. Times include match iteration and rolling hashes, and exclude I/O and compilation. The Python driver hashes `finditer` spans in Python and uses ASCII flags. Rust uses `find_iter` or `captures_iter` and its usual Unicode defaults on the ASCII data. The Zig driver uses engine-level `Iter` with current optimizations and enables capture slots for the capture case. C uses fixed fixture grammars, AVX2 candidate probes and case-specific bounded verification. The C DFA is a general ordered subset interpreter for its small supported NFA instruction set. Both C paths replay the capture case with an anchored Pike pass over the found span. `/usr/bin/time` reports peak process RSS including input and harness. [Harness](bench.py) · [C prototype](prototype.c) · [Zig driver](rite_bench.zig) · [Rust driver](rust_bench.rs)

**verified** A second 42,793-byte deterministic ASCII input includes near misses, repeated and overlapping probes, case variants, CRLF, lines with several suffix hits, line boundaries and EOF. All backends compare to rite with every fast path disabled on that input. The two C modes also passed UBSan trap mode on its eight cases, plus eight DFA spot checks including nullable, greedy and lazy matches, ambiguous starts, first-branch priority and start context. [Harness](bench.py) · [C spot checks](prototype.c) · [Raw results](results/comparison.txt) · [Supplement](results/supplement.txt)

## Machine

**verified** Linux `7.3.7-300.fc45.x86_64`, Intel Core i5-12400F with 6 cores and 12 logical CPUs, AVX2, 16,185,508 KiB RAM, btrfs. Zig 0.17.1, GCC 16.2.1, Python 3.15.2 and rustc 1.100.1. Measured with local system and tool version commands.

## Results

**verified** Median milliseconds per 15 MB walk. Span hashes are the same in all five backends. The capture case also hashes all six subgroup slot offsets in order. [Raw per-scan times and hashes](results/comparison.txt)

| Case | Matches | Span hash | rite | Python | Rust | C literal | C DFA |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Rare literal | 32 | `3090d436cb42bca0` | 11.991 | 3.996 | 0.484 | 0.646 | 29.075 |
| Log fields | 3,574 | `8afe7151307f1c6a` | 62.563 | 8.277 | 2.225 | 0.782 | 29.680 |
| Line anchored | 3,542 | `0d6b84c004dfcd12` | 111.800 | 68.972 | 23.178 | 0.694 | 29.219 |
| Missing suffix | 0 | `0000000000000000` | 349.632 | 16.064 | 12.767 | 0.546 | 29.271 |
| Literal alternation | 3,574 | `f5ed86d3eb6eefd8` | 532.575 | 35.745 | 1.645 | 0.789 | 27.258 |
| ASCII fold | 3,542 | `40e06329d3be1bf8` | 279.240 | 52.544 | 1.430 | 0.599 | 28.925 |
| Digit class | 131,072 | `79d94120170bf800` | 435.605 | 186.291 | 6.402 | 1.362 | 32.598 |
| Captured fields | 3,574 | `8afe7151307f1c6a` | 57.624 | 10.176 | 2.557 | 1.675 | 30.290 |

**verified** Captured fields also produced subgroup hash `adb49b1276df197c` in every backend. [Raw comparison](results/comparison.txt)

**verified** Across the eight cases, peak process RSS was 15,880 KiB for rite, 48,444–48,596 KiB for Python, 18,336–18,696 KiB for Rust, 16,912–17,144 KiB for C literal and 16,908–17,144 KiB for C DFA. The C graph occupies 3,920 bytes and its two fixed DFA caches together occupy 58,776 bytes. The measured DFA populated 5–44 forward and 0–43 reverse states with 4–26 byte classes. The C prototype is 675 physical lines including fixture grammars, both search engines, replay, tests and the driver. The stripped `-O3` ELF is 44,080 bytes with 33,565 bytes reported as text by `size`. With `-Os` it is 23,592 bytes with 13,290 bytes of text. The size-optimized build was sized only. [Raw comparison](results/comparison.txt) · [Size report](results/supplement.txt)

**verified** The original rite script repeated the four baseline cases. Its ReleaseSafe engine medians were 11.4, 51.9, 109.9 and 357.0 ms in table order. The interpreter measured 11, 53, 111 and 351 ms. The supplemental capture run through `rite run` measured 56 ms and 39,888 KiB peak RSS. The exact span and capture hashes for that pattern come from the engine-level run. [Original rite run](results/original-rite.txt) · [Supplement](results/supplement.txt)

**verified** Literal verification beat Python in all eight timed cases. The DFA alone beat Python on the anchored, alternation, folded-literal and digit cases. The biggest backend-level opportunity is the absent suffix. It took 349.632 ms in rite and 0.546 ms with the literal prototype. [Raw comparison](results/comparison.txt)

**inferred** The C results indicate the headroom on these workloads. Unmeasured here are generic Zig extraction, SSE2-only throughput, stripped static rite binary growth, accelerated boxed-result creation, full UTF-8, and cache exhaustion and eviction. The benchmark compiler emits fixed NFA fixture grammars, and the literal prototype uses hand-selected probes and verifiers. Time spent compiling patterns, cold-cache performance, other CPU models and broad coverage of Python's regex language are outside the measured gate.

## After the build (2026-12-07)

**verified** Decision steps 1-3 were built on branch `regex-speed`: prefilters and an ASCII
lazy DFA, with groups filled in by a backtracker bounded to the match's span. Then this harness
was run again unchanged, except that `rite_bench.zig` gained `no-req`, `no-first` and `no-dfa`
modes and `check` also times `rite-safe`. Every span and capture hash still matches. Medians in
ms. [Raw output](results/after-dfa.txt) · [Sources measured](results/after-dfa-source-sha256.txt) ·
[Full write-up, steps and tests](../regex/README.md#faster-search-measured-2026-12-07)

| Case | rite before | rite now | Python | Rust | Dense input: rite now | Python | Rust |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Rare literal | 11.991 | 0.735 | 3.991 | 0.557 | 0.005 | 0.057 | 0.004 |
| Log fields | 62.563 | 1.209 | 7.177 | 2.221 | 0.054 | 0.080 | 0.030 |
| Line anchored | 111.800 | 1.487 | 69.192 | 23.210 | 0.017 | 0.188 | 0.015 |
| Missing suffix | 349.632 | 0.669 | 16.102 | 12.789 | 0.045 | 0.105 | 0.040 |
| Literal alternation | 532.575 | 1.263 | 36.087 | 1.482 | 0.020 | 0.328 | 0.026 |
| ASCII fold | 279.240 | 0.862 | 57.611 | 1.502 | 0.011 | 0.327 | 0.022 |
| Digit class | 435.605 | 3.265 | 194.039 | 6.931 | 0.012 | 0.534 | 0.024 |
| Captured fields | 57.624 | 1.591 | 10.635 | 2.564 | 0.075 | 0.169 | 0.045 |

**verified** rite beats Python in all 16 rows, by at least 1.48× (log fields, dense input).
Peak RSS on the log was 15.8-15.9 MiB for rite, 48.8 MiB for Python and 18.4-18.7 MiB for Rust.
Against the decision's target of a 20% margin, every row passes. Against step 2's targets of
2-5 ms, every log case is under 3.3 ms. The stripped binary grew 30.9 KiB, more than the 16 KiB
this research estimated; `../regex/README.md` says where the bytes went.

## Decision

1. **inferred** Implement a shared bounded substring scan and a negative mandatory inner/suffix check first. Measure `ERROR` and missing `expired` immediately. Initial targets are under 2 ms each on this host, equivalent to at least roughly 6× and 170× over the current rite engine. The implementation needs two safe probe offsets, a bounded tail and a linear escape hatch for long or collision-heavy needles.
2. **inferred** Add fixed-offset extraction and sets of up to four prefixes with exact ASCII folding. Use an anchored bounded verifier for the class/date and line cases. Try Pike on selective candidate starts first. Aim for 2–5 ms on log fields, line-anchored and captured fields, and under 5 ms on alternation, folded literal and dates. The C results leave room for generic verification and capture replay. Check the script-level gate too, especially for dense matches where boxing can dominate.
3. **inferred** Add the 64 KiB ASCII lazy DFA only if selective literal paths leave a meaningful gap. Start with `is_match`, then fixed-width or reverse whole spans, then capture replay. The prototype gives about 2–13× improvement over rite on nonliteral cases. Keep prefix/inner scanning in front of it where applicable, since the pure DFA loses four cases to Python.
4. **inferred** Count candidate bytes including misses, verifier instruction visits, reverse/forward bytes, replay work and DFA state construction across the entire public call. Use one shared bounded allowance for speculative work and retain Pike's ordinary fallback entitlement within a bounded total. Close the accelerated lane on state/cache limit, high bytes, unsupported context, or insufficient progress per unit of verification work. Give it no further attempts in that operation. A maximum-size needle verification and bounded candidate density keep probing linear. Generic anchored verification and repeated cache misses must be limited explicitly. Preserve the public `limit` contract for adversarial walks. A cheaper engine can legitimately finish within the available work when Pike would exhaust it, so if exact `Limit` parity is required, treat that as a separate observable requirement.
5. **inferred** Measure median wall time, peak process and incremental scratch bytes, compile latency, and stripped release size after each stage. Require every corpus row to beat the same pinned Python run with at least 20% margin, and keep Rust in the comparison to catch slow candidate verification. Add tiny haystacks, dense false probes and a positive variant of the suffix case to the performance gate once the Zig changes exist.

### Acceptance tests for the builder

**inferred** Add forced accelerated versus forced Pike test modes for every optimized public route. Compare exact spans and capture vectors, including unset groups, and compare ordered iterator results, replacement output and split parts. Make dispatch visible to the test harness so fallback-only passes cannot pass as accelerator coverage.

- **inferred** Exhaust short patterns and small ASCII texts. Include `a|ab`, `ab|a`, nullable and lazy repeats, `(a?)*`, competing starts with the same end, greedy and lazy variants with several occurrences of the anchor literal, optional alternatives missing the witness, and overlapping literal hits such as `aba` in `ababa`.
- **inferred** Check empty input, nonzero cursors, literal occurrence at EOF, byte offsets around multibyte text, mixed ASCII/Unicode folds, CRLF, start/end assertions and contextual word boundaries. Exercise every vector alignment, scalar tail, and page-edge length with inaccessible guard bytes. Force high-byte DFA quit and verify restart preserves earlier viable starts.
- **inferred** For reverse/forward confirmation, include `a[^\n]*b` with several `b` hits, an earlier false suffix hit before a valid prefix, matched text immediately next to LF, and a match at the end of a narrowed search range where the original next byte affects an assertion. Compare captures in repeated groups and alternatives, including empty versus unset.
- **inferred** Force a one-row cache, forced hash collision, budget exhaustion, allocation failure and repeated early cache misses. Verify exact outputs if fallback succeeds and stable public error kinds when it exhausts its own budget. Double haystack sizes for `a.*z|a` and dense failing candidates to check that the work counters grow linearly or hit their cap. Run the existing Go differential suite alongside generated Unicode and binary-alignment fixtures. [Existing fuzz driver](../../scripts/regex_fuzz.sh) · [Budget tests](../../src/regex/regex_limits_test.zig)

## Budget (2026-12-07)

**measured** The work of one `is_match`, `find` or walk per byte of text, with the budget lifted
(ReleaseSafe, i5-12400F, one core with an idle sibling; 1 MiB texts, rows marked 64 KiB at
64 KiB). The work per byte of one search is the same at 64 KiB, 1 MiB and 16 MiB (review of
checkpoint 6), so it decides whether a call passes at any size. One unit took 4-6 ns.
[Raw output](results/budget-work.txt) · [Harness](../../reviews/opus-repros/c6/worst.zig)

| # | Pattern, text | Insts | Units/B (is_match / find / walk) | Under 512/B? |
| --- | --- | ---: | ---: | --- |
| 0 | `ERROR`, no match | 8 | 0.1 / 0.1 / 0.1 | yes |
| 13 | `x[^\n]*`, one line | 7 | 0.0 / 0.5 / 0.5 | yes |
| 1 | `[a-z]+x` on letters | 6 | 7.0 / 7.0 / 7.0 | yes |
| 8 | `\b\w{1,200}\bQ` | 405 | 5.9 / 5.9 / 5.9 | yes |
| 20 | `\b\w+\b` on log lines (walk with groups: 6.3) | 7 | 0 / 0 / 6.3 | yes |
| 19 | a log line with 4 groups (walk with groups: 2.0) | 44 | 0 / 0 / 0.4 | yes |
| 3 | `(?:a\|b)*a(?:a\|b){12}x` on `ab` | 59 | 38.3 / 38.3 / 38.3 | yes |
| 9 | `[^Q]{1,40}Q` on `é` | 83 | 60.5 / 60.5 / 60.5 | yes |
| 15 | `[^Q]{1,40}Q` on `a` | 83 | 111.2 / 111.2 / 111.2 | yes |
| 17 | 300 words as `\b(?:...)\b` on prose (one group: 237.4) | 2,381 | 237.0 / 237.0 / 237.0 | yes |
| 16 | the same 300 words, bare | 2,379 | 620.8 / 620.8 / 620.8 | no |
| 12 | `[a-z]{500}Z` (DFA full, then the VM) | 504 | 1,001.8 / 1,001.8 / 1,001.8 | no |
| 11 | `x(a?b?c?)×32[a-z]{3600}` | 3,860 | 13.3 / 38.8 / 3,849.6 | walk: no |
| 4 | `.{1000}.{1000}.{1000}.{900}z` (64 KiB for find, walk) | 3,904 | 7,787.5 / 7,570.0 / 7,570.0 | no |
| 5 | `(a?)×32[a-z]{3000}Z` (64 KiB for find, walk) | 3,132 | 6,123.4 / 17,790.2 / 5,994.7 | no |

**verified** The budget before: `min(perByte·(len+1) + 2^22, 2^30)` with
`perByte = min(8·(insts+1), 2048)`. Its fixed 2^30 total made every search over 2^30/len units
per byte fail: 64 per byte at 16 MiB, so `[^Q]{1,40}Q` failed on 16 MiB of ASCII after 5.5 s
though it passed on 1 MiB ([repro](../../reviews/opus-repros/c6/limit_15mb.rite)).

**decided** The budget now (`src/regex/regex.zig` `budget`):

```
min(perByte·(len+1) + 2^22, max(2^30, 512·(len+1)))
```

- Up to 2 MiB (2^30/512) nothing changes. Past it the total grows by 512 units per byte, so a
  call whose work per byte is within `min(perByte, 512)` passes at any size.
- 512 covers rows 0-15 except the three pathological ones with room for groups and walks
  (case 15 is 4.6× under it, the whole-word 300-word alternation 2.2×) and stops row 12 (2×
  over, past 2 MiB), rows 4 and 5 (12-35× over, at any size past the floor). 256 would leave
  the whole-word alternation 8% from the edge; 1,024 would let row 12 through.
- The bare 300-word alternation (621/B) passes up to 1.7 MiB, as before, and fails beyond.
- The cost: a pathological call now runs up to 512 units (2-3 µs) per byte before it stops,
  35-50 s on 16 MiB and 3.5-5 min on 100 MB, instead of at most 4-6 s. `is_match` and `find` stay
  fallible: rows 4 and 5 would run 8-22 min on 15 MB without a budget.
- **measured** After the change (ReleaseSafe `rite`, `limit_15mb.rite`): 16 MiB of `a` gives
  `is_match false` in 8.8 s. On 16 MiB of letters `[a-z]{500}Z` and `.{3900}z` still stop
  with kind `limit`; on 1 MiB `[a-z]{500}Z` passes and `.{3900}z` stops, as before.

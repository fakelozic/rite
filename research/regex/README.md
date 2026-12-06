# Regex for rite

## Question

**inferred** Ship `use regex` with an ordered Thompson NFA, a Pike VM, and a small literal fast path. Preserve Go-style match priority and use a shared work budget for repeated searches. The measured literal case makes a prefilter an early addition. The measured nonliteral cases make lazy DFA a candidate for a later Zig prototype.

**verified** rite already uses immutable UTF-8 `Str` values and byte offsets for slicing and string search. Library calls that can fail use `T!` and errors have a kind and a source location. `regex` is planned for milestone 2. [Specification](../../SPEC.md) · [Plan §7](../../PLAN.md#7-linux-library--effects-milestone-2)

## Options

### Automata and execution

Here, `m` is the size of the *compiled* program, including expanded repetitions and character predicates, and `n` is the length of the input. Linear in input means for a fixed compiled pattern.

| Option | Speed and memory | Code and data cost |
| --- | --- | --- |
| **documented** Thompson NFA | Compile alternation and quantifiers to branches and jumps. Follow all legal paths in lockstep, deduplicating instruction visits at each input position. A basic recognizer does `O(mn)` work with `O(m)` working space. | **inferred** Small common compiler and matcher. Use a flat instruction array and two frontier arrays. [Thompson’s paper](https://doi.org/10.1145/363347.363387) · [Thompson simulation](https://swtch.com/~rsc/regexp/regexp1.html) |
| **documented** Ordered Pike VM | Keep the highest-priority thread at each instruction and position. Save capture offsets with the thread. Priority represents alternation order and greedy or lazy repetition. Variable capture vectors add copying and working memory. | **inferred** A worklist, deduplication and capture tracking extend the same NFA. Make subgroup tracking optional. [Pike VM and submatches](https://swtch.com/~rsc/regexp/regexp2.html) · [PikeVM implementation](https://docs.rs/regex-automata/0.4.13/src/regex_automata/nfa/thompson/pikevm.rs.html) |
| **documented** Full or lazy DFA | Cache or precompute transitions between sets of NFA instructions. Hits reduce execution to a small transition per input byte. Full determinization can require exponentially many states. A lazy DFA constructs states as needed with a bounded cache, and may pay repeatedly for work after cache eviction. A regular DFA can report a match end. A reverse pass or equivalent start recovery supplies the start. Subgroups require another mechanism. | **inferred** Added work for byte classes, subset construction, cache lifecycle, reverse compilation and fallback. Full tables are a poor default for a small script runtime. [RE2 implementation notes](https://swtch.com/~rsc/regexp/regexp3.html) · [Rust lazy DFA and cache](https://docs.rs/regex-automata/0.4.13/regex_automata/hybrid/dfa/struct.DFA.html) · [Rust forward/reverse wrapper](https://docs.rs/regex-automata/0.4.13/regex_automata/hybrid/regex/struct.Regex.html) |
| **documented** One-pass engine | For patterns whose next consuming path and capture actions are unambiguous given the next input symbol and assertions, follow one path and keep one capture vector. RE2 calls this a one-pass NFA and Rust calls it a one-pass DFA. It covers a subset and generally searches anchored input. | **inferred** Extra ambiguity analysis and transition/action representation. Useful for anchored capture-heavy parses if the corpus has enough eligible patterns. [RE2 one-pass code](https://github.com/google/re2/blob/main/re2/onepass.cc) · [Rust one-pass DFA](https://docs.rs/regex-automata/0.4.13/regex_automata/dfa/onepass/struct.DFA.html) · [Go one-pass code](https://go.dev/src/regexp/onepass.go) |
| **verified** Bounded backtracking | Depth-first search with a visited bit for each `(instruction, input offset)` avoids revisiting work. Captures can use one mutable vector with an undo stack. With a cap on the bit set and other scratch, use the Pike VM when the cap would be exceeded. The visited state space grows as `O(mn)`, so this is mostly a short-input optimization. | **inferred** Extra search loop, stack, bit set and dispatch. Skip it until short, capture-heavy inputs justify it. [RE2 BitState](https://github.com/google/re2/blob/main/re2/bitstate.cc) · [Go backtracking source](https://go.dev/src/regexp/backtrack.go) · [Rust bounded backtracker](https://docs.rs/regex-automata/0.4.13/regex_automata/nfa/thompson/backtrack/struct.BoundedBacktracker.html) |
| **verified** Literal fast paths and prefilters | A mandatory literal permits skipping work. A one-byte search (the `memchr` operation), substring search, or a small multi-literal search finds candidates faster than the full matcher on selective input. A prefilter must preserve every possible match. A common literal can yield little benefit. | **inferred** Start with an exact literal and a fixed-prefix start scan. Use Zig’s scalar search facility for a one-byte search. Multi-literal extraction, SIMD dispatch and reverse/inner-literal strategies add substantially more surface. [RE2 prefix search](https://github.com/google/re2/blob/main/re2/prog.cc) · [Go substring search](https://go.dev/src/internal/stringslite/strings.go) · [Rust prefilters](https://docs.rs/regex-automata/0.4.13/regex_automata/util/prefilter/struct.Prefilter.html) · [Zig 0.17.1 memory search](https://ziglang.org/documentation/0.17.1/std/#std.mem.findScalar) |

**verified** RE2 selects among DFA, one-pass, bit-state and NFA paths. It can find the end with a forward DFA and the start with a reverse DFA. A subgroup request can require another pass, and the source has paths that fall back when the DFA cannot stay within its budget. Its prefix search can call `memchr` for a single byte. [RE2 match dispatch](https://github.com/google/re2/blob/main/re2/re2.cc) · [DFA cache](https://github.com/google/re2/blob/main/re2/dfa.cc) · [Prefix search](https://github.com/google/re2/blob/main/re2/prog.cc)

**documented** Rust `regex` is the high-level facade. `regex-automata` exposes the engines and a meta engine that chooses among them, can exploit literals, and uses capture-capable engines when needed. Prefilters can use the `memchr` and `aho-corasick` crates. Its public single-search bound is `O(mn)`, but its documentation explicitly gives repeated leftmost searches a worst case of `O(mn²)`. Turning on earliest-match mode can avoid that rescanning by changing which match is returned. [Rust regex complexity](https://docs.rs/regex/latest/regex/#untrusted-haystacks) · [Engine overview](https://docs.rs/regex-automata/0.4.13/regex_automata/#available-engines) · [Prefilter implementation](https://github.com/rust-lang/regex/blob/1.12.2/regex-automata/src/util/prefilter/mod.rs) · [Earliest mode semantics](https://docs.rs/regex-automata/0.4.13/regex_automata/struct.Input.html#method.earliest)

**verified** Go dispatches to its one-pass engine when available, then to bit-state for sufficiently small in-memory searches, and otherwise to its ordered NFA machine. It has no general lazy DFA in that dispatch. Its NFA skips to a required literal prefix when the frontier is empty. The bit-state limits in the source are 500 instructions and a 256-Kibit visited vector. [Go dispatch and prefix](https://go.dev/src/regexp/exec.go) · [Bit-state limits](https://go.dev/src/regexp/backtrack.go)

### Reusable tests

| Corpus | Useful coverage and licensing |
| --- | --- |
| **verified** RE2 | Use the native search and exhaustive tests as a source of priority, nullable repetition and submatch cases. The exhaustive harness generates patterns and compares matchers and modes. The source files point to RE2’s BSD-3-Clause license. Preserve its copyright and terms when copying, and review files with separate provenance individually. [Search cases](https://github.com/google/re2/blob/main/re2/testing/search_test.cc) · [Exhaustive harness](https://github.com/google/re2/blob/main/re2/testing/exhaustive_test.cc) · [License](https://github.com/google/re2/blob/main/LICENSE) |
| **verified** Rust `regex` | `testdata/` declares engine-neutral TOML cases, including byte spans, unset groups, search bounds and match modes. Import a small UTF-8, leftmost-first subset with compatible character classes. The project offers MIT or Apache-2.0. Use MIT with its notice for eligible fixtures. The generated Unicode tables have separate terms. [Corpus](https://github.com/rust-lang/regex/tree/1.12.2/testdata) · [TOML schema](https://github.com/rust-lang/regex/blob/1.12.2/regex-test/lib.rs) · [Licensing](https://github.com/rust-lang/regex/blob/1.12.2/README.md#license) · [MIT text](https://github.com/rust-lang/regex/blob/1.12.2/LICENSE-MIT) |
| **verified** Go `regexp` | Start with native Go API tests for iteration, captures and edge cases. Go-authored files use BSD-3-Clause. The `testdata` README separately identifies AT&T POSIX fixtures and two generated RE2 logs. The AT&T notice is permissive and disclaims warranties, and the POSIX fixtures include deliberate adaptations for Go/RE2. Preserve original notices and confirm the provenance of any copied fixture. Use a tiny selection instead of vendoring the exhaustive log. [Go API tests](https://go.dev/src/regexp/regexp_test.go) · [Go license](https://go.dev/LICENSE) · [Fixture provenance](https://github.com/golang/go/blob/master/src/regexp/testdata/README) · [AT&T notice](https://github.com/golang/go/blob/master/src/regexp/testdata/testregex.c) |

**inferred** Keep imported data in separately attributed test files pinned to an upstream revision. Keep the Zig matcher under rite’s MPL-2.0 and write its test reader locally. The imported corpus can be reduced to plain fixtures at development time without adding a TOML parser or a test dependency to the shipping binary. Verify terms per imported file. [Mozilla MPL FAQ on separate files](https://www.mozilla.org/en-US/MPL/2.0/FAQ/) · [MPL text](https://www.mozilla.org/en-US/MPL/2.0/)

## Method

**verified** Run `bash research/regex/bench.sh` from the checkout. It uses Rust `regex-automata` 0.4.13 as a controlled comparison of two known engines. The script builds stripped, optimized binaries for Pike VM and the lazy DFA separately, with pinned research-only dependencies. The first build needs the pinned crates from crates.io. Build products and Cargo downloads are under `.zig-cache/research/`. The run uses `prlimit --as=1500000000` and one logical CPU. [Runner](bench.sh) · [Benchmark](bench.rs) · [Versioned dependency](https://docs.rs/regex-automata/0.4.13/regex_automata/)

**verified** Each fresh process generates the same 131,072 ASCII log lines in memory (15,335,488 bytes), compiles one pattern, and scans for every non-overlapping whole-match span. It does one warm-up and then seven timed scans using the same input and search cache. A run with an explicit required literal prefilter is paired with a run without one. The cases cover a rare literal, selected log fields, a line-anchored parse and a missing suffix after a common prefix. The log generator and compilation are outside the scan timer. Capture extraction, Unicode and cold file I/O are outside this comparison. RSS comes from Linux `wait4`. The benchmark hashes every reported span as well as counting matches. [Benchmark](bench.rs) · [Runner](bench.sh) · [Raw output](results/host.txt) · [wait4(2)](https://man7.org/linux/man-pages/man2/wait4.2.html)

## Machine

**verified** Linux `7.3.7-300.fc45.x86_64`. Intel Core i5-12400F, 6 physical cores and 12 logical CPUs, 16,185,508 KiB RAM reported by Linux. Measured locally with `uname`, `lscpu` and `/proc/meminfo`.

## Results

**verified** Median milliseconds per full generated-log scan. Both engines and both prefilter modes reported the same match count and span hash for each case. The rightmost columns report cache heap bytes after the scan; they exclude the compiled pattern and input. [Raw measurements](results/host.txt)

| Case | Matches | Pike VM | Lazy DFA | Pike + prefix | Lazy + prefix | Pike cache | Lazy cache |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Rare literal | 32 | 283.891 | 22.263 | 0.604 | 0.589 | 512 | 1,893 |
| Log fields | 3,574 | 284.501 | 21.341 | 26.283 | 2.089 | 2,048 | 27,140 |
| Line anchored | 3,542 | 276.361 | 21.572 | 91.516 | 21.067 | 2,336 | 30,375 |
| Missing suffix | 0 | 410.484 | 21.170 | 284.469 | 11.691 | 2,336 | 14,671 |

**verified** In these runs, single-build timings were 34.6–147.0 µs for Pike and 27.7–157.2 µs for lazy DFA. Peak process RSS was 17,936–18,256 KiB for Pike and 17,884–18,324 KiB for lazy DFA, including the log and harness. The stripped research ELF sizes were 1,203,096 and 1,244,200 bytes respectively, a 41,104-byte difference between the two Rust executables. The harness times in-memory searches and uses no syscall tracing. [Raw measurements](results/host.txt) · [Harness](bench.rs)

**inferred** The rare-literal result supports a cheap prefilter. The three other cases show a 4.3–24.3× lazy-DFA advantage with both prefilters enabled, while the measured cache grows to roughly 6–13× the Pike cache in those cases. RSS is dominated by the generated input. The executable difference measures this Rust build and does not estimate a Zig implementation. Use these results to choose what to prototype and what to measure on rite workloads. [Raw measurements](results/host.txt)

## Decision

### First implementation

1. **inferred** Compile to a flat, immutable program with scalar predicates, split, jump, save, assertion and accept instructions. Use instruction indices, explicit stacks for parsing or epsilon traversal, and two ordered frontiers with generation-stamped deduplication. Inject unanchored starts into the same scan in input order. Keep the earlier or higher-priority thread when reaching the same instruction at the same input position. Commit an accept only when higher-priority alternatives can no longer win. Make subgroup saves optional in searches that only need the whole span. Preserve nullable-loop priority explicitly. Go’s compiler rewrites a nullable starred operand as an optional plus for this reason. [Go compiler](https://go.dev/src/regexp/syntax/compile.go) · [Thompson construction](https://swtch.com/~rsc/regexp/regexp1.html) · [Ordered Pike VM](https://swtch.com/~rsc/regexp/regexp2.html)
2. **inferred** Cap nesting, input pattern length, expanded instructions, range data and capture groups at compile time. Publish the limits and show both the configured cap and the offending span. As starting points, measure 64 levels of nesting, 32 capture groups, a 1,000 repeat-count limit and a 4,096-instruction cap. Check arithmetic before expanding repetitions or allocating scratch. Use reusable per-call scratch with the cleared portion bounded by the live program. The core search visits each instruction at most once at an input position. Flat capture vectors can add a factor of `c` for the number of offset slots and use `O(mc)` space. The fixed capture cap keeps both linear in the stated parameters. Charge character predicates as part of compiled program work, including range lookup. [Go count limit](https://pkg.go.dev/regexp/syntax) · [Rust size limit rationale](https://docs.rs/regex/latest/regex/#untrusted-patterns)
3. **inferred** Add a literal-only shortcut and one proven required-prefix scan once the Pike tests pass. Skip candidate-free regions only when the ordered frontier permits it. Screen candidate positions on UTF-8 boundaries, preserve assertion context and use a proven linear substring search or bound the candidate verification work. Charge shared work to prefilters as well as the VM. [Go NFA prefix skip](https://go.dev/src/regexp/exec.go) · [Measured comparison](results/host.txt)
4. **inferred** Prototype a capped lazy DFA first if measurements on actual rite large-text workloads still justify another engine after the literal path. Start with `is_match` or whole spans, share the compiler, and fall back within the shared budget on cache exhaustion or unsupported assertions. Compare stripped rite binary delta, startup and compile latency, peak scratch and complete script throughput. Revisit one-pass first for workloads dominated by eligible anchored captures, and bounded backtracking for short capture-heavy inputs only. The current comparison tests neither of those two workloads. [Measured comparison](results/host.txt) · [Engine trade-offs](https://docs.rs/regex-automata/0.4.13/regex_automata/)

### Syntax and behavior

**inferred** Specify a Go/RE2-compatible subset with leftmost-first choice and Go-style greedy and lazy priority. Include literals, dot, alternation, brackets and ranges, `* + ? {m,n}`, noncapturing and capturing groups, `(?P<name>...)`, anchors `^ $ \A \z`, ASCII `\b \B \d \s \w` and their negations, and inline or scoped `i`, `m` and `s`. Implement ASCII case folding explicitly in v1 and document the departure from Go’s Unicode folding. Dot and explicit Unicode literal/range predicates work on Unicode scalars. Dot excludes LF unless `s` is set. Default `$` means end of text, and multiline anchors use LF boundaries. Prefer a single named-group spelling and reject duplicate names with both spans. A later Unicode-property or case-folding proposal should include its table size and Unicode version. [Go syntax and ASCII classes](https://pkg.go.dev/regexp/syntax) · [RE2 syntax](https://github.com/google/re2/wiki/Syntax) · [rite string semantics](../../SPEC.md#str)

**inferred** Reject backreferences, all lookaround, atomic/possessive constructs, byte-wise matching and alternate POSIX longest mode in v1. Backreferences can require comparing earlier captured text and make instruction-and-offset deduplication insufficient. Lookaround adds separate evaluation and capture semantics even where linear algorithms exist. Suggest capturing the wanted part and using a second predicate, or comparing named captures in rite for a backreference. Keep `Bytes` and Unicode-property tables for a separately measured change. [Backreferences and automata](https://swtch.com/~rsc/regexp/regexp1.html) · [Linear restricted lookaround research](https://arxiv.org/abs/2311.17620) · [RE2 compatibility](https://github.com/google/re2/wiki/Syntax)

### Proposed API

**inferred** Use module functions and an immutable, reusable opaque `regex.Pattern`. `regex.Span` contains `start` and `end` as zero-based, half-open byte offsets into the original `Str`. `regex.Match` has the whole span and accessors `group(index: Int) -> regex.Span?` and `named(name: Str) -> regex.Span?`. Group 0 is the whole span. An unset group yields `none`, and a participating empty group yields an equal start and end. Invalid group lookups also yield `none`. Keep capture offsets compact internally and expose the original text through existing slicing. [rite optionals and slicing](../../SPEC.md) · [Go index APIs](https://pkg.go.dev/regexp)

| Proposed call | Result |
| --- | --- |
| `regex.compile(pattern: Str) -> regex.Pattern!` | `invalid` on a syntax error with the half-open byte span within the pattern, line/column and a fix. Include the call-site span. When available, map a simple source literal back to its file location. |
| `regex.is_match(re, text) -> Bool` | Stop as soon as existence is known. |
| `regex.find(re, text) -> regex.Match?` | First leftmost-first match and its captures, or `none`. |
| `regex.find_all(re, text) -> List[regex.Match]!` | Non-overlapping matches in order. Skip an empty match immediately after a previous match, and move by one Unicode scalar after an empty search result before looking again. Report at most one empty match at EOF. |
| `regex.replace(re, text, replacement: Str) -> Str!` | Treat replacement as literal text. Add separately named `replace_expand` if templates are needed. Use `${1}` and `${name}` with `$$` for a literal dollar, validate references once, and substitute empty text for an unset group. |
| `regex.split(re, text) -> List[Str]!` | Same match ordering. Return intervening fields, including empty fields at endpoints for consuming separators. Skip zero-width separators at the two outer edges and preserve the original scalar between zero-width separators. Exclude captures from the result. |

**inferred** Diagnostics should identify the construct and an actionable rewrite. For example, `regex.compile: pattern byte 6: backreference \1 is unsupported. Capture both parts and compare them in rite.` For a missing `]`, include the class opener’s location and point at the insertion end. Keep the exact same grammar for literals and dynamic patterns. Evaluate literal diagnostics in `rite check` only when the ordinary compiler can map the error accurately. [rite error conventions](../../SPEC.md#errors) · [Rust compile and search limits](https://docs.rs/regex/latest/regex/#untrusted-input)

**inferred** Put an operation-wide work meter on `find_all`, `replace` and `split`. On an all-`a` input, leftmost-first `a.*z|a` can recheck nearly the whole remaining suffix to decide each one-byte match. A per-search limit would reset on each retry. Bound the *entire* operation by a published multiple of `m(n+1)`, with saturating or checked arithmetic, and count closure visits, capture copying and literal candidate work. Charge output separately by bytes and results, build it with a growable buffer, and return a typed `limit` error with the pattern and the amount of work if a bound is reached. Suggest a bounded repeat or a scan of individual records when that preserves intent. This guarantees linear work for fixed patterns, including error returns, and keeps all successful results leftmost-first. Treat output size as additive when stating the complexity. Keep only spans in match lists, return the original string for a no-match replacement, and consider streaming output when a measured workload needs it. [Rust analysis of iterated search](https://docs.rs/regex/latest/regex/#iterating-over-matches)

**inferred** Add small rite-owned tests for equal-start alternatives, greedy/lazy captures, nullable loops, unset versus empty groups, UTF-8 and CRLF boundaries, zero-width iteration, replacement errors, allocation/output caps and the repeated-search witness. Compare common syntax with Go, and measure instruction visits as input size doubles. Run those tests through `rite check` and interpreted calls as well as the engine module. [Go test cases](https://go.dev/src/regexp/regexp_test.go) · [rite language conventions](../../SPEC.md)


## rite's implementation, measured (2026-12-06)

**verified** What was built: the ordered Pike VM of "First implementation" 1–3 (`src/regex/`), a
whole-literal search, a required-prefix skip, and a skip to the next line start for `(?m)^...`
patterns (the "anchored" case below). There is no lazy DFA. Its answers equal Go's `regexp` on
147 rite cases and on 94 cases of Go's `find_test.go` (`src/regex/testdata/`, checked in
`zig build test`, which also compares every case with the fast paths on and off), and on 4.4
million generated cases from the differential fuzzer (`scripts/regex_fuzz.sh`, 0 disagreements
in 240 s). On this corpus each rite run reported the
same match count and span hash as bench.rs (`results/host.txt`) in every case.

**verified** Method: `bash research/regex/bench_rite.sh`. It uses the same generated log as
bench.rs (131,072 lines, 15,335,488 bytes) and the same four patterns. Every run is a fresh
process pinned to one CPU (the last one, not CPU 0), under `prlimit --as=1500000000`: one warm-up
scan, then seven timed ones. The table shows the median, and the peak RSS comes from `wait4`.
The runners:

- `rite-engine` is `tools/regex_bench.zig`, the engine alone, walking the matches as `find_all`
  does (whole-match offsets, one work budget). It is built ReleaseSafe (as rite ships) and
  ReleaseFast. `auto` is the engine as `use regex` runs it. `none` turns off the whole-literal
  search and the prefix skip; the line-start skip stays.
- `rite-script` is `bench.rite` through `rite run` (ReleaseSafe): `re.find_all(log)?.len()`,
  which builds every `regex.Match` value, timed with `time.now_ms` (whole milliseconds).
- `python-re` is `bench_py.py`: `pattern.finditer(log)` with the same span hash, Python 3.15.2.

Raw output: [results/rite.txt](results/rite.txt). Same machine as above, Zig 0.17.1.

| Case | Matches | rite engine (safe) | rite engine (fast) | rite engine, no literal paths (safe) | `rite run` script | Python `re` | rite ÷ Python (script) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Rare literal | 32 | 10.8 | 9.6 | 239.6 | 10 | 3.6 | 2.8× slower |
| Log fields | 3,574 | 46.5 | 42.6 | 254.4 | 48 | 7.2 | 6.7× slower |
| Line anchored | 3,542 | 103.6 | 88.3 | 102.6 | 103 | 63.7 | 1.6× slower |
| Missing suffix | 0 | 314.1 | 277.7 | 420.1 | 320 | 14.6 | 22× slower |

Times are median milliseconds per scan of the whole log. Peak RSS was 15–16 MiB for the engine,
39 MiB for `rite run` (the log is read from a file and held as a Str), and 41 MiB for Python.

**verified** rite is slower than Python's `re` in all four cases: 1.6× to 22×. Python's engine
is a backtracking matcher in C with literal search tricks. On these patterns it tries each
candidate line with a few dozen cheap steps. Without its literal paths, rite's Pike VM steps
every live thread at every byte. It is close to the Rust Pike VM measured above (rare literal
240 against 284 ms, fields 254 against 285, missing suffix 420 against 410) and far from the Rust
lazy DFA (about 21 ms). The worst case is "missing
suffix": `request_id=[0-9a-f]{16}[^\n]*expired` with no match. The prefix skip only reaches
the next line's `request_id=`, and the VM then runs to the end of each line. Run-to-run variation
was up to about 10% (the line-anchored ReleaseFast run measured 94–118 ms across runs).
The table was measured again after the checkpoint-4 fixes (the budget now also charges
capture copies, and the VM's scratch memory is reused between searches). Every time was 4–25%
lower than in the first run, Python's too (9–14%, with no code change), so the drop is the
machine, not rite; the fixes cost nothing measurable here.

**verified** Before the line-start skip, the line-anchored case took 261 ms (ReleaseSafe). With
it, the case takes 109 ms. It was the only change kept because of this measurement. Another one
was tried and dropped: `std.mem.find` builds its 256-entry skip table on every call, once per
line here. Building it once per pattern changed nothing measurable (fields 52.8 against 50–58 ms).
The time goes to the VM after each prefix hit, not to the scan.

**inferred** Next steps, in order of cost, if real rite workloads need them:

1. a required inner literal: the pattern can't match when `expired` doesn't occur after the
   search position. One substring scan would answer "missing suffix" in a few milliseconds.
   Across a walk the scans add up to linear work, because each match ends after the occurrence
   it contains;
2. a faster literal scan than `std.mem.find` (Boyer-Moore-Horspool, 1.3–1.4 GB/s here), such
   as a SIMD scan for a rare byte (rare literal: 12 ms against Python's 4 ms);
3. the capped lazy DFA of "First implementation" 4.

The ReleaseSafe build costs 10–20% over ReleaseFast on the engine.

### Common syntax against Python's `re`

**verified** `research/regex/compare_py.py` has 59 patterns on 69 texts. Python writes its answers
in the oracle's format (code-point offsets converted to UTF-8 bytes), and `regex-check` compares
rite's matches and groups with them. They agree on 54 texts. The 15 differences are all expected,
and each is listed with its reason in the script. Output:
[results/python-compare.txt](results/python-compare.txt).

| Python does | rite does (as Go) |
| --- | --- |
| after an empty match, tries the same place again for a longer one (`a*`, `a*?`, `x*`) | moves one character on; an empty match right after a match is skipped |
| `\d`, `\w`, `\s` and `(?i)` are Unicode (`٣`, `é`, U+00A0, `É`) | ASCII only |
| `\s` takes `\v` | `\s` is `[\t\n\f\r ]` |
| `$` also matches before a final `\n` | `$` is the very end (`(?m)$` before each `\n`) |
| accepts `\Z`, `{,n}`, lookaround, backreferences | refuses each with a rewrite |
| rejects `\x{42}`; reads `[[:alpha:]]` as a set | accepts both (Go's syntax) |

# Built-in testing for rite

## Question

**Verified.** Milestone 2 calls for `rite test` to run named blocks in `*.test.rite`, reject
assertion-free and constant-only tests at check time, show what the tests never ran, and use
mutation testing to reveal weak tests. The language already checks operands by type, resolves
modules and names statically, distinguishes typed errors from panics, and has JSON-line check
diagnostics. How can the runner enforce those requirements while keeping feedback quick and
actionable for an agent? [PLAN §9](../../PLAN.md#9-milestones-and-gates) · [SPEC](../../SPEC.md) ·
[Diagnostic renderer](../../src/diag.zig)

## Options

### Runners and failure output

| Runner | Discovery, isolation and parallelism | Failure and machine-readable output |
| --- | --- | --- |
| Go | **Documented.** `go test` builds a test binary per package, finds `TestXxx(*testing.T)` in `*_test.go`, and excludes those files from regular builds. Same-package tests can use private names and external `package x_test` uses exports. Tests in one binary share process state. Packages can run in parallel and `t.Parallel()` opts a test into concurrency under `-parallel`. `t.Run` names subtests for filtering and `F.Fuzz` registers a target. Normal tests replay seeds, `-fuzz` explores new inputs, and failures become replayable corpus files. [Go test](https://pkg.go.dev/cmd/go#hdr-Test_packages) · [testing](https://pkg.go.dev/testing) · [Go fuzzing](https://go.dev/doc/security/fuzz/) | **Documented.** `t.Errorf` and `t.Fatalf` report location and the caller supplies expected/actual formatting. `go test -json` emits newline-delimited package and test events, with arbitrary output carried in an `Output` string. [testing.T](https://pkg.go.dev/testing#T) · [test2json](https://pkg.go.dev/cmd/test2json) |
| Zig 0.17.1 | **Documented.** `zig test` collects `test` declarations as it resolves the selected root and referenced declarations in imports. Tests can use local private names. Ordinary builds omit the declarations. **Verified.** The installed runner calls test functions in sequence in one executable. A build can schedule separate test artifacts independently. [Zig tests](https://ziglang.org/documentation/0.17.1/#Zig-Test) · [Build system](https://ziglang.org/learn/build-system/#testing) | **Documented.** `std.testing.expectEqual` shows values and `expectEqualStrings` shows differences. **Verified.** The installed default runner emits terminal failures/traces and has a binary `std.zig.Server` protocol for the build driver, with status and allocator leak counts. Its CLI has no JSON reporter. The inspected file is `lib/compiler/test_runner.zig` from the 0.17.1 distribution. [Zig test failure](https://ziglang.org/documentation/0.17.1/#Test-Failure) |
| Rust | **Documented.** `cargo test` builds `#[test]` functions into libtest harnesses. A unit-test module can access its parent’s private names. Each top-level integration test file under `tests/` builds a separate crate/executable using the public API. Tests in one default harness use threads and share process state. `--test-threads 1` serializes them. [Rust test organization](https://doc.rust-lang.org/book/ch11-03-test-organization.html) · [libtest](https://doc.rust-lang.org/rustc/tests/index.html) | **Documented.** Captured output and panic details appear on failure. `assert_eq!` shows both values. Libtest’s JSON-lines `--format json` is unstable. Cargo’s `--message-format=json` is a separate build stream. [libtest CLI](https://doc.rust-lang.org/rustc/tests/index.html#output-options) · [Cargo JSON messages](https://doc.rust-lang.org/cargo/reference/external-tools.html#json-messages) |
| Deno | **Documented.** `deno test` recursively discovers `test`, `*_test`, `*.test` scripts and scripts in `__tests__`. It recognizes `Deno.test` and `node:test`. Deno exposes per-test permission restrictions, resource and operation sanitizers, and test steps. `--parallel` runs test files across workers. **Verified.** The runner source creates one V8 isolate per test module, so tests in the same module can share module state. [Runner source](https://github.com/denoland/deno/blob/main/cli/tools/test/mod.rs#L713) · [Deno testing](https://docs.deno.com/runtime/test/) · [CLI](https://docs.deno.com/runtime/reference/cli/test/) · [Sanitizers](https://docs.deno.com/runtime/test/sanitizers/) | **Documented.** Pretty output shows failure errors and stack traces, and the standard assertion library can show value differences. The CLI has pretty, dots, TAP and JUnit reporters and can write XML via `--junit-path`. [Reporters](https://docs.deno.com/runtime/reference/cli/test/#reporters) · [Assertions](https://jsr.io/@std/assert/doc/~/assertEquals) |
| Bun | **Documented.** `bun test` discovers supported JS/TS files by test/spec suffix. It shares a process and JS global in a normal run. `--parallel` uses worker processes and isolates files by default. `test.concurrent` allows overlap within a file. [Discovery and execution](https://bun.com/docs/test) · [Parallel runner](https://bun.com/docs/test/parallel) | **Documented.** Jest-style expectations show mismatch/diff and location. There is a failure-focused quiet mode for agents, a dots reporter and JUnit XML output. [Bun test runner](https://bun.com/docs/test) · [Writing tests](https://bun.com/docs/test/writing-tests) |
| pytest | **Documented.** Recurses from its configured roots or cwd for `test_*.py`/`*_test.py`, then collects functions and methods by convention. Default execution is serial in one process. Fixtures provide controlled lifetimes, with scope from function through session, and pytest-xdist distributes items among worker processes. [Discovery](https://docs.pytest.org/en/stable/explanation/goodpractices.html#conventions-for-python-test-discovery) · [Fixture scopes](https://docs.pytest.org/en/stable/how-to/fixtures.html#fixture-scopes) · [xdist](https://pytest-xdist.readthedocs.io/en/stable/how-it-works.html) | **Documented.** Assertion rewriting shows subexpression values and container/string differences. Captured output accompanies failures. JUnit XML is built in and JSON reports are available through plugins. [Assertions](https://docs.pytest.org/en/stable/how-to/assert.html) · [Output and XML](https://docs.pytest.org/en/stable/how-to/output.html#creating-junitxml-format-files) · [Example JSON plugin](https://github.com/numirias/pytest-json-report) |

**Inferred.** A short human report and stable JSON Lines with typed failure fields should take an
agent fewer steps to use than scraping text or reopening an XML report. Go supplies the streaming
framing and pytest supplies the actionable failure detail. A structured delta should identify the
first mismatched field, line or index, with exact spans and a ready-to-run selector. Wall-clock
repair speed was unmeasured. Compare on held-out failures using the same model and prompt, and
count time to a passing rerun, repair rounds and output tokens. Keep raw test output identical
between treatments when comparing reporter formats.

### Assertion primitives

**Documented.** Go uses ordinary control flow and a formatted failure call. Zig supplies typed
comparison, absolute/relative approximation and expected-error helpers. Rust has `#[should_panic]`
and compares values with `assert_eq!`. pytest has `approx` and `raises`. Bun’s opt-in
`expect.hasAssertions()` checks for at least one executed assertion when called by the test.
[Bun matchers](https://bun.com/docs/test/writing-tests#matchers) · [Go testing](https://pkg.go.dev/testing) ·
[Zig language reference](https://ziglang.org/documentation/0.17.1/#Zig-Test) ·
[Rust test attributes](https://doc.rust-lang.org/reference/attributes/testing.html) ·
[pytest API](https://docs.pytest.org/en/stable/reference/reference.html#pytest-approx)

**Inferred.** Prefer matching a typed error kind, which can stay stable across message edits.
Use these checker intrinsics so every accepted check has a known assertion span
and named operands. The type parameters below describe checker rules for built-ins. Rite can keep
its language without user generics.

| Form | Rule (**inferred**) |
| --- | --- |
| `assert(condition)` | Requires `Bool`. Evaluate once. For a top-level comparison, record both operands already evaluated and its operator on failure. For a general condition report expected `true`, actual `false` and its source span. The runtime may also use `assert` in production with its normal panic behavior. |
| `expect_eq(actual, expected)` | Same resolved type and ordinary structural equality. Evaluate once each in source order. Prefer a precise expected/actual diagnostic for scalars, optionals, lists, maps, structs and enums. `expect_eq(true, 1)` fails the type check. |
| `expect_approx(actual, expected, abs_tol, rel_tol)` | Four `Float`s. Both tolerances are finite and non-negative. Exact equality first, including equal signed infinities and signed zeros. Otherwise require finite operands and accept `abs(a-b) <= max(abs_tol, rel_tol * max(abs(a), abs(b)))`. Compare scaled relative operands if the subtraction or product would overflow. NaN always fails. Report tolerances and the observed difference. Use an explicit zero for an unused tolerance. |
| `expect_error(call, ErrorKind.invalid)` | The first argument is the direct outcome of one fallible call (`T!` or void `!`), with no `?` or `??`. Handle that outcome as an assertion. A success, a wrong kind or a panic fails differently. Keep the call’s span and message. |
| `expect_ok(call)` | Same shape as `expect_error`. Assert the call completes successfully and yield its payload (or nothing for `!`). Useful for fallible operations returning nothing. Add an observable postcondition when success alone is insufficient. |
| `expect_panic(call, PanicKind.bounds)` | Add after stable language-level panic kinds exist. Evaluate the receiver and arguments before arming the expectation, then evaluate the target call once. Catch only its typed rite panic at the test boundary and assert its kind. A host crash, process exit, error or timeout has a separate result. Restrict its initial form to calls, so setup cannot accidentally satisfy it. |

### Static checks for hollow tests

**Documented.** Van Deursen et al. describe defects specific to test code. tsDetect’s Java/JUnit
rules distinguish an empty body, an unknown test with no assert, and an obvious redundant
assertion with two equal parameters. Panichella et al. found that commonly used tools can disagree
and that manually inspected generated tests sometimes called the subject without observing its
behavior. That study also questions the value of requiring messages when tools already identify
the failing assert. [Refactoring Test Code](https://ir.cwi.nl/pub/4324/04324D.pdf) ·
[tsDetect rules](https://testsmells.org/pages/testsmells.html) ·
[Test smells 20 years later](https://link.springer.com/article/10.1007/s10664-022-10207-5)

**Documented.** Clippy’s `assertions_on_constants` catches constant assertions and `eq_op`
catches obvious identical operands. Ruff’s `PT015` checks always-false pytest assertions and
`PT018` targets composite assertions for clearer failures. Go vet checks patterns such as
misuse of `FailNow` from a goroutine or redundant Boolean operands. These are local lint checks.
Rite needs an explicit relationship between an observation and the production code for a test.
[Clippy lints](https://rust-lang.github.io/rust-clippy/master/index.html#assertions_on_constants) ·
[Ruff PT015](https://docs.astral.sh/ruff/rules/pytest-assert-always-false/) ·
[Ruff PT018](https://docs.astral.sh/ruff/rules/pytest-composite-assertion/) ·
[Go vet analyzers](https://pkg.go.dev/cmd/vet)

**Inferred.** Define a *target* as an explicitly resolved production module. Infer it from the
sibling of a paired suite (`utils.rite` for `utils.test.rite`). Propose optional suite-level
`target utils, parser` declarations naming existing `use` aliases to override that default.
Require target declarations for unpaired integration and direct built-in suites. Calls to test
fixtures and to unrelated imports, including built-ins used for setup, cannot generate target
evidence. Selecting a target identifies the subject. A coverage manifest separately includes
all in-scope production files, even if no test targets them.

**Inferred.** Build the check over the typed control-flow graph before optimization. Resolve the
actual intrinsic and callee. Count reachable test-owned assertion sites, including test helpers
with parameterized summaries, and never give credit for a production assertion incidentally
executed by a target call. Analyze each reachable assertion in this order.

1. **Prove obvious fixed outcomes.** Use the checker’s valid literal folding plus local propagation
   through immutable bindings and primitive operations. Reject true or false if known independent
   of target behavior. Propagate through `and`/`or`, comparisons and copy identities so
   `assert(utils.valid(x) or true)` and `expect_eq(n, n)` fail even when `n` is a stable
   target-derived Int. Keep side effects in the real execution graph. Skip identity rewrites for
   types or operations where equality is non-reflexive or an access may do work.
2. **Track value origin along the paths that can reach the assertion.** A resolved target call
   introduces evidence on returned data, the error/success discriminant, or a receiver/out-place
   it may write. Primitive adapters preserve evidence where the result can depend on the
   operand. Copy and field/index projection carry evidence on the selected value. Whole-object
   equality may observe its fields. A literal, folded test fixture, test-built object, or a
   discarded target return supplies none. A declared constant read alone supplies none. A target value in a tolerance or diagnostic label alone supplies none. Calls
   remain observable even when they receive only literals or a later optimizer could fold them.
3. **Model helpers and control flow.** Summarize test helpers by which inputs and target calls
   influence the return, out-places and any assertion sites. Iterate recursive summaries to a
   fixed point, with an explicit unknown when precision is exhausted. Assignments kill old origins.
   Guarantee eligibility on every modeled incoming path. At a join, any target suffices on each
   path, so results from two different targets can merge if both paths carry evidence. Preserve
   control dependence when a target-derived predicate selects observably different results. Mere
   control dependence of the assertion’s execution gives no credit. Use an explicit failure arm or
   assert the target outcome before branching. Short-circuit and zero-iteration paths count.
4. **Require an executed check.** If a test can only have a conditional reachable assertion, allow
   it to run, but convert any normal completion with zero eligible checks into a test failure.
   A definite absence is a check error. A fallible target call that exits the test with `?` can
   fail the test, and by itself provides zero credits. Runner reset, fixture code, and production
   asserts never increment the observed count.

**Inferred.** Tailor the initial analysis to common code shapes. Use field-sensitive origins for
local structs and literal-index aggregates where practical, parameter return flows for test
helpers, and small per-target mutation summaries for `var self` and later `var` parameters.
Track the version of any field overwritten, so an assertion on a different known field cannot
inherit evidence. An unknown after conservative analysis gets the specific rewrite hint to
bind and assert a concrete result. Defer generic environment and heap taint.

| Example or limit | Treatment (**inferred**) |
| --- | --- |
| `utils.normalize(" A ")` then `assert(1 + 1 == 2)`, or `expect_eq(["x"].len(), 1)` in a utils suite | Reject. A production call elsewhere in the block and work on a test-built fixture do not affect these results. |
| `let got = utils.normalize(" A ")` then `expect_eq(got, "a")` | Accept. Literal input and expected values are ordinary fixtures. `expect_eq(got, reference(" A "))` can use a test-only reference implementation. |
| `expect_eq(utils.DEFAULT_PORT, 80)` | Reject as a constants-only check. Exercise the selected default through the function that uses it. Consider a separate declaration-contract feature only if a real use case requires it. |
| `expect_eq(re.is_match("aaa"), true)` | Accept when `regex` is selected as a built-in target. A built-in's result is observable even for literal arguments. An unrelated built-in call cannot satisfy a paired utils test. |
| `expect_eq(items[0], 1)` following `utils.reorder(var items)` | Accept when a receiver/out-place summary marks that element potentially changed. If summary precision is insufficient, assert an observable target return or restructure to expose the changed place. |
| `expect_eq(fs.read(path)?, "done")` after a void `utils.write(path)!` | With only utils selected, a generic filesystem read does not establish linkage. First support `expect_ok(utils.write(path))` as an outcome check. Later support observer evidence for a write and read of the same tracked resource (or captured target stdout). Avoid blanket credit for any read after any target call. |
| `if utils.valid(x) { assert(true) }`, or `if n > 0 { expect_eq(utils.f(), 1) }` | Reject the first assertion as constant even when a target controls entry. In the second, a run which takes no assertion fails. Table-driven loops remain legal and an empty case list fails the executed-check guard. |
| `expect_eq(f(x), f(x))` or a target result compared to a broad property | Static origin alone cannot establish an independent oracle or a meaningful boundary. Reject provably identical stable reads. For two effectful calls, a determinism check may be legitimate. Let mutation expose insensitive predicates and shared implementation mistakes empirically. |

### Coverage

**Documented.** Coverage.py describes branch coverage as observed source/destination arcs compared
with statically possible arcs. LLVM maps counters to source regions and tracks both outcomes of a
branch region. Inozemtseva and Holmes found only low-to-moderate correlation with test effectiveness
after controlling for suite size in their studied Java programs. Reachability and sensitivity are
separate measurements. [Coverage.py branches](https://coverage.readthedocs.io/en/7.14.3/branch.html) ·
[LLVM mapping](https://llvm.org/docs/CoverageMappingFormat.html) ·
[Coverage study](https://cs.uwaterloo.ca/~rtholmes/papers/icse_2014_inozemtseva.pdf)

**Verified.** The current interpreter walks AST statements and expressions, and their nodes have
source spans. Diagnostics use byte offsets for columns. The plan puts a typed register VM after
the interpreter. [AST](../../src/ast.zig) · [Statement executor](../../src/interp_stmt.zig) ·
[Expression evaluator](../../src/interp_expr.zig) · [PLAN §5](../../PLAN.md#5-architecture)

**Inferred.** Assign dense IDs to executable statement entries and mutation sites from the checked
tree in test mode. Set a bit after entering a site, then project hits to executable lines using
span start locations. A multiline statement contributes its entry line and any separately
instrumented regions. A line with multiple executable sites counts as visited if any was hit.
Include uncalled function locations and unloaded in-scope files as sectioned zeroes with their own
denominator, derived by checking or inspecting definitions in those files without executing them.
Exclude tests, fixture source, built-ins without rite source, comments, blank lines, declarations
without executable regions and synthetic nodes. Treat constant initialization separately from
per-test execution.

**Inferred.** Add branch IDs later for condition true/false, `match` arm selected, loop
entry/exit and short-circuit right side taken/skipped, with normal/error branches where rite
actually dispatches. Define `break` as a recorded exit distinct from a natural predicate false
when the report exposes both. Emit a source span and outcome label for each edge. A process
or worker owns its mutable accumulator and merges by OR, with no atomics in evaluation.
For the tree-walker, use compile-time modes at the evaluator entry if code size fits. Plain
execution builds no coverage map and emits no per-node hook. Compare against a nullable hook
with one predictable branch if specializing duplicates too much machine code. For the register
VM, emit optional hit opcodes or instrumented blocks and keep the same source IDs. The plain
bytecode emits none. Keep mutation selection at precise nodes rather than projected lines.

**Inferred.** For `N` sites and `B` branch outcomes, rounded u64 storage is
`8 * ceil((N+B)/64)` bytes per dense accumulator, plus metadata. At 1,000 sites and 600 outcomes
the bits cost 200 B. A compact 12-byte source map entry (file ID, start and end byte offsets)
adds 19,200 B, plus branch metadata, file/line tables and alignment. Per-test site coverage for
100 tests and 1,000 sites costs 12,800 B for the dense rows. Line/function-wide booleans can
render coverage but lack the granularity for a narrow selection. Invert sparse per-test hits to
candidate lists for large suites. Fall back to coarser safe test selection if a configured index
budget is exceeded. Keep exact hit counts and LCOV export optional until there's a consumer.

### Mutation testing

| Tool | Execution, cost and noise controls |
| --- | --- |
| PIT (Java) | **Documented.** Mutates JVM bytecode, runs a line-coverage/timing baseline and selects fast tests that covered the mutant. Common operators include conditional boundaries/negations, math, increments and return substitutions. It avoids some likely equivalent mutations, including default filtering of common logging calls. Timeout sizing uses baseline duration, and class/JVM lifecycle can add significant cost. [PIT concepts](https://pitest.org/quickstart/basic_concepts/) · [Operators](https://pitest.org/quickstart/mutators/) · [FAQ](https://pitest.org/faq/) |
| cargo-mutants (Rust) | **Documented.** Copies the tree to scratch, checks a baseline and makes one source edit per mutant. Runs a build before the tests and reports failed builds as unviable. Emits return replacements and operator substitutions. Parallel jobs use separate work dirs/build state and can contend for CPU, memory and storage. Exclusion rules can reduce noise. [Execution](https://mutants.rs/how-it-works.html) · [Mutation patterns](https://mutants.rs/mutants.html) · [Build dirs](https://mutants.rs/build-dirs.html) |
| mutmut 3.10.0 (Python) | **Verified.** The pinned wheel generates variants combined with per-function trampolines and runs selected pytest tests. LibCST generation and selection happen before executing mutants. **Documented.** Linux defaults to forking one child per mutant from a pytest-initialized parent. A forkserver and fresh spawn are also available. Optional line or stack-depth filtering and explicit exclusions reduce work. [Pinned package](https://pypi.org/project/mutmut/3.10.0/) · [Configuration and isolation](https://mutmut.readthedocs.io/en/latest/) |
| Stryker (JS/TS, .NET, Scala) | **Documented.** Encodes alternatives in one program and switches by mutant ID. Per-test coverage narrows the run. A mutant evaluated during import or initialization may require a fresh environment and a full suite. Supported operators include Boolean, arithmetic, conditional, literal and block mutations. Can disable known equivalent mutants explicitly and reports no coverage separately. [Mutation switching](https://stryker-mutator.io/docs/mutation-testing-elements/static-mutants/) · [JS configuration](https://github.com/stryker-mutator/stryker-js/blob/master/docs/configuration.md#coverageanalysis-string) · [Operators](https://stryker-mutator.io/docs/mutation-testing-elements/supported-mutators/) · [Equivalent mutants](https://stryker-mutator.io/docs/mutation-testing-elements/equivalent-mutants/) |
| go-mutesting (Go) | **Documented.** Source mutations include arithmetical changes, branch/statement removal and return substitutions. The documented v2 fork supports suite and per-test coverage filters, fail-fast runs and escaped-variant diffs. A `go test` invocation for a changed package carries compile and runner cost. It can blacklist individual mutation hashes. [Original](https://github.com/zimmski/go-mutesting) · [v2 CLI](https://jonbaldie.github.io/go-mutesting/cli/) · [v2 report schema](https://jonbaldie.github.io/go-mutesting/json-outputs/) |
| Gremlins (Go) | **Documented.** Finds mutation tokens in the Go AST, writes mutated sources for runs and rolls them back. It runs coverage first, skips uncovered mutants, supports worker parallelism and derives timeouts from coverage duration. Default operators include arithmetic, conditional boundaries/negation and increment/decrement. `nomutant` directives let users suppress flagged candidates. [Engine API](https://pkg.go.dev/github.com/go-gremlins/gremlins/internal/engine) · [Unleash](https://gremlins.dev/latest/usage/commands/unleash/) · [Operators](https://gremlins.dev/0.5/usage/mutations/) |

**Documented.** Untch, Offutt and Harrold encode mutants into one meta-program so they can be
activated without repeated compilation. Just et al. found mutant detection correlated with real
fault detection after accounting for coverage in the studied Java systems. A mutation run samples
behavior with the operators it applies. [Mutant schemata](https://doi.org/10.1145/154183.154265) ·
[Real fault study](https://homes.cs.washington.edu/~rjust/publ/mutants_real_faults_fse_2014.pdf)

**Inferred.** Start with single, type-preserving edits and keep the actionable ones. Flip
`<`/`<=` and `>`/`>=`, negate conditions, swap `==`/`!=`, replace numeric `+`/`-`, change
range inclusion and `and`/`or`, and substitute selected Bool/Int/optional returns or typed
error kinds. Produce one bounded alternative per site/category initially. Short-circuit or
error changes must preserve typing and still probe any newly reached effects under the same
declared permissions. Defer arbitrary statement deletion, invalid shifts, and broad literal
enumeration. Exclude test code. Defer constant initializers and folded sites until mutations
can rebuild constants and execute a fresh test environment.

**Inferred.** Deduplicate identical checked replacements and prove narrow equivalences only
when both behavior and evaluation effects are preserved. In checked Int arithmetic `x + 0` and
`x - 0` agree and both evaluate `x` once. The analogous Float change can affect signed zero.
Equal outputs for the observed tests are evidence of survival. Report survivors with a small
source edit, the covering tests and an operator-specific hint. Avoid labeling green variants
equivalent based on coverage, benchmark speed, or identical results on a sampled input set.
Keep an explicit future exception for a reviewed mutation ID plus a reason, invalidate it when
that source changes, and show it in totals. Ordinary tests retain their static checks.

**Inferred.** Compare three execution models. Rechecking new source in a fresh process per
mutant is a useful differential oracle with high fixed costs. Checked AST schemata can share an
immutable graph and choose a replacement using one active (site, variant) per test worker.
A worker-local patch to a checked node avoids a guard in the evaluator, and needs writeable
worker-owned nodes, restoration on failure, and attention to caches keyed by AST identity.
A future VM can patch or overlay a typed instruction. Neither shared mutable trees nor a global
active ID works for parallel mutant runs without isolation.

**Inferred.** Baseline tests must pass before mutation. Take per-test site hits during the
baseline, order covering tests by baseline duration with stable ties, stop on first kill and
give each run fresh interpreter state and fixtures. Selection is sound for deterministic,
independent tests if a mutant can only change behavior upon reaching its recorded site. A mutant
may change later paths and coverage, which is expected. For initialization, untracked async
work, effects shared between tests or incomplete coverage mapping, run a conservative superset
or the full affected suite. Treat flaky baseline or worker infrastructure failures as
inconclusive. Set per-test execution and process deadlines, and distinguish language failures,
timeouts and host failures in the report. Add bounded worker parallelism after isolation,
with a memory budget, stable output order and no filesystem races.

## Method

**Verified.** Run `research/testing/bench.sh` from the repo root, or pass `tree` or `mutmut` for
one arm. It sets `ulimit -c 0`, runs builds and benchmarks with inherited
`prlimit --as=1500000000`, pins work to CPU 2 (override with `BENCH_CPU`), and runs arms,
samples and mutation workers serially. The work, Python runtime, virtualenv, fixture outputs
and temporary and download caches live under `.zig-cache/research/testing/`. Compiler and Python
launcher elapsed time is included only when inside the measured commands. Network downloads and
GCC build are outside timed runs. Python’s monotonic clock surrounds GNU time and the commands
it launches. RSS is GNU time’s per-command Linux high-water measurement in KiB, which cannot
sum simultaneously resident processes. [Runner](bench.sh) · [Driver](measure.py) ·
[Pinned environment](mutmut-requirements.txt)

**Verified.** The C17 `-O3` tree-walker builds 1,000 indexed AST sites with one mutation per site.
Odd sites change a branch boundary and even sites change addition to subtraction. An independent
scalar formula produces checksums for 95 tests, each visiting 50 sites on 32 inputs. There are
five covering tests per reached site and 50 sites with no covering test. Some inputs miss the
boundary, and some arithmetic edits are equivalent (`+0` to `-0`). The full modes still run all
tests against uncovered mutants. Selection uses a coverage run from the baseline and runs zero
tests for the uncovered set. The fresh baseline launches the same C binary for each mutant,
rebuilds the toy graph, and recomputes expected values for the cases it runs. It has no parser
or checker. The schema arms build the graph and expected values once per trial. The guard
selects an alternative at the site. The patch arm updates and restores a root node in the
single process. The baseline modes repeat the suite 256 times with and without a hit-bit write
per site visit. Compare matching per-outcome fingerprints and total test executions, rotating
mode order and discarding trial 0 before seven measured fresh parent invocations. [C prototype](tree.c) ·
[Tree samples](results/tree.txt)

**Verified.** The tool comparison generates a 111-line Python module (96 nonblank lines, 16
functions) and 30 tests. It leaves one function untested and omits the exact threshold case in
every tested function. Each trial starts in a fresh fixture directory, runs the full mutmut
pipeline with one mutant worker, and reads `results --all true` outside the clock to compare the
per-mutant statuses. Both modes use the same generated code and pinned tool setup. Fork and
spawn trials alternate order and discard trial 0 before three measured trials each. OS and
package caches remain warm. [Fixture generator](measure.py) · [mutmut samples](results/mutmut.txt)

## Machine

**Verified.** Linux 7.3.7-300.fc45.x86_64, Intel Core i5-12400F, 6 physical cores and 12 logical
CPUs, 15,806 MiB RAM, btrfs, 4,096 B pages. GCC 16.2.1, CPython 3.13.12, pytest 9.0.2 and
mutmut 3.10.0. The outer C benchmark driver used system Python 3.15.2, and the pinned Python
environment was prepared with uv 0.13.13. [Tree metadata](results/tree.txt) ·
[mutmut metadata](results/mutmut.txt)

## Results

**Verified.** The C measurements are below. The 1,000 candidates in every mutation arm produced
787 kills, 163 covered survivors and 50 uncovered mutants with the same outcome fingerprint.
Rates include uncovered classification and baseline trace costs. C figures are per whole
prototype invocation. All modes use one 17,360 B ELF binary linked against the host libc.
The fresh mode launches 1,000 child executables. The shared modes use no mutant child
processes. Individual syscalls and binary size added to rite were unmeasured.

| C mode | Median ms (min–max) | Median peak RSS KiB | Tests run per mutation trial | Candidates/s |
| --- | ---: | ---: | ---: | ---: |
| Fresh process per mutant, full suite, first kill | 1,083.359 (1,052.433–1,094.405) | 2,012 | 56,467 | 923 |
| Shared schema, full suite, first kill | 777.701 (752.849–782.591) | 1,968 | 56,467 | 1,286 |
| Shared schema, selected tests, all selected run | 68.306 (65.524–72.628) | 2,096 | 4,750 | 14,640 |
| Shared schema, selected tests, first kill | 25.716 (23.811–26.373) | 2,096 | 1,602 | 38,886 |
| Worker-local patch, selected tests, first kill | 26.213 (24.766–27.972) | 1,968 | 1,602 | 38,149 |

**Verified.** Selection with first-kill stopping cut test invocations about 35× and wall time
30× against the full-suite schema. First-kill stopping alone cut 4,750 selected runs to 1,602
and gave a 2.7× speedup. The patch and schema variants overlap in elapsed range. The bare test
loop took 358.853 ms median (343.352–383.633), and the coverage loop 361.616 ms
(345.618–381.595) for the same 24,320 test invocations and checksum. The median adds 0.77%
in this toy and the ranges overlap. Peak RSS medians were 2,072 and 2,028 KiB respectively.
One bitmap set per site visit is represented. Branch recording and the size or speed of a
specialized rite evaluator remain unmeasured. [All C samples](results/tree.txt)

**Verified.** mutmut classified the same 176 candidates in both process modes on every run.
135 were killed, 30 survived and 11 had no tests. That is 165 candidates with a selected test.
Reusing the interpreter initialized by the parent made this end-to-end run about 17.7× quicker.
The peak RSS medians are close and do not capture the aggregate child/parent footprint or
copy-on-write sharing. [All mutmut samples](results/mutmut.txt)

| mutmut isolation | Median s (min–max) | Median peak RSS KiB | Candidates/s | Tested candidates/s |
| --- | ---: | ---: | ---: | ---: |
| Fork after initialization | 3.528 (3.506–3.659) | 64,312 | 49.9 | 46.8 |
| Spawn fresh Python per mutant | 62.285 (61.449–65.241) | 64,172 | 2.83 | 2.65 |

**Inferred.** For a 1,000-line rite module, budget in candidates and selected test time rather
than lines. Use
`wall = check + baseline_trace + report + Σ(activation/reset + selected tests until first kill)`.
If the module produces 1,000 candidates, the baseline and report total 50 ms, and activating and
resetting per candidate takes 10 µs, the following are single-worker scenarios. The toy manages
about 39,000 candidates/s because its tests do little work, have no effects, and are tightly
targeted. The mutmut rate includes pytest and process overhead and measures a different workload.

| 1,000 candidates, assumed work (**inferred**) | Approx. wall | Approx. candidates/s |
| --- | ---: | ---: |
| 2 tests at 0.1 ms each per candidate | 0.26 s | 3,850 |
| 5 tests at 1 ms each per candidate | 5.06 s | 198 |
| 5 tests at 10 ms each per candidate | 50.06 s | 20 |
| Full suite of 100 tests at 1 ms each and no early kills | 100.06 s | 10 |

**Inferred.** Treat 200–3,850 candidates/s as a planning range only for the assumed quick
unit workloads. At those assumptions 500–2,000 candidates cost about 0.16–10.07 s.
With effects, broader coverage, or a slow baseline, a run can cost substantially more.
Keep the baseline cost and counts of mutants, selected test invocations, skipped candidates
and timeouts in every report. Compare measured time against these per-phase terms once rite
runs real suites. Real candidate density, compiler/typechecking costs, checker false positives,
line/branch instrumentation cost and code size in Zig, parallel scaling, effect isolation
and time-to-repair for agents remain unmeasured. No timings were collected for PIT, cargo-mutants,
Stryker or the Go mutation tools.

## Decision

### Stages and CLI

**Inferred.** Build the feature in these stages.

1. Discover `*.test.rite` in deterministic path order, execute named `test "name" { … }`
   blocks in source order and check the whole selected suite before running any block.
   Preserve ordinary module imports and public visibility. A suite may import its sibling by
   the same qualified `use` as any other file. Defer test-only private access until users
   need it. Production imports and `rite run` reject `*.test.rite`; neither reaches test code.
   `rite check FILE.test.rite` applies the same static checks as the test runner. Give each test
   a fresh interpreter context, including constants, slots, allocations, output and failure
   state. Run serially with per-test deadlines. Reuse the ordinary permission model when it
   lands. Give tests that need write fixtures a unique scratch directory with bounded cleanup.
   Treat `exit(n)`, even `exit(0)`, as a test failure.
2. Land typed assertion sites and the static and runtime guards in the first runner,
   including `expect_error` and `expect_ok` for fallible calls. Start with simple helper
   summaries, prove fixed predicates and detect missed checks on actual completion. Reject a
   hollow assertion even if the same test includes a meaningful one. Keep diagnostics for
   type errors separate to prevent cascading "no eligible assertion" errors. Add
   `expect_panic` after the interpreter has stable, recoverable language panic kinds.
3. Report uncovered functions and line ranges in ordinary test runs and expose a detailed
   coverage report via `--coverage`. For a directory selection, inventory all production
   `.rite` sources under the chosen root. For a test-file selection, bound the report to its
   sibling, declared targets and production imports. Label a filtered run as partial coverage.
   Report a file never loaded even when source inspection cannot supply a denominator.
   Add branch coverage with source-mapped outcome IDs.
4. Deliver `--mutate` using a shared checked program, per-test site bits and first-kill
   stopping. Start with a small pure operator set. Compare schema and local-patch outcomes to
   full reruns on a differential fixture with known kills, survivors and uncovered mutants.
   Prefer an immutable shared schema first because both C modes measured similarly and sharing
   simplifies isolation. Add workers, initializer mutations and isolated effects after profiling
   real rite projects. Revisit the mutation hook after the register VM, and the reporter after
   the held-out agent repair comparison.

**Inferred.** CLI forms for the first release.

```text
rite test [DIR|FILE.test.rite] [--name NAME] [--json] [--coverage] [--timeout-ms MS]
rite test [DIR|FILE.test.rite] --mutate [--name NAME] [--json] [--timeout-ms MS]
rite check [--json] FILE.test.rite
```

**Inferred.** Default discovery starts at cwd and skips hidden directory trees and duplicate
files reached by aliases. Do not follow symlinked directories during recursive discovery.
An explicit file selects that suite. `--name` matches one exact test name within each
selected file, and the stable key is the relative suite path plus its name. Return a diagnostic
and a failing status when discovery or filtering selects zero tests. Start with a 10 s
per-test deadline adjustable by `--timeout-ms`. Language instruction checks can stop
nonterminating interpreter loops. Deadline enforcement for blocking effects needs the worker
or process boundary as well. Later add `--jobs N` with a memory-aware worker limit.
`--mutate` runs the baseline first and emits coverage in the mutation report. Mutant activation
is private to the runner.

### Exact diagnostics

**Inferred.** Proposed new check diagnostics below all exit with `3` and the suite does not
run. The generic strict comparison checker already rejects `true == 1` as a type mismatch.
Use the new messages for test-specific problems.

| Code / primary span | Message | Fix text |
| --- | --- | --- |
| `E320` test name | This test has no reachable assertion. | Call the module under test and check the result with `expect_eq(actual, expected)` or `assert(condition)`. |
| `E321` assertion | This assertion does not observe the code under test. | Bind a result from the target module, then compare it with an independently chosen expected value. |
| `E322` folded predicate or equal operands | The outcome of this assertion is fixed before the test runs. | Replace the fixed condition with a comparison between an observed result and the expected behavior. |
| `E323` suite or offending target name | This test suite has no resolved target module. | Put the suite next to its production file, or add `target module_name` for the module you import and test. |
| `E324` `test` keyword | Test blocks belong in files ending in `.test.rite`. | Move this block to a sibling `.test.rite` file and import the module it tests. |
| `E325` offending argument to `assert` | An assertion condition must be Bool. | Compare the result to the expected value to produce a Bool. |
| `E325` mismatched operand to `expect_eq` | Actual and expected must have the same type. | Write the expected value in the actual result’s type, or compare a field that already has that type. |
| `E325` offending operand to `expect_approx` | Approximate comparison takes two Float values and two Float tolerances. | Pass Float values and give absolute and relative tolerances. Use `0.0` for an unused tolerance. |
| `E325` handled call in `expect_error` | This check needs an unhandled fallible call. | Pass the fallible call directly and supply an `ErrorKind` value. |
| `E326` duplicate test name | This test name is already used in this file. | Rename this test so `--name` can select it. |

**Inferred.** For `expect_eq(true, 1)` name both types in the diagnostic and use “Compare Bool
with Bool. If you meant to compare a number, use an Int result and an Int expected value.” A successful control path which skips
every eligible assertion fails at runtime with `T001`, “This test finished without checking an
assertion.” Its fix is “Exercise a case that reaches the assertion, or move the assertion
outside the conditional or loop.” Point at the test name and link to the unexecuted assertion
site when available.

### Reports and exit codes

**Inferred.** Human output shows the failure site first with the test name, expected/actual,
a compact source/value diff and a rerun command. With `--coverage`, group missing executable
ranges and branches by file with counts and the denominator. The default summary also calls
out files or functions with no hits. On mutation runs show survivors with the original and
replacement, source location, covering test IDs and fix hint. For a boundary change, the fix
can request an equality case. A survivor establishes that these tests did not detect this
change. An uncovered mutant indicates missing execution. Use explicit statuses for
`killed`, `survived`, `uncovered`, `equivalent` (proved), `unviable`, `timeout` and
`inconclusive`. Report `killed / (killed + survived)` with both counts, and report the other
categories with separate denominators.

```text
utils.test.rite:12:5: FAIL "clamp at maximum"
    expect_eq(got, 10)
    expected Int 10
    actual   Int 11
    rerun    rite test utils.test.rite --name "clamp at maximum"
utils.rite:28-34: untested function normalize
1 failed, 4 passed, 29/36 executable lines reached
```

**Inferred.** `--json` emits versioned, newline-delimited events to stdout, reusing
`file`, `line`, `col`, `end_line`, `end_col`, `code`, `message` and `fix` from check
diagnostics. Paths are relative to the input root, lines and byte columns start at 1,
and end positions are exclusive. Include test and code locations when they differ,
and typed expected/actual values, panic/error kind and stack where relevant.
Encode Ints losslessly as decimal strings and tag non-finite floats. For long
strings and structures, emit the first changed field or index plus a bounded diff
with truncation flags and original sizes. Include per-test stdout/stderr as bounded
fields on failure, with a truncation count, so user output cannot corrupt the event stream.
Conclude with totals and the run exit code, and expose original status categories in
the summary. Do not require an agent to parse a diagnostic string to find operands or a path.

```jsonl
{"version":1,"event":"test_fail","test":{"file":"utils.test.rite","name":"clamp at maximum"},"file":"utils.test.rite","line":12,"col":5,"end_line":12,"end_col":23,"kind":"expect_eq","message":"Values differ.","expected":{"type":"Int","value":"10"},"actual":{"type":"Int","value":"11"},"rerun":["rite","test","utils.test.rite","--name","clamp at maximum"]}
{"version":1,"event":"coverage","file":"utils.rite","executable_lines":36,"hit_lines":29,"missing_lines":[[28,34]],"missing_functions":[{"name":"normalize","line":28}],"partial":false}
{"version":1,"event":"summary","passed":4,"failed":1,"exit_code":1}
```

| Status | `rite test` meaning (**inferred**) |
| --- | --- |
| `0` | Selected tests passed. A requested mutation run completed with no covered survivors. Untested lines and uncovered mutants remain visible. |
| `1` | Test failure, including an unexpected panic, error, timeout, exit or missing executed assertion. Also zero tests selected, or a completed requested mutation run with a covered survivor. |
| `2` | Runner or worker infrastructure failure, or mutation analysis incomplete with a timeout or inconclusive candidate. |
| `3` | Syntax, module or check errors before any selected test runs. |
| `64` | Invalid command-line usage. |

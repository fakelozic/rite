> **Not followed:** this was the roadmap adopted on 2026-12-07. rite went on hold on 2026-12-08 after
> the [worth test](../worth-test/README.md); kept for the record.

# IMPORTANT_PLAN: Data-Driven Roadmap for `rite`

> **Source of truth:** [reviews/tool-call-usage.md](reviews/tool-call-usage.md) — 14,665 real Claude tool calls (11,441 shell commands + 3,276 inline Python snippets) mined across 128 sessions (2026-11-06 to 2026-12-07).
>
> **Status:** Written on 2026-12-07 as the execution plan for post-`merge-6` work. Wait until the current `merge-6` branch lands on `main` before branching agents from this plan.

---

## 1. What the Data Changed

Mining real agent logs overturned several assumptions in [PLAN.md](PLAN.md):

1. **Priority inversion caught (`csv` vs. everyday glue):**
   - `csv` appeared **5 times** in 11,441 commands (0.04%). Move it down the queue.
   - `head`/`tail` + line ranges appeared **7,878 times** (~69%), `2>&1` **3,534 times**, inline Python edits + `sed -i` **2,336 times**, and `filter`/`count`/comprehensions **~1,900 times**.
2. **The #1 problem is context-window budgeting, not just slicing:**
   - `head`/`tail` (6,048), `sed -n` (1,830), and `2>/dev/null` (1,652) exist because an LLM cannot afford to flood its context window. Matching bash (`take`/`drop`) is table stakes; *beating* bash means built-in windowing (`head + "... N omitted ..." + tail`) and command output budgets.
3. **3,276 inline Python calls vs. 256 `Edit` calls:**
   - Nearly 1 in 3 shell invocations dropped into `python3 -c` for file reads (2,395), edits (1,897), JSON (466), comprehensions (297), and regex (280).
   - `rite`'s highest-value role is a **single fast inline tool (`rite -e '...'`)** that replaces `bash + python3 -c + jq + awk + sed + head/tail` and collapses multi-turn tool chains into one call.
4. **Separate universal agent work from benchmarking-month noise:**
   - 1,554 commands named `rite` itself. Stats (`median`/`mean`: 226) and process profiling (`peak RAM`: 210, `wall time`: 311) are partly inflated by benchmarking `rite` this month. Build universal primitives first (Wave 1–2), profiling/stats second (Wave 2–3).

---

## 2. Success Metric: The "Dogfood-20" Benchmark

Before closing this plan, maintain a suite of **20 real, sanitized tasks** taken from the mined command patterns (no local paths or secrets; stored under `tests/dogfood/`):
- 6 file inspection / slicing / grep / tree-search tasks
- 5 programmatic single- and multi-file edit tasks (replacing `python3 -c` and `sed -i`)
- 4 JSON query / transform tasks (replacing `jq` / Python `json`)
- 3 process orchestration tasks (`2>&1`, timeouts, background server start + poll + kill)
- 2 diff / benchmark / formatting summary tasks

Compare **`rite` vs. `bash + python3`** on every task:
- **Agent input tokens** (code written to run the task)
- **Tool-call round-trips** (goal: collapse 3–5 shell calls into 1 `rite` call)
- **Wall-clock latency** (startup + execution)
- **Silent-failure rate** (goal: 0 silent partial edits or swallowed errors)

---

## 3. Work Packages (Ranked by Empirical Impact)

### Wave 1 — Daily High-Frequency Primitives (~16,000+ command hits)

#### WP1: Inline Execution & Stdin (`rite -e`, `rite run -`, `env.stdin`)
- **Evidence:** 3,276 inline `python3 -c` snippets; 136 Python `stdin` reads. Without inline execution, agents must write a temp `.rite` file for every 5-line script.
- **Scope:**
  - `rite -e 'CODE' [ARGS...]` (alias for `rite run -e 'CODE' [ARGS...]`) and `rite check -e 'CODE'`.
  - `rite run - [ARGS...]` to read a script from stdin (errors clearly if stdin is a FIFO/pipe vs. empty; honors existing size caps).
  - **One-liner ergonomics (decision to lock before coding):** If `-e` code has no `fn main`, auto-wrap top-level statements (after leading `use` lines) in `fn main() -> ! { ... }` with accurate line/column mapping in diagnostics. If `fn main` is present, compile as-is.
  - Add `env.stdin() -> Str!` and `env.stdin_lossy() -> Str!` (16 MiB cap, same UTF-8 rules as `fs.read` / `proc`).
- **Touch points:** `src/main.zig`, `src/loader.zig` (virtual `<eval>` / `<stdin>` source provider), `src/stdlib.zig`, `src/lib/env.zig`, `src/lib/readall.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - `rite -e 'print(1 + 2)'` runs cleanly in <5 ms with exit code 0.
  - `rite -e 'use fs; print(fs.cwd())'` works without boilerplate `fn main`.
  - `rite check --json -e '...'` reports accurate spans for syntax/type errors.
  - `RITE_LEAKCHECK=1` passes on normal exit, `?` failure, and panic.

#### WP2: Clamped Slicing, Context Budgeting, Safe Edits & `fields()`
- **Evidence:** `head`/`tail` (6,048), `sed -n 'a,bp'` (1,830), Python/sed edits (1,621 + 715), `cut`/`awk` whitespace split (828 + 188).
- **Important naming guard:** `List.last()` already exists in [src/builtins.zig](src/builtins.zig) and returns `T?`. Do **not** overload `last(n)`—use `take_last(n)` (or `tail(n)`).
- **Scope:**
  - **Clamped list methods (`List[T]`):**
    - `xs.take(n) -> List[T]` — first `n` items (clamped; `n <= 0` gives `[]`, `n >= len` gives copy of all).
    - `xs.skip(n) -> List[T]` — drop first `n` items (clamped).
    - `xs.take_last(n) -> List[T]` — last `n` items (clamped).
    - `xs.slice(lo, hi) -> List[T]` — clamped `[lo..hi]` (`lo`/`hi` clamped to `[0, len]`, `lo >= hi` gives `[]`).
  - **Clamped string & context-window methods (`Str` / `List[Str]`):**
    - `s.take(n) -> Str` / `s.take_last(n) -> Str` — clamped by UTF-8 code points (never splits a multi-byte character, never panics).
    - `xs.window(head, tail) -> List[Str]` (on `List[Str]`) and `s.clip_lines(head, tail) -> Str` — if line count `<= head + tail`, returns all; otherwise returns first `head` lines, a single marker line `... ({omitted} lines omitted) ...`, and last `tail` lines.
  - **Whitespace splitting (`Str`):**
    - `s.fields() -> List[Str]` — split on runs of ASCII whitespace (` `, `\t`, `\r`, `\n`, `\x0b`, `\x0c`), ignoring leading/trailing whitespace (`"  a\t b \n".fields() == ["a", "b"]`, `"".fields() == []`).
  - **Exact-once safe editing (`Str` + `fs`):**
    - `s.replace_once(from, to) -> Str!` — panics on `from == ""` (matching `replace`); fails with `.not_found` if 0 matches, fails with `.invalid` if `> 1` matches (message states exact match count).
    - `fs.replace_once(path, from, to) -> !` — reads `path`, applies `replace_once`, writes atomically via existing `fs_write.zig`. Collapses the 1,621 read-replace-write Python snippets into 1 line.
- **Touch points:** `src/ast.zig`, `src/check_call.zig`, `src/builtins.zig`, `src/stdlib.zig`, `src/lib/fs.zig`, `src/lsp/members.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - Zero panics on empty/short lists or multi-byte UTF-8 strings (`é`, `€`, `🦀`).
  - `replace_once` unit tests cover 0, 1, 2+ matches, overlapping patterns, and empty `from`.
  - `fs.replace_once` preserves atomicity (never leaves partial file on error) and passes `RITE_LEAKCHECK=1`.

#### WP3: Non-Escaping Closures for `filter`, `map`, `count`, `any`, `all`
- **Evidence:** `grep -v` (1,147), `grep -c` (452), Python list comprehensions (297).
- **Current state:** Inline closures already parse, type-check, and evaluate in `List.sort_by_key` ([src/builtins.zig](src/builtins.zig)).
- **Scope:**
  - Reuse the existing non-escaping closure mechanism (no heap upvalues / GC required; stays compatible with the planned register VM):
    - `xs.filter(fn(x) => Bool) -> List[T]`
    - `xs.map(fn(x) => U) -> List[U]`
    - `xs.count(fn(x) => Bool) -> Int`
    - `xs.any(fn(x) => Bool) -> Bool` (short-circuits)
    - `xs.all(fn(x) => Bool) -> Bool` (short-circuits)
    - `xs.find(fn(x) => Bool) -> T?` (short-circuits)
  - Allow `?` inside closure bodies when the enclosing function returns `T!` (or document clearly if fallible closures wait for a follow-up — check how `sort_by_key` handles `?` today and match it consistently).
  - Support nested calls (e.g. `xs.filter(|x| ...).map(|x| ...)`) and maintain `rc.watch` / COW safety so mutating an outer list inside a closure cannot cause UAF.
- **Touch points:** `src/ast.zig`, `src/check_call.zig`, `src/check_expr.zig`, `src/builtins.zig`, `src/lsp/members.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - Type inference infers closure parameter type from `List[T]` and return type `U` from `map` body without redundant annotations.
  - Deeply chained `filter`/`map`/`count` and mutation-during-iteration stress tests pass under `RITE_LEAKCHECK=1`.
  - LSP member completion offers all 6 methods on `List[T]`.

#### WP4: Raw & Multi-Line Strings
- **Evidence:** 786 heredoc file writes, most of 1,621 inline Python edits, plus JSON/regex literal friction already logged in [PLAN.md](PLAN.md) (`{{ }}` escaping).
- **Scope:**
  - **Raw strings:** `r"..."` and delimiter-guarded `r#"..."#` (any matching count of `#`). No escape sequences, no `{expr}` interpolation.
  - **Multi-line strings:** `"""` ... `"""` (interpolated) and `r"""` ... `"""` (raw).
    - Opening `"""` must be followed by a newline (discarded).
    - Closing `"""` indentation defines the common left margin stripped from every non-empty line; an under-indented content line is a clear compile-time syntax error pointing at the offending line.
  - Keep lexer/parser error recovery clean for `rite lsp` and update VS Code syntax highlighting grammar.
- **Touch points:** `src/lexer.zig`, `src/parser.zig`, `src/parse_expr.zig`, `src/lsp/` (if needed), `editors/vscode/syntaxes/`, `SPEC.md`.
- **Acceptance criteria:**
  - Raw regex patterns, JSON documents, and multi-line code templates require zero escaping.
  - CRLF normalization, unclosed literals, and bad indentation emit clear diagnostics (never crash the parser or LSP fuzzer).

---

### Wave 2 — Process Control & Arbitrary-Shape JSON (~5,500+ command hits)

#### WP5: `proc` Merged Stderr (`2>&1`), Stderr Drop, Output Caps & `rusage` Timing
- **Evidence:** `2>&1` (**3,534**), `2>/dev/null` (**1,652**), wall time (311), peak RAM / `VmHWM` (210).
- **Scope:**
  - On `proc.Cmd` (builder methods returning a new `proc.Cmd`):
    - `.merge_stderr()` — in `spawn_child.zig`, `dup2(stdout_pipe, 2)` before `execve` so stdout and stderr interleave in true kernel order inside `out` (`err` is `""`).
    - `.drop_stderr()` — in `spawn_child.zig`, `dup2(/dev/null, 2)` before `execve` so discarded stderr never hits the capture buffer or 16 MiB cap.
    - `.max_output(bytes: Int)` — override the 16 MiB per-stream cap (panic on `< 0`).
  - Enrich `proc.Result` (using `wait4`'s `rusage`, which `spawn.zig` already invokes):
    - Existing fields: `code`, `signal`, `out`, `err`
    - New fields: `elapsed_ms: Int` (monotonic), `user_ms: Int`, `sys_ms: Int`, `peak_rss_kb: Int`
  - Document clearly in `SPEC.md` what `run` / `run_line` / `exec` do with stderr by default vs. `.merge_stderr()` / `.drop_stderr()`.
  - In `time`: add `time.mono_ms() -> Int` and `time.mono_ns() -> Int` using `CLOCK_MONOTONIC` (never jumps backwards on NTP adjustments).
- **Touch points:** `src/stdlib.zig`, `src/lib/proc.zig`, `src/lib/spawn.zig`, `src/lib/spawn_child.zig`, `src/lib/time.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - Chronological ordering test proves stdout and stderr lines interleave in true write order under `.merge_stderr()`.
  - `.drop_stderr()` handles a child writing >32 MiB to stderr without tripping `max_out`.
  - `peak_rss_kb` and `elapsed_ms` match `/usr/bin/time -v` within expected variance on Linux.

#### WP6: Dynamic `json.Value` (Arbitrary-Shape JSON)
- **Evidence:** 500 `jq`/Python/Node JSON shell commands + 466 Python JSON snippets. Typed `json.decode` already works; unknown-shape JSON currently forces workarounds.
- **Scope:**
  - Add `json.Value` type (sealed or tagged enum) representing `null`, `bool`, `int`, `float`, `str`, `array`, `object` (preserving RFC 8259 strictness and `Int` vs `Float` fidelity).
  - `json.parse(text: Str) -> json.Value!` (plus allow `json.decode` into `json.Value` as well, and `json.encode`/`json.pretty` accepting `json.Value`).
  - Ergonomic inspection methods on `json.Value` so agents don't write 15-line `match` ladders:
    - `.kind() -> json.Kind`
    - `.get(key: Str) -> json.Value?` (object lookup; `none` if missing or not an object)
    - `.at(index: Int) -> json.Value?` (array lookup; `none` if out of range or not an array)
    - `.as_str() -> Str?`, `.as_int() -> Int?`, `.as_float() -> Float?`, `.as_bool() -> Bool?`, `.as_list() -> List[json.Value]?`, `.as_map() -> Map[Str, json.Value]?`
    - `.path(expr: Str) -> json.Value?` (simple dot/index path like `"items.0.name"`, optional nice-to-have).
- **Touch points:** `src/stdlib.zig`, `src/lib/json.zig`, `src/lib/json_types.zig`, `src/lib/json_encode.zig`, `src/lsp/members.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - Round-trip differential fuzzing vs. Python `json` (10k+ random nested docs, 0 mismatches).
  - Deeply nested JSON respects existing depth limit and `RITE_LEAKCHECK=1` (0 leaks).
  - Replaces real `jq` queries from the mined logs in <=5 lines of `rite`.

#### WP7: Background Processes (`proc.Child`), `proc.list()`, `proc.kill()`, and `/proc` Verification
- **Evidence:** `pgrep`/`ps` (621), `kill`/`pkill` (355), `cmd &` + wait/kill (155 + 145), `/proc` reads (265).
- **Scope:**
  - **Background process handle (`proc.Child`, sealed):**
    - `cmd.start() -> proc.Child!` — spawns via existing `clone3` + `CLONE_PIDFD` + own process group.
    - `child.pid` (`Int`), `child.wait() -> proc.Result!`, `child.try_wait() -> proc.Result?!`, `child.kill(sig: proc.Signal) -> !`, `child.kill_group(sig: proc.Signal) -> !`.
    - Clean resource teardown: dropping/closing a finished or killed `Child` closes its pidfd and pipes without leaking fds or leaving zombies.
  - **Process inspection & signaling:**
    - `proc.Signal` enum (`term`, `kill`, `int`, `hup`, `usr1`, `usr2`, `stop`, `cont`).
    - `proc.kill(pid: Int, sig: proc.Signal) -> !` and `proc.kill_group(pgid: Int, sig: proc.Signal) -> !` (refuse `pid <= 0` with clear error so `kill(-1)` accidents are impossible).
    - `proc.list() -> List[proc.Info]!` — direct `/proc` scan (no libc, tolerates races where a PID vanishes mid-scan): `{ pid, ppid, name, cmdline, rss_kb, state }`.
  - **Verify `/proc` pseudo-file reads:**
    - Audit `src/lib/readall.zig` + add tests for `fs.read("/proc/self/stat")`, `fs.read("/proc/self/status")`, `fs.read("/proc/uptime")`, and `fs.read_lossy("/proc/self/cmdline")` (where `statx.size == 0`!).
- **Touch points:** `src/stdlib.zig`, `src/lib/proc.zig`, `src/lib/proc_live.zig` (new, <450 lines), `src/lib/spawn.zig`, `src/lib/readall.zig`, `SPEC.md`.
- **Acceptance criteria:**
  - Start a background server, verify it appears in `proc.list()`, send `term`, reap with `wait()`, verify 0 leaked fds (`/proc/self/fd` count unchanged) and 0 leaked values (`RITE_LEAKCHECK=1`).
  - `proc.kill(0, ...)` and `proc.kill(-1, ...)` fail safely with `.invalid`.

---

### Wave 3 — High-Value Utilities (~1,500+ command hits)

#### WP8: `fs.glob`, `fs.temp_dir`, and Unified Line `diff`
- **Evidence:** `diff`/`cmp` (415), `find -name` (158) + recursive tree searches (733), `mktemp` (54).
- **Scope:**
  - `fs.glob(dir: Str, pattern: Str) -> List[fs.Info]!` (or `List[Str]!` — pick one consistent with `fs.walk`): supports `*`, `?`, `**`, `[abc]`, `[!a-z]`; uses `fs.zig`'s fd-relative `O_NOFOLLOW` traversal, sorted deterministically by path.
  - `fs.temp_dir(prefix: Str) -> Str!` — creates unique mode-`0o700` directory under `$TMPDIR` or `/tmp` using `getrandom` + `mkdirat` retry on `EEXIST`.
  - `diff.unified(old: Str, new: Str, context: Int) -> Str` (new built-in module `diff`, or `text.diff`) — linear/Myers line diff returning standard unified diff hunks (`""` when identical), with a work-budget guard on pathological huge files.
- **Touch points:** `src/stdlib.zig`, `src/lib/fs.zig`, `src/lib/glob.zig` (new), `src/lib/diff.zig` (new), `SPEC.md`.

#### WP9: Number/Human Formatting & `List` Statistics
- **Evidence:** `du -h`/`ls -lh` (262), `printf %.2f` / f-strings (175 + 160), `median`/`mean` (226 + 70).
- **Scope:**
  - `Float.fixed(decimals: Int) -> Str` (clamped or panic on negative/excessive decimals; handles `-0.0`, `NaN`, `Inf` cleanly).
  - `fmt` module (or `Int`/`Str` helpers): `fmt.bytes(n: Int) -> Str` (`"1.5 MiB"`), `fmt.duration_ms(ms: Int) -> Str` (`"2.35s"`), `s.pad_left(width, fill)` / `s.pad_right(width, fill)`.
  - Numeric list methods on `List[Int]` and `List[Float]`: `.sum()`, `.min() -> T?`, `.max() -> T?`, `.mean() -> Float?`, `.median() -> Float?` (explicit NaN check, matching `sort()`).
- **Touch points:** `src/ast.zig`, `src/check_call.zig`, `src/builtins.zig`, `src/stdlib.zig`, `src/lib/fmt.zig` (new), `SPEC.md`.

#### WP10: Minimal `http` Client (Research First)
- **Evidence:** `curl`/`wget` = **290 hits**.
- **Scope (2-step per PLAN.md rule 38):**
  1. `research/http/README.md`: measure Zig 0.17.1 `std.http.Client` + `std.crypto.tls` binary size impact, Linux CA bundle discovery (`/etc/ssl/certs/ca-certificates.crt`, `/etc/pki/tls/certs/ca-bundle.crt`, `SSL_CERT_FILE`), timeout/redirect/body-cap behavior, and memory peak.
  2. Build minimal `http` module: `http.get(url)`, `http.post(url, body)`, `http.req(method, url).header(k, v).timeout_ms(n).body(s).send() -> http.Response!` (`{ status, headers, body }`, default 16 MiB body cap, 30 s default timeout).

---

### Explicitly Deferred (Backed by Data)

| Item | Reason |
| --- | --- |
| `csv` module | Only **5 uses** out of 11,441 commands (0.04%). Keep `research/csv/` intact; schedule after Wave 1–3. |
| Image processing (`PIL`: 164) | Specialized media workload; shell out to `magick`/`ffmpeg`/Python via `proc` when needed. |
| Bytecode VM / JIT | Keep all Wave 1–3 designs VM-friendly (non-escaping closures, clean value layouts), but don't block Wave 1–2 on the VM. Saving 3–5 LLM tool round-trips beats saving 20 ms of loop CPU. |

---

## 4. Parallel Execution Schedule (Zero Merge Conflicts)

Several packages touch shared files (`src/builtins.zig`, `src/check_call.zig`, `src/stdlib.zig`, `SPEC.md`). Run agents in these batches so parallel branches stay disjoint:

```text
Prerequisite: land current `merge-6` onto `main` cleanly first.

Batch A (3 parallel agents — disjoint source files)
├── Agent A1: WP4  (Raw & multi-line strings)         → lexer.zig, parse_expr.zig, editors/vscode/
├── Agent A2: WP5  (proc 2>&1, drop_stderr, rusage,   → lib/proc.zig, lib/spawn*.zig, lib/time.zig, stdlib.zig
│                   time.mono_ms)
└── Agent A3: WP1  (rite -e, rite run -, env.stdin)   → main.zig, loader.zig, lib/env.zig

  [Merge Batch A -> main; run ./scripts/check.sh]

Batch B (3 parallel agents — disjoint source files)
├── Agent B1: WP2  (take/skip/take_last/slice/window, → ast.zig, check_call.zig, builtins.zig, lib/fs.zig
│                   fields, replace_once, fs.replace_once)
├── Agent B2: WP6  (Dynamic json.Value)               → lib/json*.zig, stdlib.zig
└── Agent B3: WP7  (proc.Child, proc.list, proc.kill, → lib/proc_live.zig, lib/spawn.zig, lib/readall.zig
                    /proc read verification)

  [Merge Batch B -> main; run ./scripts/check.sh]

Batch C (3 parallel agents — disjoint source files)
├── Agent C1: WP3  (Closures: filter/map/count/any/   → ast.zig, check_call.zig, builtins.zig
│                   all/find)
├── Agent C2: WP8  (fs.glob, fs.temp_dir, diff)       → lib/glob.zig, lib/diff.zig, lib/fs.zig, stdlib.zig
└── Agent C3: WP9  (Float.fixed, fmt helpers, stats)  → lib/fmt.zig, check_call.zig (or split after C1)

  Note: If running C1 and C3 simultaneously, keep C3's stdlib `fmt` module separate from
        `builtins.zig`, or run C3's `List` stats immediately after C1 lands to avoid
        conflicts in `builtins.zig` / `check_call.zig`.

Batch D (Research + Dogfood Gate)
├── Agent D1: WP10 (`research/http/` -> minimal http)
└── Agent D2: Dogfood-20 benchmark suite (`tests/dogfood/`) comparing rite vs. bash+Python
```

---

## 5. Rules & Quality Gate for Every Agent Brief

Include these non-negotiable checks in every agent task prompt:

1. **Base branch:** Branch from `main` (after `merge-6` is merged). Never commit local paths, transcripts, or secrets from the local mining data.
2. **File modularity:** Keep individual `.zig` files focused and under ~650 lines; split new subsystems into dedicated files (`proc_live.zig`, `glob.zig`, `diff.zig`, `fmt.zig`).
3. **LSP boundary:** `src/lsp/` must never import `interp*`, `builtins.zig`, or `stdlib_run.zig` (`scripts/lsp_test.sh` enforces this).
4. **Docs & spec stay in sync:** Update `SPEC.md`, embedded docs (`docs/`), and `src/lsp/members.zig` whenever adding methods or modules.
5. **Memory & crash hygiene:**
   - Run all tests with `ulimit -c 0`.
   - Pass `./scripts/check.sh` including `RITE_LEAKCHECK=1` (0 leaked values on normal exit, `?` errors, and panics).
   - Add regression tests for every edge case (empty inputs, multi-byte UTF-8, negative bounds, NUL bytes, error paths).
6. **Dogfood proof:** Every PR adds at least 1–2 short real-world examples replacing a mined shell/Python pattern from [reviews/tool-call-usage.md](reviews/tool-call-usage.md).

---

## 6. Two Small Design Choices to Confirm Before Launching Batch A

1. **`rite -e` top-level sugar:** Should `rite -e 'print(1 + 2)'` auto-wrap snippets without `fn main` in `fn main() -> ! { ... }`, or require an explicit `fn main()` everywhere? *(Recommended: auto-wrap in `-e` only, keeping `.rite` files strict.)*
2. **Multi-step chain mining (optional 15-min pass):** Before Batch B/C, optionally run one more local analysis on the local mining data to extract the top 10 **multi-command sequences** (where Claude needed 3–5 sequential tool calls) and use those directly as the Dogfood-20 benchmark.

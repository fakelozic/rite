# rite: plan (v3, 2026-12-06, after review by Opus, Sol and Hydrogen)

rite is a strictly checked scripting language for AI agents (and people) running jobs on a Linux PC.
Files are `.rite`, the command is `rite`, blocks use braces, comments are `#` (so `#!/usr/bin/env rite`
works). It learns from Python, Rust, Swift, Go and TypeScript but is a subset or superset of none of
them and runs on none of their runtimes. Implemented in Zig 0.17.1 (assembly only where measured).

## 1. Goal, user, non-goals

- **Main user:** an AI agent operating a Linux PC: inspect the system, move files, run commands,
  process logs/JSON/CSV, automate jobs. Test of every choice: does it let an agent use Linux better,
  more safely, with fewer failed attempts?
- **Priority:** AI first, humans second. Explicit over terse, one spelling per thing, errors that state
  the fix, structured (JSON) output wherever a tool reads it. **But never unreadable for humans**, and
  **sane defaults:** every symbol means what it means in mainstream languages (no surprises like `-`
  for plus). Claude is expected to be the heaviest user, so "what helps Claude most" decides ties.
- **Platform (user decision):** Linux 7.0+ on x86_64 only, no libc. Reviewers noted the features used
  exist from 5.13-6.6; the 7.0+ floor is kept on purpose for simpler code with no fallbacks.
- **Non-goals (for now):** GUI, web, a central package registry, C FFI, other OSes/CPUs, user generics,
  classes/inheritance, async/await, a Go-style M:N scheduler (see section 6).

## 2. AI-first principles

1. **Learnable in context:** spec under ~3,000 tokens, shipped in the binary (`rite spec`); every
   example in it runs as a test.
2. **Familiar shapes:** syntax models already write well; first-try pass rate is measured (section 8).
3. **Checked before anything runs:** no null (`T?`), no implicit conversions, no `Any`, no shadowing.
4. **Errors written for the fixer:** code, exact span, message and a literal fix; `--json` output;
   hints for Python/JS/Rust habits. Every suggested fix is tested by applying it.
5. **Declared effects, enforced by the kernel** (milestone 2, section 7).
6. **Never silent wrong data:** bugs panic loudly; data-dependent failures are errors or optionals;
   every panicking operation has a safe twin that the panic message names.
7. **One format** (`rite fmt`).
8. **Typed data in:** JSON, command output and env arrive as typed values.
9. **Strict, but never painful like Rust (user rule).** Strictness lives in the checker, not in what
   the script writer must type. No lifetimes, no borrow checker, no `&`/`&mut`, no `.clone()` (value
   semantics copies for you), no `.unwrap()` chains, no trait bounds or turbofish, no fighting the
   compiler: every error comes with the fix. Types are inferred inside functions; only function
   signatures and empty collections need them.
10. **Really well documented, built in (user rule).** The runtime carries full human docs:
   `rite --docs` (alias `rite docs`) opens them in the browser, offline (section 5b). `rite spec` stays
   the compact text version for agents.
11. **Fix Python's problems:** every Python issue met in real work is logged in
   `notes/python-issues.md` with what rite does about it.

## 3. Language decisions

| Area | Decision |
|---|---|
| Types | `Int` (i64), `Float` (f64), `Bool`, `Str` (UTF-8), `List[T]`, `Map[K, V]` (insertion order; keys Int/Str/Bool), `T?`, structs, enums with payloads. v0.1 adds `Bytes`, `Set[T]`, tuples (multiple returns), a closed `Json` enum, type aliases. Nested optionals: forbidden; `Map[K, V?]` disallowed until defined |
| User types | structs + methods + enums + `match`, Go/Rust style; no classes. v0.1: struct field defaults |
| Semantics | **value semantics** everywhere: assigning, passing, iterating copies (snapshot); the VM uses refcount + copy-on-write; a `for` loop walks a snapshot |
| Mutability | `let` never changes; `var` may change in place. Methods that change their struct: `fn m(var self)`. v0.1: `var` parameters with a call-site marker (`add_all(var names)`) and an exclusivity rule; a warning when a copy is changed and never written back |
| Errors | **Rust-strict, user requirement: a program with any unhandled error does not run.** `-> T!`, `fail("msg")`, `?` (pass it up), `??` (lazy default), `match ok/err` (Go-style explicit handling). Errors carry a closed **kind** (`NotFound`, `PermissionDenied`, `Exists`, `InvalidData`, `Timeout`, `ProcessFailed`, `Other`, ...) plus message and context. An unhandled fallible call is a check error (E142), never a warning |
| Loops | **Go-style, one keyword (user decision): `for` only, no `while`/`do-while`.** `for { }` forever, `for cond { }`, `for i in 0..n { }`, `for x in xs { }`, `for (k, v) in m { }`, with `break`/`continue`. `while` gives a check error whose fix says `for cond { }` |
| Bugs vs errors | panics (exit 2 for now) with file:line:col, a stable panic kind and a folded trace for: index out of range, `m[k]` missing key, overflow, division by zero, failed `assert`. Safe twins: `xs.get(i) -> T?`, `m.get(k) -> V?`, `pop() -> T?`, `s.take(n)` |
| Numbers | no Int/Float mixing. **Sane defaults: `/` and `%` work like Go, Rust, C, Swift and Java**: Int / Int is Int (truncates toward zero), Float / Float is Float, `%` is the remainder. **`//` is removed** (it is a comment in most brace languages); writing it gives a check error with the fix. Division by zero panics. `Int(x)` truncates toward zero, panics on NaN/inf/out of range. v0.1: `0o755`, bitwise ops, `abs/min/max/round`. The AI test still measures the Int `/` average mistake (`total / count`) |
| Strings | `"{expr}"` interpolation; `len()` bytes; `s[a..b]` byte range, panics on a cut character (safe twin `take`); `upper_ascii`/`lower_ascii`. v0.1: raw `r"..."` and multi-line `"""..."""`, `split_whitespace()`, format specs `{x:.2}` `{s:<20}`; `to_int()`/`to_float()` return `T!` with a message saying why |
| Expressions | v0.1: `if` as an expression; closures only as arguments to built-ins (`map`, `filter`, `any`, `all`, `find`, `count`, `sort_by_key`), capture by value, can't escape |
| Names | no shadowing; sibling scopes may reuse a name; module names live in their own namespace |
| Printing | top-level Str raw; containers as rite literals; Floats like Python repr. v0.1: `eprint`, `json.encode` |
| Exit codes | 0 ok, 1 error reached main, 2 panic, 3 check/syntax error, 64 usage; v0.1 adds `exit(n)` and revisits these numbers so they don't collide with user codes |
| Config files | **decided when the first one exists (user decision)**; machine output is JSON |
| Not in v0/v0.1 | user generics, interfaces, `match` as expression |
| Your own modules | built (2026-12-06, §10): a file is a module; `use "./x.rite"` (`as` to rename), qualified names, `pub`, paths relative to the file, cycles refused (SPEC "Modules") |

## 4. Status

Built (about 12,000 lines of Zig, 2026-12-06): lexer, parser with recovery (E000-E035), interned
types, diagnostics (text + JSON), checker (E101-E305), reference interpreter, modules (`use
"./x.rite"`), CLI (`run`, `check`, `spec`, `--docs`, `--json`, `lsp`), built-in modules `fs`, `env`, `hash`,
`proc`, `time`, `json` (Linux syscalls, no libc), embedded docs with a page per error code, a language server (`rite lsp`, `src/lsp/`), VS Code
extension (grammar, snippets, language client). Gate: unit tests, 62 case programs, module
programs, 236 doc examples, process tests, stress tests, the language server, docs server and UI,
crash fuzzers. Pushed to `main` up to the review
fixes (0d57281); A2, modules, L1, L1b and L2 are local until checkpoint 2's code review.
Code layout (user: "not bloating one file"): one job per file, none over ~650 lines. The checker
is `check.zig` (shared state, entry points) plus one file per pass (`check_decl`, `check_stmt`,
`check_match`, `check_expr`, `check_call`, `check_hints`); the parser is `parser.zig` plus
`parse_decl`, `parse_stmt`, `parse_expr`, with tests in `parser_test.zig`; the library is
`src/lib/` (one file per module plus `ctx`, `spawn`, `proc_start`, `civil`, `zone`) and
`src/stdlib.zig` holds its signatures. A pass calls the others as `c.name(...)` through aliases
in the struct (`pub const checkExpr = @import("check_expr.zig").checkExpr;`).
Memory (2026-12-06): refcount + copy-on-write is built in the reference interpreter (`rc.zig`;
the interpreter split into `interp`, `interp_stmt`, `interp_expr`, `interp_place`). The gate runs
with `RITE_LEAKCHECK=1` (any value never freed fails the run) and `stress_test.sh` (time and
peak-memory budgets).

## 5. Architecture

```
source → lexer → parser → AST → checker → reference interpreter (oracle, + runtime type monitor)
                                        → compiler → typed register bytecode → VM (milestone 5)
```
- Static binary, no libc, start-up ≤ 2 ms.
- **Memory:** refcount + copy-on-write for List/Map/struct/Str. Value semantics means no cycles, so no
  tracing GC. Mutation through a place detaches shared storage from the root down. Last-use moves
  avoid needless copies. The oracle gets real freeing before milestone 2 (100 MB inputs).
- VM is **stackless** (frames on the heap), so tasks need no native stacks or assembly.

## 5b. Built-in docs (`rite --docs`)

- **What:** a full guide and reference for people: getting started, a tour, every language feature,
  every error code with its fix, every standard-library function, how-tos for common Linux jobs
  ("parse `df` output", "walk a directory", "run a command safely"), and rite for Python users.
- **How it opens:** the docs are embedded in the `rite` binary (compressed, no network, no CDN).
  `rite --docs` writes them once per version to `~/.cache/rite/docs/<version>/` and opens
  `index.html` with `xdg-open`; `rite --docs errors/E142` opens a page directly; `--print-path` just
  prints the path (for headless use).
- **UI/UX:** human first, fast and calm. A sidebar with sections and an always-visible search (`/` to
  focus, results as you type, works offline), readable type at a comfortable line length, light and
  dark mode following the system, code with syntax highlighting and a copy button, every example
  showing its output, error pages showing the bad code, the message and the fix side by side,
  keyboard navigation, previous/next links, works on a phone screen. No frameworks; small hand-written
  HTML/CSS/JS so the whole site stays a few hundred KB and opens instantly.
- **Source of truth:** docs are written in Markdown in `docs/` and turned into HTML at build time by
  a small Zig tool. Every code example in them is run by the test suite, and its shown output must
  match. Every error code has a page, and a test fails if one is missing.
- **When:** the docs site skeleton and generator in milestone 1b, growing with every milestone. Gate
  for each milestone: every feature it adds is documented, every example passes, and the site is
  reviewed for UI/UX (screenshots in light/dark, desktop/phone).

## 5c. Editor support: VS Code extension (user request)

- **Step 1 (milestone 1b):** `editors/vscode/`: the `.rite` language (comments `#`, brackets,
  auto-closing, indentation), a TextMate grammar for highlighting (keywords, types, strings with
  `{expr}` parts, numbers, comments), and snippets (`fn`, `for`, `match`, `struct`, `enum`).
- **Step 2 (now, user request 2026-12-06; replaces the old steps 2 and 3): `rite lsp`**, a language
  server in the runtime binary (`src/lsp/`, never imports `interp`, never runs user code), and a
  VS Code client. Plan text-reviewed by Opus, Sol and Hydrogen (reviews/lsp-plan-review-*.md); all
  three agreed on the points below.
  - **v0 features:** live diagnostics (full sync, re-check on every change, publish `[]` when clean
    and on close, `source: "rite"`, fix text appended when present); hover with the type (fenced
    `rite` markdown, nothing for invalid types); go to definition (fns, types, consts, locals,
    params, fields, methods, variants); document symbols (full-decl `range`, name `selectionRange`);
    completion of keywords and names in scope only. **Deferred:** member completion after `.`
    (needs a methods table and a design for half-typed code), rename, format, edit code actions,
    workspace features, semantic tokens.
  - **Broken code:** the parser gets decl-level recovery when run for the editor (skip to the next
    top-level `fn`/`struct`/`enum`/`const`), but only the first syntax error is published (one
    mistake, one error). The checker gets an `analyze` entry that keeps types and a name index
    (use -> decl span, locals by (fn, slot), scope ranges) even when there are errors. Ordinary
    input must never panic: fix the struct/enum same-name crash first; a prefix test runs
    parse + analyze + index + hover on every prefix of every example file. Zig panics can't be
    caught: the server dies and VS Code restarts it; ship ReleaseSafe.
  - **Protocol:** positions in UTF-16 (what VS Code offers; UTF-8 if offered), one line table per
    version, clamping; framing reads exactly `Content-Length` bytes with a size cap, headers
    case-insensitive; no debounce or poll: handle every buffered message, then check dirty documents,
    then block on read; `std.json` with `ignore_unknown_fields`, strings copied out of the frame;
    responses always carry `result` (null allowed) or `error`, `id` echoed as given; lifecycle per
    LSP 3.17 (`-32002` before initialize, `-32600` after shutdown, `-32601` unknown, `$/` ignored,
    exit code 0/1, EOF = exit); stdout only protocol, flushed per message; one arena per document
    version. No `codeDescription.href` (the docs server isn't always running).
  - **Extension:** TypeScript client (TypeScript 7, `vscode-languageclient` 12, esbuild bundle, `vscode` external,
    `vsce package --no-dependencies`), server `{command: rite.path, args: ["lsp"]}` without a transport;
    checks the binary before starting (one message with "Set path", highlighting keeps working);
    `rite.path` (fallback `~/.local/bin/rite`), `rite.trace.server`; restart on path change; commands
    "Run file" (needs Workspace Trust), "Open docs", "Explain error" (both through one
    `rite --docs --no-open` server the extension owns, opened with `env.openExternal`), "Restart
    language server".
  - **Tests:** the server takes a `*std.Io.Reader`/`*std.Io.Writer` and is driven in-process in unit
    tests (split/merged frames, lifecycle, UTF-16 with `é € 🦀` and CRLF, two documents, close);
    `scripts/lsp_test.sh` smoke-tests the real binary; the VS Code end-to-end test is opt-in
    (needs a download and a display): isolated profile, xvfb, `prlimit --core=1:1`.
  - **Build pieces (one at a time, each checked before the next):** A1 checker prep (crash fix,
    full-decl spans, `analyze`); A2 parser recovery + prefix test; B name index, hover,
    definition, symbols (pure functions); C server + `rite lsp`; D extension client; E docs.
    **Status (2026-12-06): A1, A2, B, C, D and E done** (see §10).
- Tested in an isolated VS Code profile (`--user-data-dir`, `--extensions-dir`); installed into the
  user's VS Code (they asked, 2026-12-06), settings changed only when they ask.

## 6. Concurrency (milestone 7)

- **User decision: OS-thread pool first.** `scope { spawn f() }` waits for its tasks; `parallel for`;
  results returned explicitly. Error policy: an unhandled child error cancels siblings, joins all,
  then propagates. Cancellation kills child processes. Deterministic test scheduler.
- Values crossing threads are deep-copied or carry atomic refcounts (proof required for any
  shortcut). Channels and `select` come after the basics work.
- Go/Tokio-style M:N scheduler, io_uring and an assembly context switch: **only if a benchmark shows
  the need**, on top of the stackless VM.

## 7. Linux library + effects (milestone 2)

- Modules: `fs`, `proc`, `json` (decode into declared types), `env` (args, vars), `csv`, `regex`,
  `hash`, `time`; `Bytes` for non-UTF-8 data; streaming line reads for large files;
  `fs.write_atomic` (write temp + rename) instead of a general `atomic { }`.
- **First library (2026-12-06, user: real tasks vs Python and JS soon):** built in three pieces,
  L1 `fs` `env` `hash` + error kinds + `eprint`/`exit`; L2 `proc` `time`; L3 `json`. Effects (`allow`)
  come after the real-task test. API (every call that can fail returns `T!`):
  - **Error kinds:** `e.kind` is the built-in enum `ErrorKind { not_found  permission  exists
    not_dir  is_dir  invalid  failed  timeout  io  other }`; `match e.kind { not_found => ... }`.
    `fail(msg)` makes kind `other`. Messages name the path or command.
  - **fs:** `read(p) -> Str!` (UTF-8 checked, kind `invalid` otherwise), `lines(p) -> List[Str]!`,
    `write(p, s)` (atomic: temp file + rename, keeps the mode), `append(p, s)`, `exists(p) -> Bool`,
    `info(p) -> fs.Info!` {path name kind size mtime mode}, `list(dir) -> List[fs.Info]!` (sorted by
    name), `walk(dir) -> List[fs.Info]!` (recursive, sorted, never follows symlinks),
    `mkdir(p)` (with parents, ok if it exists), `remove(p)` (file or empty dir), `rename(a, b)`,
    `copy(a, b)`; paths: `join(a, b)`, `base(p)`, `dir(p)`, `ext(p)`, `cwd()`. `fs.Kind` is
    `file dir link other`. Paths are Str.
  - **env:** `args() -> List[Str]` (after the script), `get(name) -> Str?`, `home() -> Str`.
  - **hash:** `sha256(s) -> Str` (hex), `sha256_file(p) -> Str!` (streamed).
  - **Built-ins:** `eprint(x)` (stderr), `exit(code)` (0-255; ends the program, deferred output flushed).
  - **proc (L2):** argv lists only, never a shell. `run(argv) -> Str!` gives stdout and FAILS on a
    non-zero exit (kind `failed`, message has the command, code and stderr's last lines);
    `exec(argv) -> proc.Result!` {code out err} never fails on a non-zero exit, only when it can't
    start (kind `not_found`); `run_in(dir, argv)`; a timeout form `run_for(argv, ms)` (kind `timeout`).
  - **time (L2):** `now() -> Int` (Unix seconds), `now_ms() -> Int`, `iso(t) -> Str` (UTC),
    `local(t) -> Str` ("2026-12-06 14:03:00", local zone), `sleep(ms)`, `parse_iso(s) -> Int!`.
  - **json (L3):** `json.decode(text)` returns the type the context asks for (`let c: Config =
    json.decode(s)?`): structs by field name, `T?` fields may be missing or null, extra keys ignored,
    List/Map/Int/Float/Bool/Str; a mismatch fails with kind `invalid` and the JSON path (`.items[3].size`).
    No annotation is a check error with the fix. `json.encode(v) -> Str` and `json.pretty(v) -> Str`.
- **Changes from reading real implementations (2026-12-06, research/sources/proc-fs.md and
  json-and-tasks.md, local):**
  - **fs (L1b):** `write`/`copy` fsync the file and the directory, delete the temp file on any
    error; `rename` never moves into a directory, and across filesystems fails `invalid` with the
    fix "fs.copy + fs.remove"; `exists -> Bool!` (permission/loop are errors, not false); `join(a, b)`
    with an absolute `b` fails; `copy` copies regular files only, refuses the same file and a
    directory target; `walk` fails naming an unreadable directory, depth cap 256; new
    `remove_tree(p)` (directory fds, never follows links, refuses `/` `.` `..` `$HOME` and a symlink
    root, ok if missing); `chmod(p, mode)`; `read_lossy(p)` and `lines_lossy(p)` (bad bytes become
    U+FFFD, for logs); `read` caps at 1 GiB (kind `io`); `fs.Info` gains `inode`, `links`, `target: Str?`;
    `ErrorKind` gains `loop`, `busy`, `no_space`, `not_empty`. Skipped as rare: chown as root, xattrs,
    mount boundaries.
  - **proc (L2):** a builder instead of option combos: `proc.cmd(argv)` then `.dir(p)`,
    `.timeout_ms(n)`, `.input(s)`, `.env(k, v)`, ending in `.run() -> Str!` / `.exec() -> proc.Result!`;
    `proc.run(argv)` / `proc.exec(argv)` stay as shorthands; `run_line` drops one trailing newline and
    fails on more than one line. PATH is searched in rite (empty/relative entries skipped; default
    `/usr/local/bin:/usr/bin:/bin`); `dir` checked first and named; a missing `#!` interpreter is named;
    ENOEXEC is `invalid` ("missing #! line?"), never retried through a shell. stdin is /dev/null
    unless `.input`. stdout and stderr are read together (poll), capped at 16 MiB each (kill + `io`);
    the `failed` message carries the last ~20 lines of stderr. `proc.Result {code signal out err}`.
    Output is UTF-8 checked (`invalid` with the offset). Each child gets its own process group and
    PDEATHSIG; the child resets signals and closes fds above 2; started with clone3 + pidfd and always
    reaped. Timeout: TERM to the group, 2 s, KILL, then at most 1 s for the pipes to close.
  - **json (L3):** strict RFC 8259 (no comments, trailing commas, NaN); one BOM skipped; lone
    surrogates fail; depth 512; keys match exactly; unknown keys ignored; duplicate keys fail; `T?` is
    `none` when missing or null, a required field missing or null fails; Int takes only integer syntax
    that fits (no `1.0`, no `"1"`); Float rejects overflow; enums without payloads from their name;
    first error only: `json: .items[3].size: expected Int, got string "12" (line 4, column 17)`.
    Encode: declaration order, insertion order, `none` -> null, shortest round-trip floats, NaN/Inf
    make `json.encode -> Str!` fail with the path; `pretty` indents by 2.
  - **AI test:** the 15 real tasks in research/sources/json-and-tasks.md, in a throwaway `$W` with
    `HOME=$W/home`, no network, bubblewrap; fixtures from a seed, hidden checks on a fresh fixture;
    scored first-try pass, pass within 3 repair rounds, silent wrong output (worst, counted apart),
    errors caught before running, runtime/memory, start-up; same prompt per language, fresh sessions,
    >= 5 trials, 2 models, 8 dev + 7 held-out tasks.
- **Effects, honest model:** `allow read|write|run|net` lines. Literal paths are checked statically;
  computed paths are checked at run time (`openat2` with `RESOLVE_BENEATH`). Landlock + seccomp are
  installed at start-up, before any thread exists, as the backstop. `allow run` implies the system
  paths a program needs to start (loader, libraries). Commands that act outside the sandbox (`sudo`,
  `systemctl`, `docker`) are their own class that must be allowed by name. Network rules are per TCP
  port (what Landlock can enforce). `rite effects --json` lists what a script may touch.

## 8. Correctness

- **Checker soundness:** the oracle checks every runtime value against the type the checker gave it;
  a generator of well-typed programs; mutation-based negative tests; coverage fuzzing of the parser
  and checker; every error code tested, including applying its fix.
- **Two engines:** oracle and VM must agree on stdout, stderr and exit code for every case and every
  generated program (replayable seeds); plus independent expected outputs, since both share one checker.
- **Memory:** leak-balance checks after repeated nested mutation, drops and failures; asymptotic tests
  that catch accidental O(n²) copying.
- **AI test from milestone 1b on:** fixed models (at least 2), fixed prompt (`rite spec` only), held-out
  tasks, several fresh trials, compared with a Python baseline. Scored: first-try check pass, correct
  output, repair rounds. Target set after the baseline; counts published with denominators.

## 9. Milestones and gates

1. **Core** (done): spec v0, lexer, parser, checker, oracle, CLI. t10 correct.
1b. **Hardening + measurement:** SPEC.md brought in line with this plan and doc-tested; code review by
   Opus, Sol and Hydrogen and its fixes; `check.zig` split; a test per error code with fix applied;
   runtime type monitor; parser/checker fuzzing; AI test harness and Python baseline; docs generator,
   site skeleton and `rite --docs`, with the v0 language and every error code documented; VS Code
   extension step 1 (highlighting).
   Gate: `scripts/check.sh` green, every code tested, 24 h fuzz without a crash, baseline recorded.
   **First code push after this gate.**
2. **Complete the language** (user decision 2026-12-06, the next work after checkpoint 3): the
   rest of the library (`csv`, `regex`), permissions (`allow` effects, §7), the v0.1 language
   additions (§3), raw strings, a dynamic `json.Value`, built-in testing (right after `regex`; user
   2026-12-06: `rite test` runs `test "name" { }` blocks in `*.test.rite` files; the tool must reject
   hollow tests: "i don't want ai to check true == 1 and pass the test": no-assertion and
   constant-only tests are check errors, untested code is reported, mutation testing shows tests
   that pass whatever the code does), thread pool concurrency (§6; user decision
   2026-12-06: "yeah lets do multithreading"), and the rest of 1b/2. Packages: local `use` of files
   and folders only for now; fetching other people's packages comes later, the Go way (user
   2026-12-06: "i want the go way to do it no caro or npm too big fo me"), see §10.
   Gate: all 11 bench tasks plus held-out Linux tasks; escape tests pass; `parallel for` over
   commands scales with cores, no orphans after cancellation, deterministic-scheduler tests; AI test ≥ Python baseline on
   correct output within 3 repair rounds. No measurement or VM work before milestone 3 (the user:
   "spec freeze will be good point to measure not before").
3. **"Spec freeze" point = the language is complete.** Nothing is actually frozen: breaking changes
   stay allowed (no editions yet, §10). Here feature work **pauses for a research phase**: read
   papers, clone and study language runtimes (experimental ones too), build small prototypes and
   measure them on rite's benchmarks, then pick the design on evidence. There is no legacy code to
   protect, so value representation, memory, the VM and the compile tier may be redesigned freely.
4. **Measure everything**, from triggering `rite` to the process ending: every phase of every path,
   off by default and about free when off. CLI: process start, load, lex, parse, check, run, exit
   (time and memory per phase). LSP: frame read, JSON parse, analyze (load/parse/check), the feature
   (e.g. completion), JSON write, and the client-side round trip in the extension. Then benchmarks
   against Python, Bun, Lua 5.4, LuaJIT and Go (Go is a stretch aim). Baseline (2026-12-06,
   10M-iteration int loop): rite tree-walker 0.29 s / 2.1 MB; Python 0.53 s / 10 MB; Lua 5.4
   0.07 s / 3 MB; LuaJIT 0.02 s; Bun 0.01 s / 31 MB.
5. **VM:** stackless, typed registers, RC + COW (or what the research phase picks). Gate: matches the
   oracle everywhere; zero leaks; start-up ≤ 2 ms; check + run of a 1,000-line script ≤ 15 ms;
   agent-shaped benchmarks (100 MB log, 50 MB JSON, 10⁶ files, 1,000 processes) **faster than
   Lua 5.4, with the lowest peak memory of the runtimes compared** (Python, Bun, Lua 5.4, LuaJIT;
   Go as the stretch aim). The goal, in the user's words: "if we can't make it fastest while taking
   lowest resources not point in making".
6. **Machine-code tier**, after the VM: a JIT and ahead-of-time compilation (user 2026-12-06: "i
   really want to beat bun as runtime and make it the best scripting language compared to python
   and js. We will add jit and ahead of time compilation someday"). Gate: faster than Bun on the
   benchmarks, with rite's lower start-up time and memory kept.
7. **Optional speed work** (M:N, io_uring, assembly) only with a benchmark that shows the need.

## 10. Decisions log

- 2026-12-06 plan review (Opus, Sol, Hydrogen at extra high; reviews kept locally): milestones
  reordered; error kinds; safe twins; honest effects model; v0.1 language gaps; stronger tests.
- User decisions: Linux 7.0+ kept; thread pool first; config format decided when needed; push only
  after thorough tests.
- User direction (same day): readable for humans, sane defaults, Go-style `for` only (no `while`),
  Rust-strict errors (unhandled error = does not run). From "sane defaults": `/` works per type like
  Go/Rust and `//` is dropped, replacing the earlier "decide `//` from the AI test".
- User decision (same day): source files end in `.rite`, not `.rt` (icon themes show `.rt` as R, and
  `.rt` is also RealText). `rite PATH` runs a file when PATH ends in `.rite` or contains a `/`, so
  extensionless `#!/usr/bin/env rite` scripts work. Reviews and notes stay local (gitignored).
- Built (milestone 1b): `for` only (`while` = E030 with the fix); `/` truncates on Ints, `%` takes
  the sign of the left side on Ints and Floats, `//` = E031 (and E032 when used as a comment);
  `pop() -> T?`, `xs.get(i) -> T?`, `sort_by_key(|x| key)` (stable, keys computed once),
  `upper_ascii`/`lower_ascii`. Nested optionals are check errors, including `List[T?]` (it would make
  `xs.get(i)` a `T??`), which follows from "nested optionals: forbidden" above.
- Built (milestone 1b): every error code has a page `docs/errors/E###.md` with a wrong example
  (`rite error=E###`, must report that code and nothing else) and the fixed program (must check and
  run). `scripts/doc_examples.sh` checks all of them and that every code the compiler emits has a page;
  it runs in `scripts/check.sh`. Every diagnostic now carries a fix (lint + a unit-test helper that
  fails on a fix-less diagnostic). One mistake gives one error: an undeclared name is reported once,
  `const X = none` gives only E104. E165 is retired (it can't happen since `/` works on Ints).
- Built (milestone 1b): `rite --docs [PAGE] [--print-path]` (also `rite docs`). `tools/docgen` turns
  docs/*.md, SPEC.md and every error page into a static site at build time, running each example
  through the real checker and interpreter (pages show real messages and real output), and `rite`
  embeds it (uncompressed for now: ~600 KB; compress if it grows). Unpacked per content hash into
  `$XDG_CACHE_HOME/rite/docs/<id>/`, older copies removed, opened with `xdg-open`. Pages: Welcome,
  Getting started, The rite command, Language reference (SPEC.md), Error codes (+104 pages), Coming
  from Python. Search (`/`, Ctrl+K), light/dark/system theme, phone drawer, copy buttons, "on this
  page". `scripts/ui_test.sh` (headless Chromium via playwright-core) checks search, theme, menu,
  copy, script errors on every page and every link/anchor; it runs in `scripts/check.sh`.
- Built (milestone 1b): VS Code extension step 1 in `editors/vscode/` (language config, TextMate
  grammar with 176 grammar assertions passing, snippets, file icon), built by a delegated agent and checked.
  Installed into the user's VS Code on request (2026-12-06, `.vsix` via `vsce package`).
- Changed (2026-12-06): `rite --docs` serves the site on 127.0.0.1 (port 7483, else a free one)
  from the embedded bundle and opens `http://` with `$BROWSER` or `xdg-open`; Ctrl+C stops it.
  Why: `xdg-open file.html` went to the HTML-file app (Brave) instead of the default browser (Zen),
  and a Flatpak browser gets only the one file it is handed, not the CSS, JS and other pages next to it.
  `--print-path` still writes the files to the cache for tools; `--no-open` serves without a browser.
  `scripts/serve_test.sh` (in check.sh) covers it.
- Decided (2026-12-06, user asked how packages work; chose "after the LSP"; asked which design is
  better, I recommended this one): **a file is a module.** `use "./util.rite"` makes `util`; every
  use is qualified (`util.slug(x)`), so each name shows which file it comes from. Only `pub` items
  are visible outside a file. Paths are relative to the file that writes them (never a search path
  or the working directory), no config file, cycles are a check error. Built-in modules stay bare
  (`use fs`). Rejected: Go-style folder = package (unrelated scripts in one folder would join one
  package; you can't tell which file a name is in) and JS-style named imports (bare names hide where
  they come from; renaming syntax). Packages from other people (fetching, versions): later, the Go
  way (2026-12-06, see §9 milestone 2): no central registry or npm/cargo-style package manager.
- Built (2026-12-06): library piece L1 (§7): `use fs`/`use env`/`use hash`, `ErrorKind` and
  `e.kind`, `eprint`, `exit`. The checker types module calls from a data table (`src/stdlib.zig`);
  `src/stdlib_run.zig` runs them with raw Linux syscalls, so each errno becomes a kind. Choices the
  API left open: `exists`/`info`/`walk` never follow symlinks (top folder of `list`/`walk` may be
  one), `write` follows a symlink to its target, `walk` is pre-order with names sorted per folder
  and excludes the root, `list(".")` paths are bare names, a non-empty folder is kind `exists`,
  `cwd()` and `home()` panic when the system can't answer, `exit` has type `Never` (code after it
  is E131). Arguments after FILE go to `env.args()`; options only before FILE.
- Built (2026-12-06): L1b (the fs list in §7) plus three fixes from the L1 trial: patterns may
  name the type (`ErrorKind.not_found =>`, `fs.Kind.file =>`, `geo.Shape.circle(r) =>`; checked
  against the matched value, E183); `fail(msg, kind)` (optional second argument, so
  `fail("...: {e.message}", e.kind)` re-wraps and keeps the kind; E251 for a non-ErrorKind); the
  plain report is `error[kind]: ...`. Choices left open by the list: `fs.join` with an absolute `b`
  is a panic, not `Str!` (a bug, like an index out of range; a fallible `join` would put `?` on
  every join); `exists` is false for ENOENT and ENOTDIR only; a non-empty folder is now
  `not_empty`, a full disk `no_space`; a non-UTF-8 name makes `list`/`walk` fail `invalid` (shown
  with `\xff`); writing through a dangling symlink makes its target; `remove_tree` has no depth
  cap (fd-relative; the open-file limit is the bound), removes a plain file too, and also refuses
  `""`; `copy` refuses fifos/devices via `O_NONBLOCK` + fstat; the folder fsync after a rename only
  reports EIO (replaced 2026-12-06 after research/fsio: every sync failure is an error, through
  one folder fd; `scripts/fs_test.sh` fails each fsync in turn with seccomp); `0o755` literals were added for `fs.chmod`. Not tested: crash mid-write, a full
  disk, a dir swapped for a symlink during `remove_tree` (the code opens with O_NOFOLLOW).
- Built (2026-12-06): L2, `proc` and `time` (§7), per the research list, with these choices:
  the child is started with `fork` + `pidfd_open` instead of `clone3` (same safety: an unreaped
  pid can't be reused; simpler) - replaced 2026-12-06 by `clone3` (CLONE_VM | CLONE_VFORK |
  CLONE_PIDFD | CLONE_CLEAR_SIGHAND, child stack in the caller's frame; research/spawn: 27 ms ->
  0.19 ms per start with 1 GiB resident), legacy `clone` only when seccomp refuses clone3; a builder method may share a field's name (`c.dir` reads,
  `c.dir(p)` sets), so the checker tries a library method before a field when there are `()`;
  `exec` also fails on a timeout, the 16 MiB cap and non-UTF-8 stdout (one rule for all three
  forms); `run_line` allows empty output (`""`); PWD follows `.dir`; `time.local` follows glibc
  (TZ file, TZ rule string like `IST-5:30`, else `/etc/localtime`, else UTC; never fails) and has
  its own POSIX-rule evaluator for dates past a zone file's last transition (checked against GNU
  `date` on 374 moments in 22 zones); `parse_iso` reads text without a zone as UTC. Also: the
  library split into `src/lib/` (one file per module); E035 "a value can't hold an error" for
  `T!` as a parameter, variable, field or type argument; `&&`/`||` get "rite writes `and`/`or`";
  test setup lines run with `bash -u` and a failing one fails its case. After reading Bun's
  `src/spawn/process.rs` (user's suggestion): SIGINT/SIGTERM/SIGHUP/SIGQUIT that reach rite are
  passed to the running child's group, then end rite (a signal rite ignores stays ignored), as
  `bun run` does. Not done: Bun's opt-in `--no-orphans` (a child subreaper that kills `setsid`
  escapees); a rite script may start a background server on purpose, so leftovers aren't killed
  when the child exits normally. A child that calls `setsid` escapes a timeout's group kill.
- Built (2026-12-06): `regex` (§7, first piece of "complete the language"), per
  research/regex/README.md: an ordered Pike VM (leftmost-first, Go/RE2 semantics, no
  backtracking), std-only in `src/regex/` so `rite check` compiles literal patterns (E282, at the
  exact characters). Fast paths: a whole-literal search, a required-prefix skip and a line-start
  skip for `(?m)^...`. Limits are checked at compile time, and the walks (`find_all`, `replace`,
  `replace_expand`, `split`) share one linear work budget (new kind `limit`). Changes from the
  proposal: methods on `regex.Pattern` (`re.find(text)`) instead of module functions;
  `m.group(i)` gives the text (`Str?`) and `m.span(i)` the offsets; a group the pattern lacks
  stops the program instead of giving `none`; templates are `$<1>`/`$<name>`/`$$`, because
  `${1}` in a rite string is interpolation; `{4}` in a pattern literal is E284; regex values
  are sealed (E283); patterns are cached by their text (64 kept); splitting the empty text gives
  `[""]`. Tested with 123 own cases and 94 of Go's, all answered by Go's `regexp`, plus a
  differential fuzzer against Go (0 disagreements in 1.6M cases; mutants are caught). Measured
  (research/regex/README.md): rite is 1.6-21x slower than Python `re` on the log corpus.
  Python's backtracker with literal tricks wins on these patterns, and the Pike VM alone is close
  to Rust's. Next if needed: a required inner literal, then a capped lazy DFA. Also built for it:
  member completion after `name.` in the language server (`lsp/members.zig`), also while the
  line with the dot doesn't parse yet.
- **2026-12-06 stress test (user: "stress test the code already written")**. Clean: `time.local`
  vs Python zoneinfo (598 zones x 307 moments, 0 mismatches), 3000 random TZ rules, 20k
  `parse_iso` inputs, 300+ garbage files, 57k mutants through `check` and 40k through `run`
  (0 crashes). Fixed: no freeing at all (a 300k-step `s += "x"` ran out of memory; passing a list
  to a function copied it; 6000 `proc` runs held 1.25 GB) -> refcount + copy-on-write (same
  programs: 2.5 MB, 5 MB, 4 MB; 7x faster spawns); a 3M-deep value or recursion on a small stack
  crashed -> clean panic; a 100k-call trace printed every call -> capped at 20+20; a FIFO as the
  entry file or `fs.read` target hung; invalid UTF-8 and bare `\r` in source got a confusing
  error; a 1 MB line or message flooded the terminal (now cut, with the size); the docs server let
  idle connections pile up (now 64 max, 30 s idle); out of memory printed a Zig trace (now
  `rite: out of memory`, exit 2). Known, not fixed: E033 on a flat chain of >256 `+`; `fs.list`
  fails on a non-UTF-8 name (by design); `fs.read` briefly needs 2x the file; a self-`use` gives
  E303 twice; a `use` symlink loop reads as a missing file.
- **2026-12-06 L3 json built** (`src/lib/json.zig` decode, `json_encode.zig`): the rules above,
  plus: `json.decode` takes its type from where the value goes (a typed `let`, a parameter, `return
  ...?` in a `-> T!` function, `?? fallback`); with no such place it is E280 (fix: annotate, or a
  small `-> T!` function to `match` on). E281 for types JSON can't hold. Root errors have no path
  (`json: expected Config (an object), got an array`). Compact encode has no spaces (JS style).
  Checked: 40k random documents round-trip exactly vs Python and 20k mutants agree with Python's
  strict reading (only lone surrogates differ, on purpose); 300k records decode+encode in 0.65 s vs
  Python 0.93 s, but peak memory 587 MB vs 307 MB (a box per value; the VM's job). Found: JSON in
  a string literal needs `{{ }}` (interpolation), so real-task scripts read JSON from files; raw
  strings would fix it. No dynamic `json.Value` yet (an object of unknown shape is a `Map[Str, T]`
  with one value type); decide after the real-task test.
- **2026-12-06 LSP B-E built** (§5c): `rite lsp` in `src/lsp/` (`protocol.zig` framing,
  `position.zig` UTF-16/UTF-8 line tables, `uri.zig`, `workspace.zig` documents + open-buffers-first
  provider, `server.zig` lifecycle/dispatch, `features.zig` answers, `complete.zig` completion v0);
  the VS Code client uses `vscode-languageclient` 12 and TypeScript 7 (not 9 / plain JS). Decided
  while building: diagnostics are published for the open document only; a document that changes
  marks every open document whose last check loaded it dirty; "no `main`" (E107) is not shown for
  a file with a `pub` declaration (it is a module); the client checks that `rite` with no
  arguments mentions `rite lsp` and otherwise asks to update. Found: the checker reached the
  interpreter through `lib/json.zig` (for `json.unsupported`), so the type check moved to
  `lib/json_types.zig`; `scripts/lsp_test.sh` now fails if any file the server imports reaches
  `interp*`, `builtins` or `stdlib_run`. Tested: in-process sessions (split/merged frames,
  lifecycle, `é € 🦀` + CRLF, UTF-8 negotiation, two documents, close, untitled, broken code),
  the real binary over pipes (`lsp_test.sh`, in `check.sh`) and VS Code against the real server
  (`npm run test:e2e:real`, isolated, opt-in). Not built: locals in a function whose body doesn't
  parse (only its parameters are offered), except for a dangling `name.` at the end of a line,
  which the editor parser keeps (built with `regex`: member completion after `name.`,
  `lsp/members.zig`; nothing yet after a call or an index).
- **2026-12-06 checkpoint 3 (397cb88, the language server) reviewed** by Opus (10 findings, with
  repro scripts) and Neon (8, checked against the code); reviews kept locally. All fixed, each with
  a regression test that failed first, except where noted:
  - crashes: `documentSymbol` with half a `position` (`character.?` on null); hover on a field or
    variant of a type declared twice (the second declaration indexed the first one's lists; only
    the declaration the checker registered is walked now, and `describe` bounds-checks).
  - wrong answers: a misspelled variant in a `match` arm read as variant 0 (looked up by name now);
    `Lines.position` walked back over stray continuation bytes into the line above; an inverted
    span could put an outline entry's selection outside its range.
  - multi-file: a `use` of a missing file stayed an error after the file appeared. Each analysis now
    records every path it asked for, found or not, and a document opening, changing or closing at
    one of them, or a `workspace/didChangeWatchedFiles` event there (the client watches
    `**/*.rite`), marks it dirty. Document paths are normalized (`.`, `..`, `//`), the loader keeps
    paths absolute for editors (`Options.keep_absolute`; an entry that is a symlink gave a
    cwd-relative path and a `file:///lib/...` definition), and an open buffer is also found by its
    real path, so a folder opened through a symlink still sees unsaved edits.
  - errors in a used file: `rite check` reports them, the editor showed nothing. Decided: each file's
    own problems are published under its own URI (`src/lsp/used.zig`); a used file that is open
    speaks for itself; one that drops out gets `[]`. Replaces "diagnostics for the open document
    only" from the LSP entry above.
  - protocol: a header block without a usable `Content-Length` now stops the server (exit 1; the
    client restarts it) instead of leaving it alive and deaf; text that isn't UTF-8 goes out as a
    string with U+FFFD, not a JSON array (`utf8.writeText`); a lone surrogate escape from the client
    becomes `\uFFFD` before parsing (same UTF-16 length) instead of dropping the change; nothing is
    published after `shutdown`; the analysis arena keeps at most 1 MiB between versions.
  - client: a relative `rite.path` is resolved against the first workspace folder, only in a trusted
    workspace (not the extension host's working folder); the docs server gets
    `--exit-on-stdin-close` (new flag) and a stdin pipe, so it stops when the extension host dies
    without cleanup. The flag is opt-in rather than `--no-open` changing behavior: a person running
    `rite --docs --no-open </dev/null` must not see it exit at once.
  Checked: every Opus repro re-run (f17 no longer crashes, f05/f11/f18 now right), the capped fuzzer
  (13.2M requests, no crash), `lsp_test.sh` (4 new cases), `serve_test.sh`. VS Code e2e (fake 7/7,
  real 9/9) run under a 3 GB cgroup cap (`systemd-run --user --scope -p MemoryMax=3G`): Electron
  doesn't start under `prlimit --as`, which caps address space, not RAM. Pushed as 487bfc9.
- **Open, to settle when that part is built** (SPEC v0 vs this plan, found by a consistency check):
  `s.take(n)` as the safe twin of `s[a..b]` (not built; SPEC says "check `len()` first"); `assert`
  (listed as a panic, not built); error kinds (§3 says v0, SPEC lists them as coming next);
  closures (§3 says v0.1, but `sort_by_key` in v0 already takes one); `List[T?]` being an error.

## 11. Working rules

- Read the Zig knowledge bank before Zig work; add verified lessons after.
- Research first (`research/`, user rule 38): measure the options for a part before building it.
- When Python bites during any work, add the issue to `notes/python-issues.md`.
- Short steps: no single write over ~300 lines; a progress line every few minutes.
- Test binaries run with core dumps off (`ulimit -c 0`).
- Commit and push only after the chunk is thoroughly tested.

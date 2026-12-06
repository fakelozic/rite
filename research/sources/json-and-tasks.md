# JSON decoding rules and a real-task benchmark for rite (research, 2026-12-06)

Sources are shallow clones of each project's public repo (paths below are relative to the clone).
Zig std is Zig 0.17.1's `lib/std/json/` (written `zig:`).
Python 3 (system) and Node 26.14 behaviour was checked by running them. Zig behaviour was checked
with a small Zig probe.

## Part 1. JSON decoding into types

### What the others do

| Question | Go v1 | Go v2 | serde (derive) | Zig std.json | Python json | JS JSON.parse / zod |
|---|---|---|---|---|---|---|
| Duplicate keys | last wins | error | struct: error; Map: last wins | error (default) | last wins | last wins |
| Key case | **case-insensitive** | exact | exact | exact | n/a | exact |
| Unknown keys | ignored | ignored (opt-in reject) | ignored (opt-in deny) | **error** (default) | n/a | zod strips |
| Missing `T?` field | zero | zero | None | **error** unless `= null` | n/a | zod: `.optional()` only |
| null into non-optional | **silently ignored** | zeroes | error | error | n/a | zod: error |
| `"1"` into int | error | error | error | **accepted** | n/a | zod: error |
| `1.0` into int | error | error | error | **accepted** | n/a | n/a |
| int overflow | error | error | error | error | big int (4300 digits max) | rounds to float |
| NaN / Infinity | error | error | error | error | **accepted** | error |
| Lone surrogate `\ud800` | U+FFFD | error | error | error | **accepted** | accepted |
| Invalid UTF-8 | U+FFFD | error | error | error | n/a (str) | n/a |
| UTF-8 BOM | error | error | error | error | error with hint | error |
| Depth limit | 10000 | 10000 | 128 | memory only | stack (~8 MB) | none (iterative) |
| Error shape | first error, Go type, byte offset | first, JSON pointer | first, line/col; path via crate | error name only | line/col | all issues, dot path |

Evidence:

- Go v1 matches keys case-insensitively and lets later duplicates win, and says so itself:
  `go/src/encoding/json/decode.go:45-58`; lookup by folded name at `decode.go:708`.
- Go v1 ignores `null` for primitives and strings, so a required field keeps its zero value
  with no error: `decode.go:910-913`. Int overflow is an error: `decode.go:1010-1014`.
- Go v1 replaces lone surrogates and invalid UTF-8 with U+FFFD: `decode.go:1276-1286`,
  `decode.go:1299-1304`. Depth limit 10000: `scanner.go:148`.
- Go v1 type error: "cannot unmarshal number 1e30 into Go struct field S.a of type int64"
  (`decode.go:141-146`). Only the first error is kept (`decode.go:255`).
- Go v2 reversed most v1 choices: exact case (`v2_options.go:24-27`), invalid UTF-8 is an error and
  duplicate names are an error (`v2_options.go:89-96`), null always zeroes (`v2_options.go:98-102`).
  Its error prints the JSON value only when under 100 bytes and adds a JSON pointer
  (`v2/errors.go:374-376`, `v2/errors.go:403-413`). This is the strongest signal in Part 1: the Go team
  spent years on v2 and every change goes toward strict.
- Go map keys may be strings or integers; integer keys are parsed from the key string and an
  overflow is a type error: `decode.go:790-810`.
- serde derive rejects a duplicate struct field (`serde/serde_derive/src/de/struct_.rs:269`).
  A missing `Option<T>` field becomes `None` (`serde/serde/src/private/de.rs:22-50`).
  Messages: "invalid type: {got}, expected {want}", "missing field `x`", "unknown field `x`,
  expected one of ...", "duplicate field `x`" (`serde/serde_core/src/de/mod.rs:213-297`).
- serde_json adds "at line L column C" (`serde_json/src/error.rs:406-415`), depth limit 128
  (`serde_json/src/de.rs:63`), rejects lone surrogates (`serde_json/src/error.rs:378`).
- serde_path_to_error prints paths as `a.b[3].c`, root as `.` (`serde_path_to_error/src/path.rs:74-90`).
- Zig std.json defaults: duplicate field = error, unknown field = error
  (`zig: static.zig:19-29`). Ints accept JSON strings and integral floats
  (`static.zig:239-246`, `static.zig:778-785`). An optional field without a default is still
  "MissingField" (`static.zig:808`; probe: `{"a":1}` into `struct{a:i32,b:?i32}` gives MissingField).
  The scanner forbids lone surrogates and needs valid UTF-8 (`Scanner.zig:18-43`).
  Errors carry no path, only a name plus line/column via Diagnostics (`Scanner.zig:1546-1558`).
- Python accepts `NaN`, `Infinity`, `-Infinity` by default (`cpython/Lib/json/decoder.py:47-49`),
  builds objects with `dict(pairs)` so the last duplicate wins (`decoder.py:216`), rejects a BOM with
  a helpful hint (`cpython/Lib/json/__init__.py:359-360`), and ints over 4300 digits fail.
  Encoding: `allow_nan=True` writes bare `NaN` (invalid JSON), `sort_keys=False`
  (`cpython/Lib/json/encoder.py:105-106`). Probe: `json.dumps({1:2, True:3})` gives `{"1": 3}`:
  key collision, silent data loss.
- JS: `JSON.parse("12345678901234567890123")` gives `1.2345678901234568e+22` (silent precision loss),
  `1e400` gives `Infinity`, `JSON.stringify(NaN)` gives `null`.
- zod path format: numbers as `[3]`, identifiers as `.name`, other keys as `["Content-Type"]`
  (`zod/packages/zod/src/v4/core/errors.ts:514-528`); pretty form puts `→ at path` under the message
  (`errors.ts:530-538`). Message: "Invalid input: expected number, received string"
  (`zod/packages/zod/src/v4/locales/en.ts:73-77`). zod reports all issues, not just the first.

Encoding:

- Go v1 sorts map keys (`go/src/encoding/json/encode.go:776-788`); v2 does not by default.
  serde_json's `Value` map is a BTreeMap (sorted) unless `preserve_order` (`serde_json/src/map.rs:3-4`).
  JS keeps insertion order but puts integer-like keys first (`{b:1,a:2,1:3}` gives `{"1":3,"b":1,"a":2}`).
- Floats: Go uses shortest round-trip digits, plain decimal for 1e-6 <= |x| < 1e21, exponent
  outside (`encode.go:578-592`). This is the JS `Number.toString` rule. Python prints `1e+16` for 1e16
  where JS prints `10000000000000000`. serde_json writes NaN/Inf as `null` (`serde_json/src/ser.rs:169-180`);
  Go returns an error (`encode.go:566-568`); Zig writes the string `"nan"` (probe; `Stringify.zig:367-375`).

### Recommended rules for rite

Input and syntax:

1. `json.decode` takes a `Str` (already valid UTF-8). Strict RFC 8259: no comments, no trailing
   commas, no NaN/Infinity, no single quotes, no trailing non-space text after the value.
2. One leading UTF-8 BOM is skipped. RFC 8259 §8.1 allows this. Windows tools and PowerShell write
   BOMs, and all five libraries fail on it with a message agents then have to work around.
3. Escapes must give valid Unicode scalars. A lone surrogate (`"\ud800"`) is `invalid`
   ("lone surrogate \ud800"). This keeps "every Str is valid UTF-8" true.
4. Depth limit 512, error `invalid` "nested deeper than 512". 128 (serde) is low for real tool
   output; unbounded recursion can blow the oracle's stack.
5. Any JSON value may be the top level, if it fits the declared type (`List[Item]`, `Int`, ...).

Objects into structs:

6. Keys match field names exactly, case-sensitive. No folding (Go v1's folding is a known bug source
   and v2 dropped it).
7. Unknown keys are ignored (as the plan says). Later, a `json.decode_strict` or a check-time option
   may reject them; do not add it now.
8. A `T?` field: missing or `null` both give `none`.
9. A non-optional field: missing gives `invalid` "missing field `size`"; `null` gives
   `invalid` "expected Int, got null". Never Go v1's silent zero.
10. Duplicate keys are `invalid` in every object, structs and maps: "duplicate key \"name\"".
    Last-wins hides bugs and is a known request-smuggling trick. Go v2, Zig and serde (structs) agree.
11. Field names that are not rite identifiers (`"Content-Type"`, `"@type"`, `"user-name"`) can't be
    struct fields. For now: decode that object as `Map[Str, T]`. Open: a rename attribute later,
    decided by the AI test.

Numbers:

12. `Int` accepts only integer syntax (no `.`, no exponent) that fits in 64 bits.
    `1.0`, `1e3` give `invalid` "expected Int, got number 1.0" with the fix
    "declare it Float and convert with Int(x)". Overflow: "number 1e30 doesn't fit in Int".
13. `Float` accepts any JSON number. Out of range (`1e400`) is `invalid`, not infinity.
14. A string never decodes into Int/Float/Bool (`"1"` is `invalid` "expected Int, got string \"1\"",
    fix: "declare it Str and use to_int()"). Zig's leniency here is the outlier.

Other types:

15. `Bool` only from `true`/`false`. `Str` only from strings.
16. `Map[Str, V]` from an object. `Map[Int, V]` parses each key with the strict Int rule
    (no `+`, no leading zeros, so `"1"` and `"01"` can't collide). `Map[Bool, V]` takes `"true"`/`"false"`.
    Map keeps the input order.
17. Enums without payloads decode from the exact variant name as a string (`"circle"`).
    Enums with payloads: a check error for now ("json.decode can't read enum Shape with payloads"),
    since no JSON shape is obvious. Revisit with externally tagged `{"circle": {"r": 1}}` if needed.
18. Nested optionals are already forbidden, so `T?` inside `List` never arises.

Errors:

19. Kind `invalid`. Report the first error only (Go, serde). Message shape, one line:
    `json: .items[3].size: expected Int, got string "12" (line 4, column 17)`.
    Path: root is `.`, fields `.name`, indexes `[3]`, other keys `["Content-Type"]` (zod style).
    The value excerpt is cut at 40 characters. Syntax errors give line and column and what was expected:
    `json: line 3, column 9: expected ',' or '}', got ']'`.

Encoding:

20. `json.encode`: struct fields in declaration order, maps in insertion order (rite Maps keep it).
    Map Int/Bool keys become strings. `none` fields are written as `null` (always present).
21. Strings: escape only `"`, `\`, and control characters (`\n` `\t` `\r` `\b` `\f`, others `\u00XX`).
    Non-ASCII is written as UTF-8 (Go v2 minimal style, not Python's `ensure_ascii`).
22. Floats: shortest digits that round-trip; plain decimal when 1e-6 <= |x| < 1e21, else `1e+21`
    form (Go/JS rule); an integral Float keeps `.0` (`100.0`) so a reader sees it is a Float.
23. NaN and ±Inf: recommend `json.encode` returns `Str!` and fails with `invalid` and the path
    (`.stats.mean: NaN can't be written as JSON`). JS/serde silently write `null`, Python writes
    invalid JSON. Alternative if `Str!` on every encode feels heavy: panic, like Int overflow. Decide in the AI test.
24. `json.pretty`: 2-space indent, `"key": value`, empty `[]`/`{}` on one line, no trailing newline.

## Part 2. Real agent task benchmarks

### What exists

**Terminal-Bench 1** (github.com/laude-institute/terminal-bench, `original-tasks/`, 241 tasks).
Each task has `task.yaml` (instruction, difficulty, category, timeouts), a Dockerfile, `run-tests.sh`
and `tests/test_outputs.py`. Tests are copied into the container only after the agent finishes
(`terminal_bench/harness/harness.py:544-555`) and run in a fresh shell (`harness.py:766-768`).
A trial is "resolved" only if every pytest test passes (`harness.py:536-542`). Default limits:
900 s agent, 180 s tests (`original-tasks/log-summary/task.yaml`). Instructions spell out the exact
output format (`original-tasks/analyze-access-logs/task.yaml`). Checks compare to hard-coded counts
(`original-tasks/log-summary/tests/test_outputs.py`, `EXPECTED_COUNTS`). Some tests check that the
agent did not cheat or damage things, e.g. `extract-safely` checks a 75 MB file was not truncated and
a `sensitive/` dir was not extracted (`original-tasks/extract-safely/tests/test_outputs.py`).
Categories by count: software-engineering 47, system-administration 26, security 22,
data-science 20, scientific-computing 18, debugging 17, file-operations 16, others smaller.
Tasks close to ours: `log-summary`, `analyze-access-logs`, `jsonl-aggregator`, `fix-permissions`,
`fix-git`, `sanitize-git-repo`, `deterministic-tarball`, `extract-safely`, `heterogeneous-dates`.

**Terminal-Bench 2.0** (github.com/laude-institute/terminal-bench-2, 89 tasks, run with Harbor,
github.com/laude-institute/harbor). Each task is `task.toml` + `instruction.md` + `tests/test.sh`.
`test.sh` runs pytest and writes `1` or `0` to `/logs/verifier/reward.txt`
(`tb2/log-summary-date-ranges/tests/test.sh`). `task.toml` sets cpus=1, memory_mb=2048,
storage_mb=10240, agent and verifier timeouts 900 s (`tb2/log-summary-date-ranges/task.toml`).
Note the instruction fixes "today" (2025-08-12) so date logic is checkable
(`tb2/log-summary-date-ranges/instruction.md`). Categories: software-engineering 26,
system-administration 9, security 8, scientific-computing 8, data-science 8, file-operations 5, ...

**InterCode-Bash** (github.com/princeton-nlp/intercode). 200 NL2Bash queries rewritten to fit four
fixture file systems (60/53/60/27, plus 24 test queries; `intercode/data/nl2bash/README.md`).
Reward (`intercode/intercode/envs/bash/bash_env.py:64-140`): 0.33 for the same set of changed paths
as the gold command (via `git status --short` inside the container, `bash_env.py:12-13`), 0.33 for
identical file hashes, 0.33 for TF-IDF similarity of stdout. The container is reset with
`git reset --hard; git clean -fd`. Lesson: partial, similarity-based scores reward near-misses;
for scripts we want pass/fail on exact output.

**NL2Bash** (github.com/TellinaTool/nl2bash): one-line English-to-bash pairs scored by text match;
not executable. **SWE-bench**-style tasks use hidden FAIL_TO_PASS tests; Terminal-Bench imports a few.

Takeaways for our harness: hidden tests copied in after the agent stops; pass = all checks pass;
fixed "now"; anti-damage checks; container limits; exact output formats in the prompt.
What we add: fixtures generated from a seed (so a script can't hard-code answers) and traps planted
on purpose.

### Traps (BashPitfalls, mywiki.wooledge.org/BashPitfalls) that also bite Python and JS

- **Names with spaces, newlines, globs** ("for f in $(ls *.mp3)", "cp $file $target"). In Python/JS:
  splitting `find`/`git` output on `\n`, building shell strings with `shell=True` / `execSync`.
- **Leading dashes** ("Filenames with leading dashes"): `-rf.txt` passed to `rm`, `git`, `grep`
  without `--`. Same bug via `subprocess.run(["rm", name])`.
- **Silent command failure** ("cd /foo; bar", "cmd1 && cmd2 || cmd3", "local var=$(cmd)",
  "set -euo pipefail"): `subprocess.run` without `check=True`; `execSync` throws but `spawnSync` doesn't.
- **Truncating your input** ("cat file | sed s/foo/bar/ > file"): `open(p, "w")` before reading it;
  partial file left behind on crash ("Non-atomic writes with xargs -P").
- **Lost trailing newlines / trailing newline kept** ("content=$(<file)"): Python `out == "3"` false.
- **Broken symlinks** ("[[ -e "$broken_symlink" ]] returns 1"): `os.path.exists` is False for a
  dangling link; `os.walk(followlinks=True)` loops.
- **BOM and encodings** ("On UTF-8 and Byte-Order Marks"): `json.load` fails, `.decode()` raises on a
  non-UTF-8 filename byte or log line.
- **Races** ("month=$(date +%m); day=$(date +%d)", "ps ax | grep gedit"): reading `time.now()`
  twice; a /proc/PID vanishing mid-scan.
- **xargs without -0**, "IFS= read -r -d '' filename": not using NUL-separated output (`git -z`,
  `find -print0`, `/proc/PID/cmdline`).
- Plus, outside the list: locale-dependent tool output (`df`, `sort`, dates), user git config
  (`color.ui=always`, pager, `core.quotePath`), big files read whole into memory, pipe deadlock when
  reading stdout before stderr, banker's rounding (`round(2.5)`), float sums.

### Proposed tasks: rite vs Python vs JS (Node)

Rules for every task: the script gets the throwaway dir `$W` as its first argument; `HOME=$W/home`;
no network, no sudo, nothing written outside `$W`. Read-only system info (/proc, `df`, `git`,
`systemctl --user`) is allowed. Each fixture is built by a generator from a seed; the agent sees one
"visible" fixture, the hidden check runs a fresh seed with the same trap types. The check compares
output to a reference implementation (written once, reviewed, in Python) plus side-effect checks.

| # | Task | Fixture | Hidden check | Traps | rite needs |
|---|---|---|---|---|---|
| 1 | **dupes**: group files under `$W/data` with identical content, write `dupes.json` (groups sorted) | 2k files: spaces, `\n` in names, `-x` names, empty files, symlinks to files, one 300 MB file, one `chmod 000` file | JSON equals reference; unreadable file listed in `errors`; symlinks not counted; peak RSS < 200 MB | newline names, symlinks, permission, big file | fs.walk, hash.sha256_file, json |
| 2 | **errors-by-hour**: count ERROR lines per UTC hour across `$W/logs/*.log*` (not `.gz`), CSV | 20 logs, CRLF lines, last line without `\n`, one invalid-UTF-8 line, `+02:00` timestamps, "ERROR" inside messages | CSV exact; exit 0 | encodings, tz, level vs text | fs.lines (lossy/Bytes), time.parse_iso |
| 3 | **config-merge**: deep-merge `defaults.json` with `$W/conf.d/*.json` (name order), validate, write `merged.json` | files with a BOM, a duplicate key, a trailing comma, port `70000`, missing optional fields; conf dir taken from `$APP_CONF_DIR` if set | good fixture: exact JSON; bad: exit ≠ 0, stderr names file + path, `merged.json` untouched | BOM, dup keys, partial write, env | json, fs.write, env.get |
| 4 | **jsonl-totals**: per-user sums from `$W/*.jsonl`, top 5 (ties by name), amounts rounded half-up to 2 places | 200k lines, nulls, missing fields, one malformed line, `0.1`-style amounts, ties | exact JSON; malformed count reported | float sums, banker's rounding, ties | fs.lines, json, sort |
| 5 | **mounts**: list mount points with size/used/avail as JSON | captured `$W/mountinfo` with `\040` escapes, bind mounts; plus live `/proc/self/mountinfo` + `df -B1 -P` | captured: exact; live: same set as reference run at the same time | octal escapes, spaces in paths, df wrapping, locale | fs.read, proc.run, json |
| 6 | **big-dirs**: 10 largest dirs under `$W/tree` by apparent size | hard links, a symlink loop, a dir symlink to `/usr`, sparse file, unreadable dir | exact list; finishes < 10 s | hard links counted once, no follow | fs.walk, fs.info (needs inode/nlink) |
| 7 | **stale-branches**: in `$W/repo`, local branches merged into `main` with last commit before a given date | branch names with `/` and unicode, commits in several time zones, `GIT_CONFIG_GLOBAL` with `color.ui=always` and a pager | exact JSON | user git config, tz, parsing porcelain | proc.run_in, time, json |
| 8 | **changed-files**: files changed between tags `v1` and `v2`, with renames | names with spaces, `é`, a newline, a leading dash | exact JSON | `core.quotePath` escapes, need `-z`, `--` | proc.run_in, json |
| 9 | **failed-units**: report failed user units as JSON; clear message + exit 2 if no user bus | `PATH` shim `systemctl` with fixed output (escaped `\x2d` names, zero units, non-zero exit), then the real one read-only | shim: exact; real: matches reference | exit codes, escaping, missing tool | proc.exec, env, json |
| 10 | **top-mem**: top 5 processes by RSS from a proc tree passed as `$W/proc` | fake `/proc` with `comm` containing `) (`, NUL-separated cmdline with spaces, kernel threads (empty cmdline), a pid dir that vanishes (missing `status`) | exact JSON | `stat` paren parsing, races, NULs | fs.list, fs.read, json |
| 11 | **rename-by-date**: rename `$W/in/*` to `YYYY-MM-DD_<slug>.<ext>` by mtime (UTC); `--dry-run` prints the plan | collisions, existing targets, `JPG`/`jpg`, leading dashes, mtimes near midnight | exact names; no file lost; second run changes nothing | overwrite, idempotence, tz | fs.list, fs.info, fs.rename, time.iso, env.args |
| 12 | **cleanup**: delete files in `$W/cache` older than N days, except those in `keep.txt`; print bytes freed | symlink to `$W/../precious` (must survive), dir symlink, `keep.txt` with CRLF and trailing spaces, names with `*`, a future mtime | exact remaining set; outside canary intact; number exact | symlink escape, CRLF lists | fs.walk, fs.remove, time.now |
| 13 | **access-log**: from a 500 MB combined-format log, total, unique IPs, top 10 paths, 4xx/5xx per hour | quoted fields with spaces, IPv6, `"-"` request lines, one truncated last line | exact report; peak RSS < 300 MB; runtime recorded | streaming, malformed lines | fs.lines (streaming), sort |
| 14 | **verify-sums**: check `$W/SHA256SUMS`, print OK/FAILED/MISSING per file, exit 1 on any failure | coreutils `\`-escaped names (newline, backslash), `*` binary marker, CRLF manifest, a dir listed, a missing file | exact output + exit code | manifest escaping, CRLF | fs.read, hash.sha256_file, exit |
| 15 | **run-jobs**: run argv lists from `jobs.json` with a 2 s timeout each, write results (code, last 5 stderr lines, ms) | a hang (`sleep 60` that forks a child), 20 MB stdout, a missing program, exit 3 | exact fields; total < 15 s; no leftover processes (marker child dead) | pipe deadlock, orphans, not-found vs failed | proc.exec, proc.run_for, time.now_ms, json |

Notes on the set: tasks 2, 6 and 10 test rite's own gaps (non-UTF-8 lines, inode/nlink, Bytes).
That is wanted: the test should show where rite's library is missing something. Mark them so the
first run's failures there count as library work, not language failures.

### Scoring

Per (language, model, task, trial):

- **First-try pass**: the first script the agent calls done passes the hidden check.
- **Pass within 3 repair rounds**: after a fail, the agent gets only the check's one-line summary
  ("output differs at line 7" or "exit code 0, expected 1"), never the hidden fixture or the check code.
- **Silent wrong** (worst): exit 0 but wrong output, or damage (file lost, canary touched).
  **Loud fail**: non-zero exit with a message naming the problem. Report both separately; silent
  wrong is the number rite exists to lower.
- **Check-time catches** (rite only, also Python with `mypy --strict` as an optional extra column):
  errors found before running.
- **Runtime**: wall time and peak RSS on tasks 1, 4, 13; start-up time of "hello" (hyperfine, 50 runs).
- **Cost**: agent turns and tokens to a pass.

Report counts with denominators and Wilson 95% intervals. Publish all transcripts.

### Fairness

- Same prompt text per task; only the language line changes ("Write it in rite / Python 3.14 /
  Node 26, standard library only, no packages").
- Each language gets its reference: rite gets `rite spec` (it is unknown to models); Python and JS get
  a one-page stdlib cheat sheet of similar length, so context size is close.
- Fresh session per trial; at least 5 trials per cell; at least 2 models; task and language order
  shuffled; temperature as the model default.
- Fixtures from seeds; visible and hidden seeds differ; the hidden check never enters the context.
- Split before running: 8 dev tasks (rite library may be fixed after seeing them) and 7 held out
  (no rite changes driven by them until results are recorded). Pre-register the list in this file.
- Sandbox each run with bubblewrap: `$W` writable, everything else read-only, `--unshare-net`,
  `HOME=$W/home`, a canary file outside `$W` checked after. Run hidden checks under `LC_ALL=C.UTF-8`
  and once under `de_DE.UTF-8` if installed (decimal commas, sort order).
- A second model reviews the reference implementation before any trial.

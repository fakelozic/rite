# rite worth test, round 1: the language, not the library

Question: given only the spec, does an AI agent write correct rite as reliably and cheaply as it writes Python?

**Answer from this round: no. rite fails the pre-registered stop rule on both models.** It loses on
first-try correctness (17/22 vs 22/22 for Python + ty) and on tokens (1.4x to 2.4x). It ties on silent
errors (0 vs 0) and on final correctness (all 66 sessions ended with a correct program). This is ONE
repeat per cell: see "Confidence" below.

## Stop rule (pre-registered by the user before any run; written here before the first real run)

Compared with the **Python + ty** arm, rite must have ALL of:
- first-try correctness at least as high,
- no more silent errors,
- total tokens at most 1.3x (the spec's tokens included).

If rite is LESS often correct: stop or rethink rite. If it ties on correctness: rite's only edge is
speed, memory and the single binary, and the user decides.

The rule is judged per model (Claude Opus 5.5, GPT-6.2 Sol), plus a combined line.

How the rule's terms are measured (fixed before the full runs):
- **first-try correct**: the first complete version of the solution file the agent wrote, run by the
  harness in a fresh copy of the inputs, output checked against the verified reference.
- **silent error**: the final program exits 0 when the harness runs it, but its output is wrong.
- **total tokens**: every token the model processed in the session: Claude = input + cache writes +
  cache reads + output; Sol = input (cached included) + output (reasoning included). The rite arm's
  tokens include reading SPEC.md. "At most 1.3x" is judged on the mean over all tasks (median shown too).
- Plan change from the user before the full runs: ONE pass (each task x arm once per model), one
  session at a time.

## Verdict

| model | first-try: rite vs Python + ty | silent errors | tokens rite / Python + ty (mean; median) | stop rule |
| --- | --- | --- | --- | --- |
| Claude Opus 5.5 | 8/11 vs 11/11 (FAIL) | 0 vs 0 (pass) | 2.39x; 3.23x (FAIL) | **FAILS** |
| GPT-6.2 Sol | 9/11 vs 11/11 (FAIL) | 0 vs 0 (pass) | 1.44x; 1.45x (FAIL) | **FAILS** |
| Combined | 17/22 vs 22/22 (FAIL) | 0 vs 0 (pass) | 1.70x; 1.57x (FAIL) | **FAILS** |

Per the rule: rite is LESS often correct on the first try, on both models -> **stop or rethink rite.**
The result is the same on both models, so this isn't one model's quirk.

What rite did well: no silent errors, every session recovered (each rite first-try failure was a loud
check or run error fixed in one round), final programs used less memory (median 4-5 MB vs 12 MB), and
all 17 direct ports of the planted bugs were caught before running. What it did NOT show: a speed edge.
On these tasks the final rite programs were slower than Python on regex, word counting and number
crunching (t10: 1.6-1.8 s vs 0.4 s).

### Confidence (one repeat per cell)

- **First-try correctness**: 5 rite failures vs 0 across 22 pairs. A one-sided Fisher exact test on the
  combined counts gives p = 0.024. Per model it's 3 vs 0 (Claude) and 2 vs 0 (Sol): neither is
  significant alone. But the rule asks for "at least as high", and Python + ty was 11/11 on both models,
  so rite can at best tie. More repeats could produce a tie only if rite went 11/11 and Python + ty
  stayed perfect. Four of the five failures come from one area, regex patterns and special characters
  in string literals (below), on both models, so they don't look like random noise.
- **Tokens**: not close. rite cost more than Python + ty on 21 of 22 task pairs; the means are 2.39x
  (Claude) and 1.44x (Sol). Sol is the closer one: Codex's fixed per-session overhead is large, which
  shrinks the ratio. More repeats won't bring either below 1.3x.
- **Silent errors**: 0 vs 0 is a tie, but a fragile one: one silent error in either arm would flip it.
- **Final correctness**: 66/66. The tasks are within reach of both models in both languages, so
  this round can't separate the arms on final correctness.

## Setup

- **rite**: built from commit c2fc85a with `zig build -Doptimize=ReleaseSafe`; the agent gets SPEC.md
  exactly as committed there (29 KB, 612 lines, about 8k tokens) and `rite` on PATH.
- **Python**: 3.15.2 (system), ty 1.2.0.
- **Models**: Claude Opus 5.5 (`claude-opus-5-5`, default effort, Claude Code 2.1.339, `claude -p`,
  stream-json) and GPT-6.2 Sol (`gpt-6.2-sol`, default reasoning effort, Codex CLI 0.174.0, `codex exec --json`).
- **One pass**: each of 11 tasks x 3 arms once per model (33 sessions per model, 66 in all), one session
  at a time, 30 s apart (the user's change of plan: account safety). Pilot runs (t04 x 3 arms per model)
  were used to fix the harness and are NOT counted.
- **Prompt**: one plain-English task text, identical for every arm, then the arm line, then
  "Make it work, then stop." Nothing names a rite function or a Python module.
- **Isolation (Claude)**: a dedicated account (proved with `claude auth status` inside the sandbox);
  `--safe-mode --setting-sources "" --strict-mcp-config` with an
  empty MCP config, `--disable-slash-commands`, `--tools Bash,Read,Write,Edit`, `--no-session-persistence`,
  auto-memory off, claude.ai connectors off, `--max-turns 40`. The init event shows no MCP servers,
  skills or slash commands; a probe confirmed no user CLAUDE.md content reached the model.
- **Isolation (Sol)**: a fresh CODEX_HOME per session holding only a read-only copy of auth.json (the
  user's config.toml, AGENTS.md, skills, plugins and MCP servers are not loaded; the real Codex home was
  hash-checked unchanged); `--ephemeral`, web search off, apps/plugins/browser/computer-use/image
  generation/multi-agent/hooks/memories features off. Codex still lists its four bundled system
  skills (imagegen, openai-docs, skill-creator, skill-installer); none was used. Codex has no turn cap flag.
- **Sandbox (both)**: `systemd-run --user --scope -p MemoryMax=2G -p MemorySwapMax=0`, then bwrap:
  the whole file system read-only, $HOME replaced by an empty tmpfs (so the agent can't see the rite
  repo, transcripts or any notes), tool binaries bound back read-only, the run folder read-write,
  fresh /tmp, core dumps off, clean environment, 15-minute cap. Codex's own sandbox is OFF
  (`--dangerously-bypass-approvals-and-sandbox`) inside this outer sandbox: in the pilot its
  workspace-write sandbox gave the agent a private PID namespace (it saw 5 processes), which would
  have made the /proc and ps tasks different for Sol than for Claude.
- **Measuring versions**: in the pilot Claude wrote files with Bash heredocs and `sed -i` as often as
  with Write/Edit, and Codex's file_change events carry no content, so the harness polls the solution
  file every 50 ms and keeps every distinct version (cross-checked against the transcripts in the pilot).
- **Checking**: the harness runs the first and final versions itself in a fresh copy of the inputs in the
  same kind of sandbox, 120 s cap, with `/usr/bin/time -v`. Expected output comes from reference
  solutions (Python, verified; a rite reference for every task also matches, which shows each task can
  be done in rite today). /proc and df/ps tasks are checked against the reference run right after the
  program (properties with stated tolerances). All checks were run after each pass, with no agent
  session running (so /proc and ps were quiet).

### Tasks

11 tasks; the harness and prompt texts were kept outside the repo. Each was checked to be doable in rite today: a
rite reference solution for every task matches the Python reference.

| task | what | check |
| --- | --- | --- |
| t01 hello | print `hello` | exact |
| t02 du | walk a 1,500-file fixture tree (symlinks to files and folders, a dangling link, dotfiles, `.tar.gz`, mixed-case extensions); totals and top 10 extensions | exact |
| t03 /proc | process count and top 10 by VmRSS from /proc | against /proc read right after: count +-max(5, 3%), names exact, MB +-max(5, 5%), 8 of the true top 10 |
| t04 log | 50k-line log with 6 malformed lines; counts per level, average ms per status, distinct ERROR IPs | exact |
| t05 JSON | 20k records; active count, mean score per region to 3 decimals, tag counts | exact, means within 0.0005 |
| t07 subprocess | run df and ps, count mounts, sum used bytes, count processes | against a run right after: mounts exact, GB +-1, procs +-max(5, 5%) |
| t08 sha256 | first 16 hex digits of 4 files (one binary) | exact |
| t09 words | word frequencies in a 500k-word text | exact |
| t10 compute | primes up to 2M and a Mandelbrot count (formula given) | primes exact, Mandelbrot +-2 |
| t12 timeout (new, test-harness style) | run 10 jobs with a 2 s limit; report exit / signal / timeout / cannot start plus the last 2 stderr lines | exact |
| t13 metrics (new, test-harness style) | JSON-lines log: count, median, p95, peak per category; some `ms` are null | exact |

Skipped from the strictpy bench: t06 CSV (rite has no csv module yet) and t11 binary pack/unpack (rite
has no Bytes yet). Fixtures are smaller than the speed benchmark's (correctness, not speed).

## Results per model

### Claude Opus 5.5: per arm (11 tasks, 1 session each)

| arm | first-try correct | final correct | silent errors | loud failures | repair rounds | tokens median | tokens mean | tool calls (mean) | turns (mean) | wall s (median / mean) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rite | 8/11 | 11/11 | 0 | 0 | 3 | 64.4k | 62.4k | 3.5 | 4.5 | 17 / 16 |
| Python | 11/11 | 11/11 | 0 | 0 | 0 | 19.2k | 20.4k | 2.1 | 3.1 | 10 / 12 |
| Python + ty | 11/11 | 11/11 | 0 | 0 | 0 | 20.0k | 26.1k | 2.6 | 3.6 | 11 / 13 |


### Claude Opus 5.5: per task (first try / final; tokens; repair rounds)

| task | rite | Python | Python + ty |
| --- | --- | --- | --- |
| t01_hello | ok / ok; 19k; 0r | ok / ok; 12k; 0r | ok / ok; 12k; 0r |
| t02_du | ok / ok; 66k; 0r | ok / ok; 21k; 0r | ok / ok; 28k; 0r |
| t03_proc | ok / ok; 70k; 0r | ok / ok; 13k; 0r | ok / ok; 20k; 0r |
| t04_log | WRONG / ok; 87k; 1r | ok / ok; 29k; 0r | ok / ok; 73k; 0r |
| t05_json | WRONG / ok; 72k; 1r | ok / ok; 20k; 0r | ok / ok; 20k; 0r |
| t07_subprocess | ok / ok; 44k; 0r | ok / ok; 13k; 0r | ok / ok; 19k; 0r |
| t08_hash | ok / ok; 42k; 0r | ok / ok; 19k; 0r | ok / ok; 12k; 0r |
| t09_words | WRONG / ok; 64k; 1r | ok / ok; 19k; 0r | ok / ok; 19k; 0r |
| t10_compute | ok / ok; 44k; 0r | ok / ok; 13k; 0r | ok / ok; 20k; 0r |
| t12_timeout | ok / ok; 64k; 0r | ok / ok; 30k; 0r | ok / ok; 30k; 0r |
| t13_metrics | ok / ok; 113k; 0r | ok / ok; 35k; 0r | ok / ok; 34k; 0r |


### Claude Opus 5.5: final programs, run by the harness

| arm | run time median s | peak RSS median MB |
| --- | ---: | ---: |
| rite | 0.03 | 5.3 |
| Python | 0.02 | 12.3 |
| Python + ty | 0.03 | 12.3 |


### GPT-6.2 Sol: per arm (11 tasks, 1 session each)

| arm | first-try correct | final correct | silent errors | loud failures | repair rounds | tokens median | tokens mean | tool calls (mean) | turns (mean) | wall s (median / mean) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rite | 9/11 | 11/11 | 0 | 0 | 2 | 90.6k | 96.3k | 7.1 | n/a | 37 / 35 |
| Python | 11/11 | 11/11 | 0 | 0 | 0 | 48.5k | 53.5k | 5.5 | n/a | 26 / 26 |
| Python + ty | 11/11 | 11/11 | 0 | 0 | 1 | 62.6k | 67.0k | 7.1 | n/a | 29 / 30 |


### GPT-6.2 Sol: per task (first try / final; tokens; repair rounds)

| task | rite | Python | Python + ty |
| --- | --- | --- | --- |
| t01_hello | ok / ok; 54k; 0r | ok / ok; 46k; 0r | ok / ok; 59k; 0r |
| t02_du | ok / ok; 129k; 0r | ok / ok; 49k; 0r | ok / ok; 62k; 0r |
| t03_proc | ok / ok; 79k; 0r | ok / ok; 48k; 0r | ok / ok; 63k; 0r |
| t04_log | WRONG / ok; 159k; 1r | ok / ok; 67k; 0r | ok / ok; 82k; 0r |
| t05_json | ok / ok; 91k; 0r | ok / ok; 62k; 0r | ok / ok; 89k; 1r |
| t07_subprocess | ok / ok; 76k; 0r | ok / ok; 47k; 0r | ok / ok; 59k; 0r |
| t08_hash | ok / ok; 76k; 0r | ok / ok; 47k; 0r | ok / ok; 48k; 0r |
| t09_words | WRONG / ok; 103k; 1r | ok / ok; 47k; 0r | ok / ok; 73k; 0r |
| t10_compute | ok / ok; 99k; 0r | ok / ok; 48k; 0r | ok / ok; 49k; 0r |
| t12_timeout | ok / ok; 103k; 0r | ok / ok; 65k; 0r | ok / ok; 81k; 0r |
| t13_metrics | ok / ok; 91k; 0r | ok / ok; 61k; 0r | ok / ok; 74k; 0r |


### GPT-6.2 Sol: final programs, run by the harness

| arm | run time median s | peak RSS median MB |
| --- | ---: | ---: |
| rite | 0.01 | 3.9 |
| Python | 0.04 | 12.3 |
| Python + ty | 0.03 | 13.2 |


### Both models together (22 sessions per arm)

| arm | first-try correct | final correct | silent errors | loud failures | repair rounds | tokens median | tokens mean | tool calls (mean) | turns (mean) | wall s (median / mean) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rite | 17/22 | 22/22 | 0 | 0 | 5 | 76.0k | 79.3k | 5.3 | 4.5 | 21 / 26 |
| Python | 22/22 | 22/22 | 0 | 0 | 0 | 40.4k | 36.9k | 3.8 | 3.1 | 17 / 19 |
| Python + ty | 22/22 | 22/22 | 0 | 0 | 1 | 48.4k | 46.5k | 4.9 | 3.6 | 20 / 21 |

Turns are Claude's API turns (the combined row's turns are Claude's only). Codex doesn't report turns,
so for Sol the table shows n/a; tool calls
there are command runs plus file edits. Claude used 1.20M tokens over its 33 sessions; Sol used 2.38M.

## Planted bugs (no agents)

The 21 planted bugs from the strictpy bench, ported to rite as faithfully as the language allows.
Each was run with `rite check` and `rite run`. The ty columns were re-run for this report (ty 1.2.0)
and match the earlier report: 17/21 default, 19/21 with `--error all`.

| bug | rite port | rite | ty --error all |
| --- | --- | --- | --- |
| b01 attribute typo | `fs.info(p)?.szie` | caught at check (E245, suggests `size`) | caught |
| b02 regex no-match is None | `find(...)?` gives `Match?`, `.group(1)` on it | caught at check (E276) | caught |
| b03 `dict.get` + 1 | `counts.get("b") + 1` | caught at check (E261) | caught |
| b04 str + int | `"size: " + total` | caught at check (E261) | caught |
| b05 missing import | `json.encode` without `use json` | caught at check (E290, fix adds the line) | caught |
| b06 wrong argument count | `scale(4)` | caught at check (E270) | caught |
| b07 misspelled keyword argument | rite has no keyword arguments; misspelled option `.timout_ms(...)` | caught at check (E276) | caught |
| b08 bytes vs str | can't be written: rite has no Bytes type yet (process output is always Str) | n/a | caught |
| b09 variable unbound after a loop | `let found` inside the `if`, used after | caught at check (E290) | caught |
| b10 wrong return type | `-> Int` returning a Str | caught at check (E201) | caught |
| b11 `.items()` on a list | `results.items()` on a List | caught at check (E276) | caught |
| b12 method typo | `startwith` | caught at check (E276, suggests `starts_with`) | caught |
| b13 env var may be missing | `env.get(...).split(":")` | caught at check (E276) | caught |
| b14 float index (`len / 2`) | the honest port `xs[xs.len() / 2]` is correct rite (`/` on Ints gives an Int): the bug can't exist; forced variant `xs[Float(n) / 2.0]` caught at check (E170) | by design | caught |
| b15 int vs str compare | `size > "100"` | caught at check (E221) | caught |
| b16 `len` of an int | `n.len()` | caught at check (E276) | caught |
| b17 JSON value used wrongly | `json.decode` needs a type; `data["count"] + "x"` | caught at check (E261) | **missed** |
| b18 name typo | `totl += i` | caught at check (E161) | caught |
| b19 Path + str | can't be written: paths are Str in rite, so `"data" + "/app.log"` is correct. Closest rite mistake, `fs.join("data", "/app.log")`, stops at run (exit 2) | n/a | caught |
| b20 module attribute typo | `fs.exist` | caught at check (E290, suggests `fs.exists`) | caught |
| b21 dict iterated as pairs | the honest port `for (k, v) in m` is correct rite: the bug can't exist; forced variant `for (k, v) in m.keys()` caught at check (E151) | by design | **missed** |

Tally: **17/17 direct ports caught at check, 0 at run, 0 silent**; 2 can't exist by design (b14, b21);
2 can't be written because rite lacks the type (b08 no Bytes, b19 no Path), which isn't counted as
caught. Conservatively 17/21 caught at check plus 2 by design = 19/21, the same as ty --error all's
19/21, with different misses: ty misses b17 and b21, rite can't express b08 and b19. Every rite
catch happens before anything runs (in Python, each bug ran "step 1" first). Note that the planted
bugs are type and name errors. In the agent sessions above, none of the rite first-try failures were
of that kind.

## rite stumbles (what to fix in the spec or the checker)

All 5 first-try failures and their causes:

| model / task | what the agent wrote | what happened | spec/tool rule it missed |
| --- | --- | --- | --- |
| Claude / t04 log | a regex literal with quantifiers: `"\\d{4}-\\d{2}..."` | check error E029 `unexpected , inside {...}` | `{...}` in every string is interpolation; regex quantifiers must be `{{4}}` |
| Sol / t09 words | a regex with `\\x{0085}` escapes | check error E000 `a number can't run straight into a letter` (the message doesn't mention braces or `{{`) | same: braces in strings are interpolation |
| Sol / t04 log | a regex built by `+` and `{OCTET}` interpolation, using `\\p{Z}` (braces doubled correctly) | RUN-time error: Unicode classes `\p{...}` aren't supported. The pattern isn't a literal, so `rite check` couldn't check it | RE2 syntax without `\p`; the spec doesn't say `\p` is unsupported (the regex guide page it refers to isn't given to the agent). Sol hit this in the pilot too |
| Claude / t09 words | `"\u{b}"` in a string | check error E029 `unknown escape \u` | the spec never lists the string escapes (only the error's fix does: `\n \t \r \0 \\ \" \{ \}`) |
| Claude / t05 JSON | a local variable named `fs` in a file with `use fs` | check error E120 `fs is already a top-level name` | a module name can't be reused (stated only in the Modules section, for file modules) |

Other observations from the transcripts:
- **Regex patterns inside string literals are the #1 trap**: 4 of 5 failures involve regexes or special
  characters in strings, on both models. Two are interpolation braces (`{4}`, `\x{0085}`). Raw strings (listed under
  "Coming next") or a regex-specific literal would remove them. Short of that: show a regex with a
  `{{n}}` quantifier in the spec's regex example, and make E000/E029 inside a string say "this `{`
  starts interpolation; write `{{` for a literal brace".
- **No float formatting**: t05 needs 3 decimals. Both rite t05 solutions (one per model) hand-wrote rounding with
  `Int(x * 1000.0 + 0.5)` and zero padding. All were correct, but it costs tokens and invites
  rounding bugs. A `x.fixed(3)` / format spec would help.
- **No Unicode lowercase**: Sol's t02 rite solution falls back to running `python3` through `proc.run`
  to lowercase non-ASCII extensions (the fixtures are ASCII, so it never actually ran). It's counted
  correct, but it's a gap the agent worked around by leaving rite.
- **No regex `\p{...}` and no word-splitting on any whitespace**: agents wrote regexes for whitespace
  (`split(" ")` only takes one separator). A `split_whitespace()` would have avoided Sol's t09 failure entirely.
- Agents cross-checked rite output with Python, awk or grep in several rite sessions (allowed; it
  costs tokens). No rite session got a wrong final answer.
- Claude read the whole spec in 9 of 11 rite sessions (grep / partial reads in t01 and t08). Sol read
  it whole in all 11.

## What could bias this test

- **Ceiling effect**: Python + ty was 11/11 first try on both models. These tasks are easy for frontier
  models in Python, so rite could at best tie on correctness. Harder tasks might separate the arms
  differently (in either direction).
- **Training data**: both models have seen huge amounts of Python and no rite. This is a real-world
  advantage and the rule accepts it, but it means the test measures "rite from an 8k-token spec"
  against "Python from pre-training".
- **Token ratio depends on the harness**: the spec's cost is re-read on every turn. Claude Code's
  fixed per-session overhead is small (its Python hello-world session cost 12k tokens), Codex's is large
  (46k for the same session), so the same spec gives 2.39x on Claude and 1.44x on Sol. The ratio isn't a pure language
  property, but it is what an agent pays.
- **Task choice and author**: the tasks were written by someone who knows rite. I tried not to tilt them:
  I kept the strictpy tasks as they were (t06 and t11 skipped only because rite can't do them), kept
  JSON data uniformly typed as in the original (irregular JSON would hit rite's "decode needs a type"
  gap), and made t12's slow job `exec sleep` so Python's `subprocess.run(timeout=...)` doesn't hang on
  an inherited pipe. That last choice favors Python slightly; the other two avoid tilting toward Python.
- **Checker tolerances** (t03, t05, t07, t10) were fixed before the runs and apply to all arms equally.
  No session failed on a tolerance.
- **Codex sandbox off**: Sol ran with Codex's own sandbox disabled, inside the same outer sandbox as
  Claude, so that both saw the same processes. Codex's four bundled system skills stayed listed (unused).
- **One repeat, two models, one day**: model sampling noise is not averaged out.

## What wasn't verified

- Repeats 2 and 3 were not run (the user's decision after the plan change).
- The effort level: "default effort" was taken as not loading the user's settings (which set high
  effort for Claude). The stream doesn't report the effort that was used.
- Repair-round counting uses exit codes and error text in command output. A run whose failure was
  piped away (`| head`) and showed no error text would be missed. I read all 5 rite failures and the
  6 pilot sessions by hand, and they agreed with the counts. Four Python sessions edited a working
  program after a successful run. Those refinements are not repair rounds; the one ty-driven fix
  (Sol, t05) is counted.
- The planted-bug table was run once by hand. There's no automated re-run script for the rite side
  (the commands are in `bugs/`).

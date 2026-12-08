# What an AI agent actually runs on Linux

> **Unfinished:** this write-up was stopped part-way when rite went on hold (2026-12-08); links to a
> PLAN.md roadmap section point to text that was never merged (see [roadmap.md](roadmap.md)).

## Question

rite's first user is an AI agent operating a Linux PC. Which shell and Python patterns does such an
agent really use, how often, and which multi-step tool-call chains could one rite program replace?
The answer orders rite's work: [PLAN.md §4](../../PLAN.md#4-roadmap-2026-12-07-the-order-of-work)
builds the most-used missing pieces first.

## Options

There were two ways to answer it: guess from experience, or count real agent sessions. We counted
(**verified** below means counted in the data or checked in rite's code at `c2fc85a`).

## Method

- **Data.** Every Claude Code transcript on one developer PC: 128 transcript files (sessions and
  their subagents) in 24 project folders, with timestamps from 2026-11-06 to 2026-12-06 (UTC). The
  work was a mix of system setup, desktop and embedded apps, web projects and rite itself. Each
  tool call was extracted once (by its id): **14,665 tool calls, 11,441 of them shell commands**.
  The transcripts, the extract and the counting scripts stay on that PC: the commands contain
  local paths and personal data. Only counts and generic patterns are published here.
- **Patterns.** Each shell command was tested against one regular expression per pattern
  (`head -n N`, `2>&1`, `sed -n 'a,bp'`, ...). A command counts once per pattern but can count
  for several patterns, so rows overlap and **every count is a regex estimate, not exact**.
- **Python.** 3,276 of the 11,441 shell commands run Python (28.6%); 2,478 of them pass the code
  inline (`python3 -c`: 629, `python3 - <<EOF`: 1,898; a few do both). They are part of the shell
  count, not extra calls. Their features (file reads, `json`, list comprehensions, ...) were
  counted with the same kind of regexes.
- **Chains.** Calls were put back in transcript order and cut into sessions wherever the project
  changed, time jumped back, or nothing happened for 30 minutes. Each shell command got one token
  for its main action (see "Multi-step chains"), and goal templates were counted as ordered
  steps inside at most 5 consecutive calls, less than 5 minutes apart.
- **Bias.** One person's agent (Claude models), one month, one PC. 1,554 shell commands (13.6%)
  name rite itself (building, testing and benchmarking it), which inflates timing and memory
  measurements. The harness resets the working folder, which inflates `cd DIR && cmd`.

## Machine

Not a benchmark: no timings are reported. The counting ran on the same Linux 7 x86_64 PC.

## Results

### Shell patterns, mapped to rite (verified)

"rite today" was checked against SPEC.md and the code at `c2fc85a`. "WPn" is the work package
in [PLAN.md §4](../../PLAN.md#4-roadmap-2026-12-07-the-order-of-work) that adds the missing piece.

| Commands | Shell pattern | rite today | What rite needs |
| ---: | --- | --- | --- |
| 7,762 | `cd DIR && cmd` | have: `proc.cmd(argv).dir(p)` | - |
| 6,048 | `head -n N` / `tail -n N` | partial: `xs[a..b]` and `s[a..b]` stop the program when out of range | clamped `take`/`skip`/`take_last`/`slice`, a head+tail window (WP2) |
| 3,534 | `2>&1` | partial: `exec` gives `out` and `err` apart | stdout and stderr merged in write order (WP5) |
| 1,955 | `for x in ...` | have | - |
| 1,830 | `sed -n 'a,bp'` (a line range) | partial: same as `head` | same as `head` (WP2) |
| 1,696 | `grep -E` | have: `regex` | - |
| 1,652 | `2>/dev/null` | partial: `run` returns stdout only, but stderr is still read (its last 20 lines go into a failure message) and counts toward the 16 MiB cap | a documented way to drop it (WP5) |
| 1,621 | Python edit: read, `replace`, write | have: `fs.read` + `replace` + `fs.write` | `replace_once`: fails unless there is exactly one match (WP2) |
| 1,454 | `X=y cmd` | have: `c.env(k, v)` | - |
| 1,147 | `grep -v` (drop lines) | a loop only | `filter` with a closure (WP3; closures work only in `sort_by_key` today) |
| 1,115 | `timeout N cmd` | have: `c.timeout_ms(ms)` | - |
| 988 | `git` | have: through `proc` | - |
| 828 + 188 | `cut -d -f`, `awk '{print $2}'` | partial: `split(sep)` | split on runs of whitespace (WP2) |
| 786 | a heredoc writes a file | partial: `fs.write` | raw and multi-line strings (WP4) |
| 775 + 727 | `sleep`, `while`/`until` poll loops | have: `time.sleep` + `for cond { }` | a monotonic clock for deadlines (WP5) |
| 733 | `grep -r` over a tree | have: `fs.walk` + `fs.read_lossy` + `regex` | maybe `glob` (WP8) |
| 715 | `sed -i` | have (see the Python edit row) | `replace_once` (WP2) |
| 621 | `pgrep` / `ps` | missing | `proc.list()` (WP7) |
| 570 + 452 | `wc -l`, `grep -c` | `len()` | `count` with a closure (WP3) |
| 500 | `jq`, Python or Node JSON | partial: `json.decode` into a declared type | a JSON value of any shape (WP6) |
| 459 | `$(( ))`, `bc` | have | - |
| 415 | `diff` / `cmp` | missing | a line diff of two texts (WP8) |
| 355 | `kill` / `pkill` | missing | `proc.kill(pid, signal)` (WP7) |
| 311 | wall time (`date +%s%N`, `time`) | partial: `time.now_ms()` follows the system clock | a monotonic clock; elapsed time in `proc.Result` (WP5) |
| 290 | `curl` / `wget` | missing | `http` behind `allow net` (WP10) |
| 270 | `date` | have: `time.iso` / `time.local` | - |
| 265 | `/proc` reads | have: `fs.read` reads size-0 `/proc` files (a test case covers `/proc/self/status`) | - |
| 262 + 175 | `du -h` / `ls -lh`; `printf %.2f` | missing | fixed decimals, human sizes (WP9) |
| 226 | median / mean | missing | `median`/`mean`/`min`/`max` on number lists (WP9) |
| 210 | peak memory (`/usr/bin/time -v`, `VmHWM`) | missing | peak RSS and CPU time in `proc.Result` (WP5) |
| 208 | `tar` / `zip` | have: through `proc` | - |
| 165 + 138 | `sort -n/-k`, `sort \| uniq -c` | have: `sort_by_key`, counting in a `Map` | - |
| 158 | `find -name` | partial: `fs.walk` + `ends_with` | `glob` (WP8) |
| 155 | `cmd &`, then wait or kill | missing (every child is waited for) | start in the background, then wait or kill (WP7) |
| 54 | `mktemp` | missing | `fs.temp_dir()` (WP8) |
| 54 | `sha256sum` | have: `hash.sha256_file` | - |

CSV is rare: Python's `csv` module appears in 5 of the 3,276 Python commands, and the word "csv"
in 96 shell commands, 25 of which are rite's own CSV research. So `csv` moves after Waves 1-3.

### Python features (verified)

What the 3,276 Python commands do: read files 2,395, write files 1,897 (mostly edits), `json`
466, list comprehensions 297 (the missing `map`/`filter`), `re` 280, `try` 196, image work (PIL)
164, number formats in f-strings 160, sorting with a key 147, reading stdin 136, `subprocess` 112,
timing 102, `struct`/bytes 100, file walks 89, `Counter`/`defaultdict` 84, `statistics` 70,
`csv` 5.

Other tools in the 14,665 calls: Read 781, Write 761, Edit 256, delegating to another agent 178,
WebFetch 165, WebSearch 134. The agent edited files through inline Python (1,621 read-replace-write
commands) six times as often as through the Edit tool (256).

### Per work package (verified)

Distinct shell commands that use at least one pattern a work package covers (a command counts
once per package and once per wave). Wave 2's total matches the earlier estimate; the earlier
Wave 1 and Wave 3 figures (~16,000 and ~1,500) were sums of overlapping rows, replaced here.

| Package | Patterns counted | Commands |
| --- | --- | ---: |
| WP1 | inline Python (`-c` or a heredoc), stdin reads | 2,478 |
| WP2 | `head`/`tail`, `sed -n` ranges, Python edits, `sed -i`, `cut`, `awk` columns | 8,569 |
| WP3 | `grep -v`, `grep -c`, list comprehensions | 1,793 |
| WP4 | heredoc file writes | 786 |
| WP5 | `2>&1`, `2>/dev/null`, wall time, peak memory | 4,948 |
| WP6 | `jq`/JSON commands, Python `json` | 531 |
| WP7 | `pgrep`/`ps`, `kill`, background `&`, `/proc` reads | 998 |
| WP8 | `diff`/`cmp`, `find -name`, `grep -r`, `mktemp` | 1,307 |
| WP9 | human sizes, `printf %.Nf`, f-string formats, median/mean | 702 |
| WP10 | `curl`/`wget` | 290 |
| **Wave 1** (WP1-4) | | **9,612 (84.0%)** |
| **Wave 2** (WP5-7) | | **5,537 (48.4%)** |
| **Wave 3** (WP8-10) | | **2,169 (19.0%)** |
| any wave | | 10,393 (90.8%) |

`head`/`tail` alone appears in 52.9% of shell commands, so WP2's total is mostly that. A line
range (`head`/`tail` or `sed -n`) appears in 7,255 commands (63.4%).

### Failures (verified)

316 of the 11,441 shell commands returned an error (2.8%). The agent rarely fails loudly in shell:
it keeps output short with `head` (6,048) and hides stderr with `2>/dev/null` (1,652). The real
risk is quiet wrong output, which these counts can't see. This supports rite's rule: fail loudly
with a clear message.

## Multi-step chains

### Tokens

Each shell command got one token for its main action (the first that matches, in this order),
computed with heredoc bodies and quoted text removed: `bg-start` (`cmd &`, `nohup`, `setsid`),
`kill`, `http` (`curl`/`wget`), `ps` (`pgrep`, `ps`, `ss`, `lsof`), `poll` (`sleep N`, `until`),
`diff`, `json` (`jq`, Python `json.load`), `test`, `build`, `bench` (`time`, `hyperfine`),
`git`, `look` (`grep` and a line range in one command), `search` (`grep`/`rg`), `read`
(`head`/`tail`/`sed -n`/`cat`), `list` (`ls`/`find`/`du`/`wc`), `python`, `other`. A Python
read-replace-write or `sed -i` is `edit` and a heredoc into a file is `write`, checked first.
The Read, Edit and Write tools map to `read`, `edit` and `write`.

173 sessions had 3 or more shell or file calls (13,214 calls). Runs of nothing but looking
(`search`/`read`/`look`/`list`, 3 calls or more): 712 runs, 3,940 calls, median 4 calls, longest 40.

### The chains (verified counts, inferred programs)

Occurrences don't overlap within one template, but one stretch of calls can match two templates.
"Calls" is the mean number of calls one occurrence took, steps in between included.

| # | Chain (one goal) | Occurrences | Sessions | Calls |
| ---: | --- | ---: | ---: | ---: |
| 1 | locate, then view: `grep -n` -> line range -> grep or range again | 921 | 111 | 3.9 |
| 2 | view -> scripted edit (Python or `sed -i`) -> check | 758 | 95 | 4.3 |
| 3 | edit -> check -> next edit (several edits for one change) | 514 | 72 | 4.2 |
| 4 | run a command -> filter its output -> look again | 464 | 96 | 3.9 |
| 5 | write a file (script or fixture) -> run it -> inspect the output | 138 | 60 | 4.2 |
| 6 | `git` status -> diff -> log | 63 | 28 | 3.7 |
| 7 | list a tree -> view files -> search | 27 | 22 | 3.7 |
| 8 | change -> diff -> test | 25 | 14 | 4.1 |
| 9 | find a process -> kill it -> confirm it is gone | 15 | 11 | 3.7 |
| 10 | start in the background -> wait or probe -> stop | 11 | 8 | 3.7 |
| 11 | poll -> check -> poll -> check | 11 | 8 | 4.4 |
| 12 | JSON: read or fetch -> parse -> query again | 9 | 7 | 3.9 |

Bench A -> bench B -> compare matched only 5 times and is left out.

The agent often packed a chain into ONE shell command already: `cmd 2>&1 | tail/head` 2,782
times, `grep -n` then `sed -n` 924, a Python read + replace + write + print 302, `curl` + `jq` or
`json` 92, background start + `sleep` + `kill` 57. Those are one call but several tools, with no
error checking between the steps.

### One rite program per chain

Each program is written in rite as SPEC.md defines it; a comment names the work package that adds
each piece that doesn't exist yet. After WP1 any of them can go to `rite -e` as one call, without
the `fn main()! { }` lines. The parts that exist today were checked with `rite check`.

**1. Locate, then view** (one call instead of ~4). Every match with 3 lines around it:

```
use fs, regex, env

fn main()! {
    let re = regex.compile(env.args().first() ?? fail("usage: PATTERN"))?
    for f in fs.walk("src")? {
        if f.kind != fs.Kind.file or not f.path.ends_with(".zig") { continue }
        let lines = fs.lines_lossy(f.path)?
        for i in 0..lines.len() {
            if re.is_match(lines[i])? {
                print("== {f.path}:{i + 1}")
                print(lines.slice(i - 3, i + 4).join("\n"))    # WP2: clamped slice
            }
        }
    }
}
```

**2. View, edit, check.** The edit fails unless the old text is there exactly once, and the diff
is the check:

```
use fs, diff

fn main()! {
    let path = "src/app.zig"
    let before = fs.read(path)?
    let after = before.replace_once(r#"print("{d}\n", .{n})"#, r#"print("{d}\n", .{total})"#)?    # WP2, WP4
    fs.write(path, after)?
    print(diff.unified(before, after, 2))                  # WP8
}
```

**3. Several edits for one change.** All are checked before anything is written:

```
use fs

struct Edit {
    path: Str
    old: Str
    new: Str
}

fn main()! {
    let edits = [
        Edit { path: "src/a.zig", old: "fn start(", new: "fn begin(" },
        Edit { path: "src/b.zig", old: "a.start(", new: "a.begin(" }
    ]
    var out: Map[Str, Str] = {}
    for e in edits {
        let text = out.get(e.path) ?? fs.read(e.path)?
        out[e.path] = text.replace_once(e.old, e.new)?     # WP2: fails unless exactly one match
    }
    for (path, text) in out {
        fs.write(path, text)?
    }
    print("{edits.len()} edits in {out.len()} files")
}
```

**4. Run, filter the output, look again:**

```
use proc

fn main()! {
    let r = proc.cmd(["make", "test"]).merge_stderr().timeout_ms(300000).exec()?    # WP5
    let errors = r.out.lines().filter(|l| l.contains("error:"))                       # WP3
    print("exit {r.code} after {r.elapsed_ms} ms, {errors.len()} error lines")      # WP5
    print(errors.take(20).join("\n"))                                                 # WP2
    print(r.out.clip_lines(0, 15))                                                    # WP2: last 15 lines
}
```

**5. Write, run, inspect.** Most of these write a throwaway script to a file only to run it once;
`rite -e` (WP1) removes that step. A fixture without escaping:

```
use fs, proc

fn main()! {
    fs.write("fixture.json", r"""
        {"name": "a", "size": 3}
        """)?                                                    # WP4: raw multi-line string
    let r = proc.cmd(["./tool", "fixture.json"]).merge_stderr().exec()?    # WP5
    print(r.out.clip_lines(10, 10))                              # WP2
}
```

**6. `git` status, diff, log.** This works today; rite adds little here, since shell joins these
with `;` too:

```
use proc

fn main()! {
    print(proc.run(["git", "status", "--short"])?)
    print(proc.run(["git", "diff", "--stat"])?)
    print(proc.run(["git", "log", "--oneline", "-5"])?)
}
```

**7. List a tree, view the files, search.** The first 5 lines of every test file:

```
use fs

fn main()! {
    for f in fs.walk("tests")? {
        if f.kind == fs.Kind.file and f.path.ends_with(".rite") {
            print("== {f.path} ({f.size} bytes)")
            print(fs.read_lossy(f.path)?.clip_lines(5, 0))      # WP2
        }
    }
}
```

**8. Change, diff, test, undo on failure:**

```
use fs, proc, diff

fn main()! {
    let path = "src/parse.zig"
    let before = fs.read(path)?
    let after = before.replace_once("max_depth = 256", "max_depth = 512")?    # WP2
    fs.write(path, after)?
    print(diff.unified(before, after, 1))                                       # WP8
    let r = proc.cmd(["make", "test"]).merge_stderr().exec()?                  # WP5
    if r.code != 0 {
        fs.write(path, before)?
        fail("tests failed, edit undone:\n{r.out.clip_lines(0, 30)}", ErrorKind.failed)    # WP2
    }
}
```

**9. Find a process, kill it, confirm:**

```
use proc, time

fn main()! {
    for p in proc.list()? {                                    # WP7
        if p.name == "dev-server" { proc.kill(p.pid, proc.Signal.term)? }    # WP7
    }
    time.sleep(500)
    for p in proc.list()? {
        if p.name == "dev-server" { fail("still running: {p.pid}") }
    }
}
```

**10. Start in the background, probe, stop:**

```
use proc, time, http

fn main()! {
    let server = proc.cmd(["python3", "-m", "http.server", "8099"]).start()?    # WP7
    var up_after = -1
    for i in 0..50 {
        match http.get("http://127.0.0.1:8099/") {                              # WP10
            ok(r) => {
                up_after = i * 100
                break
            }
            err(e) => time.sleep(100)
        }
    }
    server.kill_group(proc.Signal.term)?                                         # WP7
    let r = server.wait()?
    print("up after about {up_after} ms; exit {r.code}")
}
```

**11. Poll until a job is done:**

```
use fs, time

fn main()! {
    let deadline = time.mono_ms() + 600000                     # WP5
    for {
        let log = fs.read_lossy("build.log") ?? ""
        if log.contains("result:") {
            print(log.clip_lines(0, 5))                        # WP2
            break
        }
        if time.mono_ms() > deadline { fail("no result after 10 minutes", ErrorKind.timeout) }
        time.sleep(2000)
    }
}
```

**12. JSON of unknown shape:**

```
use fs, json

fn main()! {
    let v: json.Value = json.decode(fs.read("results.json")?)?            # WP6
    let items = v.get("items") ?? fail("no `items` key")
    for item in items.as_list() ?? fail("`items` is not an array") {
        let name = item.get("name") ?? fail("an item without `name`")
        print(name.as_str() ?? "?")
    }
}
```

## Decision

- **Verified:** build what the agent runs most, in the order of
  [PLAN.md §4](../../PLAN.md#4-roadmap-2026-12-07-the-order-of-work): Wave 1 (inline runs,
  clamped slices and safe edits, raw strings, closures) covers 84% of the shell commands counted
  here; Wave 2 (process output, JSON of any shape, background processes) 48%; Wave 3 (glob, diff,
  formatting, http) 19%. `csv` (5 Python uses) moves after the waves.
- **Inferred:** chains 1-5 and 8 are the core of the Dogfood-20 benchmark (PLAN §4): they are
  where one rite call replaces 4 calls, and where a silent partial edit is most likely today.
- Revisit when rite is used for real work: count again from sessions that have `rite -e`, and
  check whether the chains got shorter.

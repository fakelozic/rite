# Coming from Python

rite will feel familiar: no semicolons, `#` comments, `and`/`or`/`not`, string interpolation,
lists and maps. The differences are mostly things Python lets slide that rite checks before
running.

## The same ideas, side by side

| Python | rite |
| --- | --- |
| `x = 5` | `let x = 5` (never changes) or `var x = 5` (may change) |
| `def area(w, h):` | `fn area(w: Float, h: Float) -> Float {` |
| `f"hi {name}"` | `"hi {name}"` |
| `len(xs)` | `xs.len()` |
| `for i in range(n):` | `for i in 0..n {` |
| `for k, v in d.items():` | `for (k, v) in m {` |
| `while n < 10:` | `for n < 10 {` |
| `while True:` | `for {` |
| `7 // 2` | `7 / 2` (on two Ints `/` gives an Int) |
| `None`, `True`, `False` | `none`, `true`, `false` |
| `xs.append(x)` | `xs.push(x)` |
| `d.get(k, 0)` | `m.get(k) ?? 0` |
| `int(s)` | `s.to_int() ?? 0` (a string may not be a number) |
| `s.strip()`, `s.upper()` | `s.trim()`, `s.upper_ascii()` |
| `sorted(xs, key=len)` | `xs.sort_by_key(|x| x.len())` (sorts in place) |
| `raise ValueError("bad")` | `fail("bad")` in a function marked `-> T!` |
| `try: ... except: ...` | `match f() { ok(v) => ... err(e) => ... }` |
| `@dataclass class P: x: int` | `struct P { x: Int }` |
| `import util` | `use "./util.rite"`, then `util.slug(x)` |
| `from util import slug` | no bare imports: always `util.slug(x)` |
| `import lib.log as applog` | `use "./lib/log.rite" as applog` |
| `_helper` (private by convention) | `fn helper` (private unless marked `pub`) |
| `print(x, file=sys.stderr)` | `eprint(x)` |
| `sys.exit(3)` | `exit(3)` |
| `sys.argv[1:]` | `env.args()` (after `use env`) |
| `os.environ.get("K")` | `env.get("K")` (a `Str?`) |
| `Path.home()` | `env.home()` |
| `import re`, `re.search(p, s)` | `use regex`, then `regex.compile(p)?.find(s)?` (see [Regular expressions](regex)) |
| `except FileNotFoundError:` | `err(e) => if e.kind == ErrorKind.not_found { ... }` |
| `raise FileNotFoundError("no config")` | `fail("no config", ErrorKind.not_found)` |
| `raise RuntimeError(f"loading: {e}") from e` | `fail("loading: {e.message}", e.kind)` (keeps the kind) |
| `0o755` | `0o755` (also `0xff`) |

## A small program in both

Counting words in Python:

```python
counts = {}
for w in "the cat and the hat".split(" "):
    counts[w] = counts.get(w, 0) + 1
for w, n in counts.items():
    print(f"{w} {n}")
```

And in rite:

```rite
fn main() {
    var counts: Map[Str, Int] = {}
    for w in "the cat and the hat".split(" ") {
        counts[w] = (counts.get(w) ?? 0) + 1
    }
    for (w, n) in counts {
        print("{w} {n}")
    }
}
```

The empty map says its types, and a map keeps insertion order, so the output order is stable.

## Imports

A rite file uses another with `use "./util.rite"`; its names are then `util.slug`, `util.Point`
and so on. Unlike Python's `import`:

- **The path is relative to the file that has the `use` line.** Python looks modules up on
  `sys.path`, which starts with the script's folder and depends on how you run it
  (`python app/main.py` and `python -m app.main` see different modules). rite has no search path,
  no `PYTHONPATH` and no config: the same program finds the same files from any folder.
- **Every name says where it comes from.** There is no `from util import *` or
  `from util import slug`, so a reader never wonders which file `slug` is in.
- **Private is checked.** Only `pub` names can be used from another file. Python's leading `_` is a
  convention that nothing enforces.
- **Every file is checked before anything runs.** Python imports a file when the `import` line runs,
  so a typo in a rarely used module shows up only when that line is reached. `rite run main.rite`
  checks every file the program uses first.
- **No circular imports.** In Python two modules that import each other can see each other half
  set up (`AttributeError: partially initialized module`). In rite it is a check error that names
  the files ([E302](errors/E302)).

```rite-frag
use "./util.rite"
use "./lib/log.rite" as applog

fn main() {
    applog.info(util.slug("Hello World"))
}
```

## Files, arguments, hashes

`use fs`, `use env` and `use hash` bring in the built-in modules. Every call that can fail gives a
`T!`, so it is handled like any other error; `e.kind` says what went wrong, so there is no
exception class to remember.

| Python | rite |
| --- | --- |
| `open(p).read()`, `Path(p).read_text()` | `fs.read(p)?` |
| `open(p).read().splitlines()` | `fs.lines(p)?` |
| `open(p, errors="replace").read()` | `fs.read_lossy(p)?` (also `fs.lines_lossy(p)?`) |
| `open(p, "w").write(s)` | `fs.write(p, s)?` |
| `open(p, "a").write(s)` | `fs.append(p, s)?` |
| `os.path.exists(p)` | `fs.exists(p)?` (an unreadable folder is an error, not `False`) |
| `os.stat(p)`, `os.lstat(p)` | `fs.info(p)?` (`size`, `mtime`, `mode`, `kind`, `inode`, `links`, `target`) |
| `os.listdir(d)`, `Path(d).iterdir()` | `fs.list(d)?` |
| `os.walk(d)`, `Path(d).rglob("*")` | `fs.walk(d)?` |
| `os.makedirs(p, exist_ok=True)` | `fs.mkdir(p)?` |
| `os.remove(p)`, `os.rmdir(p)` | `fs.remove(p)?` |
| `shutil.rmtree(p, ignore_errors=False)` | `fs.remove_tree(p)?` (fine if missing) |
| `os.replace(a, b)` | `fs.rename(a, b)?` (never into a folder) |
| `shutil.move(a, b)` across disks | `fs.copy(a, b)?` then `fs.remove(a)?` |
| `shutil.copy(a, b)` | `fs.copy(a, b)?` (`b` is the new file's path, not a folder) |
| `os.chmod(p, 0o755)` | `fs.chmod(p, 0o755)?` |
| `os.path.join(a, b)` | `fs.join(a, b)` (an absolute `b` is a bug, not a reset) |
| `Path(p).name`, `Path(p).parent`, `Path(p).suffix` | `fs.base(p)`, `fs.dir(p)`, `fs.ext(p)` |
| `os.getcwd()` | `fs.cwd()` |
| `hashlib.sha256(s.encode()).hexdigest()` | `hash.sha256(s)` |

```rite
use fs

fn main()! {
    fs.mkdir("rite-demo")?
    fs.write("rite-demo/list.txt", "milk\neggs\n")?
    for line in fs.lines("rite-demo/list.txt")? {
        print("- {line}")
    }
    match fs.read("rite-demo/missing.txt") {
        ok(text) => print(text)
        err(e) => match e.kind {
            ErrorKind.not_found => print("no such file, as expected")
            _ => print("can't read it: {e.message}")
        }
    }
    fs.remove("rite-demo/list.txt")?
    fs.remove("rite-demo")?
}
```

Where Python surprises, rite doesn't:

- **Half-written files.** `open(p, "w")` empties the file first, so a crash or a full disk leaves it
  cut short. `fs.write` writes a new file next to it, syncs it to disk, renames it over the old
  one and syncs the folder: a reader, or the disk after a crash, has the old file or the new one,
  and a sync that fails is an error, never a silent success. It also keeps the old file's
  permissions.
- **Calls that change meaning.** `shutil.move(a, b)` and `shutil.copy(a, b)` put `a` *into* `b` when
  `b` is a folder, and `move` silently copies across disks. `fs.rename` and `fs.copy` always take
  the new path, fail (`is_dir`) when it is a folder, and `rename` fails across disks with the fix.
- **A quiet `False`.** `os.path.exists` says `False` when it can't look (a folder without
  permission). `fs.exists` fails with kind `permission` instead.
- **`os.path.join("logs", "/etc/x")` is `"/etc/x"`.** The first part is silently dropped. In rite an
  absolute second part stops the program (`fs.join`).
- **Deleting too much.** `shutil.rmtree` removes whatever it is given, the home folder included.
  `fs.remove_tree` refuses `/`, `.`, `..`, the home folder and a symlink, and never follows a link
  inside.
- **Random order.** `os.listdir` and `os.walk` give entries in whatever order the disk has.
  `fs.list` and `fs.walk` sort by name, so the same folder always gives the same output.
- **Swallowed errors.** `os.walk` skips folders it can't read unless you pass `onerror`. `fs.walk`
  fails and names the folder.
- **Symlink loops.** `os.walk(d, followlinks=True)` can go round a loop. `fs.walk` never enters a
  symlink; it lists it as kind `link`.
- **Edge cases of paths.** `os.path.basename("a/b/")` is `""` and `os.path.dirname("x")` is `""`.
  In rite `fs.base("a/b/")` is `"b"` and `fs.dir("x")` is `"."`.
- **Text that isn't text.** `open(p).read()` decodes with the locale's encoding. `fs.read` reads
  UTF-8 and fails with kind `invalid` (and the byte offset) when the file isn't; `fs.read_lossy`
  turns the bad bytes into `�` when you want the text anyway. A file over 1 GiB fails (kind `io`)
  instead of filling memory.

## Running programs, time

`use proc` runs programs, `use time` reads the clock. A command is always a list, never a string
for a shell.

| Python | rite |
| --- | --- |
| `subprocess.run(argv, check=True, capture_output=True, text=True).stdout` | `proc.run(argv)?` |
| `....stdout.strip()` for a one-line answer | `proc.run_line(argv)?` |
| `subprocess.run(argv, capture_output=True, text=True)` | `proc.exec(argv)?` (`code`, `signal`, `out`, `err`) |
| `subprocess.run(argv, cwd=d, timeout=5, input=s, env={**os.environ, "K": "v"})` | `proc.cmd(argv).dir(d).timeout_ms(5000).input(s).env("K", "v").run()?` |
| `shutil.which("git")` | not needed: `proc` searches PATH and says when it can't find the program |
| `time.time()` | `time.now()` (an `Int`), `time.now_ms()` |
| `datetime.now(timezone.utc).isoformat()` | `time.iso(time.now())` |
| `datetime.fromtimestamp(t).strftime("%Y-%m-%d %H:%M:%S")` | `time.local(t)` |
| `datetime.fromisoformat(s).timestamp()` | `time.parse_iso(s)?` |
| `time.sleep(0.5)` | `time.sleep(500)` |

```rite
use proc
use time

fn main()! {
    let start = time.now_ms()
    let who = proc.run_line(["sh", "-c", "echo agent"])?
    let r = proc.cmd(["sh", "-c", "cat; exit 3"]).input("hello").exec()?
    print("{who}: code {r.code}, out {r.out}")
    match proc.run(["sh", "-c", "echo broken >&2; exit 1"]) {
        ok(out) => print(out)
        err(e) => print("{e.kind}: {e.message}")
    }
    print("took {time.now_ms() - start} ms, at {time.iso(time.now())}")
}
```

Where Python surprises, rite doesn't:

- **A shell in the middle.** `subprocess.run(f"grep {pat} {file}", shell=True)` breaks on a space or
  a quote in `pat`, and runs whatever a `;` in it says. rite has no shell form: the list goes to the
  program as is.
- **Ignored exit codes.** `subprocess.run` without `check=True` returns normally when the program
  fails. `proc.run` fails (kind `failed`) and puts the exit code and the end of stderr in the
  message; `proc.exec` is there when a non-zero code is expected.
- **A hang waiting for a human.** Python passes its own stdin on, so `git commit` or `ssh` can wait
  forever for an answer. A rite program's stdin is empty unless `.input` gives one.
- **Deadlocks and runaway output.** `p.stdout.read()` then `p.stderr.read()` hangs when the program
  fills stderr first, and `capture_output` keeps everything in memory. rite reads both at once and
  stops a program that prints more than 16 MiB to either.
- **Timeouts that leave things running.** `subprocess.run(timeout=)` kills only the program, not
  what it started, and then can hang on their open pipes. rite stops the whole process group
  (SIGTERM, then SIGKILL 2 s later) and never waits more than 1 s for leftovers.
- **"No such file" for the wrong file.** A missing `cwd` or a missing `#!` interpreter both look
  like the program is missing (`FileNotFoundError`). rite checks the folder first and names the
  interpreter.
- **Naive times.** `datetime.fromisoformat("2026-12-06T10:00")` has no zone and compares wrongly
  with one that has. In rite a moment is always UTC seconds; text without a zone is read as UTC.

## JSON

`use json` reads JSON into your own types and writes values back. Declare the shape once as a
struct; the reading checks it all, so a field is never "maybe a string" later.

| Python | rite |
| --- | --- |
| `cfg = json.loads(text)` | `let cfg: Config = json.decode(text)?` |
| `cfg = json.load(open("c.json"))` | `let cfg: Config = json.decode(fs.read("c.json")?)?` |
| `cfg.get("note")` (may be missing) | a field `note: Str?` |
| `json.dumps(v)` | `json.encode(v)?` |
| `json.dumps(v, indent=2)` | `json.pretty(v)?` |
| a dict of any shape | `Map[Str, T]` for keys that aren't field names (`"Content-Type"`) |

```rite
use json

enum Level {
    debug
    info
}

struct Settings {
    name: Str
    level: Level
    retries: Int?
    limits: Map[Str, Int]
}

fn main()! {
    let s: Settings = json.decode("{{\"name\": \"api\", \"level\": \"info\", \"limits\": {{\"cpu\": 2}}}}")?
    print("{s.name} {s.level} {s.retries ?? 3}")
    print(json.encode(s)?)
    let bad: Settings = json.decode("{{\"name\": \"api\", \"level\": \"loud\", \"limits\": {{}}}}") ?? s
    print(bad.level)
}
```

Where Python surprises, rite doesn't:

- **A wrong field is found late.** `json.loads` accepts anything; a missing key is a `KeyError`
  where it is used, and `"8080"` where a number was meant breaks an addition much later. rite checks
  the whole shape when reading and names the place: `json: .port: expected Int, got string "8080"`.
- **Duplicate keys.** Python keeps the last `"port"` silently. rite refuses the text.
- **Not quite JSON.** Python reads `NaN` and `Infinity`, and `json.dumps(float("nan"))` writes
  `NaN`, which other tools refuse. rite reads strict JSON only, and `json.encode` fails on NaN.
- **A byte-order mark.** `json.loads` fails on text that starts with one (Windows tools write it).
  rite skips it.

## Python bugs rite refuses

Each of these runs in Python and gives a wrong result or crashes halfway through a job. In rite
it is a message before anything runs.

- **Shared data changed by accident.** `b = a; b.append(1)` changes `a` too. In rite `let b = a`
  is a copy.
- **`for k, v in d:` splits each key.** rite asks for `for (k, v) in m`, and refuses two names
  on a list ([E151](errors/E151)).
- **A typo runs until that line.** `s.strp()` or `totl += 1` fail only when reached. rite checks
  every name and method first and suggests the right one ([E276](errors/E276),
  [E290](errors/E290)).
- **`None` where a value was expected.** `d.get(k) + 1` crashes. In rite `m.get(k)` is an `Int?`
  that must be unwrapped first ([E261](errors/E261)).
- **Mixing text and numbers.** `"n=" + 3` and `"10" > 9` fail at run time. rite refuses both and
  shows the conversion ([E261](errors/E261), [E221](errors/E221)).
- **A swallowed error.** `except: pass` hides everything, typos included. rite has no catch-all:
  each error is handled where it happens ([E142](errors/E142)).
- **A float used as an index.** `xs[n / 2]` breaks in Python 3. In rite `/` on two Ints gives an
  Int.
- **Shadowing a built-in.** `list = [...]` breaks later code. rite allows no shadowing
  ([E120](errors/E120)).
- **A regular expression that never ends.** `re.match(r"(a+)+$", "a" * 40 + "b")` runs for
  hours: each extra `a` doubles the time. rite's `regex` never backtracks, so a search takes time
  in step with the text. A bad pattern is reported by `rite check` ([E282](errors/E282)).

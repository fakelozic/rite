# rite language spec, v0

rite is a small, strictly checked scripting language for Linux. The whole program is checked before
it runs; if the checker finds a problem, nothing runs, and every problem comes with its fix.
Read this once and write rite.

## Files and running

- Source files end in `.rite` and are UTF-8 text (a leading byte order mark is skipped; bytes that
  aren't UTF-8, or a `\r` without `\n` after it, are an error). `rite run x.rite` checks and runs; `rite check x.rite` only checks;
  add `--json` for machine-readable output. `rite x.rite` also runs, so `#!/usr/bin/env rite` works.
- A program starts at `fn main()`. The top level holds `use`, `const`, `fn`, `struct` and `enum`.
- A program can be several files: see Modules. Files, arguments and the environment come from the
  built-in modules (`use fs`, `use env`): see Built-in modules.
- Comments: `# to end of line` (`//` is not a comment). A newline ends a statement; inside `(`, `[`
  and a map literal's `{ }`, and after an operator or `,`, lines continue. No semicolons.

## Values and types

| Type | Literals | Notes |
| --- | --- | --- |
| `Int` | `42`, `-7`, `1_000`, `0xff`, `0o755` | 64-bit. Overflow stops the program. |
| `Float` | `3.14`, `1e9`, `2.0` | 64-bit. Never mixed with `Int`: convert with `Float(n)` or `Int(x)`. |
| `Bool` | `true`, `false` | |
| `Str` | `"hi {name}"`, `"a\nb"`, `"{{\"a\": 1}}"` | Immutable UTF-8. `{expr}` puts any value in. `{{` and `}}` (or `\{`) are literal braces. |
| `List[T]` | `[1, 2, 3]` | Growable. |
| `Map[K, V]` | `{"a": 1}` | Keeps insertion order. Keys are `Int`, `Str` or `Bool`. |
| `T?` | `none`, or any `T` | May be empty. Must be unwrapped before it is used as a `T`. |

An empty `[]` or `{}` needs its type written: `var xs: List[Int] = []`. Other local types are inferred.
There is no optional of an optional: `T??`, `List[T?]` and `Map[K, V?]` are errors (`xs.get(i)` and
`m.get(k)` already give `T?`).

## Variables, functions, values

```
const LIMIT = 200            # top-level constant: a literal, or `+ - * / %` on constants
let x = 5                    # never changes
var total = 0                # may change
total += x

fn rect_area(w: Float, h: Float) -> Float {
    return w * h
}
fn greet(name: Str) {        # no `->`: returns nothing
    print("hi {name}")
}
```

- Parameter and return types are always written. Arguments are passed by position.
- **No shadowing:** a name can't be declared again while an outer one with that name is visible.
  Sibling blocks may reuse a name.
- **Values are copied, never shared.** `let b = a`, passing `a` to a function and `for x in xs` all
  work on copies, so changing one never changes another. (Under the hood a copy shares the value
  until one side changes it; see "Exit codes" for how memory is freed.)
- `let` means the value never changes, not even `xs.push(1)`. Use `var` for anything that changes:
  with `var xs = [1]` you may write `xs.push(2)` and `xs[0] = 5`; with `var p = ...`, `p.x = 3` and
  `p.tags.push("a")`.
- Parameters are read-only. To change a list in a function, return the new one: `xs = add(xs, 4)`.

## Operators

- `+ - * / %` on two `Int`s or two `Float`s, never mixed. `/` on Ints divides and truncates toward
  zero (`7 / 2 == 3`, `-7 / 2 == -3`); on Floats it is ordinary division. `%` is the remainder and
  takes the sign of the left side (`-7 % 2 == -1`, `-7.5 % 2.0 == -1.5`). Division by zero stops the
  program. For a fraction: `Float(a) / Float(b)`. There is no `//`: `/` on Ints already gives a whole
  number.
- `+` also joins two `Str`s or two `List`s.
- `== !=` on any two values of the same type; `< <= > >=` on `Int`, `Float` and `Str`.
- `and`, `or`, `not` on `Bool`. Conditions must be `Bool`: `if xs.len() > 0`, never `if xs`.
- `a ?? b`: the value in `a`, or `b` if `a` is `none` or failed (see Errors). `b` is only computed
  when needed.
- Assignment: `= += -= *= /= %=`.

## Control flow

```
if n > 10 { ... } else if n > 5 { ... } else { ... }
for i in 0..n { ... }          # 0 to n-1;  0..=n includes n
for x in xs { ... }            # each item of a List
for (k, v) in m { ... }        # each entry of a Map, in insertion order
for n < 10 { n += 1 }          # repeat while the condition holds
for { ... break }              # repeat until break
break  continue  return
```

`for` is the only loop; there is no `while`.

## Optionals

```
let xs = [3, 1]
let m = {"k": 7}
let first = xs.first()                  # Int?: empty lists have no first item
if let v = first { print(v) }           # v is an Int inside
let n = m.get("k") ?? 0
match first {
    some(v) => print(v)
    none => print("empty")
}
```

## Structs and enums

```
struct Counter {
    name: Str
    n: Int
    fn label(self) -> Str { return "{self.name}: {self.n}" }
    fn bump(var self) { self.n += 1 }        # `var self`: may change the struct
}
var c = Counter { name: "hits", n: 0 }
c.bump()                                     # needs a `var` receiver

enum Shape {
    circle(r: Float)
    rect(w: Float, h: Float)
    empty
}
let shapes = [Shape.circle(1.0), Shape.rect(2.0, 3.0), Shape.empty]

fn area(s: Shape) -> Float {
    match s {
        circle(r) => return 3.14159 * r * r
        rect(w, h) => return w * h
        empty => return 0.0
    }
}
```

`match` arms are `pattern => statement` or `pattern => { ... }`, one per line, no commas. A `match`
covers every case or ends with `_ =>`. It works on enums, optionals (`some(v)`, `none`), results
(`ok(v)`, `err(e)`), and `Int`/`Str` values (these need `_ =>`). An enum variant may be written
with its type in front, as it is built: `Shape.circle(r) =>`, `ErrorKind.not_found =>`,
`fs.Kind.file =>`, `geo.Shape.empty =>`; the type must be the matched value's.

## Errors

A function that can fail says so with `!` and fails with `fail("message")`:

```
fn parse_port(s: Str) -> Int! {
    let n = s.to_int() ?? fail("not a number: {s}")
    if n < 1 or n > 65535 { fail("out of range: {n}") }
    return n
}
fn main()! { ... }                 # returns nothing, can fail
```

**An error can't be ignored: a program with an unhandled call that can fail does not run.**
Handle each one:

- `parse_port(s)?` hands the error up (only inside a function marked `!`).
- `parse_port(s) ?? 8080` uses a default instead.
- `match` handles both cases:
  ```
  match parse_port(s) {
      ok(p) => print("port {p}")
      err(e) => print("bad port: {e.message}")
  }
  ```

`fail(...)` can also stand where a value is expected, as in `?? fail(...)` above. In `err(e)`, `e`
is the error; `e.message` is its text and `e.kind` says what it is about. `?` is only for calls
that can fail; for an optional use `??` or `if let`.
An error that reaches the top of `main` prints `error[<kind>]: <message>` and the place, and exits
with 1 (`--json` gives the kind as `"error_kind"`).

`e.kind` is an `ErrorKind`, a built-in enum. The built-in modules set it; `fail(msg)` gives `other`
and `fail(msg, kind)` the kind given. `ErrorKind` is open: rite adds kinds as its library grows, so
a `match` on it needs a `_` arm (E184), and a program that handles some kinds keeps compiling
when a new one comes. To add context to an error and keep its kind, pass `e.kind`
on:

```
use fs

fn load(path: Str) -> Str! {
    match fs.read(path) {
        ok(text) => return text
        err(e) => fail("loading the settings: {e.message}", e.kind)
    }
}
fn main()! {
    match load("settings.txt") {
        ok(text) => print(text)
        err(e) => match e.kind {
            ErrorKind.not_found => print("no settings yet")
            _ => fail("{e.message}", e.kind)
        }
    }
}
```

| Kind | The error is about |
| --- | --- |
| `not_found` | a file or folder that doesn't exist |
| `permission` | something not allowed: file permissions, a read-only file system |
| `exists` | something in the way: the path exists already |
| `not_empty` | a folder that isn't empty (`fs.remove`) |
| `not_dir`, `is_dir` | a folder was expected, or a file was expected but it is a folder |
| `loop` | too many levels of symbolic links |
| `busy` | the file is in use (a mount point, a running program) |
| `no_space` | the disk is full, or the disk quota is used up |
| `invalid` | bad input: a file that isn't UTF-8 text, a path with a NUL byte, a rename across file systems |
| `failed`, `timeout` | a command that failed or took too long (with `proc`, coming next) |
| `io` | the system failed: an I/O error, a file over `fs.read`'s 1 GiB, ... |
| `other` | anything else, and `fail(msg)` without a kind |
| `limit` | a published limit was reached: a `regex` search over its work budget, a result over 1 GiB |

```
use fs

fn main() {
    match fs.read("settings.txt") {
        ok(text) => print(text)
        err(e) => match e.kind {
            not_found => print("no settings yet; using the defaults")
            _ => print("can't read the settings: {e.message}")
        }
    }
}
```

**Bugs are not errors.** These stop the program at once with the file, line, column and the calls
that led there (exit 2). Each has a safe form that never stops:

| Stops the program | Safe form |
| --- | --- |
| `xs[i]` out of range | `xs.get(i) -> T?` |
| `m[k]` with a missing key | `m.get(k) -> V?` |
| `s[a..b]` or `xs[a..b]` out of range, or cutting a character | check `len()` first |
| Int overflow, division by zero | check the values first |
| `Int(x)` with a Float that is NaN, infinite or too big | check the value first |
| `fs.join(a, b)` with an absolute `b` | check `b.starts_with("/")` first |

## Modules

A file can use another file. `use "./util.rite"` makes the module `util`, named after the file:

```
# util.rite
pub const MAX = 3
pub struct Point {
    x: Int
    y: Int
    fn len2(self) -> Int { return self.x * self.x + self.y * self.y }
}
pub enum Shape {
    circle(r: Float)
    empty
}
pub fn slug(s: Str) -> Str { return s.lower_ascii().replace(" ", "-") }
fn helper() { }                          # no `pub`: only util.rite can use it

# main.rite
use "./util.rite"
use "./lib/log.rite" as applog           # `as` names the module yourself

fn main() {
    print(util.slug("Hello World"))      # every use says which file it comes from
    let p: util.Point = util.Point { x: 1, y: util.MAX }
    print(p.len2())                      # methods work as usual
    let s = util.Shape.circle(1.0)
    match s {
        circle(r) => print(r)
        empty => print("empty")
    }
}
```

- Only `pub fn`, `pub struct`, `pub enum` and `pub const` can be used by other files. A `pub struct`
  shows all its fields and methods, a `pub enum` all its variants. Everything else is private to
  its file. A `pub` declaration can't use a private type of its file.
- The path starts with `./` or `../`, ends in `.rite`, and is relative to the folder of the file
  that has the `use` line. Never the working directory: a program runs the same from anywhere.
  There is no search path and no config file.
- The module's name is the file's name without `.rite`. It must be lowercase letters, digits and
  `_`; otherwise give one with `as`. Two `use` lines can't give the same name, and a module name
  can't be used for anything else in the file.
- A file is loaded once, however many paths lead to it. Files can't use each other in a circle.
  A `use` that is never used is fine.
- `rite check main.rite` and `rite run main.rite` load and check every file; if any file has a
  problem, nothing runs. Each file's constants are computed once, before `main`, the files it uses
  first.
- Only the `main` of the file you run is called. A file you `use` may have its own `main` (so it can
  also run as a script); it isn't called.
- Built-in modules are written without quotes (`use fs`): see Built-in modules.

## Built-in modules

`use fs` brings in the built-in module `fs`; its names are then written with the module's name, as
in `fs.read(path)`. One line may bring in several: `use fs, env`. Calling `fs.read` without
`use fs` is a check error, and its fix adds the line. Paths are `Str`. A relative path is relative
to the working folder (unlike a `use` path, which is relative to its file). Functions that can fail
give `T!`, and their messages start with the call: `fs.read("notes.txt"): no such file or directory`.

### fs

| Function | Gives | Notes |
| --- | --- | --- |
| `read(path)` | `Str!` | the whole file; kind `invalid` when it isn't UTF-8 text, `io` when it is over 1 GiB; a fifo with no writer reads as `""` instead of waiting |
| `lines(path)` | `List[Str]!` | the file's lines, like `s.lines()` |
| `read_lossy(path)`, `lines_lossy(path)` | `Str!`, `List[Str]!` | the same, but bytes that aren't UTF-8 become U+FFFD (`�`): for logs and other text of unknown origin |
| `write(path, text)` | nothing, `!` | replaces the file in one step (a new file next to it, synced to disk, renamed over it, the folder synced too), keeps its permissions, writes through a symlink (a dangling one makes the file it points to; a chain of more than 40, or a loop, fails with kind `loop` and no link is replaced); every failed sync is an error (a file system that has no sync for folders isn't one), and one after the rename says the new file is in place but may not survive a crash; a folder that can't be read (opened to sync it) is refused before anything is written (`permission`) |
| `append(path, text)` | nothing, `!` | adds at the end; makes the file if needed |
| `exists(path)` | `Bool!` | true when anything is there, a broken symlink too; false only when nothing is: a folder that can't be searched is an error (`permission`), not false |
| `info(path)` | `fs.Info!` | a symlink is reported as kind `link`, not followed |
| `list(dir)` | `List[fs.Info]!` | the folder's entries, sorted by name (byte order: `"10" < "9" < "A" < "a"`) |
| `walk(dir)` | `List[fs.Info]!` | every entry below `dir`: each folder, then its contents, sorted by name; never enters a symlink; fails naming a folder it can't read, or below 256 levels |
| `mkdir(path)` | nothing, `!` | makes missing parents too; fine if the folder exists |
| `remove(path)` | nothing, `!` | a file, a symlink or an empty folder (else kind `not_empty`) |
| `remove_tree(path)` | nothing, `!` | a folder and everything in it (or a file); fine if nothing is there; never follows a symlink, removes a link inside as a link; refuses `/`, a path ending in `.` or `..`, the home folder and a symlink given as `path` (kind `invalid`) |
| `rename(from, to)` | nothing, `!` | `to` is the new path: replaces a file there, never moves into a folder (kind `is_dir`); across file systems it fails (`invalid`): use `copy` then `remove` |
| `copy(from, to)` | nothing, `!` | a regular file (a symlink to one is followed), with its permissions, written like `write`; refuses a fifo or device (`invalid`), the same file (`invalid`), and a folder as `to` (`is_dir`) |
| `chmod(path, mode)` | nothing, `!` | sets the permission bits, e.g. `fs.chmod(p, 0o755)`; follows a symlink |
| `join(a, b)` | `Str` | `a/b` with one `/` between; an absolute `b` stops the program (a bug: Python would give `b`, Go `a/b`) |
| `base(p)`, `dir(p)`, `ext(p)` | `Str` | `"a/b.txt"` gives `"b.txt"`, `"a"`, `".txt"`; `dir("b.txt")` is `"."`, `ext(".bashrc")` is `""` |
| `cwd()` | `Str` | the working folder |

`fs.Info` is a struct: `path: Str` (as given; `list` and `walk` join it to the folder), `name: Str`,
`kind: fs.Kind`, `size: Int` (bytes), `mtime: Int` (Unix seconds), `mode: Int` (the permission
bits: `0o644` is 420), `inode: Int` and `links: Int` (two paths with the same inode are one file;
`links` counts its names) and `target: Str?` (where a symlink points, as written in the link;
`none` for anything else). `fs.Kind` is an enum: `file`, `dir`, `link`, `other`. A name that isn't
UTF-8 text makes `list` and `walk` fail (`invalid`), showing it with `\xff` escapes.

```
use fs

fn main()! {
    fs.mkdir("demo/logs")?
    fs.write("demo/logs/today.txt", "started\n")?
    fs.append("demo/logs/today.txt", "done\n")?
    for x in fs.walk("demo")? {
        if x.kind == fs.Kind.file {
            print("{x.path}: {x.size} bytes, {fs.lines(x.path)?.len()} lines")
        }
    }
    fs.remove("demo/logs/today.txt")?
    fs.remove("demo/logs")?
    fs.remove("demo")?
}
```

### env and hash

| Function | Gives | Notes |
| --- | --- | --- |
| `env.args()` | `List[Str]` | the arguments after the script: `rite run x.rite a b` gives `["a", "b"]` |
| `env.get(name)` | `Str?` | an environment variable |
| `env.home()` | `Str` | `$HOME`, else the user's home folder from the system |
| `hash.sha256(text)` | `Str` | 64 lowercase hex digits |
| `hash.sha256_file(path)` | `Str!` | reads the file in pieces, so any size works |

```
use env
use hash

fn main() {
    let name = env.args().first() ?? "world"
    print("hello {name}: {hash.sha256(name)}")
}
```

### proc

Programs are started from an argv list, never through a shell: `["git", "log", "-1"]`, so a
space or a `;` in an argument is just text. `proc.run(argv)` is the short form; `proc.cmd(argv)`
makes a `proc.Cmd` to set options on first. Each option gives a new `proc.Cmd` (the old one is
unchanged), and its fields can be read: `c.dir` is a `Str?`, `c.dir(p)` sets it.

| Function | Gives | Notes |
| --- | --- | --- |
| `proc.run(argv)` | `Str!` | what it printed to stdout; fails with kind `failed` when the exit code isn't 0, the message giving the code and the last 20 lines of stderr |
| `proc.run_line(argv)` | `Str!` | like `run`, minus one trailing newline; more than one line fails (`invalid`); no output is `""` |
| `proc.exec(argv)` | `proc.Result!` | whatever the exit code: `code`, `signal`, `out`, `err` |
| `proc.cmd(argv)` | `proc.Cmd` | the list is copied |
| `c.dir(path)` | `proc.Cmd` | run in that folder (checked first: a missing folder is never reported as a missing program); PWD is set to it; a relative program path with `/` is relative to it |
| `c.timeout_ms(ms)` | `proc.Cmd` | stop it after `ms` milliseconds: SIGTERM to it and everything it started, SIGKILL 2 s later; the call fails with kind `timeout`. 0 (the default) waits forever; negative stops the program |
| `c.input(text)` | `proc.Cmd` | its stdin; without it, stdin is empty (`/dev/null`), so a program that asks a question ends instead of waiting |
| `c.env(name, value)` | `proc.Cmd` | adds a variable to rite's own (the last one for a name wins); a name with `=` stops the program |
| `c.run()`, `c.run_line()`, `c.exec()` | as above | start it |

All of them fail when the program can't start: `not_found` (not on PATH, or a `#!` line naming a
program that doesn't exist; the message says which), `permission` (not executable), `invalid` (an
empty list, a NUL byte, a script without a `#!` line), `not_dir`. A program name without `/` is
looked up on PATH (the command's own PATH when `.env` sets it, else rite's, else
`/usr/local/bin:/usr/bin:/bin`), skipping empty and relative entries. They also fail when it
prints more than 16 MiB to stdout or stderr (`io`; it is stopped) or prints stdout that isn't
UTF-8 text (`invalid`, with the offset); bad bytes in stderr become U+FFFD.

`proc.Result` is a struct: `code: Int` (for a signal, 128 + the signal, like a shell), `signal: Int`
(0 when it exited by itself), `out: Str`, `err: Str`. Each program runs in its own process group,
dies with rite, and gets only stdin, stdout and stderr. Ctrl-C, SIGTERM, SIGHUP and SIGQUIT sent to
rite are passed on to the program and everything it started, then end rite too. Once the program
ends, rite waits at most 1 s more for programs it left running in the background to close its
output; those keep running.

```
use proc

fn main()! {
    let branch = proc.run_line(["git", "rev-parse", "--abbrev-ref", "HEAD"])?
    let r = proc.cmd(["make", "test"]).dir("build").timeout_ms(60000).exec()?
    if r.code != 0 {
        print("tests failed on {branch}:\n{r.err}")
    }
}
```

### time

A moment is an `Int` of Unix seconds (UTC).

| Function | Gives | Notes |
| --- | --- | --- |
| `time.now()` | `Int` | seconds since 1970-01-01 UTC |
| `time.now_ms()` | `Int` | milliseconds since 1970-01-01 UTC, for timing; it follows the system clock, so a clock change shifts it |
| `time.iso(t)` | `Str` | `"2026-12-06T14:03:00Z"` (UTC) |
| `time.local(t)` | `Str` | `"2026-12-06 19:33:00"` in the local time zone: `TZ` (a zone name like `Europe/Berlin`, a file, or a rule like `IST-5:30`), else `/etc/localtime`, else UTC |
| `time.sleep(ms)` | nothing | negative stops the program |
| `time.parse_iso(text)` | `Int!` | `2026-12-06`, then optionally `T` or a space and `14:03`, `:00`, a fraction (dropped), and `Z`, `+05:30`, `+0530` or `+05`; no zone means UTC. Anything else fails (`invalid`) saying what is wrong |

```
use time

fn main()! {
    let start = time.now_ms()
    let t = time.parse_iso("2026-12-06T14:03:00+05:30")?
    print("{time.iso(t)} is {time.local(t)} here; parsed in {time.now_ms() - start} ms")
}
```

### json

`json.decode(text)` reads JSON into the type its place asks for: `let c: Config =
json.decode(text)?`, a parameter, `return json.decode(text)?` in a function `-> Config!`, or
`json.decode(text) ?? fallback`. With no such place it is a check error (E280).

| JSON | reads into | notes |
| --- | --- | --- |
| object | a struct | fields by exact name; other keys are skipped; a missing or `null` `T?` field is `none`; any other missing field fails |
| object | `Map[Str, V]`, `Map[Int, V]`, `Map[Bool, V]` | in the text's order; Int keys only as `"12"` / `"-3"`, Bool keys as `"true"` / `"false"` |
| array | `List[T]` | |
| string | `Str`, an enum without fields | an enum from its variant's name: `"red"` |
| number | `Int`, `Float` | `Int` takes only whole numbers written without `.` or `e` that fit in 64 bits; `Float` takes any number but one too big (`1e400`) |
| `true` / `false` | `Bool` | |
| `null` | `T?` | `none` |

The text must be strict JSON (RFC 8259): no comments, trailing commas, single quotes, `NaN` or
text after the value. One byte-order mark at the start is skipped. A key twice in one object, a
`\u` escape that isn't a whole character (a lone surrogate), and arrays and objects nested deeper
than 512 fail. A string never reads as a number (`"8080"` isn't an `Int`). Every failure is kind
`invalid` and names the first problem, where it is in the data and in the text:

```text
json: .items[1].size: expected Int, got string "12" (line 2, column 24); declare it Str and convert it with `to_int()`
json: line 1, column 12: JSON allows no comma before `}`
```

`json.encode(v)` gives `Str!`: one line with no spaces; `json.pretty(v)` indents by 2. Struct
fields come in declaration order, maps in their order (Int and Bool keys become strings), `none`
is `null`, an enum is its variant's name. Strings escape only `"`, `\` and control characters.
Floats keep a `.0` when whole (`100.0`) and use an exponent below 1e-6 and from 1e21 on (`1e+21`);
NaN and infinity fail (`json: .stats.mean: NaN can't be written as JSON ...`). JSON can't hold a
closure, an error, nothing, or an enum with fields: such a type is a check error (E281).

```
use json, fs

struct Item {
    name: Str
    size: Int
    note: Str?
}

struct Config {
    port: Int
    items: List[Item]
}

fn main()! {
    let c: Config = json.decode(fs.read("config.json") ?? "{{\"port\": 80, \"items\": []}}")?
    print(c.port)
    print(json.pretty(c)?)
}
```

### regex

Regular expressions with Go/RE2 syntax, matched in time linear in the text (no backtracking, so no
lookaround or backreferences). The guide page "Regular expressions" has the whole syntax, the
limits and examples.

| Call | Gives | Notes |
| --- | --- | --- |
| `regex.compile(pattern)` | `regex.Pattern!` | kind `invalid` with the pattern byte and the fix; a literal pattern is checked by `rite check` (E282, E284) |
| `regex.escape(text)` | `Str` | a pattern that matches exactly `text` |
| `re.is_match(text)` | `Bool!` | |
| `re.find(text)` | `regex.Match?!` | the first match: leftmost, then the first alternative and the greediest repeat |
| `re.find_all(text)` | `List[regex.Match]!` | every match, none overlapping; after an empty match one character on |
| `re.replace(text, with)` | `Str!` | `with` literally |
| `re.replace_expand(text, template)` | `Str!` | `$<1>`, `$<name>`, `$$`; any other `$` fails with kind `invalid` |
| `re.split(text)` | `List[Str]!` | Go's rules; the empty text gives `[""]` |
| `m.group(i)`, `m.named(name)` | `Str?` | `none` when the group took no part; a group the pattern lacks stops the program |
| `m.span(i)` | `regex.Span?` | `start`, `end` |

`regex.Pattern { source }` and `regex.Match { start, end, text }` (byte offsets) are made only by
the library (E283); `==` on a match compares `start`, `end` and `text`. Every search has a work
budget of `min(8 × (instructions + 1), 2048) × (bytes + 1) + 2^22` steps, at most 2^30 or
`512 × (bytes + 1)`, whichever is more (a walk, `find_all`, `replace`, `replace_expand`, `split`,
shares one), and fails with kind `limit` past it;
so does a `find_all` or `split` result over 1 GiB, or over 1 GiB of new text. Classes, `\b` and `(?i)` are ASCII; `.` is one UTF-8 character.

```
use regex

fn main()! {
    let kv = regex.compile("(?P<key>\\w+)=(?P<value>\\S*)")?
    for m in kv.find_all("a=1 b=two")? {
        print("{m.named("key") ?? ""} -> {m.named("value") ?? ""}")
    }
    print(kv.replace_expand("a=1", "$<value>=$<key>")?)
}
```

## Printing

`print(x)` prints one value and a newline; join several with interpolation: `print("{a} {b}")`.
`eprint(x)` is the same on stderr, for progress and warnings; what `print` wrote before it comes
first.
A `Str` prints as is. Inside lists, maps and structs, values print the way you would write them:
`["a", "b"]`, `{"k": 1}`, `Point { x: 1, y: 2 }`, `Shape.circle(1.0)`, `none`. Floats always show a
`.` or an exponent: `3.0`, `0.1`, `1e+16`.

## Built-in methods (v0)

Methods marked *changes it* work in place, so the value must be a `var`. The others return a new
value and leave the original alone.

### Str

| Method | Gives | Notes |
| --- | --- | --- |
| `len()` | `Int` | bytes; for characters use `s.split("").len()` |
| `upper_ascii()`, `lower_ascii()` | `Str` | ASCII letters only |
| `trim()` | `Str` | removes surrounding spaces, tabs and newlines |
| `starts_with(s)`, `ends_with(s)`, `contains(s)` | `Bool` | |
| `find(s)` | `Int?` | byte offset of the first match |
| `split(sep)` | `List[Str]` | `split("")` gives characters |
| `lines()` | `List[Str]` | no final empty line; `\r\n` is fine |
| `replace(a, b)` | `Str` | every `a` becomes `b` |
| `to_int()`, `to_float()` | `Int?`, `Float?` | ignore surrounding spaces |
| `s[a..b]` | `Str` | bytes `a` to `b-1` |

### List[T]

| Method | Gives | Notes |
| --- | --- | --- |
| `len()` | `Int` | |
| `get(i)` | `T?` | `none` when `i` is out of range |
| `first()`, `last()` | `T?` | `none` when empty |
| `contains(x)` | `Bool` | |
| `join(sep)` | `Str` | `List[Str]` only |
| `xs[i]`, `xs[a..b]` | `T`, `List[T]` | out of range stops the program |
| `push(x)` | *changes it* | adds `x` at the end |
| `pop()` | `T?` | *changes it*: removes the last item; `none` when empty |
| `sort()` | *changes it* | stable; Int, Float or Str items |
| `sort_by_key(\|x\| key)` | *changes it* | stable; the key is an Int, Float or Str, e.g. `people.sort_by_key(\|p\| p.age)`; for descending order, `reverse()` after |
| `reverse()` | *changes it* | |

### Map[K, V]

| Method | Gives | Notes |
| --- | --- | --- |
| `len()` | `Int` | |
| `get(k)` | `V?` | `none` when `k` is missing |
| `has(k)` | `Bool` | |
| `keys()`, `values()` | `List[K]`, `List[V]` | in insertion order |
| `m[k]` | `V` | a missing key stops the program |
| `m[k] = v` | *changes it* | adds or replaces |
| `remove(k)` | *changes it* | |

### Conversions and closures

- `Int(x)`: a Float truncates toward zero, a Bool gives 0 or 1. `Float(n)`. `Str(x)` takes any value.
- A closure `|x| expr` is allowed only as the argument of `sort_by_key`.

## Exit codes

`0` ok · `1` an error reached `main` · `2` a bug stopped the program · `3` check errors, did not run ·
`64` wrong command-line usage.

`exit(code)` ends the program at once with `code`, 0 to 255 (anything else stops the program as a
bug). What was printed comes out first; nothing after the call runs.

A bug (exit `2`) prints where it happened and the calls that led there; a long chain of calls
shows its first and last 20 and folds repeated ones (`... N more calls ...`). Besides a bad index,
a missing key, overflow and the like, these are bugs: recursion more than 2000 calls deep or deeper
than the stack allows, and comparing or printing a value nested too deeply for the stack (a chain
of millions of enum variants). Building and freeing such a value always works.

Values are freed as soon as nothing uses them (reference counts; values never form cycles).
Passing or copying a value shares it; changing a shared value copies it first, so a copy is never
changed by changing the original. `s += t` and `s = s + t` on a string grow it in place.

## Coming next

Built-in module `csv`; a `json` value of any shape (today `json.decode` needs a type); `Bytes`; raw and multi-line strings; `if`
as a value; `allow read|write|run|net` lines enforced by the kernel; tasks with `scope { spawn ... }`
and `parallel for`.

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

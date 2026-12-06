# rite

rite is a small scripting language for operating Linux. It is designed to be written by AI agents
and read by people. The whole program is checked before it runs: if anything is wrong, nothing runs,
and every problem comes with its fix.

```rite
struct File {
    name: Str
    size: Int
}

fn main() {
    var files = [
        File { name: "notes.txt", size: 1200 },
        File { name: "photo.jpg", size: 48000 },
        File { name: "todo.md", size: 300 },
    ]
    files.sort_by_key(|f| f.size)
    for f in files {
        print("{f.size} {f.name}")
    }
}
```

## Why rite

- **Checked before it runs.** Types, names, every `match` case and every error are checked first.
  A typo or a missing case is a message with a fix, not a crash halfway through a job.
- **Errors can't be ignored.** A call that can fail must be handled with `?`, `??` or `match`, or
  the program doesn't run.
- **No sharing by accident.** Values are copied, so changing a list in one place never changes it
  somewhere else.
- **No surprises.** `for` is the only loop, `/` on Ints gives an Int, nothing converts silently,
  and one name always means one thing.
- **One binary.** The checker, the runtime and these docs are all in `rite`. `rite --docs` opens
  them offline.

## Where to go next

- [Getting started](start): install rite and run your first program.
- [Language reference](reference): the whole language on one page.
- [Error codes](errors/index): every message the checker can give, with a fixed example.
- [Coming from Python](python): the same ideas in rite, and the Python bugs rite refuses.

> rite is at v0, an early design. The language core works; the Linux library (files, processes,
> JSON) comes next.

# Getting started

## Install

rite is built from source with [Zig](https://ziglang.org) 0.17.1:

```sh
git clone https://github.com/fakelozic/rite.git
cd rite
zig build -Doptimize=ReleaseSafe
cp zig-out/bin/rite ~/.local/bin/
```

rite runs on Linux 7.0 or newer.

## Your first program

Save this as `hello.rite`:

```rite
fn main() {
    let name = "world"
    print("hello, {name}")
}
```

Run it with `rite hello.rite` (or `rite run hello.rite`). A program starts at `fn main()`, and
`{...}` inside a string puts a value in.

## Run it as a script

Add `#!/usr/bin/env rite` as the first line, make the file executable with `chmod +x hello.rite`,
and run it as `./hello.rite`. The file doesn't need the `.rite` extension.

## When something is wrong

rite checks the whole program first. Here a name is misspelled, so nothing runs:

```rite error=E290
fn main() {
    let total = 3
    print(totl)
}
```

Every problem has a code (here [E290](errors/E290)), the place, and a fix. `rite check --json`
gives the same problems as JSON, one per line.

## Errors are values you must handle

A function that can fail says so with `!` and fails with `fail("...")`. Callers handle it with
`?`, `??` or `match`, and a program that leaves one unhandled doesn't run:

```rite
fn parse_port(s: Str) -> Int! {
    let n = s.to_int() ?? fail("not a number: {s}")
    if n < 1 or n > 65535 {
        fail("out of range: {n}")
    }
    return n
}

fn main() {
    print(parse_port("8080") ?? 80)
    match parse_port("http") {
        ok(p) => print("port {p}")
        err(e) => print("bad port: {e.message}")
    }
}
```

## Next

The [language reference](reference) covers the whole language on one page. If you know Python,
[Coming from Python](python) maps what you know to rite.

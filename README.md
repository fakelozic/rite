# rite

A strictly checked scripting language for AI agents (and people) running jobs on Linux.

> **Status: on hold (2026-12-08).** A test of whether AI agents write rite as reliably and cheaply as
> Python + a type checker said no: on both models tried, rite was less often correct on the first try
> and cost 1.4-2.4x the tokens. Details: [research/worth-test](research/worth-test/README.md). The
> code here works and is tested, but rite is not being developed further for now.

## What it is for

rite is meant for the scripts an agent writes to operate a Linux machine: inspecting the system,
moving files, running commands, and turning logs, JSON and CSV into reports. The whole program is
type-checked before anything runs, so a script either runs correctly or doesn't start.

## Design in short

- **AI first, humans second.** A spec small enough to read in context (`rite spec`), one way to write
  each thing, and errors that state the exact fix, as text or JSON.
- **Strict.** No null (`T?` instead), no implicit number conversions, no `Any`, no shadowing.
  Errors are values that must be handled (`?`, `??`, `match`).
- **Values, not shared objects.** Assigning or passing a value copies it, so two names never
  secretly share one thing. `let` never changes; `var` may.
- **Structs and enums**, Go/Rust style: data plus methods, enums with payloads and exhaustive `match`.
  No classes, no inheritance.
- **Linux only**, x86_64, a single static binary with no libc. Written in Zig.

## A taste

```
#!/usr/bin/env rite

enum Shape {
    circle(r: Float)
    rect(w: Float, h: Float)
}

fn area(s: Shape) -> Float {
    match s {
        circle(r) => return 3.14159 * r * r
        rect(w, h) => return w * h
    }
}

fn parse_port(s: Str) -> Int! {
    let n = s.to_int() ?? fail("not a number: {s}")
    if n < 1 or n > 65535 {
        fail("out of range: {n}")
    }
    return n
}

fn main()! {
    let shapes = [Shape.circle(1.0), Shape.rect(2.0, 3.5)]
    var total = 0.0
    for s in shapes {
        total += area(s)
    }
    print("total area {total}")
    print(parse_port("8080")?)
}
```

## Planned

- Language core: parser, type checker, reference interpreter.
- Linux library: files, paths, processes, JSON, CSV, with declared permissions.
- Fast bytecode VM, checked against the reference interpreter.
- Lightweight tasks and parallel loops.

## License

rite is licensed under the [Mozilla Public License 2.0](LICENSE). You can use it in any
project, open or closed; changes to rite's own files must be shared under the same license.
Programs you write in rite are yours, under any license you choose.

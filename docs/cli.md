# The rite command

| Command | What it does |
| --- | --- |
| `rite FILE [ARGS...]` | Check, then run. Same as `rite run FILE`; this is what `#!/usr/bin/env rite` runs. |
| `rite run [--json] FILE [ARGS...]` | Check the program; if it has no problems, run it. |
| `rite check [--json] FILE` | Only check. Nothing runs. |
| `rite spec` | Print the language spec (the [language reference](reference)) as text. |
| `rite --docs [PAGE]` | Open these docs in your browser, offline. Also `rite docs`. |
| `rite lsp` | The language server, for editors. It talks LSP on stdin and stdout. |

`FILE` is a path. A path ending in `.rite` or containing a `/` runs directly, so `rite x.rite` and
`./script` (with a `#!/usr/bin/env rite` line) both work.

Options such as `--json` come before `FILE`. Everything after `FILE` belongs to the program:
`rite run x.rite a b --json` and `./script a b --json` both give `["a", "b", "--json"]` to
`env.args()`.

`check` and `run` also load every file that `FILE` uses (`use "./util.rite"`, see Modules in the
[language reference](reference)) and check them all; if any file has a problem, nothing runs. Each
message names its own file: `lib/util.rite:3:5: error[E201]: ...`.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | The program finished. |
| `1` | An error reached the top of `main` (`fn main()!` handed it up). |
| `2` | A bug stopped the program: a panic, such as an index out of range. |
| `3` | The checker found problems, so the program did not run. |
| `64` | The command line was wrong. |

A program can also end with a code of its own: `exit(code)`, 0 to 255.

## Problems as JSON

With `--json`, problems are printed as one JSON object per line on stderr, so tools and agents
can read them without parsing text. A check problem:

```json
{"file":"x.rite","line":2,"col":18,"end_line":2,"end_col":21,"code":"E201","message":"the value of `x` should be `Int`, but this is `Str`","fix":"parse it: `s.to_int() ?? 0`"}
```

An error that reached `main` (exit 1), and a panic with the calls that led to it (exit 2):

```json
{"kind":"error","file":"x.rite","line":2,"col":5,"message":"boom","error_kind":"other","function":"f","trace":[]}
{"kind":"panic","file":"x.rite","line":3,"col":14,"message":"index 3 is out of range for a list of length 1 (valid: 0 to 0)","trace":[{"function":"main","times":1}]}
```

`error_kind` is the error's `e.kind`: `not_found` for `fs.read("x.txt"): no such file or
directory`, `other` for a `fail(msg)`, the kind given for `fail(msg, kind)`. Without `--json` the
kind is in the first line: `error[not_found]: fs.read("x.txt"): no such file or directory`.

In a program of several files, each problem has its own `file`, and each call in a `trace` has the
file of the place it was called from: `{"function":"nth","file":"main.rite","line":9,"col":11,"times":1}`.

Every check problem has a `code`; [Error codes](errors/index) lists them all, each with a fixed
example.

## The docs

`rite --docs` serves this site from the `rite` binary itself, on your own machine only
(`127.0.0.1`, port 7483, or a free port if that one is taken), and opens it in your default web
browser. Nothing is downloaded. It runs until you press Ctrl+C.

- `rite --docs E142` opens the page for an error code; `rite --docs start` opens a page by name.
- The browser is `$BROWSER` if you set it, otherwise whatever `xdg-open` uses for web addresses.
- `rite --docs --no-open` serves the docs and prints the address, without opening a browser.
- `--exit-on-stdin-close` stops the server when its stdin closes: a program that starts it with a
  pipe (the VS Code extension does) takes it down with it, even when that program crashes.
- `rite --docs --print-path` writes the site to `~/.cache/rite/docs/` (or under `$XDG_CACHE_HOME`)
  and prints the page's file path. Nothing is served, so tools and scripts can read the files.

Why a local server and not a file: a browser installed as a Flatpak or Snap may only open the one
file it is handed, without the pages, styles and scripts next to it.

## The language server

`rite lsp` is the language server built into the `rite` binary, for editors that speak the
Language Server Protocol (LSP). The editor starts it and talks to it on stdin and stdout; you don't
run it yourself. The [VS Code extension](https://github.com/fakelozic/rite/tree/main/editors/vscode)
starts it for `.rite` files.

It gives:

- **Errors as you type**: the same problems as `rite check`, each with its code, and the fix on a
  second line (`fix: ...`). After a syntax error only that first error shows, until it is fixed.
  Problems in a file the program `use`s show under that file, open or not (VS Code lists them in
  the Problems panel).
- **Hover**: what the name under the cursor is, written as rite: `let total: Int`,
  `fn area(s: Shape) -> Float`.
- **Go to definition**, also into a file the program `use`s.
- **Outline**: the file's functions, structs (fields, methods), enums (variants) and constants.
- **Completion**: the names you can write at the cursor (locals in scope, the file's functions,
  constants, types and modules, built-ins and keywords). After `name.`: a built-in module's
  functions and types (`regex.`), a value's fields and methods (`re.`, `m.`, `s.`), an enum's
  variants, each with its type or signature; also while the line with the dot doesn't parse yet.

It checks what is in the editor, saved or not: when `main.rite` does `use "./util.rite"` and
`util.rite` is open with unsaved changes, `main.rite` is checked against those. A file with no
path yet (an untitled tab) is checked on its own. A used file that appears or changes later
(created in the editor, saved, or changed on disk by `git checkout`) checks its users again; for
changes on disk the editor has to report them (`workspace/didChangeWatchedFiles`; the VS Code
extension watches `**/*.rite`).

It only checks: it never runs your program. Messages to the editor go to stdout and its own log
lines to stderr. It ends when the editor asks it to (exit code 0) or when stdin closes, and with
exit code 1 when a message arrives without a usable `Content-Length` header (the editor then
starts a new server).


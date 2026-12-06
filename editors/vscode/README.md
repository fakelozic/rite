# rite for VS Code

Editor support for [rite](../../SPEC.md), a small, strictly checked scripting language
(`.rite` files).

- **Language server** (`rite lsp`): errors as you type, hover, go to definition, the outline
  (document symbols) and completion. Errors in a file your program `use`s show under that file
  (in the Problems panel when it isn't open). The extension watches `**/*.rite` on disk, so a used
  file that is created or changed outside the editor (`git checkout`) re-checks the files using it.
- **Commands** (Ctrl+Shift+P, all under "rite"):
  - **rite: Run file** saves the file and runs `rite <file>` in a terminal (also the ▷ button in
    the editor title). It needs a trusted workspace.
  - **rite: Explain error** opens the docs page for the error under the cursor (`errors/E120`), or
    asks for a code.
  - **rite: Open docs** opens the docs home page.
  - **rite: Restart language server**.

  The docs come from one `rite --docs --no-open --exit-on-stdin-close` process that the extension
  starts on first use and stops when VS Code closes (if the extension host crashes, the server
  sees its stdin close and stops too); pages open in your browser.
- **Syntax highlighting** with standard TextMate scopes, so any theme colours it: comments and the
  `#!` line, strings with `{expr}` interpolation (the expression is highlighted as code) and escapes,
  numbers, keywords, `and`/`or`/`not`, types, function and method names, `self`, `UPPER_CASE`
  constants, enum variants (`Shape.circle`), `match` arm patterns (`some(v)`, `ok(v)`, `err(e)`,
  `_`) and closure parameters (`|x| ...`).
- **Language configuration**: `#` comments (toggle with Ctrl+/), bracket matching, auto-closing
  and surrounding pairs, and indentation after `{`.
- **Snippets**: `main`, `fn`, `fnf` (a function that can fail), `struct`, `enum`, `match`,
  `forin`, `forr` (range), `iflet`, `matchres` (match `ok`/`err`).
- **File icon** for `.rite` files. Files starting with `#!/usr/bin/env rite` are recognised too.

Highlighting, snippets and the language configuration need no binary: they keep working when
`rite` isn't found, and the extension then shows one message with a "Set path" button.

## Pointing it at the binary

The extension runs `rite` from `PATH`. If it isn't there (VS Code started from a desktop launcher
often has a shorter `PATH` than your terminal), it tries `~/.local/bin/rite`. Otherwise set the
path in your user settings:

```json
"rite.path": "~/zig/rite/zig-out/bin/rite"
```

A leading `~` is expanded. A relative path (`./zig-out/bin/rite`) is resolved against the first
workspace folder, and only in a trusted workspace (so a repository can't pick the binary it runs).
Changing `rite.path` restarts the language server.

The binary needs the `lsp` command (`rite` with no arguments lists it). An older `rite` without it
gets one message asking you to update it; Run file and the docs commands still use it.

## Settings

| Setting | Default | |
| --- | --- | --- |
| `rite.path` | `"rite"` | The binary: a name looked up on `PATH`, or a path. |
| `rite.trace.server` | `"off"` | `messages` or `verbose` logs the LSP traffic to the "rite trace" output. |

The extension's own log is the "rite" output.

**Workspace Trust.** In an untrusted workspace the language server still runs, but `rite.path`
is read only from your user settings (a workspace can't pick the binary), and Run file is off.

## Try it

After `npm install && npm run bundle`, start VS Code from this folder with the extension loaded
from source, in a throwaway profile so
your own settings and extensions are untouched:

```sh
code --extensionDevelopmentPath=. \
     --user-data-dir "$HOME/.cache/rite-vscode-dev/data" \
     --extensions-dir "$HOME/.cache/rite-vscode-dev/extensions" \
     ../../tests/cases/basics.rite
```

Delete `~/.cache/rite-vscode-dev` when you are done. To see the scopes under the cursor, run
**Developer: Inspect Editor Tokens and Scopes** from the command palette.

## Build and test

```sh
npm install
npm run check     # strict type check (tsc --noEmit), bundle (esbuild -> out/extension.js), grammar tests
npm run package   # rite-<version>.vsix, with the bundle only (no node_modules)
```

The client is TypeScript (`src/extension.ts`, TypeScript 7 in strict mode) and uses
`vscode-languageclient`; esbuild bundles it into one file with `vscode` left external.

The grammar has assertion tests in `test/*.test.rite` and a snapshot test in `test/snap/`
(`npm test`).

`npm run test:e2e` runs the client in a real VS Code against a fake `rite`
(`test/e2e/fake-rite.js`): diagnostics, hover, Explain error, Open docs, Restart, Run file and
path changes. `npm run test:e2e:real` runs it against the real server, `../../zig-out/bin/rite`
(run `zig build` first): diagnostics (UTF-16 columns), hover, go to definition into a used file,
outline, completion, and unsaved edits of the file and of a file it uses (`test/e2e/suite-real.js`).
Both are fully isolated (their own profile, extensions folder, `HOME`, runtime folder and D-Bus
session under `.zig-cache/`, a virtual display, no core dumps) and need `code`, `xvfb-run` and
`dbus-run-session`.

After an intended grammar change, refresh the snapshot with
`npx vscode-tmgrammar-snap -g syntaxes/rite.tmLanguage.json -u "test/snap/*.rite"` and review the diff.

## License

[MPL-2.0](LICENSE), like rite itself.

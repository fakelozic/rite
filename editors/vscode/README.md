# rite for VS Code

Editor support for [rite](../../SPEC.md), a small, strictly checked scripting language
(`.rite` files).

This first version is declarative only: no language server, and it never runs the compiler.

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

## Try it

From this folder, start VS Code with the extension loaded from source, in a throwaway profile so
your own settings and extensions are untouched:

```sh
code --extensionDevelopmentPath=. \
     --user-data-dir "$HOME/.cache/rite-vscode-dev/data" \
     --extensions-dir "$HOME/.cache/rite-vscode-dev/extensions" \
     ../../tests/cases/basics.rite
```

Delete `~/.cache/rite-vscode-dev` when you are done. To see the scopes under the cursor, run
**Developer: Inspect Editor Tokens and Scopes** from the command palette.

## Tests

The grammar has assertion tests in `test/*.test.rite` and a snapshot test in `test/snap/`:

```sh
npm install
npm test
```

After an intended grammar change, refresh the snapshot with
`npx vscode-tmgrammar-snap -g syntaxes/rite.tmLanguage.json -u "test/snap/*.rite"` and review the diff.

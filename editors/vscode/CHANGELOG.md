# Changelog

## 0.1.0

- Language client: starts `rite lsp` (diagnostics, hover, go to definition, document symbols,
  completion). Checks the binary first; if it's missing, or too old to have `lsp`, one message
  with "Set path", and highlighting keeps working.
- Settings: `rite.path` (default `rite` on `PATH`, then `~/.local/bin/rite`; changing it restarts
  the server) and `rite.trace.server`.
- Commands: Run file (needs Workspace Trust), Open docs, Explain error (through one
  `rite --docs --no-open` process the extension owns) and Restart language server.
- Built with TypeScript 7 (strict) and bundled with esbuild; the .vsix carries no `node_modules`.
- Checkpoint 3 review fixes: a `**/*.rite` file watcher feeds `workspace/didChangeWatchedFiles`
  (a used file created or changed on disk re-checks its users); the docs server is started with
  `--exit-on-stdin-close` and a stdin pipe, so it doesn't outlive a crashed extension host; a
  relative `rite.path` is resolved against the workspace folder (trusted workspaces only), not
  the extension host's working folder.

## 0.0.1

- First version: syntax highlighting (TextMate grammar), language configuration (comments,
  brackets, indentation), snippets and a file icon for `.rite` files.

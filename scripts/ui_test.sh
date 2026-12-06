#!/usr/bin/env bash
# Headless browser test of the built-in docs (search, theme, menu, copy, every link and anchor).
# Needs node and a Playwright headless Chromium in ~/.cache/ms-playwright; `playwright-core` is
# installed into .zig-cache/uitest on first use. Skips (exit 0) when the browser isn't there.
set -u
cd "$(dirname "$0")/.."
exe=$(ls -d ~/.cache/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-linux64/chrome-headless-shell 2>/dev/null | tail -1)
if [[ -z $exe ]] || ! command -v node >/dev/null; then echo "ui: skipped (no node or headless Chromium)"; exit 0; fi
dir=.zig-cache/uitest
if [[ ! -d $dir/node_modules/playwright-core ]]; then
  mkdir -p "$dir" && (cd "$dir" && npm init -y >/dev/null && npm i --no-audit --no-fund playwright-core >/dev/null) || exit 1
fi
docs=$(dirname "$(./zig-out/bin/rite --docs --print-path)")
cp scripts/ui_test.mjs "$dir/"
mkdir -p .zig-cache/shots
ulimit -c 0
cd "$dir" && timeout 300 node ui_test.mjs "$docs" "$exe" ../shots

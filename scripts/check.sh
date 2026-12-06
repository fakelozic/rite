#!/usr/bin/env bash
# Run everything: unit tests, every tests/cases/*.rite, every program of several files
# (tests/modules/NAME/main.rite, with the files it uses next to it), every example in docs/
# (doc_examples.sh), what `proc` and `fs` programs can't check themselves (proc_test.sh,
# fs_test.sh), time and memory budgets that catch quadratic copying or leaks (stress_test.sh),
# peak memory of big library calls (memory_test.sh), the language server over pipes
# (lsp_test.sh), half-typed regex patterns through check, run and the language server
# (regex_editor_test.sh), the docs server (serve_test.sh) and the docs UI in a headless browser
# (ui_test.sh).
#   - stdout must equal NAME.out (main.out for a module test) when it exists
#   - exit code must equal `# expect-exit: N` (default 0)
#   - `# expect-code: E123` lines: `rite check --json` must report each code
#   - `# expect-err: TEXT` lines: stderr of `rite run` must contain TEXT
#   - `# expect-json: TEXT` lines: stderr of `rite run --json` must contain TEXT
#   - `# args: A B` passes A and B to the program (`env.args()`; split on spaces)
#   - `# setup: CMD` lines run in bash from the repo root before each run (files the program
#     can't make itself, e.g. a file with mode 000); `# needs-nonroot` skips the case for root
#   - `# env: NAME=VALUE` lines set environment variables for the run (e.g. a fake HOME)
set -u
cd "$(dirname "$0")/.."
# every program that ends normally (or with an error reaching main, or a panic) must free all its values
export RITE_LEAKCHECK=1
zig build test || { echo "unit tests FAILED"; exit 1; }
zig build -Doptimize=ReleaseSafe || exit 1
rite=./zig-out/bin/rite
pass=0; fail=0
setup() { # FILE.rite
  local t rc=0
  # -u: a typo in a variable name stops the line instead of expanding to "" (then `rm -rf $d/x` is `/x`)
  while IFS= read -r t; do bash -uc "$t" || { echo "FAIL setup in $1: $t"; rc=1; }; done < <(grep -oP '^# setup: \K.*' "$1")
  return $rc
}
one() { # FILE.rite OUT
  local f=$1 outf=$2 ok=1 want_exit codes out got_exit json t args=() envs=()
  if grep -q '^# needs-nonroot' "$f" && [[ $(id -u) == 0 ]]; then echo "skip $f (root)"; return; fi
  want_exit=$(grep -m1 -oP '^# expect-exit: \K\d+' "$f" || echo 0)
  codes=$(grep -oP '^# expect-code: \K\S+' "$f" || true)
  read -ra args <<<"$(grep -m1 -oP '^# args: \K.*' "$f" || true)"
  mapfile -t envs < <(grep -oP '^# env: \K.*' "$f")
  setup "$f" || ok=0
  out=$(env "${envs[@]}" $rite run "$f" "${args[@]}" 2>.zig-cache/rite-err); got_exit=$?
  if [[ $got_exit != "$want_exit" ]]; then echo "FAIL $f: exit $got_exit, want $want_exit"; cat .zig-cache/rite-err; ok=0; fi
  if [[ -f $outf ]] && [[ "$(cat "$outf")" != "$out" ]]; then
    echo "FAIL $f: stdout differs"; diff -u "$outf" <(printf '%s\n' "$out") | head -20; ok=0
  fi
  if [[ -n $codes ]]; then
    json=$($rite check --json "$f" 2>&1)
    for c in $codes; do
      grep -q "\"code\":\"$c\"" <<<"$json" || { echo "FAIL $f: no $c in: $json"; ok=0; }
    done
  fi
  while IFS= read -r t; do
    grep -qF -- "$t" .zig-cache/rite-err || { echo "FAIL $f: stderr lacks: $t"; cat .zig-cache/rite-err; ok=0; }
  done < <(grep -oP '^# expect-err: \K.*' "$f")
  if grep -q '^# expect-json: ' "$f"; then
    setup "$f" || ok=0
    json=$(env "${envs[@]}" $rite run --json "$f" "${args[@]}" 2>&1 >/dev/null)
    while IFS= read -r t; do
      grep -qF -- "$t" <<<"$json" || { echo "FAIL $f: --json lacks: $t"; echo "$json"; ok=0; }
    done < <(grep -oP '^# expect-json: \K.*' "$f")
  fi
  if ((ok)); then pass=$((pass+1)); else fail=$((fail+1)); fi
}
for f in tests/cases/*.rite; do one "$f" "${f%.rite}.out"; done
for d in tests/modules/*/; do one "${d}main.rite" "${d}main.out"; done
# arguments after the script reach `env.args()` however it is started, a shebang script included
args_ok() { if [[ $1 == '["a", "b c", "--json"]' ]]; then pass=$((pass+1)); else echo "FAIL args via $2: $1"; fail=$((fail+1)); fi; }
args_ok "$($rite run tests/cases/lib_args.rite a 'b c' --json)" "rite run FILE"
args_ok "$($rite tests/cases/lib_args.rite a 'b c' --json)" "rite FILE"
cp tests/cases/lib_args.rite .zig-cache/args-shebang && chmod +x .zig-cache/args-shebang
args_ok "$(PATH="$PWD/zig-out/bin:$PATH" .zig-cache/args-shebang a 'b c' --json)" "a shebang"
rm -f .zig-cache/args-shebang
rm -f .zig-cache/rite-err
echo "cases: $pass passed, $fail failed"
((fail == 0)) || exit 1
./scripts/doc_examples.sh || exit 1
./scripts/proc_test.sh || exit 1
./scripts/fs_test.sh || exit 1
./scripts/stress_test.sh || exit 1
./scripts/memory_test.sh || exit 1
./scripts/lsp_test.sh || exit 1
./scripts/regex_editor_test.sh || exit 1
./scripts/serve_test.sh || exit 1
./scripts/size_test.sh || exit 1
./scripts/ui_test.sh

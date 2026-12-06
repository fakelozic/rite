#!/usr/bin/env bash
# Run everything: unit tests, every tests/cases/*.rite, every program of several files
# (tests/modules/NAME/main.rite, with the files it uses next to it), every example in docs/
# (doc_examples.sh), the docs server (serve_test.sh) and the docs UI in a headless browser (ui_test.sh).
#   - stdout must equal NAME.out (main.out for a module test) when it exists
#   - exit code must equal `# expect-exit: N` (default 0)
#   - `# expect-code: E123` lines: `rite check --json` must report each code
#   - `# expect-err: TEXT` lines: stderr of `rite run` must contain TEXT
#   - `# expect-json: TEXT` lines: stderr of `rite run --json` must contain TEXT
set -u
cd "$(dirname "$0")/.."
zig build test || { echo "unit tests FAILED"; exit 1; }
zig build -Doptimize=ReleaseSafe || exit 1
rite=./zig-out/bin/rite
pass=0; fail=0
one() { # FILE.rite OUT
  local f=$1 outf=$2 ok=1 want_exit codes out got_exit json t
  want_exit=$(grep -m1 -oP '^# expect-exit: \K\d+' "$f" || echo 0)
  codes=$(grep -oP '^# expect-code: \K\S+' "$f" || true)
  out=$($rite run "$f" 2>.zig-cache/rite-err); got_exit=$?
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
    json=$($rite run --json "$f" 2>&1 >/dev/null)
    while IFS= read -r t; do
      grep -qF -- "$t" <<<"$json" || { echo "FAIL $f: --json lacks: $t"; echo "$json"; ok=0; }
    done < <(grep -oP '^# expect-json: \K.*' "$f")
  fi
  if ((ok)); then pass=$((pass+1)); else fail=$((fail+1)); fi
}
for f in tests/cases/*.rite; do one "$f" "${f%.rite}.out"; done
for d in tests/modules/*/; do one "${d}main.rite" "${d}main.out"; done
rm -f .zig-cache/rite-err
echo "cases: $pass passed, $fail failed"
((fail == 0)) || exit 1
./scripts/doc_examples.sh || exit 1
./scripts/serve_test.sh || exit 1
./scripts/ui_test.sh

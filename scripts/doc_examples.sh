#!/usr/bin/env bash
# Check every example in the docs.
#   ```rite              must pass `rite check` and `rite run` must exit 0
#   ```rite error=E123   `rite check` must report E123 and no other code (exit 3)
#   ```rite-frag         not run: one file of a program of several (tests/modules runs those); on an
#                        error page it counts as the right example, `rite-frag error=E123` as the wrong one
# Also checks that every error code the compiler can emit has a page in docs/errors/, that every
# page belongs to a real code, and that each page has a wrong and a right example.
set -u
cd "$(dirname "$0")/.."
rite=${RITE:-./zig-out/bin/rite}
out=.zig-cache/docex
rm -rf "$out"
mkdir -p "$out"
pass=0
fail=0
bad() { echo "FAIL $*"; fail=$((fail + 1)); }

# 1. every emitted code has a page, every page is a real code
# the compiler's sources (the checker and parser are split into several files; tests excluded)
compiler=$(ls src/lexer.zig src/pars*.zig src/loader.zig src/check*.zig src/main.zig | grep -v '_test\.zig$')
emitted=$(grep -ohE '"E[0-9]{3}"' $compiler | tr -d '"' | sort -u)
pages=$(ls docs/errors/ | sed -n 's/^\(E[0-9]\{3\}\)\.md$/\1/p' | sort -u)
for c in $(comm -23 <(echo "$emitted") <(echo "$pages")); do bad "$c has no page docs/errors/$c.md"; done
for c in $(comm -13 <(echo "$emitted") <(echo "$pages")); do bad "docs/errors/$c.md: the compiler never emits $c"; done

# 1b. every diagnostic comes with a fix: no literal `null` fix in the source
nofix=$(grep -nE '(c\.err|p\.fail)\("E[0-9]+", [^,]+(\([^)]*\))?, null' $compiler)
[[ -z $nofix ]] || bad "diagnostics without a fix: $nofix"

# 2. split each page into one file per example: PAGE.N.WANT.rite (WANT = ok or a code)
for md in docs/*.md docs/errors/*.md; do
  base=$(basename "$md" .md)
  [[ $md == docs/errors/* ]] || base="page-$base"
  awk -v dir="$out" -v base="$base" '
    /^```rite-frag/ { n++; want = ($2 ~ /^error=/) ? "frag-" substr($2, 7) : "frag"; f = dir "/" base "." n "." want ".txt"; blk = 1; printf "" > f; next }
    /^```rite( |$)/ { n++; want = ($2 ~ /^error=/) ? substr($2, 7) : "ok"; f = dir "/" base "." n "." want ".rite"; blk = 1; printf "" > f; next }
    /^```/ && blk { blk = 0; close(f); next }
    blk { print > f }
  ' "$md"
  [[ $md == docs/errors/* ]] || continue # guide pages may have any mix of examples
  compgen -G "$out/$base.*.ok.rite" >/dev/null || compgen -G "$out/$base.*.frag.txt" >/dev/null || bad "$md has no right example (\`\`\`rite)"
  compgen -G "$out/$base.*.E*.rite" >/dev/null || compgen -G "$out/$base.*.frag-E*.txt" >/dev/null || bad "$md has no wrong example (\`\`\`rite error=...)"
  for f in "$out/$base".*.E*.rite "$out/$base".*.frag-E*.txt; do
    [[ -e $f ]] || continue
    want=${f%.*}; want=${want##*.}; want=${want#frag-}
    [[ $want == "$base" ]] || bad "$md: a wrong example expects $want, not $base"
  done
done

# 3. run them
for f in "$out"/*.rite; do
  want=${f%.rite}; want=${want##*.}
  if [[ $want == ok ]]; then
    msg=$(timeout 10 "$rite" run "$f" 2>&1 >/dev/null); code=$?
    if [[ $code != 0 ]]; then bad "$f: right example exits $code: $msg"; continue; fi
  else
    json=$(timeout 10 "$rite" check --json "$f" 2>&1); code=$?
    got=$(grep -oE '"code":"E[0-9]{3}"' <<<"$json" | cut -d'"' -f4 | sort -u | tr '\n' ' ')
    if [[ $code != 3 || $got != "$want " ]]; then bad "$f: want only $want (exit 3), got [${got}] exit $code: $json"; continue; fi
    if grep -q '"fix":null' <<<"$json"; then bad "$f: $want has no fix: $json"; continue; fi
  fi
  pass=$((pass + 1))
done
echo "doc examples: $pass passed, $fail failed"
((fail == 0))

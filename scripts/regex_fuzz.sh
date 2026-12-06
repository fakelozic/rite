#!/usr/bin/env bash
# Differential fuzzer for rite's regex engine: random patterns and texts (regex_fuzz_gen.py),
# Go's answers (research/regex/oracle), rite's checker (tools/regex_check.zig). Batches of
# 2000 cases, rotating structured, --any and --lit patterns (--lit: the shapes the prefilters
# read), for SECONDS (default 120) of wall time. Every case also runs with each fast path on
# alone, all on and all off (fixture.zig); the summary says how often each path acted.
# One process at a time, each under a 1.5 GB address-space cap and a 60 s timeout. A crash, a
# hang or a disagreement with Go is written to .zig-cache/regex-fuzz/findings/ and fails the run.
# Needs `go` (nothing is downloaded). Usage: scripts/regex_fuzz.sh [SECONDS] [SEED]
set -uo pipefail
cd "$(dirname "$0")/.."
secs=${1:-120}
seed=${2:-1}
out=.zig-cache/regex-fuzz
mkdir -p "$out/findings"
ulimit -c 0
export GOCACHE="$PWD/.zig-cache/research/regex/gocache" GOFLAGS=-mod=mod
oracle=.zig-cache/research/regex/oracle
(cd research/regex/oracle && go build -o "../../../$oracle" .) || exit 1
zig build regex-check -Doptimize=ReleaseSafe || exit 1
end=$((SECONDS + secs))
batches=0; cases=0; found=0; notes=0
: > "$out/paths.txt"
while ((SECONDS < end)); do
  modes=("" --any --lit); mode=${modes[batches % 3]}
  s=$((seed * 100000 + batches))
  python3 -I scripts/regex_fuzz_gen.py 2000 "$s" $mode > "$out/in.jsonl"
  "$oracle" < "$out/in.jsonl" > "$out/want.jsonl" || { echo "oracle failed on batch $s"; exit 1; }
  timeout 60 prlimit --as=1500000000 ./zig-out/bin/regex-check "$out/want.jsonl" $mode > "$out/got.txt" 2>&1
  rc=$?
  n=$(wc -l < "$out/want.jsonl"); cases=$((cases + n))
  notes=$((notes + $(grep -c '^note:' "$out/got.txt")))
  grep '^note:' "$out/got.txt" >> "$out/notes.txt"
  grep '^paths' "$out/got.txt" >> "$out/paths.txt"
  if ((rc != 0)); then
    found=$((found + 1))
    f="$out/findings/batch-$s${mode}"
    cp "$out/want.jsonl" "$f.jsonl"; cp "$out/got.txt" "$f.txt"
    case $rc in
      124) echo "HANG in batch $s (over 60 s): $f.jsonl" ;;
      1) echo "DISAGREE in batch $s: $(grep -c '^FAIL' "$out/got.txt") cases, see $f.txt" ;;
      *) echo "CRASH (exit $rc) in batch $s: $f.txt"; tail -5 "$out/got.txt" ;;
    esac
  fi
  batches=$((batches + 1))
done
awk '{for (i = 2; i <= NF; i++) {split($i, kv, "="); sum[kv[1]] += kv[2]}} END {printf "fast paths acted:"; for (k in sum) printf " %s=%d", k, sum[k]; print ""}' "$out/paths.txt"
echo "regex fuzz: $batches batches, $cases cases, $found findings, $notes notes (patterns only Go accepts: $out/notes.txt)"
((found == 0))

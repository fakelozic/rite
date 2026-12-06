#!/usr/bin/env bash
set -euo pipefail
if [[ ${1-} != --capped ]]; then
    exec prlimit --as=1500000000 -- bash "$0" --capped
fi
ulimit -c 0
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
src="$root/research/csv"
scratch="$root/.zig-cache/research/csv"
mkdir -p "$scratch"/{tmp,cargo,go-cache}
export TMPDIR="$scratch/tmp" CARGO_HOME="$scratch/cargo" CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0
export LC_ALL=C GOCACHE="$scratch/go-cache" GOMAXPROCS=1 CGO_ENABLED=0 CCACHE_DISABLE=1
cd "$scratch"
cpu=${BENCH_CPU:-2}

for scanner in 0 1 2; do
    cc -O3 -Wall -Wextra -Werror -march=x86-64 -DSCANNER="$scanner" "$src/parser.c" -o "parser-$scanner"
    cc -Os -march=x86-64 -ffunction-sections -fdata-sections -DSCANNER="$scanner" \
        -c "$src/parser.c" -o "parser-$scanner.o"
done
GOGC=20 GOMEMLIMIT=80MiB go build -p 1 -ldflags="-s -w" -o csv-go "$src/bench.go"
cp "$src"/{Cargo.toml,Cargo.lock,bench.rs} .
taskset -c "$cpu" cargo build --locked --release >&2

uname -sr
cc --version | sed -n '1p'
rustc --version
go version
python3 --version
python3 "$src/corpus.py" corpus.csv
echo "cpu=$cpu runs=7 clock=monotonic peak_rss=gnu_time_kib"
python3 "$src/check.py" ./parser-{0,1,2}
for scanner in 0 1 2; do
    size -A "parser-$scanner.o" | awk -v scanner="$scanner" \
        '/^\.(text|rodata)/ {sum += $2} END {print "scanner=" scanner " object_text_rodata_bytes=" sum}'
done
stat -c 'elf=%n bytes=%s' parser-{0,1,2} csv-go target/release/csv-bench
# Record the pinned Rust alternate path's output on a small unterminated final record.
printf 'item-a,14,ac' > nfa-fixture.csv
for mode in dfa nfa; do
    printf 'unterminated_record_%s=' "$mode"
    taskset -c "$cpu" ./target/release/csv-bench "$mode" nfa-fixture.csv
done
cat corpus.csv >/dev/null
taskset -c "$cpu" python3 - "$src" <<'PY'
from pathlib import Path
import subprocess
import sys
import time

commands = {
    "python": [sys.executable, sys.argv[1] + "/bench.py"],
    "go": ["./csv-go"],
    "rust-dfa": ["./target/release/csv-bench", "dfa"],
    "rust-utf8": ["./target/release/csv-bench", "utf8"],
    "rust-nfa": ["./target/release/csv-bench", "nfa"],
    "c-byte": ["./parser-0"],
    "c-memchr": ["./parser-1"],
    "c-sse2": ["./parser-2"],
}
expected = None
for run in range(8):
    names = list(commands)
    for name in names[run % len(names):] + names[:run % len(names)]:
        start = time.perf_counter_ns()
        result = subprocess.run(
            ["/usr/bin/time", "-f", "%M", "-o", "last-rss.txt", *commands[name], "corpus.csv"],
            capture_output=True, text=True, check=True,
        )
        elapsed = time.perf_counter_ns() - start
        counts = result.stdout.strip()
        rss = int(Path("last-rss.txt").read_text())
        if expected is None:
            expected = counts
            print("rows fields decoded_bytes edge_sum = " + counts, flush=True)
        if counts != expected and name == "rust-nfa":
            if not run:
                print("rust-nfa checksum differs; timings are excluded from comparisons = " + counts,
                      flush=True)
        elif counts != expected:
            raise SystemExit(f"{name}: {counts} != {expected}")
        if run:
            print(f"run={run} parser={name} ns={elapsed} peak_rss_kib={rss}", flush=True)
PY

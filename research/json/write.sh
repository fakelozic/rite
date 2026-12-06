#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$root/.zig-cache/research/json"
if [[ ${1-} != --capped ]]; then
    exec flock "$scratch/../benchmark.lock" prlimit --as=1500000000 -- taskset -c "${BENCH_CPU:-2}" bash "$0" --capped
fi
ulimit -c 0
cd "$scratch"
export TMPDIR="$scratch/tmp" LC_ALL=C CCACHE_DISABLE=1
# bench.sh prepares this pinned dependency and the deterministic corpus.
c++ -O3 -std=c++20 -march=x86-64 -I deps/yyjson/src "$root/research/json/writer.cc" yyjson.o -o json-writer
for case in api escapes; do
    ./json-writer "$case" "corpus/$case.json"
done

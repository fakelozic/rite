#!/usr/bin/env bash
set -euo pipefail
if [[ ${1-} != --capped ]]; then
    exec prlimit --as=1500000000 -- bash "$0" --capped
fi
ulimit -c 0
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
src="$root/research/threads"
scratch="$root/.zig-cache/research/threads"
mkdir -p "$scratch"/{tmp,zig-local,zig-global}
export TMPDIR="$scratch/tmp" ZIG_LOCAL_CACHE_DIR="$scratch/zig-local" ZIG_GLOBAL_CACHE_DIR="$scratch/zig-global"
export CCACHE_DISABLE=1
cd "$scratch"
cc -O3 -std=gnu17 -march=x86-64 -Wall -Wextra -Werror -pthread "$src/probe.c" -o probe
# Restrict the compiler's CPU count too, to keep its address space within the cap.
one=${BENCH_CPU:-2}
two=${BENCH_CPUS_TWO:-2,4}
four=${BENCH_CPUS_FOUR:-2,4,6,8}
taskset -c "$one" zig build-exe "$src/spawn.zig" -O ReleaseFast -fno-llvm -fno-lld \
    -target x86_64-linux -fstrip -femit-bin=spawn
uname -sr
cc --version | sed -n '1p'
zig version
echo "cpu_sets=$one/$two/$four runs=7 clock=monotonic"
stat -c 'elf=%n bytes=%s' spawn probe
if readelf -l spawn | rg -q INTERP || readelf -d spawn | rg -q NEEDED; then
    echo "unexpected dynamic dependency in Zig spawn probe" >&2
    exit 1
fi
echo "spawn_elf=static_no_interp_no_needed"
taskset -c "$one" ./probe kernel

measure() {
    local mode=$1 cpus=$2
    shift 2
    LC_ALL=C /usr/bin/time -f "run=$run case=$mode cpus=$cpus peak_rss_kib=%M" \
        -o "$scratch/last-rss.txt" taskset -c "$cpus" "$@"
    cat "$scratch/last-rss.txt"
}
sample() {
    echo "run=$run"
    measure refs "$one" ./probe refs
    measure refs "$two" ./probe refs
    measure refs "$four" ./probe refs
    measure futex "$one" ./probe futex
    measure futex "$two" ./probe futex
    measure pool "$one" ./probe pool
    measure pool "$four" ./probe pool
    measure copy "$one" ./probe copy
    measure spawn "$one" ./spawn
}
for run in {0..7}; do
    if ((run == 0)); then sample >/dev/null; else sample; fi
done

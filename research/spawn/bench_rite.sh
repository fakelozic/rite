#!/usr/bin/env bash
# rite's own spawn module, before/after a change: 1,000 sequential launches of /bin/true from a
# parent with 2 MiB, 100 MiB and 1 GiB resident, and capture of 8 MiB and 100 MiB (half on each
# stream). Also the native clone3 + pidfd launcher from bench.c, as the floor.
#   bash research/spawn/bench_rite.sh [LABEL] [TRIALS]
# Prints TSV: label kind mib n trial elapsed_ns peak_kib resident_kib p50_ns p95_ns count.
# Address space is capped at 1.5 GB, 3 GB for the 1 GiB rows; one process at a time.
set -euo pipefail
ulimit -c 0
here=$(cd -- "$(dirname -- "$0")" && pwd)
root=$(cd -- "$here/../.." && pwd)
scratch="$root/.zig-cache/research/spawn"
mkdir -p "$scratch"/{zig-local,zig-global}
label=${1:-now}
trials=${2:-3}
limit=(prlimit --as=1500000000 --)
"${limit[@]}" zig build-exe -O ReleaseFast -fstrip \
    --cache-dir "$scratch/zig-local" --global-cache-dir "$scratch/zig-global" \
    --dep spawn -Mroot="$here/rite_bench.zig" -Mspawn="$root/src/lib/spawn.zig" -femit-bin="$scratch/rite-spawn-$label"
[[ -x $scratch/native ]] || "${limit[@]}" gcc -std=gnu11 -O2 -Wall -Wextra -Werror -s \
    "$here/bench.c" "$here/launch-x86_64.S" -o "$scratch/native"
row() { # KIND MIB N TRIAL CMD...
    local kind=$1 mib=$2 n=$3 t=$4 cap=1500000000
    shift 4
    ((mib == 1024)) && cap=3000000000
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$kind" "$mib" "$n" "$t" \
        "$(prlimit --as=$cap -- "$@" | cut -f1-6)"
}
# warm-up, discarded: the first runs after idle are several times slower (CPU frequency ramp)
"$scratch/native" launch clone3-pidfd waitpid 2 3000 1 >/dev/null
for t in $(seq "$trials"); do
    for mib in 2 100 1024; do
        row launch "$mib" 1000 "$t" "$scratch/rite-spawn-$label" launch "$mib" 1000
        row native-clone3-pidfd "$mib" 1000 "$t" "$scratch/native" launch clone3-pidfd waitpid "$mib" 1000 1
    done
    for mb in 8 100; do
        row capture "$mb" 1 "$t" "$scratch/rite-spawn-$label" capture 0 1 "$scratch/native" $((mb << 20))
    done
done

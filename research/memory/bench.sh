#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
scratch="$root/.zig-cache/research/memory"
mkdir -p "$scratch"/{tmp,local,global,bin}
if [[ ${1-} != --capped ]]; then
    exec flock "$scratch/../benchmark.lock" prlimit --as=1500000000:3000000000 -- \
        taskset -c "${BENCH_CPU:-2}" bash "$0" --capped "$@"
fi
shift
ulimit -c 0
export TMPDIR="$scratch/tmp" TMP="$scratch/tmp" TEMP="$scratch/tmp" LC_ALL=C
export PYTHONDONTWRITEBYTECODE=1 CCACHE_DISABLE=1 ZIG_GLOBAL_CACHE_DIR="$scratch/global"
export ZIG_LOCAL_CACHE_DIR="$scratch/local"
mode=${1:-all}
case "$mode" in
    all|build)
        shift || true
        python3 research/memory/prepare.py "$scratch"
        variants=(base owned statx scoped keys lists boxes header all profile profile-keys)
        if [[ $mode == build && $# -gt 0 ]]; then variants=("$@"); fi
        for name in "${variants[@]}"; do
            src="$scratch/source/$name"
            printf '# building %s\n' "$name" >&2
            zig build-exe -O ReleaseFast -mcpu=x86_64 -fstrip \
                --dep spec --dep docs_bundle -Mroot="$src/src/main.zig" \
                -Mspec="$scratch/source/SPEC.md" -Mdocs_bundle="$scratch/source/docs.bundle" \
                -femit-bin="$scratch/bin/$name"
        done
        if [[ $mode == build ]]; then exit; fi
        ;;
esac
if [[ $mode == verify ]]; then
    exec python3 research/memory/verify.py "$scratch"
fi
if [[ $mode == run ]]; then shift; fi
if [[ $mode == all || $mode == adapters ]]; then
    research/memory/adapters.sh "$scratch"
    if [[ $mode == adapters ]]; then exit; fi
fi
python3 research/memory/run.py "$scratch" "$@"

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

export BENCH_CPU="${BENCH_CPU:-2}"
ulimit -c 0
root=$PWD
work=.zig-cache/research/vm
inputs=research/vm
mkdir -p "$work" "$inputs/results"
export TMPDIR="$root/$work/tmp"
export TMP="$TMPDIR" TEMP="$TMPDIR" LC_ALL=C
export CCACHE_DISABLE=1
export PYTHONDONTWRITEBYTECODE=1
mkdir -p "$TMPDIR"
exec 9>.zig-cache/research/benchmark.lock
flock 9

cap() { taskset -c "$BENCH_CPU" prlimit --as=1500000000 -- "$@"; }
[[ "$(cap zig version)" == 0.17.1 ]]
cp "$inputs/dispatch.zig.in" "$work/dispatch.zig"
cp "$inputs/layouts.zig.in" "$work/layouts.zig"
cp "$inputs/kernels.lua.in" "$work/kernels.lua"
snapshot="$work/source"
case "${VM_SOURCE:-worktree}" in
    cached) [[ -f "$snapshot/docs.bundle" && -d "$snapshot/tests/cases" ]] ;;
    worktree)
        rm -rf -- "$snapshot"
        mkdir -p "$snapshot/tests"
        cp -r src SPEC.md "$snapshot/"
        cp -r tests/cases tests/modules "$snapshot/tests/"
        git rev-parse HEAD > "$snapshot/base-ref"
        ;;
    *)
        rm -rf -- "$snapshot"
        mkdir -p "$snapshot"
        git archive "$VM_SOURCE" src SPEC.md tests/cases tests/modules | tar -x -C "$snapshot"
        git rev-parse "$VM_SOURCE" > "$snapshot/base-ref"
        ;;
esac
printf '' > "$snapshot/docs.bundle"

case "${1:-all}" in
    dispatch|all)
        cap zig build-exe "$work/dispatch.zig" -O ReleaseFast -fllvm -fno-lld \
            --cache-dir "$work/local" --global-cache-dir "$work/global" \
            -femit-bin="$work/vm" -femit-asm="$work/vm.s"
        cap python3 "$inputs/large_dispatch.py"
        cap zig build-exe "$work/large.zig" -O ReleaseFast -fllvm -fno-lld \
            --cache-dir "$work/local" --global-cache-dir "$work/global" \
            -femit-bin="$work/vm-large"
        if [[ ! -x "$work/lua-5.4.9/src/lua" ]]; then
            if [[ ! -f "$work/lua.tar.gz" ]]; then
                cap curl -fsSL https://www.lua.org/ftp/lua-5.4.9.tar.gz -o "$work/lua.tar.gz"
            fi
            printf '%s  %s\n' 2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6 "$work/lua.tar.gz" |
                sha256sum -c -
            tar -xf "$work/lua.tar.gz" -C "$work"
            cap make -s -j1 -C "$work/lua-5.4.9" linux
        fi
        cap python3 "$inputs/inspect.py"
        cap python3 "$inputs/bench.py"
        ;;
    rc) ;;
    *) echo "usage: $0 [all|dispatch|rc]" >&2; exit 2 ;;
esac

if [[ "${1:-all}" != dispatch ]]; then
    cap python3 "$inputs/count_rc.py"
fi

cap python3 "$inputs/metadata.py" "${1:-all}"

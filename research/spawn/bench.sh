#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0
here=$(cd -- "$(dirname -- "$0")" && pwd)
root=$(cd -- "$here/../.." && pwd)
scratch="$root/.zig-cache/research/spawn"
mkdir -p "$scratch"/{tmp,zig-local,zig-global,go-cache,go-tmp}
export TMPDIR="$scratch/tmp" TMP="$scratch/tmp" TEMP="$scratch/tmp" LC_ALL=C
export CCACHE_DISABLE=1 PYTHONDONTWRITEBYTECODE=1
export XDG_CACHE_HOME="$scratch/runtime-cache" BUN_INSTALL_CACHE_DIR="$scratch/bun-cache"
export GOCACHE="$scratch/go-cache" GOTMPDIR="$scratch/go-tmp" GOMAXPROCS=2 CGO_ENABLED=0 GOTELEMETRY=off
exec 9>"$root/.zig-cache/research/benchmark.lock"
flock 9
cc=${CC:-gcc}
flags=(-std=gnu11 -O2 -Wall -Wextra -Werror -ffunction-sections -fdata-sections -Wl,--gc-sections -s)
limit=(prlimit --as=1500000000 --)
"${limit[@]}" "$cc" "${flags[@]}" "$here/bench.c" "$here/launch-x86_64.S" -o "$scratch/native"
if command -v musl-gcc >/dev/null; then
    if ! "${limit[@]}" musl-gcc "${flags[@]}" -DNO_RING -idirafter /usr/include -idirafter /usr/include/x86_64-linux-gnu \
        "$here/bench.c" "$here/launch-x86_64.S" -o "$scratch/musl"; then
        rm -f "$scratch/musl"
        printf '# musl build unavailable\n'
    fi
fi
if command -v zig >/dev/null; then
    if ! "${limit[@]}" zig build-exe -O ReleaseFast -fstrip -fno-llvm -fno-lld \
        --cache-dir "$scratch/zig-local" --global-cache-dir "$scratch/zig-global" \
        --dep spawn -Mroot="$here/rite_bench.zig" -Mspawn="$root/src/lib/spawn.zig" -femit-bin="$scratch/rite-spawn"; then
        rm -f "$scratch/rite-spawn"
        printf '# Zig spawn module build unavailable\n'
    fi
fi
if command -v go >/dev/null; then
    if ! "${limit[@]}" env GOGC=20 go build -p 1 -gcflags=all=-dwarf=false -trimpath -o "$scratch/go" "$here/compare.go"; then
        rm -f "$scratch/go"
        printf '# Go build unavailable\n'
    fi
fi
if command -v rustc >/dev/null; then
    if ! "${limit[@]}" rustc --edition=2024 -C opt-level=2 -C codegen-units=1 -C linker-features=-lld -C link-arg=-fuse-ld=bfd -o "$scratch/rust" "$here/compare.rs"; then
        rm -f "$scratch/rust"
        printf '# Rust build unavailable\n'
    fi
fi
printf '# kernel=%s, libc=%s\n' "$(uname -r)" "$(getconf GNU_LIBC_VERSION)"
printf '# Python %s; Bun %s\n' "$("${limit[@]}" python3 --version)" "$("${limit[@]}" bun --version 2>/dev/null || printf unavailable)"
printf '# Go %s; Rust %s\n' "$("${limit[@]}" go version 2>/dev/null || printf unavailable)" "$("${limit[@]}" rustc --version 2>/dev/null || printf unavailable)"
# The orchestrator retains the normal cap. It starts each row with an explicit
# cap, so only the rows that dirty a 1 GiB parent get 3 GB.
prlimit --as=1500000000:3000000000 -- python3 "$here/run.py" "$scratch" "$@"

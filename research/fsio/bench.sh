#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0
here=$(cd -- "$(dirname -- "$0")" && pwd)
root=$(cd -- "$here/../.." && pwd)
scratch="$root/.zig-cache/research/fsio"
mkdir -p "$scratch/tmp"
export TMPDIR="$scratch/tmp" TMP="$scratch/tmp" TEMP="$scratch/tmp" LC_ALL=C
export CCACHE_DISABLE=1 PYTHONDONTWRITEBYTECODE=1
export XDG_CACHE_HOME="$scratch/runtime-cache" BUN_INSTALL_CACHE_DIR="$scratch/bun-cache"
exec 9>"$root/.zig-cache/research/benchmark.lock"
flock 9
cc=${CC:-gcc}
prlimit --as=1500000000 -- "$cc" -std=gnu11 -O2 -Wall -Wextra -Werror -ffunction-sections -fdata-sections -Wl,--gc-sections -s "$here/bench.c" -o "$scratch/fsio"
prlimit --as=1500000000 -- "$cc" -std=gnu11 -O2 -Wall -Wextra -Werror -ffunction-sections -fdata-sections -Wl,--gc-sections -s -DNO_RING "$here/bench.c" -o "$scratch/fsio-no-ring"
printf '# stripped ELF bytes (with-ring without-ring): '
stat -c %s "$scratch/fsio" "$scratch/fsio-no-ring" | paste -sd ' '
printf '# ELF text,data,bss (with-ring then without-ring)\n'
size "$scratch/fsio" "$scratch/fsio-no-ring" | awk 'NR>1 {print "#", $1, $2, $3}'
printf '# kernel=%s fs=%s\n' "$(uname -r)" "$(findmnt -T "$scratch" -n -o FSTYPE)"
printf '# Python %s; Bun %s\n' "$(prlimit --as=1500000000 -- python3 --version)" "$(prlimit --as=1500000000 -- bun --version 2>/dev/null || printf unavailable)"
prlimit --as=1500000000 -- python3 "$here/run.py" "$scratch" "$@"

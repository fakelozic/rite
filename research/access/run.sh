#!/usr/bin/env bash
set -euo pipefail

if [[ ${1-} != --capped ]]; then
    exec prlimit --as=1500000000 -- bash "$0" --capped
fi
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$root/.zig-cache/research/access"
mkdir -p "$scratch"
export TMPDIR="$scratch" CCACHE_DISABLE=1
cd "$scratch"

for name in probe bench; do
    cc -std=c11 -Wall -Wextra -Werror -O2 -static -s "$root/research/access/$name.c" -o "$name"
done
printf 'cc=%s\n' "$(cc -dumpfullversion)"
for name in probe bench; do
    printf '%s stripped_static_elf_bytes=%s\n' "$name" "$(stat -c %s "$name")"
done
if [[ -r /sys/kernel/security/lsm ]]; then
    printf 'lsm=%s\n' "$(cat /sys/kernel/security/lsm)"
else
    printf 'lsm=unreadable\n'
fi
python3 - <<'PY'
import os
import subprocess

os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
subprocess.run(["./probe", os.getcwd()], check=True)
subprocess.run(["./bench"], check=True)
PY

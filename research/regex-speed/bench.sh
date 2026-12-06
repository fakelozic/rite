#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
ulimit -c 0
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$root"
topic="$root/research/regex-speed"
work="$root/.zig-cache/research/regex-speed"
snapshot="$work/snapshot"
mkdir -p "$work"/{tmp,cargo,zig-global,zig-cache} "$snapshot"
cpu=${REGEX_SPEED_CPU:-$(python3 -c 'import os; print(max(os.sched_getaffinity(0)))')}
cap=(prlimit --as=1500000000 -- taskset -c "$cpu")
export TMPDIR="$work/tmp" CARGO_HOME="$work/cargo"
export ZIG_GLOBAL_CACHE_DIR="$work/zig-global" CARGO_TARGET_DIR="$work/target"
mkdir -p "$snapshot/research"
cp -a src tools docs SPEC.md build.zig build.zig.zon "$snapshot/"
cp -a research/regex "$snapshot/research/"
(cd "$snapshot" && sha256sum src/regex/*.zig) > "$work/source-sha256.txt"

if [[ ${1:-} == original ]]; then
    # The original script builds and installs rite. Run its exact body in this scratch snapshot.
    # Pin the compiler too and serialize Zig jobs under the address-space limit.
    mkdir -p "$work/runner-bin"
    export REGEX_SPEED_ZIG=$(command -v zig)
    cat > "$work/runner-bin/zig" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == build ]]; then
    exec "$REGEX_SPEED_ZIG" "$@" -j1
fi
exec "$REGEX_SPEED_ZIG" "$@"
SH
    chmod +x "$work/runner-bin/zig"
    export PATH="$work/runner-bin:$PATH"
    cd "$snapshot"
    exec "${cap[@]}" bash research/regex/bench_rite.sh
fi

cp "$topic"/{Cargo.toml,Cargo.lock,prototype.c,rite_bench.zig,rust_bench.rs} "$work/"
"${cap[@]}" gcc -O3 -mavx2 -Wall -Wextra -Werror -s "$work/prototype.c" -o "$work/prototype"
"${cap[@]}" zig build-exe -O ReleaseSafe --dep regex -Mroot="$work/rite_bench.zig" \
    -O ReleaseSafe -Mregex="$snapshot/src/regex/regex.zig" \
    --cache-dir "$work/zig-cache" -femit-bin="$work/rite-bench"
"${cap[@]}" cargo build --locked --release -j 1 --manifest-path "$work/Cargo.toml"

"${cap[@]}" "$work/prototype" self-test
"${cap[@]}" python3 -I -B "$topic/bench.py" make-log "$root/research/regex/bench_py.py" "$work/log.txt"
"${cap[@]}" python3 -I -B "$topic/bench.py" log "$work"
"${cap[@]}" python3 -I -B "$topic/bench.py" check "$work"
printf 'prototype_source_lines='
wc -l < "$topic/prototype.c"
printf 'prototype_stripped_elf_bytes='
stat -c '%s' "$work/prototype"
(cd "$work" && size prototype)
"${cap[@]}" gcc -Os -mavx2 -Wall -Wextra -Werror -s "$work/prototype.c" -o "$work/prototype-size"
(cd "$work" && stat -c 'prototype_Os_elf_bytes=%s' prototype-size && size prototype-size)
"${cap[@]}" gcc -O1 -mavx2 -fsanitize=undefined -fsanitize-undefined-trap-on-error \
    -Wall -Wextra -Werror "$work/prototype.c" -o "$work/prototype-ubsan"
"${cap[@]}" "$work/prototype-ubsan" self-test
for i in {0..7}; do
    "${cap[@]}" "$work/prototype-ubsan" literal "$i" "$work/check.txt" > /dev/null
    "${cap[@]}" "$work/prototype-ubsan" dfa "$i" "$work/check.txt" > /dev/null
done
printf '%s\n' 'UBSan trap mode passed on 16 ASCII fixture walks.'

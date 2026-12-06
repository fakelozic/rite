#!/usr/bin/env bash
set -euo pipefail
ulimit -c 0
root=$(cd "$(dirname "$0")/../.." && pwd)
src="$root/research/hashing"
if [[ ${1:-all} == all ]]; then
    for phase in hashes tables sizes cow seeds; do
        bash "$0" "$phase" > "$src/results/$phase.txt"
    done
    exit
fi
shared="$root/.zig-cache/research"
scratch="$shared/hashing"
mkdir -p "$scratch"/{tmp,cargo,go-cache,zig-local,zig-global}
exec 9>"$shared/benchmark.lock"
flock 9
export TMPDIR="$scratch/tmp" CARGO_HOME="$scratch/cargo" CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0
export GOCACHE="$scratch/go-cache" GOTMPDIR="$scratch/tmp" GOMAXPROCS=1 CGO_ENABLED=0
export GOENV=off GOTOOLCHAIN=local CCACHE_DISABLE=1 LC_ALL=C
export ZIG_LOCAL_CACHE_DIR="$scratch/zig-local" ZIG_GLOBAL_CACHE_DIR="$scratch/zig-global"
cd "$scratch"
cpu=${BENCH_CPU:-2}
runs=${BENCH_RUNS:-3}
small() { taskset -c "$cpu" prlimit --as=1500000000 -- "$@"; }

metadata() {
    uname -sr
    lscpu | awk -F: '/^Model name:|^CPU\(s\):|^Core\(s\) per socket:/{print $1 ":" $2}'
    awk '/MemTotal/{print}' /proc/meminfo
    stat -f -c 'filesystem=%T' .
    cc --version | sed -n '1p'
    small rustc --version
    small zig version
    printf 'cpu=%s default_as_bytes=1500000000 runs=%s governor=%s\n' \
        "$cpu" "$runs" "$(cat "/sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_governor" 2>/dev/null || echo unavailable)"
}

rust_build() {
    cp "$src"/{Cargo.toml,Cargo.lock,hash.rs,table.rs} .
    export RUSTFLAGS="-C target-cpu=x86-64"
    small cargo build --locked --release --bin "$1" >&2
}

zig_build() {
    small zig build-exe "$src/$1.zig" -O ReleaseFast -fllvm \
        -target x86_64-linux -mcpu=baseline -fstrip -femit-bin="$1-zig"
}

measured() {
    local n=$1 label=$2 limit
    shift 2
    for limit in 1500000000 3000000000; do
        if taskset -c "$cpu" prlimit --as="$limit" -- /usr/bin/time -f '%M' -o rss.txt \
            "$@" >sample.txt 2>sample-error.txt; then
            printf 'n=%s case=%s as_bytes=%s peak_rss_kib=%s %s\n' \
                "$n" "$label" "$limit" "$(cat rss.txt)" "$(tr '\n' ' ' < sample.txt)"
            return
        else
            local code=$?
            printf 'n=%s case=%s as_bytes=%s failure_exit=%s\n' "$n" "$label" "$limit" "$code"
            head -5 sample-error.txt | awk '
                /MemoryError|not enough memory|out of memory|Cannot allocate memory/{
                    print "diagnostic=out_of_memory"; exit
                }
                /OutOfMemory/{print "diagnostic=out_of_memory"; exit}'
        fi
        if [[ $n != 10000000 ]]; then exit 1; fi
    done
}

case "$1" in
hashes)
    metadata
    rust_build hash-bench
    zig_build hash
    RUSTFLAGS="-C target-cpu=x86-64 -C target-feature=+aes,+ssse3" \
        small cargo build --locked --release --bin hash-bench --target-dir target-aes >&2
    size target/release/hash-bench target-aes/release/hash-bench hash-zig
    readelf -l hash-zig | if grep -q INTERP; then exit 1; else printf 'zig_hash_elf_interpreter=none\n'; fi
    small ./target/release/hash-bench >/dev/null
    zig_hashes=(zig_wyhash zig_wy_stream zig_xxh3 zig_xxh64 zig_city64 zig_sip13 zig_int)
    for h in "${zig_hashes[@]}"; do small ./hash-zig "$h" >/dev/null; done
    for ((r=1; r<=runs; r++)); do
        printf 'sample=%s implementation=rust_portable\n' "$r"
        small ./target/release/hash-bench
        if grep -qw aes /proc/cpuinfo; then
            printf 'sample=%s implementation=rust_aes\n' "$r"
            small ./target-aes/release/hash-bench | awk '/hash=ahash-aes|quality=ahash-aes/'
        fi
        for h in "${zig_hashes[@]}"; do
            printf 'sample=%s implementation=zig\n' "$r"
            small ./hash-zig "$h"
        done
    done
    ;;
tables)
    metadata
    small python3 --version
    small go version
    lua="$shared/closures/lua-5.4.9/src/lua"
    if [[ ! -x $lua ]]; then
        archive=lua-5.4.9.tar.gz
        if [[ ! -f $archive ]]; then small curl -fsSLO "https://www.lua.org/ftp/$archive"; fi
        sha256sum -c <<<"2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6  $archive"
        small tar xzf "$archive"
        small make -s -C lua-5.4.9 -j1 linux
        lua="$scratch/lua-5.4.9/src/lua"
    fi
    small "$lua" -v
    rust_build rust-table
    zig_build table
    for lang in "$shared/closures/go-cache" "$shared/csv/go-cache"; do
        if [[ -d $lang ]]; then cp -an --reflink=auto "$lang/." "$GOCACHE/"; fi
    done
    go_ok=1
    if ! GOGC=15 GOMEMLIMIT=100MiB small go build -p 1 -ldflags="-s -w" -o table-go "$src/table.go" 2>go-build.txt; then
        printf 'go_build_failed_under_cap\n'
        go_ok=0
    fi
    for l in 0 1 2; do
        for k in 0 1; do
            small cc -O3 -s -march=x86-64 -Wall -Wextra -Werror -DLAYOUT="$l" -DSTRING_KEYS="$k" "$src/table.c" -o "table-c-$l-$k"
            small "./table-c-$l-$k" check
        done
    done
    size table-zig table-c-?-? target/release/rust-table
    if ((go_ok)); then size table-go; fi
    readelf -l table-zig | if grep -q INTERP; then exit 1; else printf 'zig_table_elf_interpreter=none\n'; fi
    printf 'delete_count=128_small_8_10M insert_permutation_multiplier=53 hit_permutation_multiplier=31\n'
    for n in ${BENCH_COUNTS:-1000 100000 10000000}; do
        for ((r=0; r<=runs; r++)); do
            for kind in int str; do
                k=0
                if [[ $kind == str ]]; then k=1; fi
                cases=(linear robin dense zig-sparse zig-ordered zig-set rust python-dict python-set lua)
                if ((go_ok)); then cases+=(go); fi
                for ((offset=0; offset<${#cases[@]}; offset++)); do
                    which=${cases[(offset+r)%${#cases[@]}]}
                    case "$which" in
                        linear) command=("./table-c-0-$k");;
                        robin) command=("./table-c-1-$k");;
                        dense) command=("./table-c-2-$k");;
                        zig-*) command=(./table-zig "${which#zig-}" "$kind");;
                        rust) command=(./target/release/rust-table "$kind");;
                        go) command=(./table-go "$kind");;
                        python-*) command=(python3 "$src/table.py" "$kind");;
                        lua) command=("$lua" "$src/table.lua" "$kind");;
                    esac
                    extra=()
                    if [[ $which == python-* ]]; then extra+=("${which#python-}"); fi
                    if ((r == 0)); then
                        small "${command[@]}" 1000 "${extra[@]}" >/dev/null
                    else
                        printf 'run=%s key=%s\n' "$r" "$kind"
                        measured "$n" "$which" "${command[@]}" "$n" "${extra[@]}"
                    fi
                done
            done
        done
        for kind in int str; do
            k=0
            if [[ $kind == str ]]; then k=1; fi
            printf 'run=1 key=%s\n' "$kind"
            measured "$n" 'dense-sort-one-sample' "./table-c-2-$k" "$n" sort
            printf 'run=1 key=%s\n' "$kind"
            measured "$n" 'zig-copy-one-sample' ./table-zig ordered "$kind" "$n" copy
        done
    done
    ;;
sizes)
    metadata
    for h in zig_wyhash zig_wy_stream zig_xxh3 zig_xxh64 zig_city64 zig_sip13 zig_int; do
        printf 'pub const name = "%s";\n' "$h" > hash-choice.zig
        small zig build-obj -O ReleaseSmall -fllvm -target x86_64-linux -mcpu=baseline \
            --dep choice -Mroot="$src/hash_size.zig" -Mchoice=hash-choice.zig -femit-bin="$h.o"
        size -A "$h.o" | awk -v hash="$h" \
            '/^\.(text|rodata)/ {sum += $2} END {print "hash=" hash " text_rodata_bytes=" sum}'
    done
    ;;
cow)
    metadata
    small zig build-exe -O ReleaseFast -fllvm -target x86_64-linux -mcpu=baseline -fstrip \
        --dep rite_rc -Mroot="$src/cow.zig" -Mrite_rc="$root/src/rc.zig" -femit-bin=cow-zig
    for n in 1000 100000; do
        for ((r=1; r<=runs; r++)); do
            for kind in int str; do
                printf 'run=%s key=%s\n' "$r" "$kind"
                measured "$n" 'rite-cow' ./cow-zig "$kind" "$n"
            done
        done
    done
    ;;
seeds)
    metadata
    small cc -O3 -s -march=x86-64 -Wall -Wextra -Werror -DLAYOUT=0 -DSTRING_KEYS=0 "$src/table.c" -o table-seed
    for method in seed seed-syscall; do
        printf 'method=%s bytes=16 calls=1000\n' "$method"
        small ./table-seed "$method"
    done
    ;;
*) printf 'usage: %s [all|hashes|tables|sizes|cow|seeds]\n' "$0" >&2; exit 2;;
esac

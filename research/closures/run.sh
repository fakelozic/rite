#!/usr/bin/env bash
set -euo pipefail
if [[ ${RITE_RESEARCH_LIMITED:-} != 1 ]]; then
    exec prlimit --as=1500000000 -- env RITE_RESEARCH_LIMITED=1 bash "$0" "$@"
fi
ulimit -c 0
root=$(cd "$(dirname "$0")/../.." && pwd)
src="$root/research/closures"
shared="$root/.zig-cache/research"
scratch="$shared/closures"
mkdir -p "$scratch"/{tmp,go-cache}
exec 9>"$shared/benchmark.lock"
flock 9
export TMPDIR="$scratch/tmp" GOTMPDIR="$scratch/tmp" GOCACHE="$scratch/go-cache"
export GOMAXPROCS=1 CGO_ENABLED=0 GOENV=off GOTOOLCHAIN=local CCACHE_DISABLE=1 LC_ALL=C
cd "$scratch"
cpu=${BENCH_CPU:-2}
runs=${BENCH_RUNS:-3}

archive=lua-5.4.9.tar.gz
if [[ ! -f $archive ]]; then curl -fsSLO "https://www.lua.org/ftp/$archive"; fi
sha256sum -c <<<"2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6  $archive"
if [[ ! -x lua-5.4.9/src/lua ]]; then
    tar xzf "$archive"
    taskset -c "$cpu" make -s -C lua-5.4.9 -j1 linux
fi
taskset -c "$cpu" cc -O3 -march=x86-64 -Wall -Wextra -Werror "$src/bench.c" -o closure-c
if [[ -d $shared/csv/go-cache ]]; then cp -an --reflink=auto "$shared/csv/go-cache/." "$GOCACHE/"; fi
closure_cases=11
if ! GOGC=15 GOMEMLIMIT=100MiB taskset -c "$cpu" go build -p 1 -gcflags=command-line-arguments=-m -ldflags="-s -w" -o closure-go "$src/bench.go" 2>go-build.txt; then
    closure_cases=10
    printf "go_build_failed_under_cap\n"
fi

uname -sr
lscpu | awk -F: '/^Model name:|^CPU\(s\):|^Core\(s\) per socket:/{print $1 ":" $2}'
awk '/MemTotal/{print}' /proc/meminfo
stat -f -c 'filesystem=%T' .
cc --version | sed -n '1p'
lua-5.4.9/src/lua -v
python3 --version
go version
printf 'cpu=%s as_bytes=1500000000 runs=%s warmup_n=100000 governor=%s\n' \
    "$cpu" "$runs" "$(cat "/sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_governor" 2>/dev/null || echo unavailable)"
size closure-c
if ((closure_cases == 11)); then size closure-go; fi
if ((closure_cases == 11)); then grep -E 'func literal does not escape|f does not escape' go-build.txt | sed -E 's|^(.*/)?bench.go:|bench.go:|'; fi
for n in ${BENCH_COUNTS:-1000000 10000000}; do
    for ((run=0; run<=runs; run++)); do
        for ((offset=0; offset<closure_cases; offset++)); do
            which=$(((offset + run) % closure_cases))
            case "$which" in
                8) command=(python3 "$src/bench.py");;
                9) command=(./lua-5.4.9/src/lua "$src/bench.lua");;
                10) command=(./closure-go);;
                *) command=(./closure-c "$which");;
            esac
            if ((run == 0)); then
                taskset -c "$cpu" "${command[@]}" 100000 >/dev/null
                continue
            fi
            printf 'run=%s case=%s\n' "$run" "$which"
            taskset -c "$cpu" /usr/bin/time -f 'peak_rss_kib=%M' -o rss.txt "${command[@]}" "$n"
            cat rss.txt
        done
    done
done

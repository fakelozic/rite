#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
src="$root/research/json"
scratch="$root/.zig-cache/research/json"
cpu=${BENCH_CPU:-2}
if [[ ${1-} != --capped ]]; then
    mkdir -p "$scratch"
    exec flock "$scratch/../benchmark.lock" prlimit --as=1500000000:3000000000 -- taskset -c "$cpu" bash "$0" --capped
fi
ulimit -c 0
mkdir -p "$scratch"/{tmp,cargo,go-cache,go-tmp,zig-local,zig-global,deps,python}
export TMPDIR="$scratch/tmp" CARGO_HOME="$scratch/cargo" CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0
export LC_ALL=C GOCACHE="$scratch/go-cache" GOTMPDIR="$scratch/go-tmp" GOMAXPROCS=1 CGO_ENABLED=0
export GOENV=off GOTOOLCHAIN=local GOGC=5 GOMEMLIMIT=96MiB CCACHE_DISABLE=1
export PYTHONPATH="$scratch/python" PYTHONDONTWRITEBYTECODE=1
export RUSTFLAGS="-C target-cpu=native"
cd "$scratch"

download() {
    local file=$1 url=$2 digest=$3
    if ! [[ -f $file ]]; then
        curl -fsSL --retry 2 --max-time 60 "$url" -o "$file.part"
        mv -- "$file.part" "$file"
    fi
    sha256sum --check --status <<< "$digest  $file"
}

archive() {
    local project=$1 url=$2 digest=$3
    download "deps/$project.tar.gz" "$url" "$digest"
    mkdir -p "deps/$project"
    tar -xzf "deps/$project.tar.gz" -C "deps/$project" --strip-components=1
}

archive yyjson https://codeload.github.com/ibireme/yyjson/tar.gz/refs/tags/0.12.0 \
    b16246f617b2a136c78d73e5e2647c6f1de1313e46678062985bdcf1f40bb75d
archive simdjson https://codeload.github.com/simdjson/simdjson/tar.gz/refs/tags/v4.3.0 \
    bf0d5fb1f6544153b50111fe644aa1f201e2d8fcf5109f17a9805dc6392974dd

py_tag=$(python3 -c 'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}")')
if [[ $py_tag == cp315 ]]; then
    wheel=orjson-3.13.0-cp315-cp315-manylinux_2_39_x86_64.whl
    download "deps/$wheel" \
        "https://files.pythonhosted.org/packages/48/eb/3411fbfdad61b3f3af22343b5af7ed5c8a1679e35f442e8f1b229b33040e/$wheel" \
        0526a3456db67b264c6d661b5f090077f326b6cd074d0ef53a72763595dec5d7
    python3 -m zipfile -e "deps/$wheel" python
elif ! python3 -c 'import orjson; assert orjson.__version__ == "3.13.0"'; then
    echo "orjson comparison requires CPython 3.15 x86_64 glibc 2.39+ or orjson 3.13.0" >&2
    exit 1
fi

GOEXPERIMENT=nojsonv2 go build -p 1 -ldflags="-s -w" -o json-go-v1 "$src/bench.go" "$src/go_legacy.go"
GOEXPERIMENT=jsonv2 go build -p 1 -ldflags="-s -w" -o json-go-v2 "$src/bench.go" "$src/go_v2.go"
# Go benchmark processes use the default GC target and suppress runtime stack paths.
unset GOGC GOMEMLIMIT
export GOTRACEBACK=none
cp "$src"/{Cargo.toml,Cargo.lock,bench.rs} .
cargo build --locked --release >&2
zig build-exe "$src/bench.zig" -O ReleaseFast -mcpu=x86_64 -fstrip \
    --cache-dir zig-local --global-cache-dir zig-global -femit-bin=json-zig
cc -O3 -march=x86-64 -c deps/yyjson/src/yyjson.c -o yyjson.o
c++ -O3 -std=c++20 -march=x86-64 -I deps/simdjson/singleheader \
    -c deps/simdjson/singleheader/simdjson.cpp -o simdjson.o
c++ -O3 -std=c++20 -march=x86-64 -I deps/simdjson/singleheader -I deps/yyjson/src \
    -s "$src/bench.cc" yyjson.o simdjson.o -o json-cpp

uname -sr
lscpu | sed -n '/^Model name:/p'
awk '/^MemTotal:/ {print}' /proc/meminfo
findmnt -no FSTYPE --target .
cc --version | sed -n '1p'
zig version
go version
rustc --version
python3 --version
python3 -c 'import orjson; print("orjson=" + orjson.__version__)'
printf 'yyjson=0.12.0 simdjson=4.3.0 cpu=%s runs=%s as_limit_bytes=1500000000\n' "$cpu" "${BENCH_RUNS:-5}"
stat -c 'elf=%n bytes=%s' json-go-v1 json-go-v2 json-zig json-cpp target/release/rite-json-bench
size -A yyjson.o simdjson.o | awk '/: *$/ {print} /^\.(text|rodata)/ {sum += $2} /^Total/ {print "object_text_rodata_bytes=" sum; sum=0}'
python3 "$src/corpus.py" corpus
python3 "$src/run.py" "$src" "${BENCH_RUNS:-5}"

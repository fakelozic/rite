#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
src="$root/research/numfmt"
scratch="$root/.zig-cache/research/numfmt"
cpu=${BENCH_CPU:-2}
if [[ ${1-} != --capped ]]; then
    mkdir -p "$scratch"
    exec flock "$scratch/../benchmark.lock" prlimit --as=1500000000 -- taskset -c "$cpu" bash "$0" --capped
fi
ulimit -c 0
mkdir -p "$scratch"/{deps,tmp,zig-local,zig-global}
cd "$scratch"
export TMPDIR="$scratch/tmp" LC_ALL=C CCACHE_DISABLE=1 PYTHONDONTWRITEBYTECODE=1

archive() {
    local name=$1 repo=$2 version=$3 digest=$4
    local file="deps/$name.tar.gz"
    if ! [[ -f $file ]]; then
        curl -fsSL --retry 2 --max-time 60 "https://codeload.github.com/$repo/tar.gz/refs/tags/$version" -o "$file.part"
        mv -- "$file.part" "$file"
    fi
    sha256sum --check --status <<< "$digest  $file"
    mkdir -p "deps/$name"
    tar -xzf "$file" -C "deps/$name" --strip-components=1
}

archive ryu ulfjack/ryu v2.0 a362882dca2b692810aa1508b4fa16572590babd3db394442fb77c89bc1ce9b7
archive dragonbox jk-jeon/dragonbox 1.1.3 09d63b05e9c594ec423778ab59b7a5aa1d76fdd71d25c7048b0258c4ec9c3384
archive fast_float fastfloat/fast_float v8.1.0 4bfabb5979716995090ce68dce83f88f99629bc17ae280eae79311c5340143e1
dragon=deps/dragonbox
grisu="$dragon/subproject/3rdparty/grisu_exact"
schub="$dragon/subproject/3rdparty/schubfach"

cc -O3 -march=x86-64 -I deps/ryu -c deps/ryu/ryu/d2s.c -o ryu.o
c++ -O3 -std=c++20 -march=x86-64 -I "$dragon/include" -I deps/fast_float/include -I deps/ryu \
    -I "$grisu" -I "$schub" "$src/bench.cc" "$dragon/source/dragonbox_to_chars.cpp" \
    "$grisu/fp_to_chars.cpp" "$schub/schubfach_64.cc" ryu.o -o numfmt-cpp
zig_cache=(--cache-dir zig-local --global-cache-dir zig-global)

for optimize in ReleaseFast ReleaseSmall; do
    zig build-exe "$src/bench.zig" -O "$optimize" -mcpu=x86_64 -fstrip \
        "${zig_cache[@]}" "-femit-bin=numfmt-$optimize"
    for operation in 0 1 2; do
        printf 'pub const operation = %s;\n' "$operation" > size-mode.zig
        zig build-obj -O "$optimize" -mcpu=x86_64 -fstrip -fno-stack-protector \
            "${zig_cache[@]}" --dep mode "-Mroot=$src/size.zig" -Mmode=size-mode.zig \
            "-femit-bin=size-$operation-$optimize.o"
    done
done

uname -sr
lscpu | sed -n '/^Model name:/p'
awk '/^MemTotal:/ {print}' /proc/meminfo
findmnt -no FSTYPE --target .
c++ --version | sed -n '1p'
zig version
python3 --version
printf 'ryu=2.0 dragonbox=1.1.3 fast_float=8.1.0 cpu=%s as_limit_bytes=1500000000\n' "$cpu"
size -A size-*.o | awk '/: *$/ {print} /^\.(text|rodata)/ {sum += $2} /^Total/ {print "object_text_rodata_bytes=" sum; sum=0}'
python3 "$src/corpus.py" corpus
./numfmt-cpp corpus
./numfmt-ReleaseFast corpus
./numfmt-ReleaseSmall corpus
python3 - <<'PY'
import struct

for i, value in enumerate((2.5, -2.5, 2.675, 1.005, 0.125, -0.0)):
    precision = 0 if i < 2 else 2
    bits = struct.pack(">d", value).hex()
    print(f"fixed backend=python bits={bits} precision={precision} out={value:.{precision}f}")
PY

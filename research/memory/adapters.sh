#!/usr/bin/env bash
set -euo pipefail
scratch=$1
here=$PWD/research/memory
python3 "$here/capture.py" "$scratch"
for name in cap-base cap-free cap-owned cap-hint cap-exact; do
    zig build-exe -O ReleaseFast -mcpu=x86_64 -fstrip \
        -Mroot="$scratch/source/$name/capture_main.zig" -femit-bin="$scratch/bin/$name"
done
zig build-exe -O ReleaseFast -mcpu=x86_64 -fstrip \
    -Mroot="$here/native.zig" -femit-bin="$scratch/bin/native"
gcc -O2 -s "research/spawn/bench.c" "research/spawn/launch-x86_64.S" -o "$scratch/bin/emitter"
cd "$scratch"
if [[ ! -d lua-5.4.9 ]]; then
    curl -fLsS https://www.lua.org/ftp/lua-5.4.9.tar.gz -o lua.tar.gz
    printf '%s  %s\n' 2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6 lua.tar.gz | sha256sum -c - >&2
    tar -xf lua.tar.gz
fi
if [[ ! -d lua-cjson-2.1.0.10 ]]; then
    curl -fLsS https://codeload.github.com/openresty/lua-cjson/tar.gz/refs/tags/2.1.0.10 -o cjson.tar.gz
    printf '%s  %s\n' 0c551d6898f89f876e48730f9b55790d0ba07d5bc0aa6c76153277f63c19489f cjson.tar.gz | sha256sum -c - >&2
    tar -xf cjson.tar.gz
fi
make -s -C lua-5.4.9 -j1 linux >&2
cc -O2 -s -shared -fPIC -I lua-5.4.9/src -o bin/cjson.so \
    lua-cjson-2.1.0.10/{lua_cjson,strbuf,fpconv}.c -lm
cc -O2 -Wall -Wextra -Werror -s -shared -fPIC -I lua-5.4.9/src \
    -o bin/capture.so "$here/capture_lua.c"

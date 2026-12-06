#!/usr/bin/env bash
set -euo pipefail

if [[ ${1-} != --capped ]]; then
    exec prlimit --as=1500000000 -- bash "$0" --capped
fi
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$root/.zig-cache/research/regex"
mkdir -p "$scratch"/{tmp,cargo}
export TMPDIR="$scratch/tmp" CARGO_HOME="$scratch/cargo"
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0
cd "$scratch"

cat > Cargo.toml <<'MANIFEST'
[package]
name = "rite-regex-research"
version = "0.0.0"
edition = "2021"

[[bin]]
name = "regex-bench"
path = "bench.rs"

[features]
pike = ["regex-automata/nfa-pikevm"]
lazy = ["regex-automata/hybrid"]

[dependencies]
regex-automata = { version = "=0.4.13", default-features = false, features = ["std", "syntax", "perf-literal"] }
regex-syntax = "=0.8.8"
memchr = "=2.7.6"
aho-corasick = "=1.1.3"

[profile.release]
opt-level = 3
lto = "thin"
codegen-units = 1
panic = "abort"
strip = true
MANIFEST
cp "$root/research/regex/bench.rs" .
for engine in pike lazy; do
    cargo build --release --target-dir "target-$engine" --features "$engine" >&2
done
rustc --version
cargo tree --features pike,lazy --prefix none | sed '1d'
python3 - <<'PY'
import os
import subprocess

os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
for engine in ("pike", "lazy"):
    name = f"./target-{engine}/release/regex-bench"
    print(f"backend={engine} stripped_elf_bytes={os.stat(name).st_size}", flush=True)
print("fresh process per case/mode/backend; one warm-up before seven timed scans", flush=True)
for case in ("rare-literal", "fields", "anchored", "absent"):
    for mode in ("none", "prefix"):
        for engine in ("pike", "lazy"):
            name = f"./target-{engine}/release/regex-bench"
            child = subprocess.Popen([name, case, mode])
            _, status, usage = os.wait4(child.pid, 0)
            child.returncode = os.waitstatus_to_exitcode(status)
            if child.returncode:
                raise SystemExit(child.returncode)
            print(f"backend={engine} case={case} mode={mode} peak_rss_kib={usage.ru_maxrss}", flush=True)
PY

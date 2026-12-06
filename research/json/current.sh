#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$root/.zig-cache/research/json"
if [[ ${1-} != --capped ]]; then
    exec flock "$scratch/../benchmark.lock" prlimit --as=1500000000 -- taskset -c "${BENCH_CPU:-2}" bash "$0" --capped
fi
ulimit -c 0
mkdir -p "$scratch"/{tmp,rite-local,zig-global}
export LC_ALL=C TMPDIR="$scratch/tmp" PYTHONDONTWRITEBYTECODE=1
export ZIG_LOCAL_CACHE_DIR="$scratch/rite-local" ZIG_GLOBAL_CACHE_DIR="$scratch/zig-global"
cd "$root"
zig build -j1 -Doptimize=ReleaseFast -Dcpu=x86_64 --prefix "$scratch/rite-out" >&2
cd "$scratch"
stat -c 'current_rite_unstripped_elf_bytes=%s' rite-out/bin/rite
readelf -d rite-out/bin/rite | sed -n '/There is no dynamic section/p'
python3 - "$root/research/json/current.rite" <<'PY'
import json
from pathlib import Path
import subprocess
import sys
import time

manifest = json.loads(Path("corpus/manifest.json").read_text())
for case, info in manifest.items():
    path = Path("corpus", case + ".json")
    with path.open("rb") as warmed:
        while warmed.read(1024 * 1024):
            pass
    for run in range(6):
        start = time.perf_counter_ns()
        result = subprocess.run(
            ["/usr/bin/time", "-f", "%M", "-o", "rite-last-rss.txt",
             "rite-out/bin/rite", "run", sys.argv[1], str(path), info["shape"]],
            capture_output=True, text=True,
        )
        elapsed = time.perf_counter_ns() - start
        if result.returncode:
            print(f"case={case} run={run} status={result.returncode}", flush=True)
            print(result.stderr, file=sys.stderr)
            break
        assert int(result.stdout) == info["rows"], (case, result.stdout)
        rss = Path("rite-last-rss.txt").read_text().strip()
        print(f"case={case} run={run} ns={elapsed} peak_rss_kib={rss} rows={info['rows']}", flush=True)

fixtures = {
    "duplicate-decoded-key": (br'{"items":[],"it\u0065ms":[]}', "duplicate key"),
    "trailing-comma-in-skipped-field": (b'{"items":[],"extra":{"x":[1,]}}', "JSON allows no comma"),
    "typed-mismatch": (b'{"items":[{"id":"12","name":"x","ok":true,"values":[]}]}',
                       ".items[0].id: expected Int"),
    "unpaired-surrogate": (br'{"items":[{"id":1,"name":"\uD800","ok":true,"values":[]}]}',
                           "lone surrogate"),
    "too-deep": (b'{"items":[],"extra":' + b"[" * 513 + b"0" + b"]" * 513 + b"}",
                 "nested deeper than 512"),
    "float-overflow": (b'{"items":[{"id":1,"name":"x","ok":true,"values":[1e400]}]}',
                       ".items[0].values[0]: number 1e400 is too big"),
}
for name, (content, diagnostic) in fixtures.items():
    Path("current-fixture.json").write_bytes(content)
    result = subprocess.run(
        ["rite-out/bin/rite", "run", sys.argv[1], "current-fixture.json", "envelope"],
        capture_output=True, text=True,
    )
    assert result.returncode == 1 and diagnostic in result.stderr, (name, result.stderr)
    assert "line " in result.stderr and "column " in result.stderr, name
    print(f"fixture={name} status={result.returncode} matched={diagnostic!r}", flush=True)
PY

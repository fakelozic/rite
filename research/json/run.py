"""Rotate the backend order in fresh-process trials and enforce the corpus digest."""
import json
import subprocess
import sys
import time
from pathlib import Path

source, repeats = Path(sys.argv[1]), int(sys.argv[2])
corpus = Path("corpus")
manifest = json.loads((corpus / "manifest.json").read_text())
commands = {
    "scalar": ["./json-cpp", "scalar"],
    "simdjson": ["./json-cpp", "simdjson"],
    "yyjson": ["./json-cpp", "yyjson"],
    "zig": ["./json-zig"],
    "serde": ["./target/release/rite-json-bench", "serde"],
    "simd-json": ["./target/release/rite-json-bench", "simd"],
    "go-v1": ["./json-go-v1", "v1"],
    "go-v2": ["./json-go-v2", "v2"],
    "python": [sys.executable, str(source / "bench.py"), "json"],
    "orjson": [sys.executable, str(source / "bench.py"), "orjson"],
}
rss_file = Path("last-rss.txt")

for case, info in manifest.items():
    path = corpus / f"{case}.json"
    with path.open("rb") as warmed:
        while warmed.read(1024 * 1024):
            pass
    candidates = [(name, mode) for name in commands for mode in ("typed", "tree")]
    for run in range(repeats + 1):
        rotation = run * 7 % len(candidates)
        for name, mode in candidates[rotation:] + candidates[:rotation]:
            command = [*commands[name], mode, info["shape"], str(path)]

            def invoke(limit):
                start = time.perf_counter_ns()
                result = subprocess.run(
                    ["/usr/bin/time", "-q", "-f", "%M", "-o", str(rss_file),
                     "prlimit", f"--as={limit}:3000000000", "--", *command],
                    check=False, capture_output=True, text=True,
                )
                return result, time.perf_counter_ns() - start

            limit = 1_500_000_000
            result, elapsed = invoke(limit)
            if (result.returncode and name.startswith("go-") and mode == "tree"
                    and "out of memory" in result.stderr):
                print(f"retry case={case} backend={name} mode={mode} run={run}"
                      f" as_limit={limit} peak_rss_kib={rss_file.read_text().strip()}"
                      " reason=go-out-of-memory", flush=True)
                limit = 3_000_000_000
                result, elapsed = invoke(limit)
            actual = tuple(map(int, result.stdout.split())) if result.returncode == 0 else None
            expected = info["rows"], info["check"]
            if actual != expected:
                print(f"failure case={case} backend={name} mode={mode} run={run}"
                      f" status={result.returncode} count_check={actual}", flush=True)
                print(result.stderr, file=sys.stderr)
                raise SystemExit(1)
            print(f"case={case} backend={name} mode={mode} run={run} ns={elapsed}"
                  f" as_limit={limit} peak_rss_kib={rss_file.read_text().strip()} rows={actual[0]} check={actual[1]}",
                  flush=True)

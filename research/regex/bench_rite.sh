#!/usr/bin/env bash
# rite's regex vs Python's `re` on the corpus of bench.rs (131,072 generated log lines, 15 MB):
# bench.rs's four patterns and research/regex-speed's four (alternation, ASCII case folding,
# digit classes, capture groups). The builds run first, uncapped (as in check.sh); each measured run is
# a fresh process pinned to one CPU under a 1.5 GB address space cap: one warm-up scan, then
# seven timed ones; the summary is the median, and the peak RSS comes from wait4. Rows:
#   rite-engine safe/fast  tools/regex_bench.zig, ReleaseSafe (as rite ships) and ReleaseFast;
#                          `auto` = as `use regex` runs, `none` = literal fast paths off
#   rite-script            bench.rite through `rite run` (ReleaseSafe): `re.find_all(log)?`,
#                          which also builds every regex.Match value (each sample is ten walks
#                          timed in whole ms, so the median is to 0.1 ms)
#   python-re              bench_py.py: `pattern.finditer(log)`
# A span hash equal to bench.rs's (results/host.txt) means the same matches.
set -euo pipefail
ulimit -c 0
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$root/.zig-cache/research/regex"
mkdir -p "$scratch"
cd "$root"
zig build regex-bench -Doptimize=ReleaseSafe -p "$scratch/safe"
zig build regex-bench -Doptimize=ReleaseFast -p "$scratch/fast"
zig build -Doptimize=ReleaseSafe
cap="prlimit --as=1500000000 --"
$cap python3 -I research/regex/bench_py.py --make-log "$scratch/log.txt"
zig version
python3 --version
$cap python3 -I - "$scratch" <<'PY'
import os, re, statistics, subprocess, sys
scratch = sys.argv[1]
os.sched_setaffinity(0, {max(os.sched_getaffinity(0))})  # not CPU 0, which takes more interrupts
CASES = {
    "rare-literal": r"ERROR",
    "fields": r"level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}",
    "anchored": r"(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+",
    "absent": r"request_id=[0-9a-f]{16}[^\n]*expired",
    "alternation": r"WARN|ERROR|TIMEOUT",
    "insensitive": r"(?i)wArN",
    "digits": r"\d{4}-\d{2}",
    "captures": r"level=(WARN|ERROR) service=(auth|api) code=([45][0-9]{2})",
}
def run(argv):
    p = subprocess.Popen(argv, stdout=subprocess.PIPE)
    out = p.stdout.read().decode()
    _, status, usage = os.wait4(p.pid, 0)
    if os.waitstatus_to_exitcode(status):
        raise SystemExit(f"failed: {argv}")
    print(out.strip(), f"peak_rss_kib={usage.ru_maxrss}", flush=True)
    return out, usage.ru_maxrss
def ms(out):
    m = re.search(r"scan_ns=\[([^\]]*)\]", out)
    if m:
        return statistics.median(int(x) for x in m.group(1).split(",")) / 1e6
    return statistics.median(int(x) for x in re.search(r"scan_ms_x10=\[([^\]]*)\]", out).group(1).split(",")) / 10
rows = []
for case, pat in CASES.items():
    for build in ("safe", "fast"):
        for mode in ("auto", "none"):
            out, rss = run([f"{scratch}/{build}/bin/regex-bench", case, mode])
            rows.append((case, f"rite-engine {build} {mode}", ms(out), rss))
    out, rss = run(["./zig-out/bin/rite", "run", "research/regex/bench.rite", f"{scratch}/log.txt", pat])
    rows.append((case, "rite-script", ms(out), rss))
    out, rss = run(["python3", "-I", "research/regex/bench_py.py", case, f"{scratch}/log.txt"])
    rows.append((case, "python-re", ms(out), rss))
print("\n| case | runner | median scan ms | peak RSS MiB |\n| --- | --- | ---: | ---: |")
for case, who, t, rss in rows:
    print(f"| {case} | {who} | {t:.2f} | {rss / 1024:.0f} |")
PY

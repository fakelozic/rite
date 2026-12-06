"""Run warm, rotated trials, or verify selected rite correctness and memory budgets."""
import argparse
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

p = argparse.ArgumentParser()
p.add_argument("scratch", type=Path)
p.add_argument("--mode", choices=("bench", "profiles", "gate"), default="bench")
p.add_argument("--runs", type=int, default=5)
p.add_argument("--json-only", action="store_true")
p.add_argument("--capture-only", action="store_true")
p.add_argument("--rite-bin", type=Path, help="patched production CLI for the JSON gate")
p.add_argument("--variants", nargs="+")
p.add_argument("--cases", nargs="+")
args = p.parse_args()
root = Path.cwd()
here = root / "research/memory"
scratch = args.scratch
bin_dir = scratch / "bin"
corpus = scratch / "corpus"
emitter = bin_dir / "emitter"
lua = scratch / "lua-5.4.9/src/lua"
env = dict(os.environ, LUA_CPATH=str(bin_dir / "?.so"))

rite_versions = "base owned statx scoped keys lists boxes header all".split()
cap_versions = "cap-base cap-free cap-owned cap-hint cap-exact".split()
comparators = ["python", "lua", "native-borrow", "native-own"]
extra_json_cases = {"api-read": ["base", "statx", "all"], "records-decode": ["base", "scoped", "keys", "all"]}
json_cases = ["api", "records", "tiny", "tiny-records", "repeat"]
capture_cases = {"capture": 100 << 20, "cap-small": 8 << 20, "cap-tiny": 1024}
checked_outputs = {}


def run_cmd(case, variant, *, profile=False, extra_env=None):
    if case in capture_cases:
        argv = [emitter, str(capture_cases[case])]
        adapter_case = "capture"
    else:
        filename = {"repeat": "tiny", "api-read": "api", "records-decode": "records"}.get(case, case)
        argv = [corpus / f"{filename}.json"]
        adapter_case = "records" if "records" in case else "api"
    if variant == "lua":
        cmd = [lua, here / "compare.lua", adapter_case, *argv]
    elif variant in ("native-borrow", "native-own"):
        cmd = [bin_dir / "native", adapter_case, *argv, "owned" if variant == "native-own" else "borrowed"]
    elif variant == "python":
        cmd = [sys.executable, here / "compare.py", adapter_case, *argv]
    elif case in capture_cases:
        cmd = [bin_dir / variant, *argv, *(["profile"] if profile else [])]
    elif case == "api-read":
        cmd = [bin_dir / variant, "run", here / "read.rite", *argv]
    elif case in ("api", "tiny"):
        cmd = [bin_dir / variant, "run", root / "research/json/current.rite", *argv, "envelope"]
    else:
        script = {"repeat": "repeat.rite", "records-decode": "records_decode.rite"}.get(case, "records.rite")
        cmd = [bin_dir / variant, "run", here / script, *argv]
    cpu_env = dict(env, **(extra_env or {}))
    peak_path = scratch / "peak.txt"
    for limit in (1500000000, 3000000000):
        # The only permitted retry is the full historical record workload.
        start = time.perf_counter_ns()
        invocation = ["prlimit", f"--as={limit}", "--", "/usr/bin/time", "-f", "%M", "-o", peak_path, *cmd]
        got = subprocess.run(invocation, capture_output=True, env=cpu_env, text=True)
        ns = time.perf_counter_ns() - start
        if not got.returncode:
            break
        if case not in ("records", "records-decode") or limit != 1500000000 or "ofmemory" not in got.stderr.replace(" ", "").lower():
            raise RuntimeError((case, variant, got.returncode, got.stderr))
        print(f"# retry case={case} variant={variant} limit={limit} reason=OutOfMemory", flush=True)
    assert got.returncode == 0, got.stderr
    if profile:
        print(got.stderr.strip())
    values = tuple(map(int, got.stdout.split()))
    if case in capture_cases:
        assert values == (capture_cases[case],), values
    else:
        first = {"api": 332190, "api-read": 50000039, "records": 300000, "records-decode": 300000, "tiny": 1, "tiny-records": 1, "repeat": 600000}[case]
        assert values[0] == first, (case, values)
        if variant not in comparators:
            assert values == checked_outputs.setdefault(case, values), (case, variant, values)
    return ns, int(peak_path.read_text().strip()), limit, values


def cases():
    if not args.capture_only:
        for case in json_cases:
            yield case, rite_versions + (comparators if case != "repeat" else [])
        yield from extra_json_cases.items()
    if not args.json_only:
        for case in capture_cases:
            yield case, cap_versions + comparators[:2]


def gate():
    # GNU time peak RSS in KiB. Build and wire in the capture path before gating the CLI.
    budgets = {"api": 200 * 1024, "api-read": 52 * 1024, "records": 230 * 1024, "records-decode": 230 * 1024, "tiny": 6 * 1024,
               "tiny-records": 6 * 1024, "repeat": 8 * 1024, "capture": 110 * 1024,
               "cap-small": 12 * 1024, "cap-tiny": 6 * 1024}
    for case, _ in cases():
        variant = ("cap-owned" if case in capture_cases else str(args.rite_bin.resolve())
                   if args.rite_bin else "all")
        peaks = [run_cmd(case, variant)[1] for _ in range(3)]
        label = "production" if args.rite_bin and case not in capture_cases else variant
        print(f"gate\t{case}\t{label}\t{max(peaks)}\t{budgets[case]}")
        assert max(peaks) <= budgets[case], (case, peaks, budgets[case])


if args.mode == "gate":
    gate()
elif args.mode == "profiles":
    for case, versions in (("api", ["profile"]), ("records", ["profile", "profile-keys"]),
                           ("capture", cap_versions), ("cap-small", ["cap-base", "cap-owned"])):
        if args.variants:
            versions = [v for v in versions if v in args.variants]
        for variant in versions:
            print(f"# profile {case} {variant}", flush=True)
            print(run_cmd(case, variant, profile=True))
else:
    print(f"# cpu={','.join(map(str, sorted(os.sched_getaffinity(0))))} warmups=1 trials={args.runs}")
    for name in rite_versions + cap_versions + ["profile", "profile-keys", "native"]:
        path = bin_dir / name
        if path.exists():
            print(f"# elf {name} {path.stat().st_size}")
    if lua.exists():
        print(f"# elf lua54 {lua.stat().st_size} cjson { (bin_dir / 'cjson.so').stat().st_size}"
              f" lua_capture {(bin_dir / 'capture.so').stat().st_size}")
    for case, versions in cases():
        if args.cases and case not in args.cases:
            continue
        if args.variants:
            versions = [v for v in versions if v in args.variants]
        if not versions:
            continue
        if case not in capture_cases:
            filename = {"repeat": "tiny", "api-read": "api", "records-decode": "records"}.get(case, case)
            with (corpus / f"{filename}.json").open("rb") as f:
                while f.read(1024 * 1024):
                    pass
        trials = {v: [] for v in versions}
        for j in range(args.runs + 1):
            for version in versions[j % len(versions):] + versions[:j % len(versions)]:
                ns, peak, limit, result = run_cmd(case, version)
                joined = ",".join(map(str, result))
                print(f"trial\t{case}\t{version}\t{j}\t{ns}\t{peak}\t{limit}\t{joined}", flush=True)
                if j:
                    trials[version].append((ns, peak))
        for version, measured in trials.items():
            ns = statistics.median(x[0] for x in measured)
            peak = statistics.median(x[1] for x in measured)
            print(f"median\t{case}\t{version}\t{ns / 1e6:.2f}\t{peak / 1024:.2f}", flush=True)

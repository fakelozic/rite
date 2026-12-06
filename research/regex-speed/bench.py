"""One-process workers and pinned, serial comparison for the research prototypes."""
import ast
import hashlib
from pathlib import Path
import random
import re
import runpy
import statistics
import subprocess
import sys
import time

CASES = {
    "rare-literal": ("ERROR", False),
    "fields": (r"level=(?:WARN|ERROR) service=(?:auth|api) code=[45][0-9]{2}", False),
    "anchored": (r"(?m)^2026-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z level=WARN service=[a-z]+", False),
    "absent": (r"request_id=[0-9a-f]{16}[^\n]*expired", False),
    "alternation": ("WARN|ERROR|TIMEOUT", False),
    "insensitive": ("(?i)wArN", False),
    "digits": (r"\d{4}-\d{2}", False),
    "captures": (r"level=(WARN|ERROR) service=(auth|api) code=([45][0-9]{2})", True),
}
MASK = (1 << 64) - 1


def python_scan(pat, hay, captures):
    count = spans = groups = 0
    for m in pat.finditer(hay):
        start, end = m.span()
        count += 1
        spans = ((spans * 31 + start) * 31 + end) & MASK
        if captures:
            for group in range(1, pat.groups + 1):
                start, end = m.span(group)
                groups = ((groups * 31 + (start & MASK)) * 31 + (end & MASK)) & MASK
    return count, spans, groups


def python_worker(case, path):
    hay = Path(path).read_bytes().decode("ascii")
    source, captures = CASES[case]
    start = time.perf_counter_ns()
    pat = re.compile(source, re.ASCII)
    build_ns = time.perf_counter_ns() - start
    expected = python_scan(pat, hay, captures)
    times = []
    for _ in range(7):
        start = time.perf_counter_ns()
        got = python_scan(pat, hay, captures)
        times.append(time.perf_counter_ns() - start)
        assert got == expected
    count, spans, groups = expected
    print(f"matches={count} span_hash={spans:016x} capture_hash={groups:016x} "
          f"build_ns={build_ns} bytes={len(hay)} scan_ns={times}")


def run(argv):
    proc = subprocess.run(
        ["/usr/bin/time", "-f", "%M", *argv], capture_output=True, text=True,
    )
    if proc.returncode:
        raise SystemExit(f"worker {Path(argv[0]).name} failed: {proc.stderr}")
    out = proc.stdout.strip()
    rss = int(proc.stderr.strip())
    times = ast.literal_eval(re.search(r"scan_ns=(\[.*?\])", out)[1])
    fields = dict(re.findall(r"(\w+)=([^ \[]+)", out))
    return out, fields, statistics.median(times) / 1e6, rss


def make_check(path):
    """Portable edge cases plus a seeded rotation of possible matches and false probes."""
    pieces = [
        "expired\n",
        "expired before request_id=1234567890abcdef nothing\n",
        "request_id=1234567890abcdef expired expired\n",
        "request_id=1234567890ABCDEf expired request_id=1234567890abcdef expired\n",
        "request_id=1234567890abcdef\nexpired\n",
        "request_id=1234567890abcdefexpired\n",
        "2026-99-99T:::::999Z level=WARN service=abcdefgh!\n",
        " 2026-99-99T:::::999Z level=WARN service=api\n",
        "2026-99-99T:::::999Z level=WARN service=\n",
        "2026-99-99T:::::999Z level=WARN service=API\n",
        "level=ERROR service=auth code=599",
        "level=WARN service=api code=401",
        "level=ERROR service=auth code=699",
        "level=WARN service=api code=40",
        "ERRWArNwaRNRRORTIMEOUTWARNERROR",
        "12345-672345-90 123-45 1234-5\r\n",
    ]
    rng = random.Random(1729)
    with path.open("w", encoding="ascii") as out:
        for shift in range(64):
            out.write("." * shift + "\n")
            rng.shuffle(pieces)
            for fragment in pieces:
                out.write(fragment + rng.choice(["", " ", "\n", "xxx"]))
        out.write("\n2026-00-00T00:00:00Z level=WARN service=x")


def comparisons(work, kind):
    log = work / ("log.txt" if kind == "log" else "check.txt")
    if kind == "check":
        make_check(log)
    with log.open("rb") as f:
        print(f"input={kind} bytes={log.stat().st_size} sha256={hashlib.file_digest(f, 'sha256').hexdigest()}")
    print("input\tcase\tengine\tmedian_ms\tpeak_rss_kib\traw")
    p = str(log)
    for index, (case, (pattern, captures)) in enumerate(CASES.items()):
        groups = "groups" if captures else "spans"
        engines = [("rite-pike", [work / "rite-bench", p, pattern, groups, "pike"])] if kind == "check" else []
        engines += [
            ("rite-safe", [work / "rite-bench", p, pattern, groups, "auto"]),
            ("python-re", [sys.executable, "-I", "-B", __file__, "python", case, p]),
            ("rust-regex", [work / "target/release/rust-bench", p, pattern, groups]),
            ("c-literal", [work / "prototype", "literal", str(index), p]),
            ("c-dfa", [work / "prototype", "dfa", str(index), p]),
        ]
        expected = None
        for label, args in engines:
            out, fields, ms, rss = run(args)
            key = tuple(fields[k] for k in ("matches", "span_hash", "capture_hash"))
            if expected is None:
                expected = key
            if expected != key:
                raise SystemExit(f"{kind}/{case}/{label}: {key} != {expected}")
            print(f"{kind}\t{case}\t{label}\t{ms:.3f}\t{rss}\t{out}", flush=True)


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    if command == "python":
        python_worker(*args)
    elif command == "make-log":
        runpy.run_path(args[0])["make_log"](args[1])
    else:
        comparisons(Path(args[0]), command)

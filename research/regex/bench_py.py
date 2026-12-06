r"""Python `re` on the log corpus of bench.rs: python3 -I bench_py.py CASE LOGFILE.

bench.rs's four cases and research/regex-speed's four, the same span hash; one warm-up scan,
then seven timed scans of `pattern.finditer(log)`, compiled with `re.ASCII` (rite's `\d` and
`(?i)` are ASCII too). Prints one line in bench.rs's format.
"""
import re
import sys
import time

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
MASK = (1 << 64) - 1


def scan(pat, log):
    count = h = 0
    for m in pat.finditer(log):
        s, e = m.span()
        count += 1
        h = ((h * 31 + s) * 31 + e) & MASK
    return count, h


def main():
    case, path = sys.argv[1], sys.argv[2]
    with open(path, encoding="utf-8") as f:
        log = f.read()
    t = time.perf_counter_ns()
    pat = re.compile(CASES[case], re.ASCII)
    build_ns = time.perf_counter_ns() - t
    expected = scan(pat, log)
    times = []
    for _ in range(7):
        t = time.perf_counter_ns()
        got = scan(pat, log)
        times.append(time.perf_counter_ns() - t)
        assert got == expected
    print(f"backend=python-re case={case} mode=auto lines={log.count(chr(10))} bytes={len(log.encode())} "
          f"matches={expected[0]} span_hash={expected[1]:016x} build_ns={build_ns} scan_ns={times}", flush=True)


def make_log(path):
    """bench.rs's make_log, written to `path`."""
    with open(path, "w", encoding="utf-8") as f:
        for i in range(131072):
            if i % 4096 == 0:
                level, service, code = "ERROR", "auth", 503
            elif i % 37 == 0:
                level, service, code = "WARN", "api", 429
            else:
                level, service, code = "INFO", "web", 200
            f.write(f"2026-12-06T12:34:56Z level={level} service={service} code={code} "
                    f"request_id={i:016x} path=/v1/jobs msg=processed request\n")


if __name__ == "__main__":
    if sys.argv[1] == "--make-log":
        make_log(sys.argv[2])
    else:
        main()

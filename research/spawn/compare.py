"""CPython subprocess timings. Bytes, no text decode."""
from pathlib import Path
import subprocess
import sys
import time

op = sys.argv[1]


def proc_kib(key):
    return int(next(line.split()[1] for line in Path("/proc/self/status").read_text().splitlines()
                    if line.startswith(key)))


mib = int(sys.argv[2])
pad = bytearray(max(0, mib * 1048576 - proc_kib("VmRSS:") * 1024))
for at in range(0, len(pad), 4096):
    pad[at] = (at // 4096) & 255
resident = proc_kib("VmRSS:")
count = int(sys.argv[3])
width = int(sys.argv[4])
samples = []
start = time.monotonic_ns()
if op == "capture":
    done = subprocess.run([sys.argv[5], "emit", sys.argv[6]], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
    value = len(done.stdout) + len(done.stderr)
    assert value == int(sys.argv[6]) and done.stdout[0] == done.stderr[-1] == ord("x")
else:
    for first in range(0, count, width):
        pending = []
        for _ in range(min(width, count - first)):
            before = time.monotonic_ns()
            p = subprocess.Popen(["/bin/true"], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if width == 1:
                assert p.wait() == 0
            else:
                pending.append(p)
            samples.append(time.monotonic_ns() - before)
        for p in pending:
            assert p.wait() == 0
    value = count
elapsed = time.monotonic_ns() - start
samples.sort()
p50 = samples[(count - 1) // 2] if samples else "-"
p95 = samples[(count * 95 + 99) // 100 - 1] if samples else "-"
print(f"{elapsed}\t{proc_kib('VmHWM:')}\t{resident}\t{p50}\t{p95}\t{value}\t-")

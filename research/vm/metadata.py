"""Write machine and source identifiers without personal or absolute paths."""
import hashlib
import os
from pathlib import Path
import platform
import subprocess
import sys

WORK = Path(".zig-cache/research/vm")
OUT = Path("research/vm/results")


def digest(files):
    sha = hashlib.sha256()
    for path in sorted(files):
        rel = path.relative_to(WORK / "source").as_posix()
        sha.update(f"{rel}\t{hashlib.sha256(path.read_bytes()).hexdigest()}\n".encode())
    return sha.hexdigest()


def run(*args):
    return subprocess.check_output(args, stderr=subprocess.STDOUT, text=True).strip()


cpu = next(iter(os.sched_getaffinity(0)))
with (OUT / f"metadata-{sys.argv[1]}.txt").open("w") as out:
    print("Verified. Benchmark configuration and source fingerprints.", file=out)
    print(f"Kernel {platform.release()}", file=out)
    for line in run("lscpu").splitlines():
        if line.partition(":")[0] in ("Architecture", "CPU(s)", "Model name", "Core(s) per socket", "Socket(s)"):
            print(line, file=out)
    print(next(line for line in Path("/proc/meminfo").read_text().splitlines() if line.startswith("MemTotal")), file=out)
    print("Filesystem", run("findmnt", "-no", "FSTYPE", "-T", "."), file=out)
    topology = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list")
    governor = Path(f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_governor")
    print(f"CPU {cpu}, siblings {topology.read_text().strip()}, governor {governor.read_text().strip()}", file=out)
    print("Zig", run("zig", "version"), file=out)
    if sys.argv[1] != "rc":
        print("GCC", run("gcc", "-dumpfullversion"), file=out)
        print(run(str(WORK / "lua-5.4.9/src/lua"), "-v"), file=out)
        print(run("luajit", "-v"), file=out)
    print("Base ref", (WORK / "source/base-ref").read_text().strip(), file=out)
    print("Copied src digest", digest((WORK / "source/src").rglob("*.zig")), file=out)
    print("Copied tests/cases digest", digest(p for p in (WORK / "source/tests/cases").iterdir() if p.is_file()), file=out)

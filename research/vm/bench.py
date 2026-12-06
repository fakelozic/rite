"""Run each case sequentially inside the affinity and address-space limit from run.sh."""
import csv
import os
from pathlib import Path
import resource
import shutil
import subprocess
import time

WORK = Path(".zig-cache/research/vm")
OUT = Path("research/vm/results")
VM = str(WORK / "vm")
LARGE = str(WORK / "vm-large")
LUA = str(WORK / "lua-5.4.9/src/lua")
LUAJIT = shutil.which("luajit")
SCRIPT = str(WORK / "kernels.lua")

cases = []


def expected(kernel, n):
    if kernel in ("int", "call", "native_opt", "native_scalar"):
        q, remainder = divmod(n, 7)
        return 21 * q + remainder * (remainder - 1) // 2
    if kernel in ("field", "sum", "keys", "error_ok"):
        return n * (n - 1) // 2
    if kernel == "error_rare":
        return n * (n - 1) // 2 - n // 2
    if kernel == "append":
        return sum(8 + 97 + (i % 26) for i in range(0, n - 7, 8))
    if kernel == "build":
        return sum(4 + i % 8 + 97 + (i + 3 + i % 8) % 26 for i in range(n))
    if kernel == "split":
        return n * sum(len(part) + ord(part[-1]) for part in ("a", "bcd", "efghijk", "lmnopqrstu"))
    if kernel == "records":
        return n * (n + 4)
    if kernel == "footprint_large":
        return n * 192 * sum(j % 42 + 1 for j in range(63))
    if kernel == "footprint":
        return n * 192 * 63
    if kernel == "rc_cost":
        q, remainder = divmod(n, 4096)
        return q * 4096 * 4095 // 2 + remainder * (remainder - 1) // 2
    if kernel == "lifetime":
        q, remainder = divmod(n, 26)
        return 65 * n + q * 325 + remainder * (remainder - 1) // 2
    raise ValueError(kernel)


def add(kernel, n, label, argv):
    cases.append((kernel, n, label, argv, expected(kernel, n)))


def vm(kernel, n, label, *, style="labeled", fmt="fixed", value="raw",
       fusion="range", modulus="constant", checked=False, error_mode=0, binary=VM):
    arg_kernel = "footprint" if kernel == "footprint_large" else kernel
    add(kernel, n, label, [binary, arg_kernel, str(n), style, fmt, value, fusion, modulus,
                           str(int(checked)), str(error_mode)])


def lua(kernel, n):
    for label, binary in (("lua54", [LUA]), ("luajit", [LUAJIT]), ("luajit_off", [LUAJIT, "-joff"])):
        add(kernel, n, label, [*binary, SCRIPT, kernel, str(n)])


for kernel, n in (("int", 10_000_000), ("call", 5_000_000),
                  ("field", 10_000_000), ("append", 2_000_000)):
    for style in ("plain", "labeled", "threaded"):
        vm(kernel, n, style, style=style, modulus="generic")
    lua(kernel, n)
    for style in ("plain", "labeled", "threaded"):
        vm(kernel, n, f"large_{style}", style=style, modulus="generic", binary=LARGE)

for style in ("plain", "labeled", "threaded"):
    vm("footprint_large", 2_000, f"large_{style}", style=style, binary=LARGE)

for kernel, n in (("int", 10_000_000), ("sum", 10_000_000)):
    for fusion in ("none", "compare", "immediate", "range"):
        vm(kernel, n, f"fusion_{fusion}", fusion=fusion)
    if kernel == "sum":
        lua(kernel, n)
    for checked in (False, True):
        vm(kernel, n, "checked" if checked else "unchecked", checked=checked)
vm("int", 10_000_000, "checked_generic", checked=True, modulus="generic")
vm("int", 10_000_000, "check_add_only", checked=True, fusion="immediate")

for kernel, n in (("int", 10_000_000), ("footprint", 2_000)):
    for fmt in ("fixed", "wide", "variable"):
        vm(kernel, n, f"format_{fmt}", fmt=fmt)

for kernel, n in (("int", 10_000_000), ("call", 5_000_000), ("field", 10_000_000), ("append", 2_000_000)):
    for tag in ("raw", "tagged16", "tagged24"):
        vm(kernel, n, f"value_{tag}", value=tag)

for kernel, n in (("error_ok", 10_000_000), ("error_rare", 10_000_000)):
    vm(kernel, n, "flag")
    vm(kernel, n, "tagged", error_mode=1)
    if kernel == "error_ok":
        vm(kernel, n, "no_check", error_mode=2)
    lua(kernel, n)

for kernel, n in (("build", 400_000), ("split", 200_000), ("keys", 200_000), ("records", 400_000)):
    for mode in ("today", "small"):
        add(kernel, n, mode, [VM, kernel, str(n), mode])
    lua(kernel, n)

for kernel in ("native_opt", "native_scalar"):
    add(kernel, 10_000_000, "native", [VM, kernel, "10000000"])

add("lifetime", 2_000_000, "today", [VM, "lifetime", "2000000", "today"])

for mode in (0, 1):
    add("rc_cost", 50_000_000, "pair" if mode else "borrowed",
        [VM, "rc_cost", "50000000", str(mode)])


def measure(entry):
    kernel, n, label, argv, want = entry
    start = time.perf_counter_ns()
    result = subprocess.run(["/usr/bin/time", "-f", "%M", *argv],
                            capture_output=True, text=True, timeout=30, check=True)
    elapsed = time.perf_counter_ns() - start
    fields = result.stdout.split()
    count = 2 if kernel.startswith("native_") else 1
    if len(fields) != count or fields[0] != str(want):
        raise ValueError(f"{kernel}/{label}: {result.stdout!r} != {want}")
    return kernel, n, label, elapsed, int(result.stderr.strip()), want, fields[1] if count == 2 else "-"


def main():
    assert len(os.sched_getaffinity(0)) == 1
    assert resource.getrlimit(resource.RLIMIT_AS)[0] == 1_500_000_000
    assert resource.getrlimit(resource.RLIMIT_CORE)[0] == 0
    assert LUAJIT, "luajit must be installed"
    for entry in cases:
        measure(entry)
    with (OUT / "trials.tsv").open("w") as file:
        rows = csv.writer(file, delimiter="\t", lineterminator="\n")
        rows.writerow(("round", "kernel", "n", "variant", "wall_ns", "rss_kib", "checksum", "native_body_ns"))
        for round_id in range(1, 8):
            shift = round_id * 17 % len(cases)
            order = cases[shift:] + cases[:shift]
            if round_id % 2 == 0:
                order = order[::-1]
            for entry in order:
                rows.writerow((round_id, *measure(entry)))
            file.flush()
            print(f"Completed round {round_id} of 7", flush=True)


if __name__ == "__main__":
    main()

"""Serial benchmark driver. Raw TSV goes to stdout."""
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile

scratch = Path(sys.argv[1]).resolve()
here = Path(__file__).resolve().parent
native = [str(scratch / "fsio")]
MiB = 1 << 20
INFO = 0x347
randomizer = random.Random(4242)
quick = "--quick" in sys.argv


def run(command, *args):
    return subprocess.run([*command, *map(str, args)], text=True, capture_output=True, timeout=300)


def row(command, args, op, shape, method, n, trial, expected=None):
    p = run(command, *args)
    if p.returncode:
        error = (p.stderr.strip().splitlines() or [f"exit {p.returncode}"])[0].replace(str(scratch), "<scratch>")
        print(f"{op}\t{shape}\t{method}\t{trial}\t{n}\tERROR\t-\t-\t{error.replace(chr(9), ' ')}", flush=True)
        return False
    fields = p.stdout.strip().split("\t")
    assert len(fields) == 4 and (expected is None or int(fields[2]) == expected), (op, shape, method, fields)
    print(f"{op}\t{shape}\t{method}\t{trial}\t{n}\t" + "\t".join(fields), flush=True)
    return True


def prepare(*args):
    p = run(native, *args)
    if p.returncode:
        raise RuntimeError(p.stderr)


def trials(options, emit, count=3):
    unavailable = set()
    for trial in range(1, (1 if quick else count) + 1):
        order = list(options)
        randomizer.shuffle(order)
        for option in order:
            if option not in unavailable and not emit(option, trial):
                unavailable.add(option)


print("# nanoseconds are aggregate over n operations; rss_kib is process peak", flush=True)
print("op\tshape\tmethod\ttrial\tn\tns\trss_kib\tcheck\tdetail", flush=True)
with tempfile.TemporaryDirectory(prefix="run-", dir=scratch) as work:
    os.chdir(work)
    Path("save").mkdir()
    if "--bun-lines" in sys.argv:
        prepare("fixture", "input-1024", 1024)
        for trial in range(1, 4):
            row(["bun", str(here / "compare.js")], ("lines", "input-1024", 1024, 500),
                "runtime-fs", "1024", "Bun/lines", 500, trial, 13)
        sys.exit(0)
    sizes = (1024, MiB, 100 * MiB)
    for size in sizes:
        prepare("fixture", f"input-{size}", size)

    modes = [(method, sync) for method in ("plain", "rename", "tmpfile")
             for sync in ("none", "file", "dir", "both", "data", "data+dir")]
    modes += [(method, "both") for method in ("exchange", "noreplace", "link-new", "tmpfile-empty-path")]
    for size, n in ((1024, 24), (MiB, 9), (100 * MiB, 1)):
        trials(modes, lambda m, t: row(native, ("write", "save", *m, size, n, 0),
                                      "save", str(size), "/".join(m), n, t))

    batch_modes = [(m, s) for m in ("plain", "rename", "tmpfile", "link-new")
                   for s in ("none", "both", "data+dir", "batch")]
    n = 50 if quick else 1000
    trials(batch_modes, lambda m, t: row(native, ("write", "save", *m, 1024, n, 1),
                                        "save-many", "1024", "/".join(m), n, t))

    reads = [("sized", 16384), ("growing", 65536), ("mmap", 0), ("sized-scan", 16384), ("mmap-scan", 0)]
    scans = [("lines", size) for size in (4096, 16384, 65536, 262144, 1048576)]
    for size, n in ((1024, 1000), (MiB, 40), (100 * MiB, 3)):
        for cache in (0, 1) if size == 100 * MiB else (0,):
            trials(reads + scans, lambda m, t: row(native, ("read", f"input-{size}", *m, size, n, cache),
                                             "read-drop" if cache else "read-warm", str(size),
                                             f"{m[0]}/{m[1]}", n, t))
        copies = [(m, sync) for m in ("buffer", "range", "sendfile", "clone") for sync in (0, 1)]
        trials(copies, lambda m, t: row(native, ("copy", f"input-{size}", *m, size),
                                      "copy", str(size), f"{m[0]}/{m[1]}", 1, t))

    prepare("entries", "small", 10000, 0, 1024)
    batch = [("read", 1, 0, 0), ("stat", 1, 1, 0), ("stat", 1, INFO, 0), ("stat", 1, 0x7ff, 0), ("stat", 1, 0xfff, 0)]
    batch += [("openat", 1, 0, 0)] + [("openat2", 1, 0, f) for f in (0, 8, 15, 16, 32)]
    for depth in (8, 64, 256):
        batch += [(m, depth, INFO if m == "ring-stat" else 0, 0)
                  for m in ("ring-setup", "ring-stat", "ring-read", "ring-read-split")]
    for count in (1, 100, 10000):
        trials(batch, lambda m, t: row(native, ("batch", "small", count, *m),
                                      "batch", str(count if m[0] != "ring-setup" else 0),
                                      "/".join(map(str, m)), count if m[0] != "ring-setup" else 1, t))

    comparison = [("Python", [sys.executable, str(here / "compare.py")])]
    if shutil.which("bun"):
        comparison += [("Bun", ["bun", str(here / "compare.js")])]
    for name, cmd in comparison:
        for size, n in ((1024, 500), (MiB, 10), (100 * MiB, 1)):
            for op in ("read", "lines", "copy", "save-plain", "save-durable"):
                expected = (size + 79) // 80 if op == "lines" else size
                count = min(n, 12) if op in ("copy", "save-plain", "save-durable") else n
                trials([op], lambda m, t: row(cmd, (m, f"input-{size}", size, count),
                                              "runtime-fs", str(size), f"{name}/{m}", count, t, expected))
        trials(["small"], lambda m, t: row(cmd, (m, "small", 10000, 1),
                                         "runtime-fs", "10000", f"{name}/{m}", 1, t, 10000))
    shutil.rmtree("small")

    if not quick:
        prepare("entries", "flat", 100000, 0, 0)
        trials([4096, 16384, 32768, 65536, 262144, 1048576],
               lambda m, t: row(native, ("dir", "flat", m, 0, 0, 100000), "list",
                                 "100000", str(m), 100000, t, 100000))
        shutil.rmtree("flat")
    for size in (10000,) if quick else (100000, 1000000):
        prepare("entries", "tree", size, 1, 0)
        total = size + size // 1000
        trials([(b, mask) for b in (4096, 32768, 262144) for mask in (0, INFO)],
               lambda m, t: row(native, ("dir", "tree", m[0], 1, m[1], total), "walk",
                                 str(total), f"{m[0]}/{m[1]}", total, t, total))
        if size <= 100000:
            trials([("stat", 1), ("ring-stat", 8), ("ring-stat", 64), ("ring-stat", 256)],
                   lambda m, t: row(native, ("batch", "tree", size, *m, INFO, 0),
                                     "tree-stat", str(size), f"{m[0]}/{m[1]}", size, t))
        for name, cmd in comparison:
            trials(["walk"], lambda m, t: row(cmd, (m, "tree", size, 1),
                                              "runtime-fs", str(total), f"{name}/{m}", 1, t, total))
        shutil.rmtree("tree")

"""Serial spawn driver; raw TSV goes to stdout."""
import os
from pathlib import Path
import random
import resource
import shutil
import subprocess
import sys
import tempfile

scratch = Path(sys.argv[1]).resolve()
here = Path(__file__).resolve().parent
native = str(scratch / "native")
quick = "--quick" in sys.argv
randomizer = random.Random(4242)
MiB = 1 << 20

# The driver itself is launched at 1.5 GB. Raise only its soft limit for the
# 1 GiB row using a child prlimit. The hard limit must allow a child to do so.
soft, hard = resource.getrlimit(resource.RLIMIT_AS)
assert soft == 1500000000 and (hard == resource.RLIM_INFINITY or hard >= 3000000000)


def row(command, kind, mib, n, width, method, trial, expected):
    cap = 3000000000 if mib == 1024 else 1500000000
    p = subprocess.run(["prlimit", f"--as={cap}:{cap}", "--", *map(str, command)],
                       capture_output=True, text=True, timeout=300)
    label = f"{kind}\t{mib}\t{n}\t{width}\t{method}\t{trial}"
    if p.returncode:
        err = (p.stderr.strip().splitlines() or [f"exit {p.returncode}"])[0].replace(str(scratch), "<scratch>")
        print(label + f"\tERROR\t-\t-\t-\t-\t-\t{err.replace(chr(9), ' ')}", flush=True)
        return False
    fields = p.stdout.strip().split("\t")
    assert len(fields) == 7 and int(fields[5]) == expected, (label, fields)
    print(label + "\t" + "\t".join(fields), flush=True)
    return True


def trials(options, emit):
    unavailable = set()
    for trial in range(1, 2 if quick else 4):
        order = list(options)
        randomizer.shuffle(order)
        for option in order:
            if option not in unavailable and not emit(option, trial):
                unavailable.add(option)


print("# Width 1 samples are spawn+wait; larger-width samples are launches only.", flush=True)
print("# Peak and resident KiB are /proc/self/status VmHWM and VmRSS.", flush=True)
print("kind\tparent_mib\tn\twidth\tmethod\ttrial\tns\tpeak_kib\tresident_kib\tp50_ns\tp95_ns\tcheck\tdetail", flush=True)
with tempfile.TemporaryDirectory(prefix="run-", dir=scratch) as work:
    os.chdir(work)
    langs = {"Python": [sys.executable, str(here / "compare.py")]}
    for binary, name in (("go", "Go"), ("rust", "Rust")):
        if (scratch / binary).is_file():
            langs[name] = [str(scratch / binary)]
    if shutil.which("bun"):
        langs["Bun"] = ["bun", str(here / "compare.js")]
    if (scratch / "rite-spawn").is_file():
        rite = [str(scratch / "rite-spawn")]
    else:
        rite = None

    if "--bun-large" in sys.argv:
        for width in (1, 1000):
            trials(["Bun"], lambda m, t: row(["env", "BUN_JSC_useJIT=false", *langs[m], "launch", 1024, 1000, width],
                                            "launch", 1024, 1000, width, m, t, 1000))
        sys.exit(0)

    if "--supplement" in sys.argv:
        payload = 100 * MiB
        if "Go" in langs:
            trials(["Go/exact"], lambda m, t: row([*langs["Go"], "capture-exact", 0, 1, 1, native, payload],
                                                  "capture", 0, 1, 1, m, t, payload))
        for width in (1, 1000):
            trials(["fork", "clone3-pidfd"],
                   lambda m, t: row([native, "launch", m, "epoll", 2, 1000, width],
                                    "wait", 2, 1000, width, f"{m}/epoll", t, 1000))
        options = ["waitpid", "waitid", "pidfd", "poll", "epoll"]
        trials(options, lambda m, t: row([native, "ready", m, 1000], "wait-ready", 2, 1000, 1000, m, t, 1000))
        sys.exit(0)

    launch_options = [(native, m, m) for m in ("fork", "vfork", "clone3-vm", "clone3-pidfd", "posix")]
    if (scratch / "musl").is_file():
        launch_options += [(str(scratch / "musl"), "posix", "musl-posix")]

    n = 30 if quick else 1000
    for mib in (2,) if quick else (2, 100, 1024):
        for width in (1, n):
            trials(launch_options, lambda m, t: row([m[0], "launch", m[1], "waitpid", mib, n, width],
                                                    "launch", mib, n, width, m[2], t, n))
            trials(langs, lambda m, t: row([*langs[m], "launch", mib, n, width],
                                          "launch", mib, n, width, m, t, n))
            if width == 1 and rite:
                trials(["rite-native"], lambda m, t: row([*rite, "launch", mib, n], "launch", mib, n, 1, m, t, n))

    for width in (1, n):
        wait_options = [(m, wait) for m in ("fork", "clone3-pidfd")
                        for wait in ("waitpid", "waitid", "poll", "epoll")]
        wait_options += [("clone3-pidfd", "pidfd"), ("clone3-fork", "waitpid")]
        trials(wait_options, lambda m, t: row([native, "launch", *m, 2, n, width],
                                               "wait", 2, n, width, "/".join(m), t, n))

    payload = (8 if quick else 100) * MiB
    capture_options = [(method, buf, size) for method in ("poll", "epoll", "ring")
                       for buf in ("grow", "exact") for size in (0, 4096, 65536, 262144, 1048576)]
    capture_options += [("poll", buf, size) for buf in ("splice-null", "splice-file") for size in (0, 65536)]
    trials(capture_options, lambda m, t: row([native, "capture", *m, payload], "capture",
                                             0, 1, 1, "/".join(map(str, m)), t, payload))
    trials(langs, lambda m, t: row([*langs[m], "capture", 0, 1, 1, native, payload], "capture",
                                  0, 1, 1, m, t, payload))
    if rite:
        for payload in (8 * MiB,) if quick else (100 * MiB, 8 * MiB):
            trials(["rite-native"], lambda m, t: row([*rite, "capture", 0, 1, native, payload],
                                                     "capture", 0, 1, 1, m, t, payload))

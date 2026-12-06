#!/usr/bin/env python3
# Run fuzzer: mutates the example programs, keeps the ones `rite check` accepts, and runs them in a
# read-only sandbox (bwrap: no network, a private /tmp, the work folder the only writable place).
# A program the checker accepted must never crash the interpreter: a signal, a Zig panic or an exit
# code other than 0-3 (or the program's own exit(n)) is a bug in rite.
# Usage: scripts/fuzz_run.py [N] [binary]   (build first: zig build)
import glob, os, re, random, subprocess, sys, shutil, concurrent.futures as cf
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
N = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
rite = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else os.path.join(repo, "zig-out/bin/rite")
work = os.path.join(repo, ".zig-cache/fuzz-run"); shutil.rmtree(work, ignore_errors=True); os.makedirs(work)
srcs = [open(f).read() for f in sorted(glob.glob(repo + "/tests/cases/*.rite"))]
for md in sorted(glob.glob(repo + "/docs/*.md") + glob.glob(repo + "/docs/errors/*.md")):
    for m in re.finditer(r"^```rite[^\n]*\n(.*?)^```", open(md).read(), re.S | re.M):
        if "fn main" in m.group(1): srcs.append(m.group(1))
srcs = [s for s in dict.fromkeys(srcs) if "proc." not in s]  # spawned programs aren't rite's to fuzz
random.seed(int(os.environ.get("SEED", "1")))
snips = ["0", "1", "-1", "9223372036854775807", "\"\"", "\"x\"", "[]", "none", "x", "xs", "s", "i", "n", "+ 1", "- 1",
         "* 2", "/ 0", "% 3", ".len()", ".pop()", ".first()", "?", " ?? 0", "[0]", "[1..]", "[0..0]", ".trim()", ".lines()",
         ".split(\"\")", ".reverse()", ".sort()", "not ", "-", "return", "break", "continue", "exit(0)", "(", ")"]
def mutate(s):
    lines = s.split("\n"); r = random.random()
    if r < 0.2 and len(lines) > 2:
        i = random.randrange(len(lines)); return "\n".join(lines[:i] + lines[i+1:])
    if r < 0.35:
        i = random.randrange(len(lines)); return "\n".join(lines[:i+1] + lines[i:])
    toks = list(re.finditer(r"[A-Za-z_][A-Za-z_0-9]*|\d+|\"[^\"\n]*\"", s))
    if not toks: return s
    t = random.choice(toks)
    if r < 0.7:
        o = random.choice(toks).group(); return s[:t.start()] + o + s[t.end():]
    k = random.choice([t.start(), t.end()])
    return s[:k] + random.choice(snips) + s[k:]
cands = set()
while len(cands) < N:
    s = random.choice(srcs)
    for _ in range(random.randint(1, 3)): s = mutate(s)
    cands.add(s)
cands = sorted(cands)
def one(k_s):
    k, s = k_s
    d = os.path.join(work, str(k)); os.makedirs(d)
    f = os.path.join(d, "p.rite"); open(f, "w").write(s)
    c = subprocess.run([rite, "check", f], capture_output=True)
    if c.returncode not in (0, 3) or c.returncode == 3 and b"error[" not in c.stderr:
        return ("check", k, c.returncode, c.stderr[-600:])
    if c.returncode != 0:
        shutil.rmtree(d); return None
    cmd = ["prlimit", "--as=2000000000", "--core=0", "--cpu=10", "bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
           "--tmpfs", "/tmp", "--bind", d, d, "--unshare-net", "--unshare-pid", "--die-with-parent", "--chdir", d,
           "timeout", "-s", "KILL", "8", rite, "p.rite", "a", "b"]
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=20, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return ("hang", k, None, b"")
    err = r.stderr
    exits_any = "exit(" in s
    zig_panic = re.search(rb"thread \d+ panic|reached unreachable|Segmentation fault", err)
    if r.returncode in (124, 137): return ("timeout", k, r.returncode, err[-300:])
    if r.returncode < 0 or zig_panic or (r.returncode not in (0, 1, 2, 3) and not exits_any):
        if b"OutOfMemory" in err or b"out of memory" in err: return ("oom", k, r.returncode, err[-200:])
        return ("CRASH", k, r.returncode, err[-800:])
    shutil.rmtree(d); return ("ran", k, r.returncode, b"")
stats = {}
bad = []
with cf.ThreadPoolExecutor(max_workers=os.cpu_count() - 2) as ex:
    for res in ex.map(one, enumerate(cands)):
        if res is None: stats["rejected"] = stats.get("rejected", 0) + 1; continue
        stats[res[0]] = stats.get(res[0], 0) + 1
        if res[0] in ("CRASH", "check", "hang"): bad.append(res)
print(len(srcs), "programs,", len(cands), "mutants:", stats)
for kind, k, code, err in bad[:20]:
    print(f"--- {kind} {work}/{k}/p.rite exit {code}\n{err.decode(errors='replace')}")
sys.exit(1 if bad else 0)

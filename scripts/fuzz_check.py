#!/usr/bin/env python3
# Crash fuzzer for the parser and checker: runs `rite check` on every prefix, every deleted and
# duplicated line of every example program (tests/cases, each file of tests/modules, the docs).
# Any exit code other than 0 or 3 is a crash. `more` adds deleted characters and swapped names; `rand` inserts random tokens.
# Usage: scripts/fuzz_check.py [more|rand]   (build first: zig build)
import glob, os, re, subprocess, sys, concurrent.futures as cf
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
rite = os.path.join(repo, "zig-out/bin/rite")
work = os.path.join(repo, ".zig-cache/fuzz"); os.makedirs(work, exist_ok=True)
srcs = []
for f in sorted(glob.glob(repo + "/tests/cases/*.rite") + glob.glob(repo + "/tests/modules/**/*.rite", recursive=True)):
    srcs.append(open(f).read())
for md in sorted(glob.glob(repo + "/docs/*.md") + glob.glob(repo + "/docs/errors/*.md")):
    for m in re.finditer(r"^```rite[^\n]*\n(.*?)^```", open(md).read(), re.S | re.M):
        srcs.append(m.group(1))
srcs = list(dict.fromkeys(srcs))
MODE = sys.argv[1] if len(sys.argv) > 1 else ''
inputs = set()
for s in srcs:
    step = 1 if len(s) < 3000 else 3
    for i in range(0, len(s) + 1, step): inputs.add(s[:i])
    lines = s.split("\n")
    for i in range(len(lines)):
        inputs.add("\n".join(lines[:i] + lines[i+1:]))
        inputs.add("\n".join(lines[:i+1] + lines[i:]))  # duplicated line
    if MODE == "more":
        for i in range(len(s)): inputs.add(s[:i] + s[i+1:])  # one char deleted
        toks = list(re.finditer(r"[A-Za-z_][A-Za-z_0-9]*", s))
        names = sorted({t.group() for t in toks})[:40] + ["Int", "Str", "Float", "Bool", "none", "self", "main", "List", "Map"]
        for t in toks[:200]:
            for n in names:
                if n != t.group(): inputs.add(s[:t.start()] + n + s[t.end():])
if MODE == "rand":
    import random
    random.seed(7)
    inputs = set()
    snips = [".", "?", "??", "self", "var self", "fn", "struct", "enum", "(", ")", "{", "}", "[", "]", ",", ":", "=", "+=", "-", "none", "fail(", "|x|", "..", "..=", "!", "->", "Int", "List[", "Map[Str,", "match x {", "_ =>", "if let", "for", "in", "\n", "\"", "{x}", "0", "1.5", "x.", "return", "break", "const", "let", "var", "and", "not", "=>", "Shape", "Point", "main"]
    for s in srcs:
        for _ in range(250):
            t = s
            for _ in range(random.randint(1, 3)):
                i = random.randint(0, len(t))
                t = t[:i] + random.choice(snips) + t[i:]
            inputs.add(t)
# deep nesting and long chains: the parser's limit (E033) must stop them before the stack runs out
for pre, op, mid, cl, post in [
    ("fn main() {\n    let x = ", "(", "1", ")", "\n}\n"), ("fn main() {\n    let x = ", "[", "1", "]", "\n}\n"),
    ("fn main() {\n", "if true {\n", "print(1)\n", "}\n", "}\n"), ("fn main() {\n", "{\n", "", "}\n", "}\n"),
    ("fn main() {\n    print(", "not ", "true", "", ")\n}\n"), ("fn main() {\n    print(", "-", "1", "", ")\n}\n"),
    ("fn main() {\n    print(1", " + 1", "", "", ")\n}\n"), ("fn main() {\n    print(s", ".trim()", "", "", ")\n}\n"),
    ("fn main() {\n    print(a", " ?? a", "", "", ")\n}\n"), ("fn main() {\n    let f = ", "|x| ", "x", "", "\n}\n"),
    ("fn main() {\n    if x == 0 {\n    }", " else if x == 1 {\n    }", "", "", "\n}\n"),
    ("fn f(x: ", "List[", "Int", "]", ") {\n}\n"), ("fn main() {\n    print(\"", "{\"", "x", "\"}", "\")\n}\n"),
]:
    for n in (255, 256, 257, 20000):
        inputs.add(pre + op * n + mid + cl * n + post)
inputs = sorted(inputs)
print(len(srcs), "programs,", len(inputs), "inputs", flush=True)
def run(args):
    k, text = args
    p = os.path.join(work, f"{k}.rite")
    open(p, "w").write(text)
    r = subprocess.run([rite, "check", p], capture_output=True, text=True, errors="replace")
    if r.returncode in (0, 3): os.remove(p); return None
    first = next((l for l in r.stderr.splitlines() if "panic" in l), r.stderr[:200])
    loc = next((l.strip() for l in r.stderr.splitlines() if "/src/" in l), "")
    return (r.returncode, first, loc, p)
seen = {}
with cf.ThreadPoolExecutor(16) as ex:
    for res in ex.map(run, enumerate(inputs), chunksize=64):
        if res:
            key = (res[1], res[2])
            if key not in seen: seen[key] = res; print(res, flush=True)
print("distinct crashes:", len(seen))

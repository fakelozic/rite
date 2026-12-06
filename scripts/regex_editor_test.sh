#!/usr/bin/env bash
# Half-typed regex patterns through the real binary (checkpoint-4 review items 1, 7 and 12):
#   - every prefix of every class syntax (`[`, `[[`, `[[:`, `[[:a`, ... `[[:alpha:]]`), alone and
#     with the closers an editor adds, compiles or fails cleanly in `rite check` (a literal
#     pattern is compiled at check time) and in `rite run` (built at run time); never a crash;
#   - `rite lsp` survives the same text typed one character at a time into a `regex.compile("")`
#     and still answers afterwards;
#   - member completion after `re.` works while typing in the middle of a function (the next
#     line starts with `let`, `if`, ...), and offers nothing inside the text of a string.
set -u
cd "$(dirname "$0")/.."
ulimit -c 0
rite=$PWD/zig-out/bin/rite
tmp=.zig-cache/regex-editor-test; rm -rf "$tmp"; mkdir -p "$tmp"
fail() { echo "regex editor test FAILED: $*"; exit 1; }

python3 -I - "$rite" "$PWD/$tmp" <<'PY' || fail "see above"
import json, subprocess, sys, urllib.parse
rite, d = sys.argv[1], sys.argv[2]
syntaxes = ["[[:alpha:]]", "[[:^alpha:]x]", "[[:]]", "[[:]a:]]", "[[:^:]]", "[^[:digit:]]",
            "[a-z[:space:]]", "[[:foo:]]x", "[\\d-x]", "[\\x{41}-\\x{5A}]", "[]a]", "[^]a]", "[a-]",
            "[[:word:]-z]", "(?i)[[:^lower:]]", "[[::]]", "[[:::]]", "[:alpha:]", "[[[:alpha:]]]",
            "[\\[:alpha:]]", "(?P<n>[[:alpha:]]+)"]
pats = sorted({s[:n] + tail for s in syntaxes for n in range(len(s) + 1) for tail in ["", "]", "]]", ":]]", "a"]})
def lit(p):  # the pattern as a rite string literal
    return '"' + p.replace("\\", "\\\\").replace('"', '\\"').replace("{", "{{").replace("}", "}}") + '"'

def run(args, **kw):
    r = subprocess.run(args, capture_output=True, timeout=60, **kw)
    if r.returncode not in (0, 1, 3):  # a crash is a signal (negative) or rite's own 2
        print("crash:", args, r.returncode, r.stderr[-400:].decode(errors="replace")); sys.exit(1)
    return r

# check time: every literal in one file (each bad one is its own E282)
body = "".join(f"    print(regex.compile({lit(p)})?.source)\n" for p in pats)
open(d + "/check.rite", "w").write("use regex\n\nfn main()! {\n" + body + "}\n")
r = run([rite, "check", "--json", d + "/check.rite"])
codes = [json.loads(x)["code"] for x in r.stderr.decode().splitlines() if x.startswith("{")]
assert r.returncode == 3 and set(codes) == {"E282"} and len(codes) > 50, (r.returncode, codes[:5], r.stderr[:300])
# run time: the same patterns, read from a file
open(d + "/pats.txt", "w").write("\n".join(pats) + "\n")
open(d + "/run.rite", "w").write(
    'use regex\nuse fs\n\nfn main()! {\n    var ok = 0\n    var bad = 0\n'
    f'    for p in fs.read("{d}/pats.txt")?.split("\\n") {{\n'
    '        match regex.compile(p) {\n'
    '            ok(re) => {\n                ok += 1\n                if re.is_match("a[:]b")? {\n                    ok += 0\n                }\n            }\n'
    '            err(e) => bad += 1\n        }\n    }\n    print("{ok} {bad}")\n}\n')
r = run([rite, "run", d + "/run.rite"])
ok, bad = map(int, r.stdout.split())
assert r.returncode == 0 and ok > 0 and bad > 0 and ok + bad == len(pats) + 1, (r.returncode, r.stdout, r.stderr)

# the language server: one session, the patterns typed a character at a time
def uri(p): return "file://" + urllib.parse.quote(p)
def frame(o):
    b = json.dumps(o).encode()
    return b"Content-Length: %d\r\n\r\n" % len(b) + b
def req(i, m, params): return {"jsonrpc": "2.0", "id": i, "method": m, "params": params}
def note(m, params): return {"jsonrpc": "2.0", "method": m, "params": params}
def session(msgs):
    p = subprocess.run([rite, "lsp"], input=b"".join(frame(m) for m in msgs), capture_output=True, timeout=120)
    out, got, i = p.stdout, [], 0
    while i < len(out):
        j = out.index(b"\r\n\r\n", i); n = int(out[i:j].decode().split(": ")[1])
        got.append(json.loads(out[j + 4:j + 4 + n])); i = j + 4 + n
    return p.returncode, {m["id"]: m for m in got if "id" in m}, p.stderr.decode(errors="replace")
u = uri(d + "/typing.rite")
head = 'use regex\n\nfn main()! {\n    let re = regex.compile("'
tail = '")?\n    print(re.source)\n}\n'
msgs = [req(1, "initialize", {"processId": None, "rootUri": None, "capabilities": {}}), note("initialized", {}),
        note("textDocument/didOpen", {"textDocument": {"uri": u, "languageId": "rite", "version": 1, "text": head + tail}})]
v = 1
for s in syntaxes:
    typed = s.replace("\\", "\\\\")
    for n in range(1, len(typed) + 1):
        v += 1
        msgs.append(note("textDocument/didChange", {"textDocument": {"uri": u, "version": v}, "contentChanges": [{"text": head + typed[:n] + tail}]}))
pos = lambda i, line, ch: req(i, "textDocument/completion", {"textDocument": {"uri": u}, "position": {"line": line, "character": ch}})
msgs += [pos(2, 4, 13), req(3, "shutdown", None), note("exit", None)]
code, by_id, err = session(msgs)
assert code == 0 and 2 in by_id and 3 in by_id, (code, err[-400:])
assert "source" in {c["label"] for c in by_id[2]["result"]}, by_id[2]

# `re.` typed in the middle of a function, above a line that starts with a keyword
for i, nxt in enumerate(["let n = 1", "if true {\n    }", "for x in [1] {\n    }", "return", "var k = 2", "# note\n    let z = 3", "}", "print(1)"]):
    t = f'use regex\n\nfn main()! {{\n    let re = regex.compile("a")?\n    re.\n    {nxt}\n}}\n'
    msgs = [req(1, "initialize", {"processId": None, "rootUri": None, "capabilities": {}}),
            note("textDocument/didOpen", {"textDocument": {"uri": u, "languageId": "rite", "version": 1, "text": t}}),
            pos(2, 4, 7), req(3, "shutdown", None)]
    code, by_id, err = session(msgs)
    labels = {c["label"] for c in by_id[2]["result"]}
    assert code == 0 and {"find_all", "source"} <= labels, (nxt, labels, err[-300:])

# nothing inside the text of a string; the `{...}` in it is code again
t = 'use regex\n\nfn main()! {\n    let re = regex.compile("a")?\n    print("use regex. then {re.source}")\n}\n'
msgs = [req(1, "initialize", {"processId": None, "rootUri": None, "capabilities": {}}),
        note("textDocument/didOpen", {"textDocument": {"uri": u, "languageId": "rite", "version": 1, "text": t}}),
        pos(2, 4, 21), pos(3, 4, 31), req(4, "shutdown", None)]
code, by_id, err = session(msgs)
assert code == 0 and by_id[2]["result"] == [], by_id[2]
assert "source" in {c["label"] for c in by_id[3]["result"]}, by_id[3]
print(f"regex editor test: {len(pats)} patterns through check and run, {v - 1} edits through lsp, completion ok")
PY

#!/usr/bin/env bash
# Smoke-test `rite lsp`, the real binary over pipes: a session with one open (unsaved) file that
# `use`s a file on disk (diagnostics, hover, definition into the disk file, symbols, completion),
# a split write, stdout holding only protocol frames, the exit codes (0 after shutdown, 1 on exit
# without shutdown and on end of input, 64 for bad usage), a broken frame (exit 1), errors in a
# used file that isn't open, a used file that appears later, an entry that is a symlink, and that
# the server's code can't reach the interpreter (it never runs user code).
set -u
cd "$(dirname "$0")/.."
ulimit -c 0
rite=$PWD/zig-out/bin/rite
tmp=.zig-cache/lsp-test; rm -rf "$tmp"; mkdir -p "$tmp"
fail() { echo "lsp test FAILED: $*"; exit 1; }

# no file reachable from src/lsp/server.zig imports the interpreter
python3 -I - src/lsp/server.zig <<'PY' || fail "the server imports the interpreter"
import os, re, sys
seen, todo = set(), [os.path.normpath(sys.argv[1])]
while todo:
    f = todo.pop()
    if f in seen: continue
    seen.add(f)
    for m in re.finditer(r'@import\("([^"]+\.zig)"\)', open(f).read()):
        todo.append(os.path.normpath(os.path.join(os.path.dirname(f), m.group(1))))
bad = sorted(f for f in seen if re.search(r'(^|/)(interp\w*|builtins|stdlib_run)\.zig$', f))
if bad: print("reachable:", bad); sys.exit(1)
PY

"$rite" 2>&1 | grep -q 'rite lsp' || fail "usage doesn't mention lsp"
"$rite" lsp extra </dev/null >/dev/null 2>&1; [[ $? == 64 ]] || fail "rite lsp extra should be bad usage (64)"

printf 'pub fn double(n: Int) -> Int {\n    return n * 2\n}\n' > "$tmp/geo.rite"
python3 -I - "$rite" "$PWD/$tmp" <<'PY' || fail "session"
import json, subprocess, sys, time, urllib.parse
rite, d = sys.argv[1], sys.argv[2]
def uri(p): return "file://" + urllib.parse.quote(p)
main = uri(d + "/main.rite")
def frame(o):
    b = json.dumps(o).encode()
    return b"Content-Length: %d\r\n\r\n" % len(b) + b
def session(msgs, split=False):
    p = subprocess.Popen([rite, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    data = b"".join(frame(m) for m in msgs)
    if split:  # one frame cut in two writes, a pause in between
        p.stdin.write(data[:len(data) // 2]); p.stdin.flush(); time.sleep(0.2)
        data = data[len(data) // 2:]
    out, err = p.communicate(data, timeout=20)
    msgs, i = [], 0
    while i < len(out):  # stdout must be nothing but frames
        j = out.index(b"\r\n\r\n", i)
        head = out[i:j].decode()
        assert head.startswith("Content-Length: "), head
        n = int(head.split(": ")[1]); msgs.append(json.loads(out[j + 4:j + 4 + n])); i = j + 4 + n
    return p.returncode, msgs, err.decode()
def req(i, m, params): return {"jsonrpc": "2.0", "id": i, "method": m, "params": params}
def note(m, params): return {"jsonrpc": "2.0", "method": m, "params": params}
def at(i, m, line, ch): return req(i, m, {"textDocument": {"uri": main}, "position": {"line": line, "character": ch}})
text = 'use "./geo.rite"\n\nfn main() {\n    let total = geo.double(2)\n    print("{total} {nope}")\n}\n'
init = req(1, "initialize", {"processId": None, "rootUri": None, "capabilities": {}})
msgs = [init, note("initialized", {}),
        note("textDocument/didOpen", {"textDocument": {"uri": main, "languageId": "rite", "version": 1, "text": text}}),
        at(2, "textDocument/hover", 3, 9), at(3, "textDocument/definition", 3, 21),
        req(4, "textDocument/documentSymbol", {"textDocument": {"uri": main}}),
        at(5, "textDocument/completion", 4, 12),
        req(6, "shutdown", None), note("exit", None)]
for split in (False, True):
    code, got, err = session(msgs, split)
    assert code == 0, (code, err)
    by_id = {m["id"]: m for m in got if "id" in m}
    assert by_id[1]["result"]["capabilities"]["positionEncoding"] == "utf-16", by_id[1]
    assert by_id[1]["result"]["capabilities"]["completionProvider"] == {"triggerCharacters": ["."]}, by_id[1]
    assert by_id[2]["result"]["contents"]["value"] == "```rite\nlet total: Int\n```", by_id[2]
    loc = by_id[3]["result"]
    assert loc["uri"] == uri(d + "/geo.rite") and loc["range"]["start"] == {"line": 0, "character": 7}, loc
    assert [s["name"] for s in by_id[4]["result"]] == ["main"], by_id[4]
    labels = {c["label"] for c in by_id[5]["result"]}
    assert {"total", "geo", "main", "print", "for"} <= labels, labels
    pubs = [m["params"] for m in got if m.get("method") == "textDocument/publishDiagnostics"]
    assert pubs and pubs[0]["uri"] == main, pubs
    diags = pubs[-1]["diagnostics"]
    assert len(diags) == 1 and diags[0]["source"] == "rite" and diags[0]["code"].startswith("E"), diags
    assert diags[0]["range"]["start"] == {"line": 4, "character": 20}, diags
# a library module and its types while typing: `regex.`, then `re.` on a line that doesn't parse yet
rx = 'use regex\n\nfn main()! {\n    let re = regex.compile("[0-9]+")?\n    re.\n}\n'
code, got, err = session([init, note("textDocument/didOpen", {"textDocument": {"uri": main, "languageId": "rite", "version": 1, "text": rx}}),
                          at(2, "textDocument/completion", 3, 19), at(3, "textDocument/completion", 4, 7),
                          at(4, "textDocument/hover", 3, 22), req(5, "shutdown", None), note("exit", None)])
assert code == 0, (code, err)
by_id = {m["id"]: m for m in got if "id" in m}
mod = {c["label"]: c.get("detail") for c in by_id[2]["result"]}
assert mod.get("compile") == "regex.compile(pattern: Str) -> regex.Pattern!" and "Match" in mod and "total" not in mod, mod
pat = {c["label"]: c.get("detail") for c in by_id[3]["result"]}
assert pat.get("find") == "regex.Pattern.find(text: Str) -> regex.Match?!" and pat.get("source") == "Str", pat
assert by_id[4]["result"]["contents"]["value"] == "```rite\nregex.compile(pattern: Str) -> regex.Pattern!\n```", by_id[4]
diags = [m["params"] for m in got if m.get("method") == "textDocument/publishDiagnostics"][-1]["diagnostics"]
assert [x["code"] for x in diags] == ["E001"], diags
code, _, _ = session([init, note("exit", None)])
assert code == 1, f"exit without shutdown: {code}"
code, _, _ = session([init])
assert code == 1, f"end of input without shutdown: {code}"
code, got, _ = session([req(1, "textDocument/hover", {}), init, req(2, "shutdown", None)])
assert code == 0 and got[0]["error"]["code"] == -32002, got

# a frame without a usable Content-Length: the server stops (exit 1) instead of going deaf
p = subprocess.Popen([rite, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
out, err = p.communicate(frame(init) + b"Content-Length: abc\r\n\r\n{}" + frame(req(2, "shutdown", None)), timeout=20)
assert p.returncode == 1 and b"Content-Length" not in out[out.index(b"}") + 1:], (p.returncode, out, err)
assert b"without a usable Content-Length header" in err, err

import os
def doc_open(u, t): return note("textDocument/didOpen", {"textDocument": {"uri": u, "languageId": "rite", "version": 1, "text": t}})
def ask(i, m, u, line=0, ch=0): return req(i, m, {"textDocument": {"uri": u}, "position": {"line": line, "character": ch}})
def diags_for(got, u): return [m["params"]["diagnostics"] for m in got if m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"] == u]
uses = 'use "./{0}"\n\nfn main() {{\n    print("{{{1}.double(2)}}")\n}}\n'

# errors in a used file that isn't open show under that file's URI (as `rite check` reports them)
with open(d + "/bad.rite", "w") as f: f.write('pub fn double(n: Int) -> Int {\n    return n * "2"\n}\n')
m2 = uri(d + "/m2.rite")
code, got, err = session([init, doc_open(m2, uses.format("bad.rite", "bad")), ask(2, "textDocument/hover", m2), req(3, "shutdown", None)])
assert code == 0, err
assert diags_for(got, m2)[-1] == [], diags_for(got, m2)
bad = diags_for(got, uri(d + "/bad.rite"))
assert bad and [x["code"] for x in bad[-1]] == ["E261"], bad

# a used file that doesn't exist yet: opening it in the editor clears the E301
m3, later = uri(d + "/m3.rite"), uri(d + "/later.rite")
code, got, err = session([init, doc_open(m3, uses.format("later.rite", "later")), ask(2, "textDocument/hover", m3),
                          doc_open(later, "pub fn double(n: Int) -> Int {\n    return n\n}\n"), ask(3, "textDocument/hover", m3),
                          req(4, "shutdown", None)])
pubs = diags_for(got, m3)
assert code == 0 and [x["code"] for x in pubs[0]] == ["E301"] and pubs[-1] == [], pubs

# an entry that is a symlink into another folder: definition gives the real, absolute file
os.makedirs(d + "/lib", exist_ok=True); os.makedirs(d + "/app", exist_ok=True)
with open(d + "/lib/main.rite", "w") as f: f.write(uses.format("geo.rite", "geo"))
with open(d + "/lib/geo.rite", "w") as f: f.write('pub fn double(n: Int) -> Int {\n    return n * 2\n}\n')
if not os.path.lexists(d + "/app/main.rite"): os.symlink("../lib/main.rite", d + "/app/main.rite")
am = uri(d + "/app/main.rite")
code, got, err = session([init, doc_open(am, uses.format("geo.rite", "geo")), ask(2, "textDocument/definition", am, 3, 16), req(3, "shutdown", None)])
loc = [m for m in got if m.get("id") == 2][0]["result"]
assert loc and loc["uri"] == uri(d + "/lib/geo.rite"), loc
PY
rm -rf "$tmp"
echo "lsp test: ok"

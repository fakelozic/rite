#!/usr/bin/env bash
# Smoke-test `rite lsp`, the real binary over pipes: a session with one open (unsaved) file that
# `use`s a file on disk (diagnostics, hover, definition into the disk file, symbols, completion),
# a split write, stdout holding only protocol frames, the exit codes (0 after shutdown, 1 on exit
# without shutdown and on end of input, 64 for bad usage), and that the server's code can't reach
# the interpreter (it never runs user code).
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
code, _, _ = session([init, note("exit", None)])
assert code == 1, f"exit without shutdown: {code}"
code, _, _ = session([init])
assert code == 1, f"end of input without shutdown: {code}"
code, got, _ = session([req(1, "textDocument/hover", {}), init, req(2, "shutdown", None)])
assert code == 0 and got[0]["error"]["code"] == -32002, got
PY
rm -rf "$tmp"
echo "lsp test: ok"

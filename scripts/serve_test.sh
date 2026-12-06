#!/usr/bin/env bash
# Test `rite --docs` as a local server: pages, assets, 404, methods, idle connections, keep-alive,
# a second server on another port, that it opens the browser from $BROWSER (a fake one here), and
# that --exit-on-stdin-close stops it when its parent dies.
set -u
cd "$(dirname "$0")/.."
rite=$PWD/zig-out/bin/rite
tmp=.zig-cache/serve-test; rm -rf "$tmp"; mkdir -p "$tmp"
pids=()
trap 'for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done' EXIT
start() { # start LOG ARGS...: runs `rite --docs ARGS` in the background; sets $url to its address
  local log=$1; shift
  "$rite" --docs "$@" >/dev/null 2>"$log" & pids+=($!)
  for _ in $(seq 50); do grep -q 'docs are at' "$log" 2>/dev/null && break; sleep 0.1; done
  url=$(grep -o 'http://[^ ]*' "$log" | head -1)
}
fail() { echo "serve test FAILED: $*"; exit 1; }

start "$tmp/a.log" E142 --no-open
[[ $url == http://127.0.0.1:*/errors/E142.html ]] || fail "first server: $(cat "$tmp/a.log")"
base=${url%/errors/E142.html}
start "$tmp/b.log" --no-open
[[ -n $url && ${url%/index.html} != "$base" ]] || fail "second server should get its own port: $url"

python3 -I - "$base" <<'PY' || fail "http checks"
import socket, sys, time, urllib.request, urllib.error
base = sys.argv[1]; host, port = base[7:].split(":"); port = int(port)
idle = [socket.create_connection((host, port)) for _ in range(6)]  # like a browser's preconnects
def get(path, method="GET"):
    try:
        r = urllib.request.urlopen(urllib.request.Request(base + path, method=method), timeout=3)
        return r.status, r.headers.get("content-type", ""), r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("content-type", ""), e.read()
want = {"/": (200, "text/html"), "/start": (200, "text/html"), "/errors/": (200, "text/html"),
        "/errors/E142.html?x=1": (200, "text/html"), "/assets/style.css": (200, "text/css"),
        "/assets/app.js": (200, "text/javascript"), "/assets/search-index.js": (200, "text/javascript"),
        "/assets/icon.svg": (200, "image/svg+xml"), "/nope": (404, "text/html")}
for path, (code, ctype) in want.items():
    got = get(path)
    assert got[0] == code and got[1].startswith(ctype), (path, got[:2])
assert get("/", "POST")[0] == 405
import http.client
c = http.client.HTTPConnection(host, port, timeout=3); c.request("GET", "/errors"); r = c.getresponse()
assert r.status == 301 and r.getheader("location") == "/errors/", ("folder redirect", r.status, r.getheader("location"))
s = socket.create_connection((host, port))
s.sendall(b"GET /../../etc/passwd HTTP/1.1\r\nHost: x\r\n\r\n")
assert s.recv(64).startswith(b"HTTP/1.1 404"), "traversal"
s = socket.create_connection((host, port))
s.sendall(b"GET /index.html HTTP/1.1\r\nHost: x\r\n\r\nGET /assets/app.js HTTP/1.1\r\nHost: x\r\n\r\n")
data = b""; end = time.time() + 3
while data.count(b"HTTP/1.1 200") < 2 and time.time() < end: data += s.recv(1 << 16)
assert data.count(b"HTTP/1.1 200") == 2, "keep-alive"
s = socket.create_connection((host, port)); s.settimeout(3); s.sendall(b"junk\r\n\r\n")
assert s.recv(64) == b"", "a bad request should close the connection"
PY

printf '#!/bin/sh\necho "$1" > "%s/opened"\n' "$PWD/$tmp" > "$tmp/fake-browser"; chmod +x "$tmp/fake-browser"
BROWSER="$PWD/$tmp/fake-browser:other" start "$tmp/c.log" start
for _ in $(seq 30); do [[ -s $tmp/opened ]] && break; sleep 0.1; done
[[ $(cat "$tmp/opened" 2>/dev/null) == http://127.0.0.1:*/start.html ]] || fail "\$BROWSER was not opened with the address"
sleep 0.3
zombies=$(ps --ppid "${pids[-1]}" -o stat= | grep -c Z)
[[ $zombies == 0 ]] || fail "the browser launcher was left as a zombie"

# --print-path removes older versions (16 hex digits) and nothing else
cache=$PWD/$tmp/cache; mkdir -p "$cache/rite/docs/0123456789abcdef" "$cache/rite/docs/abcdef_unrelated" "$cache/rite/docs/notes"
XDG_CACHE_HOME=$cache "$rite" --docs --print-path >/dev/null || fail "--print-path"
[[ ! -e $cache/rite/docs/0123456789abcdef ]] || fail "an old docs version was not removed"
[[ -d $cache/rite/docs/abcdef_unrelated && -d $cache/rite/docs/notes ]] || fail "--print-path deleted a folder that isn't a docs version"

# --exit-on-stdin-close (what the VS Code extension uses): the server stops when the process that
# started it dies without cleanup (its end of the stdin pipe closes), even after a crash or kill -9
python3 -I - "$rite" <<'PY' || fail "--exit-on-stdin-close"
import os, signal, subprocess, sys, time
rite = sys.argv[1]
# a stand-in for the extension host: starts the docs server with a stdin pipe, prints its pid, hangs
host = subprocess.Popen([sys.executable, "-I", "-c", """
import subprocess, sys
p = subprocess.Popen([sys.argv[1], "--docs", "--no-open", "--exit-on-stdin-close"],
                     stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
line = p.stderr.readline().decode()
print(p.pid, line.strip(), flush=True)
sys.stdin.read()
""", rite], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
pid, line = host.stdout.readline().split(" ", 1)
pid = int(pid)
assert "docs are at http://127.0.0.1:" in line, line
import urllib.request
url = line.split("docs are at ", 1)[1].strip()
assert urllib.request.urlopen(url, timeout=3).status == 200  # serving
host.kill(); host.wait()
for _ in range(50):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        sys.exit(0)
    time.sleep(0.1)
os.kill(pid, signal.SIGTERM)
sys.exit("the docs server outlived the process that started it")
PY

"$rite" --docs --print-path --no-open >/dev/null 2>&1; [[ $? == 64 ]] || fail "--print-path with --no-open should exit 64"
"$rite" --docs --print-path --exit-on-stdin-close >/dev/null 2>&1; [[ $? == 64 ]] || fail "--print-path with --exit-on-stdin-close should exit 64"
"$rite" --docs nosuch >/dev/null 2>&1; [[ $? == 64 ]] || fail "an unknown page should exit 64"
echo "serve: all passed"

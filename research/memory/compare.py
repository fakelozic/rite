"""CPython's built-in JSON and process paths, on the same data."""
import json
import subprocess
import sys

case, source, *args = sys.argv[1:]
if case == "capture":
    size = int(args[0])
    out = subprocess.run([source, "emit", args[0]], stdin=subprocess.DEVNULL, capture_output=True, check=True)
    assert len(out.stdout) == len(out.stderr) == size // 2
    assert not size or out.stdout[0] == out.stderr[-1] == ord("x")
    print(size)
else:
    with open(source, encoding="utf-8") as f:
        value = json.load(f)
    if case == "api":
        rows = value["items"]
        assert len(rows) == 1 or (rows[0]["id"] == 0 and rows[-1]["id"] == len(rows) - 1)
        print(len(rows))
    else:
        assert value[0]["tags"][1] == "bé" and value[0]["kids"] == []
        print(len(value))
        print(len(json.dumps(value, separators=(",", ":"), ensure_ascii=False)))

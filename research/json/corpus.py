"""Generate byte-stable JSON corpora and their cross-language record checks."""
import hashlib
import json
import sys
from pathlib import Path

CASES = {
    "api": (50_000_000, False),
    "small": (3_000_000, True),
    "log": (15_000_000, True),
    "numbers": (16_000_000, False),
    "escapes": (16_000_000, False),
}


def row(case, i):
    value = (i * 409 + 37) % 160_000_000 - 80_000_000
    ok = i % 7 != 0
    if case == "api":
        name = f"production/Deployment/checkout-{i:07d}-replicaset-55e4/pod-dd3b6"
        values = [value / 8, 125.125, 7.75, 63.5, 268435456.0]
    elif case == "small":
        name, values = f"pr-{i % 1301}", [value / 8]
    elif case == "log":
        name = f'2026-12-06T21:{i % 60:02d}:12Z service="gateway" request={i:010x}\tGET /v1/project'
        values = [value / 8, 204.0 if ok else 503.0]
    elif case == "numbers":
        name = f"metric-{i:05d}"
        values = [((value * (j + 11)) % 320_000_000 - 160_000_000) / 8 for j in range(64)]
    else:
        segment = 'request body: "path\\route"\t\r\n\x00 café 東京 😀 '
        name = f"[{i:05d}] " + segment * (2 + i % 7) + "end"
        values = [value / 8]
    return dict(id=i, name=name, ok=ok, values=values)


def generate(directory):
    directory.mkdir(parents=True, exist_ok=True)
    manifest = {}
    for case, (target, lines) in CASES.items():
        path = directory / f"{case}.json"
        digest = hashlib.sha256()
        count = size = check = 0
        with path.open("wb") as output:
            def write(data):
                nonlocal size
                output.write(data)
                digest.update(data)
                size += len(data)

            if not lines:
                write(b'{"items":[')
            while size < target:
                item = row(case, count)
                text = json.dumps(item, ensure_ascii=case == "escapes", separators=(",", ":"))
                if lines:
                    write((text + "\n").encode())
                else:
                    write((("," if count else "") + text).encode())
                name = item["name"].encode()
                check += (item["id"] + item["ok"] + len(name) * 3 + name[0] + name[-1]
                          + len(item["values"]) * 7 + sum(int(x * 8) for x in item["values"]))
                count += 1
            if not lines:
                write(b"]}\n")
        manifest[case] = dict(bytes=size, sha256=digest.hexdigest(), rows=count, check=check,
                              shape="lines" if lines else "envelope")
        print(f"corpus={case} " + " ".join(f"{k}={v}" for k, v in manifest[case].items()))
    (directory / "manifest.json").write_text(json.dumps(manifest))


if __name__ == "__main__":
    generate(Path(sys.argv[1]))

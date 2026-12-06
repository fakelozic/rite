"""Inputs for scripts/memory_test.sh, written to the folder given as the only argument.

api.json and records.json are byte for byte the corpora of research/memory (the same SHA-256),
so the gate's numbers compare with the research tables. The others are made for one case each.
"""
import hashlib
import json
import random
import sys
from pathlib import Path


def api(path):
    # research/json/corpus.py, case "api": an envelope of rows until 50,000,000 bytes
    with path.open("wb") as out:
        size = out.write(b'{"items":[')
        i = 0
        while size < 50_000_000:
            value = (i * 409 + 37) % 160_000_000 - 80_000_000
            row = dict(id=i, name=f"production/Deployment/checkout-{i:07d}-replicaset-55e4/pod-dd3b6",
                       ok=i % 7 != 0, values=[value / 8, 125.125, 7.75, 63.5, 268435456.0])
            size += out.write((("," if i else "") + json.dumps(row, separators=(",", ":"))).encode())
            i += 1
        out.write(b"]}\n")


def records(path):
    # research/memory/prepare.py: 300,000 records, every one with an escaped tag and a one-key map
    rng = random.Random(5)
    with path.open("w", encoding="ascii") as out:
        out.write("[")
        for i in range(300_000):
            if i:
                out.write(", ")
            row = dict(id=i, name=f"user{i}", score=rng.random() * 100, ok=i % 2 == 0,
                       tags=["a", "bé"], meta={"x": 1.5}, opt=None, kids=[])
            out.write(json.dumps(row))
        out.write("]")


def escapes(path):
    # 50 MB whose every name is escaped (quotes, a backslash, \n, é, a surrogate pair)
    segment = 'say "hi"\\ path\n café \U0001F600 '
    with path.open("wb") as out:
        size = out.write(b'{"items":[')
        i = 0
        while size < 50_000_000:
            row = dict(id=i, name=f"[{i:07d}] " + segment * (1 + i % 5), ok=True, values=[0.5])
            size += out.write((("," if i else "") + json.dumps(row, separators=(",", ":"))).encode())
            i += 1
        out.write(b"]}\n")


def keys(path):
    # one object of 1,000,000 distinct keys, for a Map[Str, Int]
    with path.open("w", encoding="ascii") as out:
        out.write("{" + ",".join(f'"key{i:07d}":{i}' for i in range(1_000_000)) + "}")


def main():
    folder = Path(sys.argv[1])
    folder.mkdir(parents=True, exist_ok=True)
    for name, make, sha in (
        ("api.json", api, "ca1feadcad8311d5e1bf04d68353849112372dc01a0929a45b9a68df8d6a5569"),
        ("records.json", records, "a4d4f91d85882f847d489aeb8bd45732fdc2868c5bb99399709a339392040a7c"),
        ("escapes.json", escapes, None),
        ("keys.json", keys, None),
    ):
        path = folder / name
        if not path.exists():
            make(path)
        if sha:
            with path.open("rb") as f:
                got = hashlib.file_digest(f, "sha256").hexdigest()
            assert got == sha, f"{name}: sha256 {got}, want {sha}"
    (folder / "tiny.json").write_text('{"items":[{"id":1,"name":"small","ok":true,"values":[0.5]}]}')
    (folder / "tiny-records.json").write_text(
        '[{"id":1,"name":"short","score":0.5,"ok":true,"tags":["a","b\\u00e9"],'
        '"meta":{"x":1.5},"opt":null,"kids":[]}]')


main()

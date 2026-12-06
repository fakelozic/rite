"""Check byte-for-byte behavior and failure cleanup against the baseline."""
import json
import os
from pathlib import Path
import subprocess
import sys

scratch = Path(sys.argv[1])
root = Path.cwd()
bin_dir = scratch / "bin"
fixture_dir = scratch / "fixtures"
fixture_dir.mkdir(exist_ok=True)
context_dir = root / "research/memory"

cases = {
    "plain-known-duplicate": br'{"items":[],"items":[]}',
    "escaped-known-duplicate": br'{"items":[],"it\u0065ms":[]}',
    "escaped-unknown-duplicate": br'{"items":[],"extra":{"x":1,"\u0078":2}}',
    "escaped-key-near-error": br'{"items":[],"wrapped\u0020key":[{"bad\u0020key":[1,]}]}',
    "escaped-siblings": br'{"items":[],"wrapped\u0020key":[{"a\u0020b":"x\u0129"},{"c\u0020d":"y\u012a"}]}',
    "escaped-surrogate": br'{"items":[],"extra":"\ud800"}',
    "escaped-skip-depth": b'{"items":[],"extra":' + b"[" * 513 + b"null" + b"]" * 513 + b"}",
    "invalid-file-utf8": b'{"items":["\xff"]}',
    "raw-file-empty": b"",
    "short-list-growth": json.dumps({"items": [dict(id=i, name=f"v{i}", ok=True, values=[1.5] * i)
                                               for i in range(18)]}).encode(),
    "list-release-on-error": json.dumps({"items": [dict(id=i, name="value", ok=True, values=[0])
                                                  for i in range(9)] + [False]}).encode(),
}

for name, data in cases.items():
    path = fixture_dir / f"{name}.json"
    path.write_bytes(data)
    script = (context_dir / "read.rite") if name.startswith("raw-file") else (root / "research/json/current.rite")
    args = ["run", str(script), str(path)] + ([] if name.startswith("raw-file") else ["envelope"])
    baseline = None
    for variant in ("base", "owned", "statx", "scoped", "keys", "lists", "boxes", "header", "all"):
        got = subprocess.run([bin_dir / variant, *args], capture_output=True, text=True,
                             env=dict(os.environ, RITE_LEAKCHECK="1"))
        outcome = got.returncode, got.stdout, got.stderr
        assert got.returncode in (0, 1), (name, variant, outcome)
        if baseline is None:
            baseline = outcome
        assert outcome == baseline, (name, variant, outcome, baseline)
    print(f"fixture\t{name}\t{baseline[0]}\t9 variants agree")

extra = fixture_dir / "maps.json"
extra.write_text(json.dumps([dict(id=i, name="r", score=0.5, ok=True, tags=["a", "bé"],
                                 meta={"repeat": 1.5, f"key{i}": 0.5}, opt=None, kids=[])
                            for i in range(160)]))
outputs = []
for variant in ("base", "keys", "boxes", "header", "all"):
    got = subprocess.run([bin_dir / variant, "run", context_dir / "records.rite", extra],
                         capture_output=True, text=True, env=dict(os.environ, RITE_LEAKCHECK="1"), check=True)
    outputs.append(got.stdout)
assert len(set(outputs)) == 1, outputs
print("fixture\tmulti-entry-map-and-cache-collisions\t0\t5 variants agree")

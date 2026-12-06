"""Create repeatable, isolated release builds and the matching corpora."""
import hashlib
import json
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tarfile

from prototypes import patch

root = Path.cwd()
research = root / "research/memory"
scratch = Path(sys.argv[1])
source = scratch / "source"
source.mkdir(exist_ok=True)
revision = "cb7624a"
clean = source / "clean"
if not clean.exists():
    clean.mkdir()
    archive = source / "clean.tar"
    with archive.open("wb") as f:
        subprocess.run(["git", "archive", revision, "src", "SPEC.md"], stdout=f, check=True)
    with tarfile.open(archive) as f:
        f.extractall(clean, filter="data")
shutil.copyfile(clean / "SPEC.md", source / "SPEC.md")
(source / "docs.bundle").write_text("RITEDOCS 1\nid research\n")
for variant in "base owned statx scoped keys lists boxes header all profile profile-keys".split():
    build = source / variant
    shutil.copytree(clean / "src", build / "src", dirs_exist_ok=True)
    patch(build / "src", variant, research)

corpus = scratch / "corpus"
corpus.mkdir(exist_ok=True)
api = corpus / "api.json"
if not api.exists():
    original = root / ".zig-cache/research/json/corpus/api.json"
    if original.exists():
        shutil.copyfile(original, api)
    else:
        subprocess.run([sys.executable, "research/json/corpus.py", str(corpus)], check=True)

rng = random.Random(5)
record_file = corpus / "records.json"
if not record_file.exists():
    with record_file.open("w", encoding="ascii") as f:
        f.write("[")
        for i in range(300_000):
            if i:
                f.write(", ")
            row = dict(id=i, name=f"user{i}", score=rng.random() * 100, ok=i % 2 == 0,
                       tags=["a", "bé"], meta={"x": 1.5}, opt=None, kids=[])
            f.write(json.dumps(row))
        f.write("]")
for path, expected in (
    (api, "ca1feadcad8311d5e1bf04d68353849112372dc01a0929a45b9a68df8d6a5569"),
    (record_file, "a4d4f91d85882f847d489aeb8bd45732fdc2868c5bb99399709a339392040a7c"),
):
    with path.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    if expected:
        assert digest == expected, (path.name, digest)
    print(f"# input {path.name} bytes={path.stat().st_size} sha256={digest}")
(corpus / "tiny.json").write_text('{"items":[{"id":1,"name":"small","ok":true,"values":[0.5]}]}')
(corpus / "tiny-records.json").write_text(
    '[{"id":1,"name":"short","score":0.5,"ok":true,"tags":["a","b\\u00e9"],'
    '"meta":{"x":1.5},"opt":null,"kids":[]}]')

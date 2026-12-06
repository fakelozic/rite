"""Filesystem tasks using CPython's public APIs."""
import os
from pathlib import Path
import shutil
import sys
import time

op, raw_path, arg, repeats = sys.argv[1:]
path, arg, repeats = Path(raw_path), int(arg), int(repeats)
data = path.read_bytes() if op.startswith("save") else None


def walk(folder):
    count = 0
    with os.scandir(folder) as entries:
        for entry in entries:
            count += 1
            entry.stat(follow_symlinks=False)
            if entry.is_dir(follow_symlinks=False):
                count += walk(entry.path)
    return count


value = elapsed = 0
for i in range(repeats):
    target = Path(f"compare-{i}")
    t = time.monotonic_ns()
    if op == "read":
        result = path.read_bytes()
        value = len(result)
        del result
    elif op == "lines":
        with path.open("rb") as file:
            value = sum(1 for _ in file)
    elif op == "small":
        value = sum((path / f"f{j:07d}").read_bytes()[79] == 10 for j in range(arg))
    elif op == "walk":
        value = walk(path)
    elif op == "copy":
        shutil.copyfile(path, target)
    elif op == "save-plain":
        value = target.write_bytes(data)
    elif op == "save-durable":
        with open("compare-stage", "xb") as file:
            value = file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace("compare-stage", target)
        directory = os.open(".", os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    else:
        raise ValueError(op)
    elapsed += time.monotonic_ns() - t
    if op == "copy" or op.startswith("save"):
        value = target.stat().st_size
        target.unlink()
peak = next(line.split()[1] for line in Path("/proc/self/status").read_text().splitlines()
            if line.startswith("VmHWM:"))
print(f"{elapsed}\t{peak}\t{value}\t0")

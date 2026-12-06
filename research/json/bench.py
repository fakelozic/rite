"""CPython JSON backends. The typed row materializes a declared slotted record."""
import json
import sys
from dataclasses import dataclass
from pathlib import Path


@dataclass(slots=True)
class Row:
    id: int
    name: str
    ok: bool
    values: list[float]


def digest(i, name, ok, values):
    name_bytes = name.encode()
    return (i + ok + len(name_bytes) * 3 + name_bytes[0] + name_bytes[-1] + len(values) * 7
            + sum(int(x * 8) for x in values))


def run(load, typed, data, lines):
    count = check = 0

    def consume(rows):
        nonlocal count, check
        if typed:
            records = [Row(**row) for row in rows]
            count += len(records)
            check += sum(digest(row.id, row.name, row.ok, row.values) for row in records)
        else:
            count += len(rows)
            check += sum(digest(row["id"], row["name"], row["ok"], row["values"]) for row in rows)

    if lines:
        pos = 0
        while pos < len(data):
            end = data.index(b"\n", pos)
            consume((load(data[pos:end]),))
            pos = end + 1
    else:
        consume(load(data)["items"])
    print(count, check)


if __name__ == "__main__":
    backend, mode, shape, filename = sys.argv[1:]
    if backend == "orjson":
        import orjson
        load = orjson.loads
    else:
        load = json.loads
    run(load, mode == "typed", Path(filename).read_bytes(), shape == "lines")

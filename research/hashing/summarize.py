"""Print the tables from successful samples. Run after run.sh."""
from collections import defaultdict
from pathlib import Path
from statistics import median

RESULTS = Path(__file__).with_name("results")
NAMES = {
    "linear": "C linear",
    "robin": "C Robin Hood",
    "dense": "C ordered dense",
    "zig-sparse": "Zig HashMap",
    "zig-ordered": "Zig ArrayHashMap",
    "zig-set": "Zig ArrayHashMap Set",
    "rust": "Rust hashbrown",
    "go": "Go map",
    "lua": "Lua table",
    "python-dict": "Python dict",
    "python-set": "Python set",
}


def fields(line):
    return dict(word.split("=", 1) for word in line.split() if "=" in word)


def table_data(filename):
    groups = defaultdict(list)
    for line in (RESULTS / filename).read_text().splitlines():
        if line.startswith("run="):
            kind = fields(line)["key"]
        elif line.startswith("n="):
            d = fields(line)
            if "peak_rss_kib" in d:
                groups[int(d["n"]), d["case"], kind].append(d)
    return groups


def table_report():
    data = table_data("tables.txt")
    for n in sorted({n for n, _, _ in data}):
        print(f"**Verified. {n:,} entries.**\n")
        print("| Runtime | Insert | Hit | Miss | Iterate | Delete | Iterate after | Peak RSS |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        phases = ["insert", "hit", "miss", "iterate", "delete", "after", "peak_rss_kib"]
        deletes = 8 if n == 10_000_000 else 128
        factors = [n, n, n, n, deletes, n - deletes, 1024]
        for case, label in NAMES.items():
            values = []
            for field, factor in zip(phases, factors):
                pair = []
                for kind in ("int", "str"):
                    samples = data[n, case, kind]
                    pair.append(f"{median(int(x[field]) for x in samples) / factor:,.1f}" if samples else "—")
                values.append(" / ".join(pair))
            print("|", label, "|", " | ".join(values), "|")
        print()


def hash_report():
    data = defaultdict(list)
    for line in (RESULTS / "hashes.txt").read_text().splitlines():
        if line.startswith("hash="):
            d = fields(line)
            data[d["hash"], int(d["seeded"]), int(d["len"])].append(
                int(d["ns"]) / int(d["count"])
            )
    print("| Hasher | 4 B | 8 B | 12 B | 16 B | 24 B | 32 B | 64 B | 256 B | 4 KiB | Fixed 8 / 12 B |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name in dict.fromkeys(name for name, _, _ in list(data)):
        def display(seed, n):
            samples = data.get((name, seed, n))
            return f"{median(samples):.2f}" if samples else "—"
        vals = [display(1, n) for n in (4, 8, 12, 16, 24, 32, 64, 256, 4096)]
        vals.append(display(0, 8) + " / " + display(0, 12))
        print("|", name, "|", " | ".join(vals), "|")


if __name__ == "__main__":
    hash_report()
    print()
    table_report()

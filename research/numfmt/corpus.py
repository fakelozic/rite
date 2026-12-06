"""Build shared binary64, signed int64 and decimal input streams."""
from decimal import Decimal, localcontext
import hashlib
import math
from pathlib import Path
import struct
import sys

MASK = (1 << 64) - 1
COUNT = 262_144


def random_words(seed):
    while True:
        seed = (seed + 0x9E3779B97F4A7C15) & MASK
        word = seed
        word = ((word ^ (word >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        word = ((word ^ (word >> 27)) * 0x94D049BB133111EB) & MASK
        yield word ^ (word >> 31)


def bits(value):
    return int.from_bytes(struct.pack("<d", value), "little")


def float_value(word):
    return struct.unpack("<d", word.to_bytes(8, "little"))[0]


def significant_digits(text):
    mantissa = text.lower().split("e")[0].lstrip("-").replace(".", "")
    return max(1, len(mantissa.strip("0")))


def float_words(case):
    edges = [0, 1 << 63, 1, (1 << 63) | 1, (1 << 52) - 1, 1 << 52,
             (1 << 52) + 1, 0x7FEFFFFFFFFFFFFF, 0xFFEFFFFFFFFFFFFF,
             bits(0.1), bits(0.3), bits(1e-6), bits(1e21), bits(1.0), bits(2.0)]
    yield from edges
    random = random_words(111)
    for i in range(COUNT - len(edges)):
        word = next(random)
        if case == "short":
            mantissa = int(word % 20_000_001) - 10_000_000
            yield bits(mantissa / (10 ** (i % 7)))
        else:
            if (word >> 52) & 2047 == 2047:
                word ^= 1 << 52
            yield word


def int_words(case):
    edges = [0, 1, -1, -(1 << 63), (1 << 63) - 1]
    edges.extend(sign * (10 ** p + delta) for p in range(1, 19)
                 for delta in (-1, 0, 1) for sign in (-1, 1))
    yield from edges
    random = random_words(222)
    for _ in range(COUNT - len(edges)):
        word = next(random)
        if case == "short":
            yield int(word % 2_000_001) - 1_000_000
        else:
            yield word if word < 1 << 63 else word - (1 << 64)


def hard_numbers():
    yield from ("-0", "2.2250738585072011e-308", "2.2250738585072012e-308",
                "0.99999999999999999999999999999999999999999999999999999999",
                "1.00000000000000011102230246251565404236316680908203125",
                "1.00000000000000011102230246251565404236316680908203126",
                "9007199254740993.0", "-1e-400", "1.7976931348623158e308")
    with localcontext() as ctx:
        ctx.prec = 1500
        midpoint = Decimal(2) ** -1075
        delta = Decimal(10) ** -1100
        for x in (midpoint - delta, midpoint, midpoint + delta):
            yield str(x)
            yield str(-x)
    for i, word in enumerate(random_words(333)):
        if i == 32_768:
            break
        # Many more significant digits than fit in a uint64 mantissa.
        yield f"{word}.{word ^ MASK:020d}{i:05d}e{(i % 581) - 310}"


def publish(path, count):
    with path.open("rb") as data:
        digest = hashlib.file_digest(data, "sha256").hexdigest()
    print(f"corpus={path.name} count={count} bytes={path.stat().st_size} sha256={digest}")


def main(directory):
    directory.mkdir(parents=True, exist_ok=True)
    for case in ("short", "wide"):
        float_path = directory / f"float-{case}.bin"
        parse_path = directory / f"parse-{case}.txt"
        int_path = directory / f"int-{case}.bin"
        with float_path.open("wb") as floats, parse_path.open("w", encoding="ascii") as decimals:
            for word in float_words(case):
                text = repr(float_value(word))
                floats.write(struct.pack("<QQ", word, significant_digits(text)))
                decimals.write(f"{word:016x} {text}\n")
        with int_path.open("wb") as ints:
            for value in int_words(case):
                ints.write(struct.pack("<q", value))
        for path in (float_path, parse_path, int_path):
            publish(path, COUNT)

    parse_path = directory / "parse-hard.txt"
    with parse_path.open("w", encoding="ascii") as decimals:
        count = 0
        for text in hard_numbers():
            value = float(text)
            assert math.isfinite(value)
            decimals.write(f"{bits(value):016x} {text}\n")
            count += 1
    publish(parse_path, count)


if __name__ == "__main__":
    main(Path(sys.argv[1]))

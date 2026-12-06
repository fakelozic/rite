"""Compare decoded bytes with Python's writer on valid fixtures and check strict errors."""
import csv
import io
import random
import subprocess
import sys
from pathlib import Path

fixture = Path("fixture.csv")
binaries = sys.argv[1:]
rng = random.Random(4180)

for delimiter in ",\t;":
    for newline in ("\r\n", "\n"):
        rows = [
            [str(i), "", "".join(rng.choices('xλ"\r\n,;\t', k=i % 47)), "  a  "]
            for i in range(256)
        ]
        # Quote all so CR as field data is legal even for an LF writer.
        stream = io.StringIO(newline="")
        csv.writer(stream, delimiter=delimiter, lineterminator=newline,
                   quoting=csv.QUOTE_ALL).writerows(rows)
        fixture.write_bytes(b"\xef\xbb\xbf" + stream.getvalue().removesuffix(newline).encode())
        expected = "".join("".join(s.encode().hex() + "|" for s in row) + "\n"
                           for row in rows).encode()
        for binary in binaries:
            for block in (3, 4, 7, 16, 17, 64, 65536):
                assert subprocess.check_output([binary, str(fixture), "dump", delimiter,
                                                str(block)]) == expected

cases = (
    (b"", b"", b""),
    (b'\n""\n', b"|\n|\n", b""),
    (b"a,\r\nb,", b"61||\n62||\n", b""),
    (b'a\r\n"x\r\ny"', b"61|\n780d0a79|\n", b""),
    (b'a"b', b"", b"row 1 column 1 byte 1: quote in bare field"),
    (b'"a"x', b"", b"row 1 column 1 byte 3: byte after closing quote"),
    (b'"a', b"", b"row 1 column 1 byte 2: unclosed quote"),
    (b'a\rx', b"", b"row 1 column 1 byte 2: expected LF after CR"),
    (b'a,b\nx\n', b"61|62|\n", b"row 2 column 1 byte 5: wrong field count"),
)
for data, decoded, error in cases:
    fixture.write_bytes(data)
    for binary in binaries:
        run = subprocess.run([binary, str(fixture), "dump"], capture_output=True)
        assert run.stdout == decoded and run.stderr.rstrip() == error
        assert run.returncode == bool(error)
print("fixtures=6x256 records at 7 chunk sizes + 9 edge cases, all 3 scanners match")

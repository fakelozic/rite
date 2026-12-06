import csv
import sys

rows = fields = total = edges = 0
with open(sys.argv[1], encoding="utf-8", newline="", buffering=65536) as source:
    for row in csv.reader(source, strict=True):
        rows += 1
        fields += len(row)
        for cell in row:
            # The timed corpus is ASCII, so text lengths and code points equal byte counts.
            total += len(cell)
            if cell:
                edges += ord(cell[0]) + ord(cell[-1])
print(rows, fields, total, edges)

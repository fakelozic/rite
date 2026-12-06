import hashlib
import sys

templates = (
    b'item-a,14,active,warehouse-north,2026-01-01,ordinary shipment',
    b'item-b,15,active,"west, downtown",2026-01-02,"door ""C"""',
    b'item-c,-1,paused,warehouse-east,2026-01-03,"first line\nsecond line"',
    b'item-d,16,,warehouse-south,2026-01-04,',
    b'item-e,17,active,warehouse-central,2026-01-05,' + b'x' * 160,
    b'item-f,18,active,"north, freight",2026-01-06,',
    b'item-g,19,paused,warehouse-east,2026-01-07,scheduled',
    b'item-h,42,active,warehouse-south,2026-01-08,"three ""quoted"" words"',
)
# Vary the mixes within each cycle and repeat the exact corpus on every run.
block = b"".join(templates[(i * 5 + i // 8) % len(templates)] +
                 (b"\r\n" if i % 7 == 0 else b"\n") for i in range(56))
blocks = 100_000_000 // len(block)
last = templates[3]
digest = hashlib.sha256()
with open(sys.argv[1], "wb") as out:
    for _ in range(blocks):
        out.write(block)
        digest.update(block)
    out.write(last)
    digest.update(last)
print(f"corpus_bytes={len(block) * blocks + len(last)} records={56 * blocks + 1} "
      f"sha256={digest.hexdigest()}")

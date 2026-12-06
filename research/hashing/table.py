import sys
from time import perf_counter_ns as now


def str_key(i):
    return f"key/{i:08x}"


def int_key(i):
    return i * 4096 + 1


kind, text, layout = sys.argv[1:]
n = int(text)
deletes = 8 if n == 10_000_000 else 128
key = str_key if kind == "str" else int_key

t = now()
if layout == "dict":
    m = {key(i * 53 % n): i + 1 for i in range(n)}
else:
    m = {key(i * 53 % n) for i in range(n)}
insert = now() - t

t = now()
if layout == "dict":
    hit = sum(m.get(key(i * 31 % n), 0) for i in range(n))
else:
    hit = sum(key(i * 31 % n) in m for i in range(n))
ht = now() - t

t = now()
if layout == "dict":
    miss = sum(m.get(key(n + i * 31 % n), 0) for i in range(n))
else:
    miss = sum(key(n + i * 31 % n) in m for i in range(n))
mt = now() - t

t = now()
walk = sum(m.values()) if layout == "dict" else sum(1 for _ in m)
it = now() - t

t = now()
if layout == "dict":
    for i in range(deletes):
        del m[key((i * n // deletes) * 53 % n)]
else:
    for i in range(deletes):
        m.remove(key((i * n // deletes) * 53 % n))
dt = now() - t

t = now()
after = sum(m.values()) if layout == "dict" else sum(1 for _ in m)
at = now() - t

expected = n * (n + 1) // 2 if layout == "dict" else n
assert (hit, miss, walk, len(m)) == (expected, 0, expected, n - deletes)
dropped = sum(i * n // deletes + 1 for i in range(deletes)) if layout == "dict" else deletes
assert after == expected - dropped
print(f"insert={insert} hit={ht} miss={mt} iterate={it} delete={dt} after={at} sum={after}")

import sys
from time import perf_counter_ns


def factory(a, b, c, d):
    return lambda x: x + a + b + c + d


def run(n, chunk, filtering):
    total = 0
    for start in range(0, n, chunk):
        f = factory(3, 5, 7, 9)
        end = min(start + chunk, n)
        if filtering:
            for x in range(start, end):
                if f(x) & 1 == 0:
                    total += x + 1
        else:
            for x in range(start, end):
                total += f(x)
    return total


n = int(sys.argv[1])
print(f"repr=python n={n}")
for chunk in (n, 1024, 1):
    for filtering in (False, True):
        start = perf_counter_ns()
        count = run(n, chunk, filtering)
        elapsed = perf_counter_ns() - start
        expected = ((n + 1) // 2) ** 2 if filtering else n * (n - 1) // 2 + 24 * n
        assert count == expected
        print(f"mode={'filter' if filtering else 'map'} chunk={chunk} ns={elapsed} sum={count}")

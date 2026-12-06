"""Benchmark driver. Run via bench.sh for affinity and resource limits."""

import collections
import hashlib
import importlib.metadata
import pathlib
import re
import statistics
import subprocess
import sys
import tempfile
import time


def timed(command, work, cwd=None):
    rss_path = work / "rss.txt"
    start = time.perf_counter()
    result = subprocess.run(
        ["/usr/bin/time", "-f", "%M", "-o", rss_path, *command],
        cwd=cwd, capture_output=True, text=True,
    )
    elapsed = time.perf_counter() - start
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return elapsed, int(rss_path.read_text().strip()), result.stdout


def tree(work, rounds=7):
    modes = [
        "off", "coverage", "fresh-full", "schema-full", "schema-selected",
        "schema-selected-all", "patch-selected",
    ]
    samples = {mode: [] for mode in modes}
    expected = {}
    for trial in range(rounds + 1):
        for mode in modes[trial:] + modes[:trial]:
            seconds, rss, output = timed([work / "tree", mode], work)
            counts = dict(field.split("=") for field in output.split())
            family = "mutation" if "mutants" in counts else "baseline"
            signature = {key: value for key, value in counts.items() if key != "test_runs"}
            if signature != expected.setdefault(family, signature):
                raise RuntimeError(f"mismatched {family} outcomes in {mode}: {counts}")
            print(f"tree trial={trial} mode={mode} ms={1000 * seconds:.3f} rss_KiB={rss} {output.strip()}", flush=True)
            if trial:
                samples[mode].append((seconds, rss))
    for mode, times in samples.items():
        seconds = [sample[0] for sample in times]
        print(f"tree summary mode={mode} median_ms={1000 * statistics.median(seconds):.3f} "
              f"min_ms={1000 * min(seconds):.3f} max_ms={1000 * max(seconds):.3f} "
              f"median_rss_KiB={statistics.median(sample[1] for sample in times)}")


def fixture(project, isolation):
    source = project / "src" / "policy.py"
    source.parent.mkdir()
    tests = project / "tests"
    tests.mkdir()
    functions, cases = [], ["import policy", ""]
    for i in range(16):
        limit = 12 + i
        factor = 2 + i % 4
        name = f"price_{i:02}"
        functions.append(
            f"def {name}(count):\n"
            "    if count < 1:\n"
            "        return 0\n"
            f"    if count >= {limit}:\n"
            f"        return count * {factor} - 3\n"
            f"    return count * {factor}\n"
        )
        if i < 15:
            cases.extend([
                f"def test_{name}_small():",
                f"    assert policy.{name}(0) == 0",
                f"    assert policy.{name}(1) == {factor}",
                "",
                f"def test_{name}_large():",
                f"    assert policy.{name}({limit + 2}) == {(limit + 2) * factor - 3}",
                "",
            ])
    source.write_text("\n".join(functions))
    (tests / "test_policy.py").write_text("\n".join(cases))
    (project / "pyproject.toml").write_text(
        '[tool.mutmut]\nsource_paths = ["src/"]\n'
        f'process_isolation = "{isolation}"\n'
        '[tool.pytest.ini_options]\npythonpath = ["src"]\n'
    )
    return len(source.read_text().splitlines())


def mutmut(work):
    tool = pathlib.Path(sys.executable).with_name("mutmut")
    print(f"python={sys.version.split()[0]} mutmut={importlib.metadata.version('mutmut')} "
          f"pytest={importlib.metadata.version('pytest')} max_children=1", flush=True)
    expected = None
    samples = collections.defaultdict(list)
    for trial in range(4):
        modes = ["fork", "spawn"] if trial % 2 == 0 else ["spawn", "fork"]
        for isolation in modes:
            project = pathlib.Path(tempfile.mkdtemp(dir=work, prefix=f"py-{isolation}-"))
            loc = fixture(project, isolation)
            seconds, rss, output = timed([tool, "run", "--max-children", "1"], work, project)
            (project / "mutmut-run.log").write_text(output)
            result = subprocess.check_output([tool, "results", "--all", "true"], cwd=project, text=True)
            entries = dict(re.findall(r"^\s+(policy\.[^:\s]+): ([^\n]+)$", result, re.MULTILINE))
            if not entries or any(value not in {"killed", "survived", "no tests"} for value in entries.values()):
                raise RuntimeError(result)
            if expected is None:
                expected = entries
            if entries != expected:
                raise RuntimeError(f"mutmut outcomes changed in {isolation} trial {trial}")
            counts = ", ".join(f"{key}={value}" for key, value in sorted(collections.Counter(entries.values()).items()))
            digest = hashlib.sha256(repr(sorted(entries.items())).encode()).hexdigest()[:16]
            print(f"mutmut trial={trial} mode={isolation} ms={1000 * seconds:.3f} "
                  f"rss_KiB={rss} loc={loc} mutants={len(entries)} {counts}, hash={digest}", flush=True)
            if trial:
                samples[isolation].append((seconds, rss))
    for mode, times in samples.items():
        seconds = [sample[0] for sample in times]
        print(f"mutmut summary mode={mode} median_ms={1000 * statistics.median(seconds):.3f} "
              f"min_ms={1000 * min(seconds):.3f} max_ms={1000 * max(seconds):.3f} "
              f"median_rss_KiB={statistics.median(sample[1] for sample in times)}")


if __name__ == "__main__":
    mode = sys.argv[1]
    work = pathlib.Path(sys.argv[2])
    if mode == "tree":
        tree(work)
    elif mode == "mutmut":
        mutmut(work)
    else:
        raise SystemExit("expected tree or mutmut")

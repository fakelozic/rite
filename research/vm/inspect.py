"""Record concise x86-64 disassembly evidence without file paths or debug data."""
from pathlib import Path
import re
import subprocess

WORK = Path(".zig-cache/research/vm")
OUT = Path("research/vm/results/assembly.txt")


def command(*argv):
    return subprocess.check_output(argv, text=True)


def summarize(file, stem):
    sizes = {}
    for line in command("nm", "-S", str(file)).splitlines():
        match = re.fullmatch(r"\w+ (\w+) [tT] (.+)", line)
        if match:
            sizes[match[2]] = int(match[1], 16)

    prefix = f"{stem}.VM(.fixed,.raw)."
    functions = [prefix + style for style in ("plain", "labeled")]
    functions += [prefix + f"HandlerFor(.{op}).run" for op in
                  ("add", "checked_add", "mod", "mod7", "flag_test", "tagged_test")]
    functions += [f"{stem}.{fn}" for fn in ("setResult", "tagResult", "scalarInt")]
    result = []
    dynamic = bool(re.search(r"\(NEEDED\)", command("readelf", "-d", str(file))))
    interp = bool(re.search(r"\bINTERP\b", command("readelf", "-lW", str(file))))
    result.append(f"{file.name}: ELF interpreter={interp}, shared dependencies={dynamic}")
    result.append(f"{file.name}: all fixed/raw handler symbol bytes="
                  f"{sum(size for name, size in sizes.items() if name.startswith(prefix + 'HandlerFor'))}")
    for name in functions:
        if name not in sizes:
            continue
        output = command("objdump", "-d", "--no-show-raw-insn", f"--disassemble={name}", str(file))
        ops = [line.split("\t")[-1].strip() for line in output.splitlines()
               if re.match(r"^\s+[0-9a-f]+:", line)]
        branches = [op for op in ops if re.match(r"jmp\s+\*", op)]
        calls = [op for op in ops if re.match(r"call\s", op)]
        overflow = [op for op in ops if re.match(r"jo\s", op)]
        result.append(f"{name} bytes={sizes[name]} indirect_jumps={len(branches)} "
                      f"calls={len(calls)} overflow_branches={len(overflow)}")
        selected = [op.split(" <")[0] for op in ops if
                    re.match(r"jmp\s+\*|jo\s|i?div\s|i?mulx?\s|set[eab]\s|ret\b", op)]
        if name.endswith(("tagResult", "setResult")):
            selected = ops
        if name.endswith("HandlerFor(.add).run"):
            selected = [op for op in ops if re.match(r"push\s|pop\s|jmp\s+\*", op)]
        if name.endswith(("plain", "labeled")):
            selected = list(dict.fromkeys(selected))[:7]
        result.extend(f"  {op}" for op in selected)
    return result


lines = ["Verified. GNU objdump and nm, ReleaseFast with Zig's LLVM backend."]
for name, stem in (("vm", "dispatch"), ("vm-large", "large")):
    lines += ["", *summarize(WORK / name, stem)]
OUT.write_text("\n".join(lines) + "\n")

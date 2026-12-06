"""Instrument only a disposable tree. The existing retain and drop behavior is preserved."""
import csv
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess

WORK = Path(".zig-cache/research/vm").resolve()
SOURCE = WORK / "instrumented"
CASES = WORK / "cases"
OUT = Path("research/vm/results/rc.tsv")
COLUMNS = ("retain_calls", "drop_calls", "inc", "dec", "final_dec",
           "read_pairs", "arg_pairs", "move_pairs", "loop_pairs")


def replace(path, old, new, count=1):
    file = SOURCE / "src" / path
    text = file.read_text()
    if text.count(old) != count:
        raise ValueError(f"{path}: {old!r}: wanted {count} locations, found {text.count(old)}")
    file.write_text(text.replace(old, new))


def prepare():
    shutil.copytree(WORK / "source/src", SOURCE / "src", dirs_exist_ok=True)
    for file in ("SPEC.md", "docs.bundle"):
        shutil.copyfile(WORK / "source" / file, SOURCE / file)
    shutil.copytree(WORK / "source/tests", CASES / "tests", dirs_exist_ok=True)
    (CASES / ".zig-cache/rite-test").mkdir(parents=True, exist_ok=True)
    replace("rc.zig", "pub fn retain(v: Value) Value {", """pub const ProbeSite = enum { read, arg, move, loop };
pub var probe_sites: [4]u64 = @splat(0);
pub var probe_retain_calls: u64 = 0;
pub var probe_drop_calls: u64 = 0;
pub var probe_inc: u64 = 0;
pub var probe_dec: u64 = 0;
pub var probe_final: u64 = 0;

pub fn probeRetain(v: Value, site: ProbeSite) Value {
    if (countOf(v)) |c| {
        if (c.* != immortal) probe_sites[@intFromEnum(site)] += 1;
    }
    return retain(v);
}

pub fn retain(v: Value) Value {
    probe_retain_calls += 1;""")
    replace("rc.zig", "if (rc.* != immortal) rc.* += 1;", """if (rc.* != immortal) {
            probe_inc += 1;
            rc.* += 1;
        }""")
    replace("rc.zig", "fn drop(v: Value) bool {", """fn drop(v: Value) bool {
    probe_drop_calls += 1;""")
    replace("rc.zig", "    rc.* -= 1;\n    return rc.* == 0;", """    probe_dec += 1;
    rc.* -= 1;
    if (rc.* == 0) probe_final += 1;
    return rc.* == 0;""")
    replace("main.zig", "    th.join();", """    th.join();
    defer errw.print("RC_PROBE {d} {d} {d} {d} {d} {d} {d} {d} {d}\\n", .{
        rc.probe_retain_calls, rc.probe_drop_calls, rc.probe_inc, rc.probe_dec, rc.probe_final,
        rc.probe_sites[0], rc.probe_sites[1], rc.probe_sites[2], rc.probe_sites[3],
    }) catch {};""")
    replace("interp.zig", "    slots: []Value = &.{},", """    slots: []Value = &.{},
    probe_first_owned_slot: usize = 0,""")
    replace("interp.zig", "        it.slots = slots;", """        it.slots = slots;
        const saved_owned = it.probe_first_owned_slot;
        it.probe_first_owned_slot = f.decl.params.len + @intFromBool(f.decl.has_self);""")
    replace("interp.zig", "            it.slots = saved;", """            it.slots = saved;
            it.probe_first_owned_slot = saved_owned;""")
    replace("interp_expr.zig", "pub fn eval(it: *Interp,", """pub fn probeRead(it: *Interp, e: *Expr, site: rc.ProbeSite) EvalError!Value {
    if (e.kind == .ident or e.kind == .self_) switch (e.res) {
        .local => |slot| return rc.probeRetain(it.slots[slot], site),
        .global_const => |k| return rc.probeRetain(it.consts[k], site),
        else => {},
    };
    if (e.kind == .field and e.res == .global_const)
        return rc.probeRetain(it.consts[e.res.global_const], site);
    return eval(it, e);
}

pub fn eval(it: *Interp,""")
    replace("interp_expr.zig", "            const o = try eval(it, f.obj);",
            "            const o = try probeRead(it, f.obj, .read);")
    replace("interp_expr.zig", """            const o = try eval(it, ix.obj);
            defer it.release(o);
            const k = try eval(it, ix.index);""", """            const o = if (isPure(ix.index)) try probeRead(it, ix.obj, .read) else try eval(it, ix.obj);
            defer it.release(o);
            const k = try probeRead(it, ix.index, .read);""")
    replace("interp_expr.zig", """            const l = try eval(it, b.lhs);
            const r = eval(it, b.rhs) catch |err| {""", """            const reads = switch (b.op) {
                .eq, .ne, .lt, .le, .gt, .ge => true,
                else => false,
            };
            const l = if (reads and isPure(b.rhs)) try probeRead(it, b.lhs, .read) else try eval(it, b.lhs);
            const r = (if (reads) probeRead(it, b.rhs, .read) else eval(it, b.rhs)) catch |err| {""")
    replace("interp_expr.zig", """            const v = try eval(it, x);
            defer it.release(v);""", """            const v = try probeRead(it, x, .read);
            defer it.release(v);""")
    replace("interp_expr.zig", """fn evalArgs(it: *Interp, extra: usize, args: []*Expr)""",
            """fn evalArgs(it: *Interp, extra: usize, args: []*Expr, mark: bool)""")
    replace("interp_expr.zig", """    for (args, vals[extra..]) |a, *v| v.* = eval(it, a) catch |err| {""",
            """    var later_effect = args.len;
    if (mark) while (later_effect > 0 and isPure(args[later_effect - 1])) {
        later_effect -= 1;
    };
    for (args, vals[extra..], 0..) |a, *v, i| v.* =
        (if (mark and i >= later_effect) probeRead(it, a, .arg) else eval(it, a)) catch |err| {""")
    replace("interp_expr.zig", "try evalArgs(it, 0, args)", "try evalArgs(it, 0, args, false)", 3)
    replace("interp_expr.zig", """        .func => |fid| {
            const vals = try evalArgs(it, 0, args, false);""", """        .func => |fid| {
            const vals = try evalArgs(it, 0, args, true);""")
    replace("interp_expr.zig", "evalArgs(it, @intFromBool(recv != null), args)",
            "evalArgs(it, @intFromBool(recv != null), args, false)")
    replace("builtins.zig", "const Allocator = std.mem.Allocator;",
            """const Allocator = std.mem.Allocator;
const expr = @import("interp_expr.zig");""")
    replace("builtins.zig", "    const v = try it.eval(x);",
            "    const v = try expr.probeRead(it, x, .read);")
    replace("builtins.zig", "    const recv = try it.eval(recv_expr);", """    const pure_args = for (args) |arg| {
        if (!expr.isPure(arg)) break false;
    } else true;
    const recv = if (pure_args) try expr.probeRead(it, recv_expr, .read) else try it.eval(recv_expr);""")
    replace("builtins.zig", "const x = try it.eval(args[0]);",
            "const x = try expr.probeRead(it, args[0], .read);", 3)
    replace("builtins.zig", "const k = try it.eval(args[0]);",
            "const k = try expr.probeRead(it, args[0], .read);", 3)
    # For map_remove the key could be a child of the very graph being changed.
    replace("builtins.zig", """.map_remove => {
            const k = try expr.probeRead(it, args[0], .read);""", """.map_remove => {
            const k = try it.eval(args[0]);""")
    replace("builtins.zig", "const sep = try it.eval(args[0]);",
            "const sep = try expr.probeRead(it, args[0], .read);", 2)
    replace("interp_stmt.zig", "            const snap = try it.eval(fe.iter);",
            """            const snap = if (fe.iter.res == .global_const or pureBlock(fe.body))
                try expr.probeRead(it, fe.iter, .loop)
            else
                try it.eval(fe.iter);""")
    replace("interp_stmt.zig", """            const r = if (v) |e| try it.eval(e) else .unit;""", """            const r = if (v) |e| blk: {
                if (e.kind == .ident and e.res == .local and e.res.local >= it.probe_first_owned_slot)
                    break :blk try expr.probeRead(it, e, .move);
                break :blk try it.eval(e);
            } else .unit;""")
    replace("interp_stmt.zig", "fn exec(it: *Interp,", """fn pureBlock(block: ast.Block) bool {
    for (block.stmts) |s| {
        const pure = switch (s.kind) {
            .let => |l| expr.isPure(l.value),
            .expr => |e| viaPrint(e),
            .if_ => |b| expr.isPure(b.cond) and pureBlock(b.then) and
                (if (b.else_) |alt| pureBlock(alt) else true),
            .block => |b| pureBlock(b),
            .break_, .continue_ => true,
            .return_ => |e| if (e) |value| expr.isPure(value) else true,
            else => false,
        };
        if (!pure) return false;
    }
    return true;
}

fn viaPrint(e: *Expr) bool {
    if (e.kind != .call) return expr.isPure(e);
    const c = e.kind.call;
    if (c.callee.res != .builtin) return false;
    return (c.callee.res.builtin == .print or c.callee.res.builtin == .eprint) and
        c.args.len == 1 and expr.isPure(c.args[0]);
}

fn exec(it: *Interp,""")
    subprocess.run([
        "zig", "build-exe", "-O", "ReleaseFast", "-mcpu=x86_64", "-fstrip",
        "--cache-dir", str(WORK / "local"), "--global-cache-dir", str(WORK / "global"),
        "--dep", "spec", "--dep", "docs_bundle", f"-Mroot={SOURCE}/src/main.zig",
        f"-Mspec={SOURCE}/SPEC.md", f"-Mdocs_bundle={SOURCE}/docs.bundle",
        f"-femit-bin={WORK}/rite-rc",
    ], check=True)


def case_rows():
    for saved in sorted((WORK / "source/tests/cases").glob("*.rite")):
        rel = saved.relative_to(WORK / "source")
        path = CASES / rel
        text = path.read_text()

        def marks(name):
            return re.findall(rf"^# {name}: (.*)$", text, re.MULTILINE)

        want = int((marks("expect-exit") or ["0"])[0])
        if os.geteuid() == 0 and re.search(r"^# needs-nonroot", text, re.MULTILINE):
            yield (path.name, want, "", "requires_nonroot", *([0] * len(COLUMNS)))
            continue
        for command in marks("setup"):
            subprocess.run(["bash", "-uc", command], cwd=CASES, check=True, timeout=20)
        env = os.environ.copy()
        env.update(pair.split("=", 1) for pair in marks("env"))
        env["RITE_LEAKCHECK"] = "1"
        argv = [str(WORK / "rite-rc"), "run", str(rel), *(marks("args") or [""])[0].split()]
        result = subprocess.run(argv, cwd=CASES, env=env, capture_output=True, timeout=30)
        marker = re.search(rb"^RC_PROBE( [0-9]+){9}$", result.stderr, re.MULTILINE)
        counts = tuple(map(int, marker[0].split()[1:])) if marker else (0,) * len(COLUMNS)
        before = result.stderr if not marker else result.stderr[:marker.start()] + result.stderr[marker.end():]
        out = path.with_suffix(".out")
        ok = result.returncode == want and (not out.exists() or
                                             out.read_bytes().rstrip(b"\n") == result.stdout.rstrip(b"\n"))
        ok = ok and all(fragment.encode() in before for fragment in marks("expect-err"))
        status = ("measured" if marker else "checker_reject" if want == 3 else "no_counters") if ok else "mismatch"
        if status in ("mismatch", "no_counters"):
            print(f"{path.name}: {status} ({result.returncode}, expected {want})", flush=True)
            (WORK / f"{path.stem}.stderr").write_bytes(before)
            (WORK / f"{path.stem}.stdout").write_bytes(result.stdout)
        yield (path.name, want, result.returncode, status, *counts)


def main():
    assert len(os.sched_getaffinity(0)) == 1
    assert resource.getrlimit(resource.RLIMIT_AS)[0] == 1_500_000_000
    assert resource.getrlimit(resource.RLIMIT_CORE)[0] == 0
    prepare()
    with OUT.open("w") as file:
        writer = csv.writer(file, delimiter="\t", lineterminator="\n")
        writer.writerow(("case", "expected_exit", "exit", "status", *COLUMNS))
        all_valid = True
        for row in case_rows():
            writer.writerow(row)
            file.flush()
            all_valid = all_valid and row[3] not in ("mismatch", "no_counters")
    if not all_valid:
        raise SystemExit("one or more case outputs or counter reports differed")


if __name__ == "__main__":
    main()

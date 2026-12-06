"""Generate a 64-handler dispatcher with the same hot instruction semantics."""
from pathlib import Path

work = Path(".zig-cache/research/vm")
source = (work / "dispatch.zig").read_text()
extras = [f"extra_{i}" for i in range(42)]
source = source.replace("tagged_call, tagged_test, stop,", "tagged_call, tagged_test, stop,\n    "
                        + ", ".join(extras) + ",")
source = source.replace("        .halt, .stop => unreachable,", """        """ + ", ".join("." + op for op in extras) + """ => {
            const amount: u64 = 1 + @intFromEnum(op) - @intFromEnum(Op.extra_0);
            put(kind, regs, i.a, number(kind, regs, i.b) +% (amount *% number(kind, regs, i.c)), .int);
        },
        .halt, .stop => unreachable,""")
source = source.replace("""                for (0..block_len - 1) |_| code.appendAssumeCapacity(.abc(add, 0, 0, 5));""",
                        """                for (0..block_len - 1) |j| {
                    const op: Op = @enumFromInt(@intFromEnum(Op.extra_0) + j % 42);
                    code.appendAssumeCapacity(.abc(op, 0, 0, 5));
                }""")
source = source.replace("""        switch (format) {
            inline else => |f| switch (kind) {
                inline else => |v| break :blk try run(f, v, style, k, n, fusion, modulus, checked, error_mode),
            },
        }""", """        if (format != .fixed or kind != .raw) return error.UnsupportedFormat;
        break :blk try run(.fixed, .raw, style, k, n, fusion, modulus, checked, error_mode);""")
(work / "large.zig").write_text(source)

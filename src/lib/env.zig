//! `env`: the program's arguments, environment variables, the home folder.

const std = @import("std");
const linux = std.os.linux;
const V = @import("../value.zig");
const I = @import("../interp.zig");
const stdlib = @import("../stdlib.zig");
const cx = @import("ctx.zig");

const Value = V.Value;
const Ctx = cx.Ctx;
const RunError = cx.RunError;


/// Run `env` function `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    const it = c.it;
    switch (c.id) {
        .env_args => return cx.newStrList(c, it.args),
        .env_get => {
            const m = it.environ orelse return .none;
            const v = m.get(c.str(0)) orelse return .none;
            return .{ .str = v };
        },
        .env_home => {
            const h = cx.homeDir(c) orelse return it.panicAt(c.e.span, "env.home(): HOME isn't set and this user has no home folder in /etc/passwd", .{});
            return .{ .str = h };
        },
        else => unreachable,
    }
}

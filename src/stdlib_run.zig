//! Runs the functions of the built-in modules (`stdlib.zig` has their signatures); each module
//! has its own file in `lib/`, `lib/ctx.zig` holds what they share. Files and processes are
//! reached with Linux system calls directly (rite targets Linux only, without libc), so every
//! failure keeps its errno, which becomes the error's kind (`e.kind`). Every message starts with
//! the call and its arguments: `fs.read("notes.txt"): no such file or directory`.

const std = @import("std");
const ast = @import("ast.zig");
const V = @import("value.zig");
const I = @import("interp.zig");
const stdlib = @import("stdlib.zig");
const lib = @import("lib/ctx.zig");

pub const kindOf = lib.kindOf;
pub const toValidUtf8 = lib.toValidUtf8;
pub const firstBadUtf8 = lib.firstBadUtf8;

/// Run library function `id` on already evaluated arguments, called at `e`.
/// The arguments stay the caller's; what it gives back is new (owned). Its scratch memory
/// (`it.tmp`) is emptied when it returns.
pub fn call(it: *I.Interp, e: *ast.Expr, id: stdlib.Id, args: []const V.Value) I.EvalError!V.Value {
    defer if (it.tmp_arena) |ar| {
        _ = ar.reset(.{ .retain_with_limit = 1 << 20 });
    };
    var c: lib.Ctx = .{ .it = it, .e = e, .id = id, .args = args };
    // a path with a NUL byte can't reach the system: a function that can fail says so (the
    // others only work on the text)
    const f = stdlib.fns[@backingInt(id)];
    for (f.params, args[@intFromBool(f.recv != null)..]) |pa, a| {
        if (!pa.path or std.mem.indexOfScalar(u8, a.str, 0) == null) continue;
        if (f.fallible) return c.fail(.invalid, "a path can't contain a NUL byte (\\0)", .{});
    }
    return run(&c) catch |err| switch (err) {
        error.Sys => c.failSys(),
        else => |x| x,
    };
}

fn run(c: *lib.Ctx) lib.RunError!V.Value {
    return switch (stdlib.fns[@backingInt(c.id)].module) {
        .fs => @import("lib/fs.zig").run(c),
        .env => @import("lib/env.zig").run(c),
        .hash => @import("lib/hash.zig").run(c),
        .proc => @import("lib/proc.zig").run(c),
        .time => @import("lib/time.zig").run(c),
        .json => @import("lib/json.zig").run(c),
        .regex => @import("lib/regex.zig").run(c),
    };
}

test {
    _ = @import("lib/fs.zig");
    _ = @import("lib/civil.zig");
    _ = @import("lib/zone.zig");
    _ = @import("lib/json.zig");
    _ = @import("lib/regex_cache.zig");
    _ = @import("lib/readall.zig");
    _ = @import("lib/json_scan.zig");
    _ = @import("lib/json_msg.zig");
}

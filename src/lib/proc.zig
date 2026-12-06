//! `proc`: running programs. Only argv lists, never a shell: `proc.run(["git", "status"])`.
//!
//! - `proc.cmd(argv)` makes a `proc.Cmd`; `.dir(p)`, `.timeout_ms(n)`, `.input(s)` and `.env(k, v)`
//!   each return a new one (the old one is unchanged); `.run()`, `.run_line()` and `.exec()` start
//!   it. `proc.run(argv)` and friends are the short forms with no options.
//! - `run` gives stdout and fails (kind `failed`) when the exit code isn't 0, with the code and
//!   the end of stderr in the message. `run_line` also drops one trailing newline and fails if more
//!   than one line is left. `exec` gives a `proc.Result` whatever the exit code.
//! - All three fail when the program can't start, takes longer than its timeout (kind `timeout`),
//!   prints more than 16 MiB to stdout or stderr (kind `io`; it is stopped), or prints stdout that
//!   isn't UTF-8 (kind `invalid`). stderr that isn't UTF-8 has its bad bytes replaced by U+FFFD.
//! - How the program is started and stopped: `spawn.zig`. PATH and the environment: `proc_start.zig`.

const std = @import("std");
const V = @import("../value.zig");
const box = @import("../rc.zig");
const I = @import("../interp.zig");
const stdlib = @import("../stdlib.zig");
const cx = @import("ctx.zig");
const spawn = @import("spawn.zig");
const start = @import("proc_start.zig");

const Value = V.Value;
const Ctx = cx.Ctx;
const RunError = cx.RunError;
const CmdField = stdlib.CmdField;
const ResultField = stdlib.ResultField;

/// How many lines of stderr a `failed` message shows.
const stderr_lines = 20;

/// Run `proc` function or `proc.Cmd` method `c.id`.
pub fn run(c: *Ctx) RunError!Value {
    switch (c.id) {
        .proc_cmd => return newCmd(c, c.args[0].list.items),
        .cmd_dir => return with(c, .dir, box.retain(c.args[1])),
        .cmd_timeout_ms => {
            const ms = c.args[1].int;
            if (ms < 0) return c.panic("a timeout can't be negative (0 means none)", .{});
            return with(c, .timeout_ms, .{ .int = ms });
        },
        .cmd_input => return with(c, .input, box.retain(c.args[1])),
        .cmd_env => return withEnv(c, c.str(1), c.str(2)),
        .proc_run, .cmd_run => {
            const f = try finish(c, try cmdOf(c));
            defer f.free();
            return c.text(try runOk(c, f));
        },
        .proc_run_line, .cmd_run_line => {
            const f = try finish(c, try cmdOf(c));
            defer f.free();
            return c.text(try oneLine(c, try runOk(c, f)));
        },
        .proc_exec, .cmd_exec => {
            const f = try finish(c, try cmdOf(c));
            defer f.free();
            return result(c, f);
        },
        else => unreachable,
    }
}

fn field(comptime f: CmdField) usize {
    return @backingInt(f);
}

fn newCmd(c: *Ctx, argv: []const Value) RunError!Value {
    const heap = c.it.heap;
    const obj = try box.newObj(heap, c.it.prog.lib.proc_cmd_struct, @typeInfo(CmdField).@"enum".field_names.len);
    const out: Value = .{ .struct_ = obj };
    errdefer box.release(heap, out);
    // a list of its own: the program's list may change later; its items are shared (counted)
    const list = try box.newListCap(heap, argv.len);
    for (argv) |x| list.list.appendAssumeCapacity(box.retain(x));
    obj.fields[field(.argv)] = list;
    obj.fields[field(.dir)] = .none;
    obj.fields[field(.timeout_ms)] = .{ .int = 0 };
    obj.fields[field(.input)] = .none;
    obj.fields[field(.env)] = try box.newList(heap);
    return out;
}

/// A copy of the receiver with field `f` set to `v` (taken over).
fn with(c: *Ctx, comptime f: CmdField, v: Value) RunError!Value {
    const heap = c.it.heap;
    const old = c.args[0].struct_;
    const obj = box.newObj(heap, old.ty, old.fields.len) catch |err| {
        box.release(heap, v);
        return err;
    };
    for (old.fields, obj.fields) |x, *d| d.* = box.retain(x);
    box.release(heap, obj.fields[field(f)]);
    obj.fields[field(f)] = v;
    return .{ .struct_ = obj };
}

fn withEnv(c: *Ctx, name: []const u8, value: []const u8) RunError!Value {
    if (name.len == 0) return c.panic("an environment variable needs a name", .{});
    if (std.mem.indexOfAny(u8, name, "=\x00") != null) return c.panic("an environment variable's name can't contain `=` or a NUL byte (\\0)", .{});
    if (std.mem.indexOfScalar(u8, value, 0) != null) return c.panic("an environment variable's value can't contain a NUL byte (\\0)", .{});
    const heap = c.it.heap;
    const old = c.args[0].struct_.fields[field(.env)].list.items;
    const list = try box.newListCap(heap, old.len + 1);
    errdefer box.release(heap, list);
    for (old) |x| list.list.appendAssumeCapacity(box.retain(x));
    list.list.appendAssumeCapacity(try c.text(try std.fmt.allocPrint(c.it.tmp, "{s}={s}", .{ name, value })));
    return with(c, .env, list);
}

/// The command a run function was called with.
fn cmdOf(c: *Ctx) RunError!start.Cmd {
    if (stdlib.fns[@backingInt(c.id)].recv == null) return .{ .argv = c.args[0].list.items };
    const f = c.args[0].struct_.fields;
    // its fields can be set directly too (`cmd.timeout_ms = -1`): the builders' rules again
    if (f[field(.timeout_ms)].int < 0) return c.panic("a timeout can't be negative (0 means none)", .{});
    if (f[field(.dir)] == .str and std.mem.indexOfScalar(u8, f[field(.dir)].str, 0) != null) return c.fail(.invalid, "a path can't contain a NUL byte (\\0)", .{});
    for (f[field(.env)].list.items) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv.str, '=') orelse 0;
        if (eq == 0) return c.panic("an entry of `env` must be `NAME=value`, got {f}", .{cx.Quoted{ .s = kv.str }});
        if (std.mem.indexOfScalar(u8, kv.str, 0) != null) return c.panic("an environment variable can't contain a NUL byte (\\0)", .{});
    }
    return .{
        .argv = f[field(.argv)].list.items,
        .dir = if (f[field(.dir)] == .str) f[field(.dir)].str else null,
        .timeout_ms = f[field(.timeout_ms)].int,
        .input = if (f[field(.input)] == .str) f[field(.input)].str else null,
        .env = f[field(.env)].list.items,
    };
}

/// What a program that ran to the end gave; every other ending is a failure.
const Finished = struct {
    code: i64,
    signal: i64,
    out: []const u8,
    err: []const u8,
    /// what `spawn.run` read (`out` is this; `err` may be a fixed copy)
    raw: [2][]u8,

    fn free(f: Finished) void {
        for (f.raw) |b| spawn.freeOutput(b);
    }
};

fn finish(c: *Ctx, cmd: start.Cmd) RunError!Finished {
    const spec = try start.prepare(c, cmd);
    const outcome = try spawn.run(c.it.tmp, spec);
    const d = switch (outcome) {
        .no_start => |why| return start.explain(c, cmd, spec, why),
        // never read as exit code 0: a failed command must not pass as a success
        .lost => |en| return c.fail(cx.kindOf(en), "it ran, but its exit status couldn't be read ({s}), so whether it worked is unknown", .{cx.reason(en)}),
        .done => |d| d,
    };
    errdefer {
        spawn.freeOutput(d.out);
        spawn.freeOutput(d.err);
    }
    if (d.too_much) |s| return c.fail(.io, "it printed more than 16 MiB to std{s}, so it was stopped; have it write to a file and read that instead", .{@tagName(s)});
    if (d.timed_out) return c.fail(.timeout, "it didn't finish within {d} ms, so it was stopped (SIGTERM to it and everything it started, SIGKILL 2 s later)", .{cmd.timeout_ms});
    if (cx.firstBadUtf8(d.out)) |at| return c.fail(.invalid, "what it printed to stdout isn't UTF-8 text (bad byte at offset {d})", .{at});
    return .{ .code = d.code, .signal = d.signal, .out = d.out, .err = try cx.toValidUtf8(c.it.tmp, d.err), .raw = .{ d.out, d.err } };
}

/// stdout, if the program ended with code 0.
fn runOk(c: *Ctx, f: Finished) RunError![]const u8 {
    if (f.code == 0 and f.signal == 0) return f.out;
    const a = c.it.tmp;
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    if (f.signal != 0) {
        const name = std.enums.tagName(std.os.linux.SIG, @fromBackingInt(@intCast(f.signal))) orelse "?";
        w.print("was killed by signal {d} (SIG{s})", .{ f.signal, name }) catch {};
    } else w.print("exited with code {d}", .{f.code}) catch {};
    var text = f.err;
    if (text.len > 0 and text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
    if (text.len == 0) {
        w.writeAll(" and printed nothing to stderr") catch {};
    } else {
        // the last lines: that's where the reason usually is
        var start_at: usize = text.len;
        var n: usize = 0;
        while (start_at > 0 and n < stderr_lines) {
            start_at = if (std.mem.lastIndexOfScalar(u8, text[0..start_at], '\n')) |i| i else 0;
            n += 1;
        }
        const skipped = std.mem.count(u8, text[0..start_at], "\n") + @intFromBool(start_at > 0);
        w.writeAll("; its stderr") catch {};
        if (skipped > 0) w.print(" (last {d} lines)", .{n}) catch {};
        w.writeAll(":") catch {};
        var lines = std.mem.splitScalar(u8, text[if (start_at > 0) start_at + 1 else 0..], '\n');
        while (lines.next()) |line| w.print("\n  | {s}", .{line}) catch {};
    }
    return c.fail(.failed, "{s}", .{aw.written()});
}

fn oneLine(c: *Ctx, out: []const u8) RunError![]const u8 {
    const s = if (out.len > 0 and out[out.len - 1] == '\n') out[0 .. out.len - 1] else out;
    if (std.mem.indexOfScalar(u8, s, '\n') == null) return s;
    const n = std.mem.count(u8, s, "\n") + 1;
    return c.fail(.invalid, "it printed {d} lines, and `run_line` takes one; use `run` and `.lines()` for more", .{n});
}

fn result(c: *Ctx, f: Finished) RunError!Value {
    const heap = c.it.heap;
    const obj = try box.newObj(heap, c.it.prog.lib.proc_result_struct, @typeInfo(ResultField).@"enum".field_names.len);
    const out: Value = .{ .struct_ = obj };
    errdefer box.release(heap, out);
    obj.fields[@backingInt(ResultField.code)] = .{ .int = f.code };
    obj.fields[@backingInt(ResultField.signal)] = .{ .int = f.signal };
    obj.fields[@backingInt(ResultField.out)] = try c.text(f.out);
    obj.fields[@backingInt(ResultField.err)] = try c.text(f.err);
    return out;
}

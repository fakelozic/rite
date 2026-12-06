//! rite: a strictly checked scripting language for operating Linux.
//!
//!   rite run [--json] file.rite [ARGS...]   check, then run (also: `rite file.rite`, for
//!                                           `#!/usr/bin/env rite`); ARGS go to `env.args()`
//!   rite check [--json] file.rite   check only
//!   rite spec                     print the language spec
//!   rite --docs [PAGE]            serve the docs on 127.0.0.1 and open a browser (also `rite docs`)
//!   rite lsp                      a language server for editors, on stdin/stdout (`src/lsp/`)
//!
//! Exit codes: 0 ok, 1 an error reached `main`, 2 a bug stopped the program (panic),
//! 3 the program has check or syntax errors and did not run, 64 bad usage; `exit(code)` in the
//! program gives its own.

const std = @import("std");
const loader = @import("loader.zig");
const check = @import("check.zig");
const diag = @import("diag.zig");
const interp = @import("interp.zig");
const rc = @import("rc.zig");
const V = @import("value.zig");
const docs = @import("docs.zig");
const lsp = @import("lsp/server.zig");

const spec_text = @embedFile("spec");

const usage =
    \\usage: rite run [--json] FILE.rite [ARGS...]   check, then run (ARGS go to `env.args()`)
    \\       rite check [--json] FILE.rite   check only
    \\       rite spec                     print the language spec
    \\       rite --docs [PAGE]            open the docs in your browser (`--no-open`, `--print-path`)
    \\       rite lsp                      run the language server (for editors; stdin/stdout)
    \\
;

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        // what was printed before is already flushed (`run`'s defer)
        if (e == error.OutOfMemory) {
            std.debug.print("rite: out of memory: the program needs more memory than the system gives it (the machine's RAM, or a limit such as `ulimit -v`)\n", .{});
        } else {
            std.debug.print("rite: internal error: {s} (a bug in rite)\n", .{@errorName(e)});
        }
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [64 * 1024]u8 = undefined;
    var out_fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;
    var err_buf: [16 * 1024]u8 = undefined;
    var err_fw: std.Io.File.Writer = .init(.stderr(), io, &err_buf);
    const errw = &err_fw.interface;
    defer {
        out.flush() catch {};
        errw.flush() catch {};
    }

    if (args.len < 2) {
        try errw.writeAll(usage);
        return 64;
    }
    var cmd: []const u8 = args[1];
    var rest = args[2..];
    if (std.mem.eql(u8, cmd, "--docs") or std.mem.eql(u8, cmd, "docs")) {
        return docs.cmd(arena, io, init.environ_map, rest, out, errw);
    }
    if (std.mem.endsWith(u8, cmd, ".rite") or std.mem.indexOfScalar(u8, cmd, '/') != null) {
        // `rite file.rite` means `rite run file.rite`. A shebang script may have no extension
        // (`./deploy` runs `rite ./deploy`), so any path with a `/` is a file too.
        cmd = "run";
        rest = args[1..];
    }
    if (std.mem.eql(u8, cmd, "lsp")) {
        if (rest.len > 0) {
            try errw.print("rite: unexpected argument `{s}` (`rite lsp` takes none; it talks LSP on stdin/stdout)\n{s}", .{ rest[0], usage });
            return 64;
        }
        errw.flush() catch {};
        return lsp.cmd(std.heap.smp_allocator, io, errw);
    }
    if (std.mem.eql(u8, cmd, "spec")) {
        try out.writeAll(spec_text);
        return 0;
    }
    if (!std.mem.eql(u8, cmd, "run") and !std.mem.eql(u8, cmd, "check")) {
        try errw.print("rite: unknown command `{s}`\n{s}", .{ cmd, usage });
        return 64;
    }
    // options come before FILE; everything after it belongs to the program (`env.args()`)
    var json = false;
    var path: ?[]const u8 = null;
    var script_args: []const []const u8 = &.{};
    for (rest, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else {
            path = a;
            script_args = rest[i + 1 ..];
            break;
        }
    }
    if (std.mem.eql(u8, cmd, "check") and script_args.len > 0) {
        try errw.print("rite: unexpected argument `{s}` (`rite check` takes one FILE; arguments for the program go after `rite run FILE`)\n{s}", .{ script_args[0], usage });
        return 64;
    }
    const file = path orelse {
        try errw.writeAll(usage);
        return 64;
    };
    // the file and every file it `use`s, each parsed; then all of them checked together
    var disk: loader.Disk = .{ .io = io };
    var diags: diag.List = .{ .gpa = arena };
    const graph = loader.load(arena, disk.provider(), file, &diags, .{}) catch |e| switch (e) {
        error.EntryUnreadable => {
            // say why, as before modules existed (without reading a fifo: that would wait)
            if (std.Io.Dir.cwd().statFile(io, file, .{})) |st| {
                if (st.kind != .file) {
                    try errw.print("rite: can't run {s}: it isn't a regular file (it is a {s})\n", .{ file, @tagName(st.kind) });
                    return 64;
                }
            } else |_| {}
            _ = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 << 20)) catch |re| {
                try errw.print("rite: can't read {s}: {s}\n", .{ file, @errorName(re) });
                return 64;
            };
            try errw.print("rite: can't read {s}\n", .{file});
            return 64;
        },
        else => |x| return x,
    };
    const checked = try check.checkGraph(arena, &graph, &diags);
    if (checked == null or diags.items.items.len > 0) {
        for (diags.items.items) |d| {
            const f = graph.files[d.file];
            if (json) try diag.renderJson(errw, f.path, f.src, d) else try diag.render(errw, f.path, f.src, d);
        }
        if (!json) try errw.print("{d} problem(s); the program did not run\n", .{diags.items.items.len});
        return 3;
    }
    if (std.mem.eql(u8, cmd, "check")) return 0;

    const prog = checked.?;
    var tmp_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    var it: interp.Interp = .{
        .a = arena,
        .heap = std.heap.smp_allocator,
        .tmp = tmp_arena.allocator(),
        .tmp_arena = &tmp_arena,
        .prog = &prog,
        .out = out,
        .err_out = errw,
        .args = script_args,
        .environ = init.environ_map,
    };
    // A big stack (reserved, only touched pages cost memory) so the interpreter's own call-depth
    // limit always fires before the real stack runs out.
    var result: interp.Error!void = {};
    // Under a memory limit (`ulimit -v`) a smaller one is used; the depth limit still fits in it.
    const th = for ([_]usize{ 1 << 30, 256 << 20, 64 << 20 }) |size| {
        break std.Thread.spawn(.{ .stack_size = size }, runInterp, .{ &it, &result, size }) catch continue;
    } else return error.OutOfMemory;
    th.join();
    // RITE_LEAKCHECK=1 (for tests): after a normal end, an error that reached `main` or a panic,
    // every value must have been freed once the constants are (a panic unwinds every call)
    // the failure's text outlives the values (the leak check below frees them all)
    const fail_msg = try arena.dupe(u8, it.fail_msg);
    if (init.environ_map.get("RITE_LEAKCHECK") != null) {
        const ended = if (result) |_| true else |e| e == error.Fail or e == error.Panic;
        if (ended) {
            it.releaseAll();
            if (rc.live != 0) {
                out.flush() catch {};
                try errw.print("rite: leak check: {d} values were never freed\n", .{rc.live});
                return 70;
            }
        }
    }
    result catch |e| {
        out.flush() catch {};
        switch (e) {
            error.Fail => {
                try report(errw, json, graph.files, "error", fail_msg, it.fail_file, it.fail_span, it.fail_fn, &.{}, @tagName(it.fail_kind));
                return 1;
            },
            error.Panic => {
                try report(errw, json, graph.files, "panic", it.panic_msg, it.panic_file, it.panic_span, "", it.panic_trace, null);
                return 2;
            },
            // `exit(code)`: what was printed is flushed above
            error.Exit => return it.exit_code,
            // The output can't be written. A reader that stopped (`rite run x.rite | head`) is
            // normal: end quietly with 141, as a shell reports a program SIGPIPE stopped.
            error.WriteFailed => {
                const why = if (out_fw.err) |x| x else if (err_fw.err) |x| x else return e;
                if (why == error.BrokenPipe) return 141;
                const text = switch (why) {
                    error.NoSpaceLeft => "no space left on the device",
                    error.DiskQuota => "the disk quota is used up",
                    error.InputOutput => "an input/output error",
                    error.AccessDenied, error.PermissionDenied => "permission denied",
                    else => @errorName(why),
                };
                std.debug.print("rite: can't write the program's output: {s}\n", .{text});
                return 1;
            },
            else => return e,
        }
    };
    return 0;
}

/// Most lines a panic's trace shows (half from each end).
const max_trace = 20;

fn sameCall(a: interp.Frame, b: interp.Frame) bool {
    return a.call.start == b.call.start and a.file == b.file and std.mem.eql(u8, a.name, b.name);
}

/// How many lines the trace has once runs of the same call are folded.
fn foldedLen(trace: []const interp.Frame) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < trace.len) : (n += 1) {
        i += 1;
        while (i < trace.len and sameCall(trace[i], trace[i - 1])) i += 1;
    }
    return n;
}

fn runInterp(it: *interp.Interp, result: *interp.Error!void, stack_size: usize) void {
    // deep walks (calls, comparing or printing a deeply nested value) stop with a panic this
    // far above the end of the stack; what runs between two checks fits in the margin
    rc.stack_floor = @frameAddress() - stack_size + @max(stack_size / 8, 4 << 20);
    result.* = it.run();
}

/// `error[kind]: msg` (exit 1) or `file:line:col: panic: msg` with the calls that led there (exit 2).
/// Runs of the same call (deep recursion) are folded into one line with a count.
/// Each place is in its own file: `at` for the error itself, `Frame.file` for each call site.
/// `error_kind` is the error's `e.kind`.
fn report(w: *std.Io.Writer, json: bool, files: []const loader.File, kind: []const u8, msg: []const u8, at: u32, span: diag.Span, in_fn: []const u8, trace: []const interp.Frame, error_kind: ?[]const u8) !void {
    const file = files[at].path;
    const p = diag.position(files[at].src, span.start);
    if (json) {
        try w.print("{{\"kind\":\"{s}\",\"file\":", .{kind});
        try std.json.Stringify.value(file, .{}, w);
        try w.print(",\"line\":{d},\"col\":{d},\"message\":", .{ p.line, p.col });
        try std.json.Stringify.value(msg, .{}, w);
        if (error_kind) |ek| try w.print(",\"error_kind\":\"{s}\"", .{ek});
        if (in_fn.len > 0) {
            try w.writeAll(",\"function\":");
            try std.json.Stringify.value(in_fn, .{}, w);
        }
        try w.writeAll(",\"trace\":[");
    } else if (std.mem.eql(u8, kind, "error")) {
        try w.print("error[{s}]: {s}\n  at {s}:{d}:{d}", .{ error_kind orelse "other", msg, file, p.line, p.col });
        if (in_fn.len > 0) try w.print(" in `{s}`", .{in_fn});
        try w.writeByte('\n');
        return;
    } else {
        try w.print("{s}:{d}:{d}: panic: {s}\n", .{ file, p.line, p.col, msg });
    }
    // innermost call first; main's own frame has no call site. A long trace keeps its innermost
    // and outermost calls and says how many are left out between them.
    const total = foldedLen(trace);
    const keep_inner: usize = if (total > max_trace) max_trace / 2 else total;
    const keep_outer: usize = if (total > max_trace) max_trace / 2 else 0;
    var i = trace.len;
    var n: usize = 0;
    var first = true;
    while (i > 0) : (n += 1) {
        i -= 1;
        const fr = trace[i];
        var times: usize = 1;
        while (i > 0 and sameCall(trace[i - 1], fr)) {
            i -= 1;
            times += 1;
        }
        if (n >= keep_inner and n < total - keep_outer) {
            if (n == keep_inner) {
                const left = total - keep_inner - keep_outer;
                if (json) {
                    if (!first) try w.writeByte(',');
                    try w.print("{{\"skipped\":{d}}}", .{left});
                } else try w.print("  ... {d} more calls ...\n", .{left});
                first = false;
            }
            continue;
        }
        const site = files[fr.file];
        const fp = diag.position(site.src, fr.call.start);
        const has_site = i > 0 or times > 1;
        if (json) {
            if (!first) try w.writeByte(',');
            try w.writeAll("{\"function\":");
            try std.json.Stringify.value(fr.name, .{}, w);
            if (has_site) {
                try w.writeAll(",\"file\":");
                try std.json.Stringify.value(site.path, .{}, w);
                try w.print(",\"line\":{d},\"col\":{d}", .{ fp.line, fp.col });
            }
            try w.print(",\"times\":{d}}}", .{times});
        } else if (!has_site) {
            try w.print("  in `{s}`\n", .{fr.name});
        } else {
            try w.print("  in `{s}`, called at {s}:{d}:{d}", .{ fr.name, site.path, fp.line, fp.col });
            if (times > 1) try w.print(" ({d} times in a row)", .{times});
            try w.writeByte('\n');
        }
        first = false;
    }
    if (json) try w.writeAll("]}\n");
}

test {
    _ = @import("lexer.zig");
    _ = @import("diag.zig");
    _ = @import("loader.zig");
    _ = @import("parser.zig");
    _ = @import("parser_test.zig");
    _ = @import("types.zig");
    _ = @import("check_test.zig");
    _ = @import("interp_test.zig");
    _ = @import("value.zig");
    _ = @import("rc_test.zig");
    _ = @import("docs.zig");
    _ = @import("stdlib_run.zig");
    _ = @import("lib/spawn_test.zig");
    _ = @import("lib/out_buf.zig");
    _ = @import("regex/regex.zig");
    _ = @import("lsp/index_test.zig");
    _ = @import("lsp/complete_test.zig");
    _ = @import("lsp/members_test.zig");
    _ = @import("lsp/position.zig");
    _ = @import("lsp/uri.zig");
    _ = @import("lsp/protocol.zig");
    _ = @import("lsp/utf8.zig");
    _ = @import("lsp/features.zig");
    _ = @import("lsp/server_test.zig");
    _ = @import("lsp/server_files_test.zig");
    _ = @import("lsp/workspace_test.zig");
}

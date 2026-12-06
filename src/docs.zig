//! `rite --docs [PAGE]` (also `rite docs`): the docs site is built into the binary. It is served on
//! 127.0.0.1 (port 7483 if free: "rite" on a phone keypad) straight from memory, and the browser is
//! opened at an http:// address. A local server, not a file:// path, because a sandboxed browser
//! (Flatpak, Snap) can only open the one file it is handed, without the pages, CSS and scripts next
//! to it, and because `xdg-open file.html` picks the HTML-file app, which is not always the browser.
//! `--print-path` instead writes the files once per docs version to `$XDG_CACHE_HOME/rite/docs/<id>/`
//! (default `~/.cache/...`) and prints the page's path, for tools and agents.

const std = @import("std");

/// The docs: their length (4 bytes, little-endian), then raw deflate (tools/deflate.zig).
const packed_bundle = @embedFile("docs_bundle");

pub const usage =
    \\usage: rite --docs [PAGE] [--no-open] [--exit-on-stdin-close] | rite --docs [PAGE] --print-path
    \\  PAGE: a page such as `start`, `reference`, `errors/E142` or just `E142` (default: the home page)
    \\  --no-open: serve the docs and print the address, but don't open a browser
    \\  --exit-on-stdin-close: stop the server when its stdin closes (an editor that starts it with a
    \\    pipe; when the editor dies, even without cleanup, the pipe closes and the server goes with it)
    \\  --print-path: write the docs to the cache folder and print the page's file path; nothing is served
    \\
;

/// "rite" on a phone keypad. Using the same port each time keeps the page's origin the same, so a
/// theme picked on one run is still there on the next.
const preferred_port = 7483;

const File = struct { path: []const u8, data: []const u8 };

/// The bundle, inflated into one buffer from `a`.
fn inflate(a: std.mem.Allocator) ![]const u8 {
    if (packed_bundle.len < 4) return error.BadBundle;
    const out = try a.alloc(u8, std.mem.readInt(u32, packed_bundle[0..4], .little));
    var in: std.Io.Reader = .fixed(packed_bundle[4..]);
    var w: std.Io.Writer = .fixed(out);
    var d: std.compress.flate.Decompress = .init(&in, .raw, &.{});
    const n = d.reader.streamRemaining(&w) catch return error.BadBundle;
    if (n != out.len) return error.BadBundle;
    return out;
}

const Bundle = struct { id: []const u8, files: []File };

/// The bundle's id (a hash of its content) and its files.
fn parse(a: std.mem.Allocator) !Bundle {
    return split(a, try inflate(a));
}

/// `bundle`'s id and files (slices of it): a head, then for each file its path and size on a
/// line each, then its bytes. Anything else is `BadBundle`, never a panic.
fn split(a: std.mem.Allocator, bundle: []const u8) !Bundle {
    const head = "RITEDOCS 1\nid ";
    if (!std.mem.startsWith(u8, bundle, head)) return error.BadBundle;
    var i = head.len;
    const id_end = std.mem.indexOfScalarPos(u8, bundle, i, '\n') orelse return error.BadBundle;
    const id = bundle[i..id_end];
    i = id_end + 1;
    var files: std.ArrayList(File) = .empty;
    while (i < bundle.len) {
        const p_end = std.mem.indexOfScalarPos(u8, bundle, i, '\n') orelse return error.BadBundle;
        const n_end = std.mem.indexOfScalarPos(u8, bundle, p_end + 1, '\n') orelse return error.BadBundle;
        const n = std.fmt.parseInt(usize, bundle[p_end + 1 .. n_end], 10) catch return error.BadBundle;
        // `n_end < bundle.len`; `n_end + 1 + n` can overflow when `n` is near 2^64
        if (n > bundle.len - (n_end + 1)) return error.BadBundle;
        try files.append(a, .{ .path = bundle[i..p_end], .data = bundle[n_end + 1 .. n_end + 1 + n] });
        i = n_end + 1 + n;
    }
    return .{ .id = id, .files = files.items };
}

/// "E142" -> "errors/E142", "errors/E142.html" -> "errors/E142", "" -> "index"
fn pagePath(a: std.mem.Allocator, page: []const u8) ![]const u8 {
    var p = std.mem.trim(u8, page, "/ ");
    if (std.mem.endsWith(u8, p, ".html")) p = p[0 .. p.len - 5];
    if (p.len == 0) return "index";
    if (p.len == 4 and (p[0] == 'E' or p[0] == 'e') and std.ascii.isDigit(p[1]) and std.ascii.isDigit(p[2]) and std.ascii.isDigit(p[3])) {
        return a.print("errors/E{s}", .{p[1..]});
    }
    return p;
}

pub fn cmd(a: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, args: []const []const u8, out: *std.Io.Writer, errw: *std.Io.Writer) !u8 {
    var page: []const u8 = "";
    var print_only = false;
    var no_open = false;
    var stdin_lifeline = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--print-path")) {
            print_only = true;
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            no_open = true;
        } else if (std.mem.eql(u8, arg, "--exit-on-stdin-close")) {
            stdin_lifeline = true;
        } else if (std.mem.startsWith(u8, arg, "-") or page.len > 0) {
            try errw.print("rite: unexpected argument `{s}`\n{s}", .{ arg, usage });
            return 64;
        } else page = arg;
    }
    if (print_only and (no_open or stdin_lifeline)) {
        try errw.print("rite: --print-path serves nothing, so it takes neither --no-open nor --exit-on-stdin-close\n{s}", .{usage});
        return 64;
    }
    const b = try parse(a);
    const want = try a.print("{s}.html", .{try pagePath(a, page)});
    if (find(b.files, want) == null) {
        try errw.print("rite: there is no docs page `{s}`. Pages:", .{page});
        for (b.files) |f| if (std.mem.endsWith(u8, f.path, ".html") and !std.mem.startsWith(u8, f.path, "errors/E")) {
            try errw.print(" {s}", .{f.path[0 .. f.path.len - 5]});
        };
        try errw.writeAll(", and errors/E### for each error code\n");
        return 64;
    }
    if (!print_only) {
        if (stdin_lifeline) watchStdin() catch |e| {
            try errw.print("rite: couldn't watch stdin: {s}\n", .{@errorName(e)});
            return 1;
        };
        return serve(a, io, env, b.files, want, no_open, errw);
    }

    const cache = if (env.get("XDG_CACHE_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
    const base = cache orelse blk: {
        const home = env.get("HOME") orelse {
            try errw.writeAll("rite: neither XDG_CACHE_HOME nor HOME is set, so there is nowhere to put the docs\n");
            return 1;
        };
        break :blk try a.print("{s}/.cache", .{home});
    };
    const dir = try a.print("{s}/rite/docs/{s}", .{ base, b.id });
    unpack(a, io, b.files, dir) catch |e| {
        try errw.print("rite: couldn't write the docs to {s}: {s}\n", .{ dir, @errorName(e) });
        return 1;
    };
    try out.print("{s}/{s}\n", .{ dir, want });
    return 0;
}

/// A thread that reads (and drops) stdin until it closes, then ends the process. A pipe closes
/// when every process holding its other end is gone, however it went (crash, kill -9), and a
/// read on a pipe whose writer is already gone returns at once: no race with a parent that dies
/// before this starts.
fn watchStdin() !void {
    const t = try std.Thread.spawn(.{ .stack_size = 64 << 10 }, readUntilClosed, .{});
    t.detach();
}

fn readUntilClosed() void {
    const linux = std.os.linux;
    var buf: [512]u8 = undefined;
    while (true) {
        const rc = linux.read(0, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) break,
            .INTR => {},
            else => break,
        }
    }
    std.process.exit(0);
}

fn find(files: []const File, path: []const u8) ?File {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

/// Serves the docs on 127.0.0.1 until Ctrl+C. One thread per connection, so a connection a browser
/// opens ahead of time and leaves idle never holds up the others.
fn serve(a: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, files: []const File, want: []const u8, no_open: bool, errw: *std.Io.Writer) !u8 {
    var server = listen(preferred_port) catch listen(0) catch |e| {
        try errw.print("rite: couldn't start the docs server on 127.0.0.1: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer server.deinit(io);
    const url = try a.print("http://127.0.0.1:{d}/{s}", .{ server.socket.address.getPort(), want });
    try errw.print("rite: the docs are at {s}\nrite: press Ctrl+C to stop the docs server\n", .{url});
    if (!no_open) openBrowser(io, env, url, errw) catch {};
    try errw.flush();
    while (true) {
        const stream = server.accept(io) catch |e| switch (e) {
            error.ConnectionAborted => continue,
            else => {
                try errw.print("rite: the docs server stopped: {s}\n", .{@errorName(e)});
                return 1;
            },
        };
        // a cap on open connections, so a flood of them can't pile up threads without end
        if (open_conns.fetchAdd(1, .monotonic) >= max_conns) {
            _ = open_conns.fetchSub(1, .monotonic);
            stream.close(io);
            continue;
        }
        const t = std.Thread.spawn(.{ .stack_size = 512 << 10 }, handle, .{ io, files, stream }) catch {
            _ = open_conns.fetchSub(1, .monotonic);
            stream.close(io);
            continue;
        };
        t.detach();
    }
}

/// A TCP listener on 127.0.0.1. Built by hand for one socket option: SO_REUSEADDR lets the server
/// take its usual port again while old connections from the last run are in TIME_WAIT, which is
/// what keeps the address (and the theme saved for it) the same. `std.Io.net` also sets
/// SO_REUSEPORT with it, which would let a second `rite --docs` share the port; this doesn't.
fn listen(port: u16) !std.Io.net.Server {
    const linux = std.os.linux;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    const one: c_int = 1;
    if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int))) != .SUCCESS) return error.SocketFailed;
    var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.AddressInUse;
    if (linux.errno(linux.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(fd, @ptrCast(&sa), &len)) != .SUCCESS) return error.ListenFailed;
    return .{
        .socket = .{ .handle = fd, .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = std.mem.bigToNative(u16, sa.port) } } },
        .options = {},
    };
}

/// `$BROWSER` if set (the first entry of a `:` list), otherwise `xdg-open`, which opens an http://
/// address with the default web browser. Not waited for: it may stay until the browser closes. Its
/// own process group, so Ctrl+C for the server doesn't reach the browser.
fn openBrowser(io: std.Io, env: *std.process.Environ.Map, url: []const u8, errw: *std.Io.Writer) !void {
    const from_env = if (env.get("BROWSER")) |v| std.mem.sliceTo(v, ':') else "";
    const argv = [_][]const u8{ if (from_env.len > 0) from_env else "xdg-open", url };
    const child = std.process.spawn(io, .{ .argv = &argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = 0 }) catch |e| {
        try errw.print("rite: couldn't start {s} ({s}); open the address above in a browser\n", .{ argv[0], @errorName(e) });
        return;
    };
    // wait for it on the side, so it doesn't stay behind as a zombie while the server runs
    const t = std.Thread.spawn(.{ .stack_size = 64 << 10 }, reap, .{ io, child }) catch return;
    t.detach();
}

fn reap(io: std.Io, child: std.process.Child) void {
    var c = child;
    _ = c.wait(io) catch {};
}

/// Connections being served now, and the most at once.
var open_conns: std.atomic.Value(u32) = .init(0);
const max_conns = 64;
const idle_secs = 30;

fn handle(io: std.Io, files: []const File, stream: std.Io.net.Stream) void {
    defer _ = open_conns.fetchSub(1, .monotonic);
    defer stream.close(io);
    var rbuf: [8 << 10]u8 = undefined;
    var wbuf: [16 << 10]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var w = stream.writer(io, &wbuf);
    var http: std.http.Server = .init(&r.interface, &w.interface);
    while (true) {
        // a connection idle this long is closed: a browser reconnects when it needs to. (Not
        // SO_RCVTIMEO: std.Io treats the EAGAIN it causes as a bug and panics.)
        if (r.interface.bufferedLen() == 0) {
            var pfd = [1]std.os.linux.pollfd{.{ .fd = stream.socket.handle, .events = std.os.linux.POLL.IN, .revents = 0 }};
            if (std.os.linux.poll(&pfd, 1, idle_secs * 1000) == 0) return;
        }
        var req = http.receiveHead() catch return;
        respond(&req, files) catch return;
        // `Connection: close` (or HTTP/1.0): the response said so, now do it
        if (!req.head.keep_alive) return;
    }
}

fn respond(req: *std.http.Server.Request, files: []const File) !void {
    if (req.head.method != .GET and req.head.method != .HEAD) {
        return req.respond("only GET and HEAD\n", .{ .status = .method_not_allowed, .keep_alive = false, .extra_headers = &.{.{ .name = "allow", .value = "GET, HEAD" }} });
    }
    const target = req.head.target;
    const end = std.mem.indexOfAny(u8, target, "?#") orelse target.len;
    const path = std.mem.trimStart(u8, target[0..end], "/");
    var buf: [256]u8 = undefined;
    const f = if (path.len == 0 or path[path.len - 1] == '/')
        find(files, std.fmt.bufPrint(&buf, "{s}index.html", .{path}) catch "")
    else
        find(files, path) orelse find(files, std.fmt.bufPrint(&buf, "{s}.html", .{path}) catch "");
    // a folder without its slash (`/errors`): send the browser to `/errors/` so relative links work
    if (f == null and path.len > 0 and path[path.len - 1] != '/') {
        if (find(files, std.fmt.bufPrint(&buf, "{s}/index.html", .{path}) catch "") != null) {
            var loc: [258]u8 = undefined;
            const to = std.fmt.bufPrint(&loc, "/{s}/", .{path}) catch return error.NoSpaceLeft;
            return req.respond("", .{ .status = .moved_permanently, .extra_headers = &.{.{ .name = "location", .value = to }} });
        }
    }
    const file = f orelse return req.respond(
        "<!doctype html><meta charset=utf-8><title>Not found</title><p>There is no such docs page. <a href=\"/index.html\">Go to the docs home</a>.</p>\n",
        .{ .status = .not_found, .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} },
    );
    try req.respond(file.data, .{ .extra_headers = &.{
        .{ .name = "content-type", .value = mime(file.path) },
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    } });
}

fn mime(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js")) return "text/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    return "application/octet-stream";
}

/// Writes the site into `dir` unless it is already there. It goes to a temporary folder first
/// and is renamed into place, so a half-written site is never used.
fn unpack(a: std.mem.Allocator, io: std.Io, files: []const File, dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, try a.print("{s}/index.html", .{dir}), .{})) |_| return else |_| {}
    const tmp = try a.print("{s}.tmp-{d}", .{ dir, std.os.linux.getpid() });
    for (files) |f| {
        const p = try a.print("{s}/{s}", .{ tmp, f.path });
        try cwd.createDirPath(io, std.fs.path.dirname(p).?);
        try cwd.writeFile(io, .{ .sub_path = p, .data = f.data });
    }
    cwd.rename(tmp, cwd, dir, io) catch |e| {
        // another `rite --docs` finished first: use its copy
        cwd.deleteTree(io, tmp) catch {};
        if (cwd.access(io, try a.print("{s}/index.html", .{dir}), .{})) |_| return else |_| return e;
    };
    removeOldVersions(io, std.fs.path.dirname(dir).?, std.fs.path.basename(dir));
}

/// Deletes older unpacked versions next to `keep`: only folders named like ours (16 hex digits),
/// never anything else that may be in the folder.
fn removeOldVersions(io: std.Io, parent: []const u8, keep: []const u8) void {
    var d = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return) |e| {
        if (e.kind != .directory or e.name.len != 16 or std.mem.eql(u8, e.name, keep)) continue;
        const all_hex = for (e.name) |c| {
            if (!std.ascii.isHex(c)) break false;
        } else true;
        if (all_hex) d.deleteTree(io, e.name) catch {};
    }
}

test "page paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("index", try pagePath(a, ""));
    try std.testing.expectEqualStrings("errors/E142", try pagePath(a, "E142"));
    try std.testing.expectEqualStrings("errors/E142", try pagePath(a, "e142"));
    try std.testing.expectEqualStrings("errors/E142", try pagePath(a, "/errors/E142.html"));
    try std.testing.expectEqualStrings("start", try pagePath(a, "start"));
    const b = try parse(a);
    try std.testing.expect(b.files.len > 100);
    try std.testing.expectEqual(@as(usize, 16), b.id.len);
}

test "a bundle's files, and a size line larger than what is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try split(a, "RITEDOCS 1\nid abc\nx.html\n2\nhiy.css\n0\n");
    try std.testing.expectEqualStrings("abc", b.id);
    try std.testing.expectEqual(@as(usize, 2), b.files.len);
    try std.testing.expectEqualStrings("hi", b.files[0].data);
    try std.testing.expectEqualStrings("y.css", b.files[1].path);
    try std.testing.expectEqualStrings("", b.files[1].data);
    for ([_][]const u8{
        "RITEDOCS 1\nid abc\nx.html\n3\nhi", // one byte short
        "RITEDOCS 1\nid abc\nx.html\n18446744073709551615\nhi", // 2^64 - 1: `n_end + 1 + n` overflows
        "RITEDOCS 1\nid abc\nx.html\n18446744073709551610\nhi",
        "RITEDOCS 1\nid abc\nx.html\n99999999999999999999\nhi", // over 2^64
        "RITEDOCS 1\nid abc\nx.html\n-1\nhi",
        "RITEDOCS 1\nid abc\nx.html\nhi",
        "RITEDOCS 2\nid abc\n",
    }) |bad| {
        errdefer std.debug.print("bundle {s}\n", .{bad});
        try std.testing.expectError(error.BadBundle, split(a, bad));
    }
}

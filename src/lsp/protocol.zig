//! The wire format of the Language Server Protocol: JSON-RPC 2.0 messages, each framed by a
//! `Content-Length` header. Reading takes exactly `Content-Length` bytes (headers are
//! case-insensitive, other headers are ignored, a body over `max_body` is skipped, and a header
//! block without a usable length is an error: the stream can't be resynced, so the server stops
//! and the client starts a new one); writing
//! sends one whole message and flushes it, so stdout only ever carries complete messages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Value = std.json.Value;
pub const Stringify = std.json.Stringify;

/// The largest message body read (a document's text travels inside one).
pub const max_body: usize = 64 << 20;

/// JSON-RPC and LSP error codes.
pub const code = struct {
    pub const parse_error = -32700;
    pub const invalid_request = -32600;
    pub const method_not_found = -32601;
    pub const invalid_params = -32602;
    pub const internal_error = -32603;
    pub const server_not_initialized = -32002;
};

pub const ReadError = error{ ReadFailed, OutOfMemory, HeaderTooLong, NoContentLength };

/// The next message's body, or null at the end of the input. A body over `max_body` is reported
/// to `log` and skipped. A header block without a usable `Content-Length` is
/// `error.NoContentLength`: where its body ends is unknown, and reading on would take that body
/// (and the next frame's header with it) for headers, and so on for every frame after it.
/// Blank lines between frames are fine.
pub fn read(r: *Reader, arena: Allocator, log: ?*Writer) ReadError!?[]u8 {
    while (true) {
        var len: ?usize = null;
        var any = false;
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch |e| switch (e) {
                error.EndOfStream => return null,
                error.StreamTooLong => return error.HeaderTooLong,
                error.ReadFailed => return error.ReadFailed,
            };
            const l = std.mem.trimEnd(u8, line, "\r\n");
            if (l.len == 0) break;
            any = true;
            if (contentLength(l)) |n| len = n;
        }
        const n = len orelse {
            if (any) return error.NoContentLength;
            continue;
        };
        if (n > max_body) {
            say(log, "rite lsp: a {d}-byte message was skipped (the limit is {d})\n", .{ n, max_body });
            r.discardAll(n) catch |e| switch (e) {
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
            continue;
        }
        return r.readAllocAll(arena, n) catch |e| switch (e) {
            error.EndOfStream => null,
            error.ReadFailed => error.ReadFailed,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
}

/// The value of a `Content-Length: N` header line (any case, spaces allowed around `:` and N).
fn contentLength(line: []const u8) ?usize {
    const name, const value = std.mem.cutScalar(u8, line, ':') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " \t"), "content-length")) return null;
    return std.fmt.parseInt(usize, std.mem.trim(u8, value, " \t"), 10) catch null;
}

/// True when `buf` holds at least one whole message, so reading it won't wait for input.
pub fn hasMessage(buf: []const u8) bool {
    var i: usize = 0;
    var len: ?usize = null;
    while (std.mem.findScalarPos(u8, buf, i, '\n')) |nl| {
        const l = std.mem.trimEnd(u8, buf[i..nl], "\r");
        i = nl + 1;
        if (l.len == 0) {
            const n = len orelse return false;
            return buf.len - i >= n;
        }
        if (contentLength(l)) |n| len = n;
    }
    return false;
}

/// Frame `body` and send it; flushed at once.
pub fn send(w: *Writer, body: []const u8) Writer.Error!void {
    try w.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try w.writeAll(body);
    try w.flush();
}

fn say(log: ?*Writer, comptime fmt: []const u8, args: anytype) void {
    const w = log orelse return;
    w.print(fmt, args) catch {};
    w.flush() catch {};
}

/// Starts `{"jsonrpc":"2.0","id":ID,"result":`; the caller writes the result, then `endObject`.
pub fn beginResult(js: *Stringify, id: Value) Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("id");
    try js.write(id);
    try js.objectField("result");
}

/// Starts a notification `{"jsonrpc":"2.0","method":M,"params":`; the caller writes the params,
/// then `endObject`.
pub fn beginNotification(js: *Stringify, method: []const u8) Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("method");
    try js.write(method);
    try js.objectField("params");
}

/// A whole error response.
pub fn errorBody(arena: Allocator, id: Value, err_code: i32, message: []const u8) Allocator.Error![]const u8 {
    var aw: Writer.Allocating = .init(arena);
    var js: Stringify = .{ .writer = &aw.writer };
    errorJson(&js, id, err_code, message) catch return error.OutOfMemory;
    return aw.written();
}

fn errorJson(js: *Stringify, id: Value, err_code: i32, message: []const u8) Writer.Error!void {
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("id");
    try js.write(id);
    try js.objectField("error");
    try js.beginObject();
    try js.objectField("code");
    try js.write(err_code);
    try js.objectField("message");
    try js.write(message);
    try js.endObject();
    try js.endObject();
}

// Reading JSON values without caring whether the client left a field out.

pub fn field(v: ?Value, key: []const u8) ?Value {
    const x = v orelse return null;
    if (x != .object) return null;
    return x.object.get(key);
}

pub fn path(v: ?Value, keys: []const []const u8) ?Value {
    var x = v;
    for (keys) |k| x = field(x, k);
    return x;
}

pub fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

pub fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return if (x == .integer) x.integer else null;
}

/// A non-negative integer that fits in a `u32` (a line or character), or null.
pub fn uint(v: ?Value) ?u32 {
    const n = int(v) orelse return null;
    return std.math.cast(u32, n);
}

const testing = std.testing;

const frames = "Content-Length: 7\r\n\r\n{\"a\":1}" ++
    "content-length:3\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n[1]" ++
    "\r\n" ++ // a blank line between frames
    "CONTENT-LENGTH :  2 \r\n\r\n{}";

fn readAll(r: *Reader, a: Allocator) ![]const []const u8 {
    var got: std.ArrayList([]const u8) = .empty;
    while (try read(r, a, null)) |b| try got.append(a, b);
    return got.items;
}

test "merged frames, header case, extra headers, a blank line between frames" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var r: Reader = .fixed(frames);
    const got = try readAll(&r, a);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("{\"a\":1}", got[0]);
    try testing.expectEqualStrings("[1]", got[1]);
    try testing.expectEqualStrings("{}", got[2]);
}

test "a header block without a usable Content-Length is an error, not a skip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        "X-Other: y\r\n\r\n{}",
        "Content-Length: abc\r\n\r\n{}",
        // the tail of a body one byte longer than its Content-Length said, then the next frame
        "}Content-Length: 2\r\n\r\n{}",
    }) |input| {
        var r: Reader = .fixed(input);
        try testing.expectError(error.NoContentLength, read(&r, a, null));
    }
}

test "frames split into 1-3 byte reads; hasMessage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]usize{ 1, 2, 3 }) |lim| {
        var buf: [64]u8 = undefined;
        var tr: testing.Reader = .init(&buf, &.{.{ .buffer = frames }});
        tr.artificial_limit = .limited(lim);
        const got = try readAll(&tr.interface, a);
        try testing.expectEqual(@as(usize, 3), got.len);
        try testing.expectEqualStrings("{}", got[2]);
    }
    try testing.expect(hasMessage("Content-Length: 2\r\n\r\n{}"));
    try testing.expect(!hasMessage("Content-Length: 3\r\n\r\n{}"));
    try testing.expect(!hasMessage("Content-Length: 2\r\n"));
    try testing.expect(!hasMessage(""));
}

test "an oversized body is skipped; EOF inside a body is the end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const huge = try a.alloc(u8, 40 + max_body + 1);
    var w: Writer = .fixed(huge);
    try w.print("Content-Length: {d}\r\n\r\n", .{max_body + 1});
    @memset(huge[w.end..], ' ');
    var r: Reader = .fixed(huge);
    // skipped, then the input ends
    try testing.expect((try read(&r, a, null)) == null);
    var r2: Reader = .fixed("Content-Length: 10\r\n\r\n{}");
    try testing.expect((try read(&r2, a, null)) == null);
}

test "send frames a body; error responses echo the id" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var aw: Writer.Allocating = .init(a);
    try send(&aw.writer, try errorBody(a, .{ .string = "x1" }, code.method_not_found, "no"));
    try testing.expectEqualStrings("Content-Length: 66\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":\"x1\",\"error\":{\"code\":-32601,\"message\":\"no\"}}", aw.written());
}

//! `rite lsp`: a Language Server Protocol server on stdin/stdout. Lifecycle per LSP 3.17
//! (`-32002` before `initialize`, `-32600` after `shutdown`, `-32601` for unknown requests,
//! `$/` notifications ignored, `exit` gives 0 after `shutdown` and 1 otherwise, the end of the
//! input counts as `exit`). Full document sync. No debounce or timer: the loop handles every
//! message already buffered, then checks the documents that changed (and publishes their
//! diagnostics), then blocks on the next read. stdout carries only protocol messages, each
//! flushed whole; logs go to stderr. Never runs user code: no `interp` here.

const std = @import("std");
const protocol = @import("protocol.zig");
const position = @import("position.zig");
const features = @import("features.zig");
const workspace = @import("workspace.zig");
const utf8 = @import("utf8.zig");
const used = @import("used.zig");
const uri_mod = @import("uri.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;
const Writer = std.Io.Writer;
const field = protocol.field;
const str = protocol.str;
const eql = std.mem.eql;

pub const Error = error{ OutOfMemory, OutputFailed };

/// Runs the server on stdin/stdout until `exit` or the end of the input; returns the exit code.
pub fn cmd(gpa: Allocator, io: std.Io, errw: *Writer) Error!u8 {
    var in_buf: [64 * 1024]u8 = undefined;
    var in_fr: std.Io.File.Reader = .initStreaming(.stdin(), io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var out_fw: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    var s: Server = .init(gpa, io, &in_fr.interface, &out_fw.interface, errw);
    defer s.deinit();
    return s.run() catch |e| switch (e) {
        // the client is gone (stdout closed): nothing more to say to it
        error.OutputFailed => 1,
        else => |x| x,
    };
}

pub const Server = struct {
    io: std.Io,
    in: *std.Io.Reader,
    out: *Writer,
    log: ?*Writer,
    state: enum { uninitialized, running, shutting_down } = .uninitialized,
    enc: position.Encoding = .utf16,
    ws: workspace.Workspace,
    /// what was last published for files the open documents use but that aren't open
    used: used.UsedFiles,
    /// one message's scratch memory, reset after each
    msg_arena: std.heap.ArenaAllocator,
    exit_code: ?u8 = null,

    pub fn init(gpa: Allocator, io: std.Io, in: *std.Io.Reader, out: *Writer, log: ?*Writer) Server {
        return .{ .io = io, .in = in, .out = out, .log = log, .ws = .{ .gpa = gpa, .io = io }, .used = .{ .gpa = gpa }, .msg_arena = .init(gpa) };
    }

    pub fn deinit(s: *Server) void {
        s.ws.deinit();
        s.used.deinit();
        s.msg_arena.deinit();
    }

    pub fn run(s: *Server) Error!u8 {
        while (true) {
            _ = s.msg_arena.reset(.{ .retain_with_limit = 1 << 20 });
            const a = s.msg_arena.allocator();
            const body = protocol.read(s.in, a, s.log) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // the framing is lost: stop, and the client starts a new server
                error.NoContentLength => {
                    s.say("rite lsp: a message came without a usable Content-Length header, so where it ends is unknown; stopping (the editor starts a new server)\n", .{});
                    return 1;
                },
                error.HeaderTooLong, error.ReadFailed => {
                    s.say("rite lsp: can't read the input ({s}); stopping\n", .{@errorName(e)});
                    return 1;
                },
            };
            const b = body orelse return if (s.state == .shutting_down) 0 else 1;
            try s.handle(a, b);
            if (s.exit_code) |c| return c;
            // only while running: after `shutdown` the client expects nothing but replies
            if (s.state == .running and !protocol.hasMessage(s.in.buffered())) try s.checkChanged(a);
        }
    }

    fn say(s: *Server, comptime fmt: []const u8, args: anytype) void {
        const w = s.log orelse return;
        w.print(fmt, args) catch {};
        w.flush() catch {};
    }

    fn handle(s: *Server, a: Allocator, body: []u8) Error!void {
        utf8.fixSurrogates(body);
        const v = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return s.sendError(a, .null, protocol.code.parse_error, "the message is not valid JSON"),
        };
        if (v != .object) return s.sendError(a, .null, protocol.code.invalid_request, "a message must be a JSON object");
        const id = v.object.get("id");
        // JSON-RPC ids are integers or strings (null is tolerated); anything else can't be echoed
        if (id) |x| switch (x) {
            .integer, .string, .number_string, .null => {},
            else => return s.sendError(a, .null, protocol.code.invalid_request, "a request `id` must be an integer or a string"),
        };
        const method = str(v.object.get("method")) orelse {
            // a response to a request of ours (we send none), or junk with an id
            if (id) |x| if (v.object.get("result") == null and v.object.get("error") == null)
                return s.sendError(a, x, protocol.code.invalid_request, "a request needs a `method`");
            return;
        };
        const params = v.object.get("params");
        if (id) |x| try s.request(a, x, method, params) else try s.notification(method, params);
    }

    fn request(s: *Server, a: Allocator, id: Value, method: []const u8, params: ?Value) Error!void {
        if (s.state == .uninitialized and !eql(u8, method, "initialize"))
            return s.sendError(a, id, protocol.code.server_not_initialized, "the server is not initialized yet");
        if (s.state == .shutting_down)
            return s.sendError(a, id, protocol.code.invalid_request, "the server is shutting down");
        if (eql(u8, method, "initialize")) {
            if (s.state == .running) return s.sendError(a, id, protocol.code.invalid_request, "the server is already initialized");
            return s.initialize(a, id, params);
        }
        if (eql(u8, method, "shutdown")) {
            s.state = .shutting_down;
            return s.reply(a, id, null);
        }
        const Kind = enum { hover, definition, symbols, completion };
        const kind: Kind = if (eql(u8, method, "textDocument/hover"))
            .hover
        else if (eql(u8, method, "textDocument/definition"))
            .definition
        else if (eql(u8, method, "textDocument/documentSymbol"))
            .symbols
        else if (eql(u8, method, "textDocument/completion"))
            .completion
        else
            return s.sendError(a, id, protocol.code.method_not_found, try std.fmt.allocPrint(a, "unknown method `{s}`", .{method}));

        const uri = str(protocol.path(params, &.{ "textDocument", "uri" })) orelse
            return s.sendError(a, id, protocol.code.invalid_params, "`textDocument.uri` is missing");
        const pos = field(params, "position");
        const line = protocol.uint(field(pos, "line"));
        const character = protocol.uint(field(pos, "character"));
        if (kind != .symbols and (line == null or character == null))
            return s.sendError(a, id, protocol.code.invalid_params, "`position` is missing or not a pair of non-negative integers");
        const d = s.ws.get(uri) orelse return s.reply(a, id, null);
        try s.fresh(a, d);
        const r = &d.result.?;
        // the outline needs no position (a client may still send half of one)
        const off = if (kind == .symbols) 0 else r.lines.offset(.{ .line = line.?, .character = character.? }, s.enc);

        var aw: Writer.Allocating = .init(a);
        var js: Stringify = .{ .writer = &aw.writer };
        build: {
            protocol.beginResult(&js, id) catch break :build;
            (switch (kind) {
                .hover => features.hover(&js, a, r, off, s.enc),
                .definition => features.definition(&js, a, r, d.uri, off, s.enc),
                .symbols => features.documentSymbols(&js, a, r, s.enc),
                .completion => features.completion(&js, a, r, off),
            }) catch break :build;
            js.endObject() catch break :build;
            return s.send(aw.written());
        }
        return error.OutOfMemory; // the only way an allocating writer fails
    }

    fn initialize(s: *Server, a: Allocator, id: Value, params: ?Value) Error!void {
        // UTF-8 positions if the client can take them; UTF-16, the LSP default, otherwise
        s.enc = .utf16;
        if (protocol.path(params, &.{ "capabilities", "general", "positionEncodings" })) |encs| if (encs == .array) {
            for (encs.array.items) |e| if (str(e)) |name| if (eql(u8, name, "utf-8")) {
                s.enc = .utf8;
            };
        };
        s.state = .running;
        const enc_name = switch (s.enc) {
            .utf8 => "utf-8",
            .utf16 => "utf-16",
        };
        const body = try std.fmt.allocPrint(a,
            \\{{"jsonrpc":"2.0","id":{f},"result":{{"capabilities":{{"positionEncoding":"{s}","textDocumentSync":{{"openClose":true,"change":1}},"hoverProvider":true,"definitionProvider":true,"documentSymbolProvider":true,"completionProvider":{{"triggerCharacters":["."]}}}},"serverInfo":{{"name":"rite"}}}}}}
        , .{ std.json.fmt(id, .{}), enc_name });
        return s.send(body);
    }

    fn notification(s: *Server, method: []const u8, params: ?Value) Error!void {
        if (eql(u8, method, "exit")) {
            s.exit_code = if (s.state == .shutting_down) 0 else 1;
            return;
        }
        // before `initialize` and after `shutdown`, notifications are dropped; `$/...` always
        if (s.state != .running or std.mem.startsWith(u8, method, "$/")) return;
        if (eql(u8, method, "workspace/didChangeWatchedFiles")) {
            // a `.rite` file was created, changed or deleted on disk: re-check its users
            const changes = field(params, "changes") orelse return;
            if (changes != .array) return;
            for (changes.array.items) |c| {
                const u = str(field(c, "uri")) orelse continue;
                const p = try uri_mod.toPath(s.msg_arena.allocator(), u) orelse continue;
                s.ws.diskChanged(p);
            }
            return;
        }
        const doc = field(params, "textDocument");
        const uri = str(field(doc, "uri")) orelse return;
        if (eql(u8, method, "textDocument/didOpen")) {
            const text = str(field(doc, "text")) orelse return;
            _ = try s.ws.open(uri, protocol.int(field(doc, "version")) orelse 0, text);
        } else if (eql(u8, method, "textDocument/didChange")) {
            const d = s.ws.get(uri) orelse return;
            const changes = field(params, "contentChanges") orelse return;
            if (changes != .array or changes.array.items.len == 0) return;
            // full sync: the last change holds the whole text
            const text = str(field(changes.array.items[changes.array.items.len - 1], "text")) orelse return;
            try s.ws.change(d, protocol.int(field(doc, "version")) orelse d.version, text);
        } else if (eql(u8, method, "textDocument/didClose")) {
            if (s.ws.close(uri)) {
                try s.publish(s.msg_arena.allocator(), uri, null, null);
                try s.syncUsed(s.msg_arena.allocator());
            }
        }
    }

    /// Analyze the document now if it changed (a request about it came before the loop's check).
    fn fresh(s: *Server, a: Allocator, d: *workspace.Document) Error!void {
        if (!d.dirty and d.result != null) return;
        try s.ws.analyze(d);
        try s.publish(a, d.uri, d.version, &d.result.?);
        try s.syncUsed(a);
    }

    /// Publish what changed for the used files that aren't open (`used.zig`).
    fn syncUsed(s: *Server, a: Allocator) Error!void {
        for (try s.used.sync(a, &s.ws, s.enc)) |body| try s.send(body);
    }

    /// Check every document that changed, or whose used files changed, and publish.
    fn checkChanged(s: *Server, a: Allocator) Error!void {
        for (s.ws.docs.items) |d| if (d.dirty) try s.fresh(a, d);
    }

    fn publish(s: *Server, a: Allocator, uri: []const u8, version: ?i64, r: ?*workspace.Result) Error!void {
        var aw: Writer.Allocating = .init(a);
        var js: Stringify = .{ .writer = &aw.writer };
        protocol.beginNotification(&js, "textDocument/publishDiagnostics") catch return error.OutOfMemory;
        features.diagnostics(&js, a, uri, version, r, s.enc) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return s.send(aw.written());
    }

    fn reply(s: *Server, a: Allocator, id: Value, result: anytype) Error!void {
        var aw: Writer.Allocating = .init(a);
        var js: Stringify = .{ .writer = &aw.writer };
        protocol.beginResult(&js, id) catch return error.OutOfMemory;
        js.write(result) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return s.send(aw.written());
    }

    fn sendError(s: *Server, a: Allocator, id: Value, err_code: i32, message: []const u8) Error!void {
        return s.send(try protocol.errorBody(a, id, err_code, message));
    }

    fn send(s: *Server, body: []const u8) Error!void {
        protocol.send(s.out, body) catch return error.OutputFailed;
    }
};

//! In-process tests of `rite lsp`: whole sessions fed to `Server.run` through a `*std.Io.Reader`
//! (merged into one buffer, or split into tiny reads), with every message it writes read back.

const std = @import("std");
const protocol = @import("protocol.zig");
const Server = @import("server.zig").Server;

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Session = struct {
    code: u8,
    raw: []const u8,
    msgs: []Value,

    /// The response to request `id`.
    pub fn response(s: Session, id: i64) Value {
        for (s.msgs) |m| if (protocol.int(m.object.get("id")) == id) return m;
        std.debug.print("no response to request {d}\n", .{id});
        @panic("missing response");
    }

    pub fn result(s: Session, id: i64) Value {
        const r = s.response(id);
        if (r.object.get("error")) |e| std.debug.print("request {d} failed: {f}\n", .{ id, std.json.fmt(e, .{}) });
        return r.object.get("result").?;
    }

    pub fn errorCode(s: Session, id: i64) ?i64 {
        return protocol.int(protocol.path(s.response(id), &.{ "error", "code" }));
    }

    /// Every `publishDiagnostics` for `uri`, oldest first: each one's diagnostics array.
    pub fn published(s: Session, a: Allocator, uri: []const u8) ![]const []Value {
        var out: std.ArrayList([]Value) = .empty;
        for (s.msgs) |m| {
            const method = protocol.str(m.object.get("method")) orelse continue;
            if (!std.mem.eql(u8, method, "textDocument/publishDiagnostics")) continue;
            if (!std.mem.eql(u8, protocol.str(protocol.path(m, &.{ "params", "uri" })).?, uri)) continue;
            try out.append(a, protocol.path(m, &.{ "params", "diagnostics" }).?.array.items);
        }
        return out.items;
    }
};

/// Frames each JSON body (in `bodies`) and concatenates them.
pub fn frames(a: Allocator, bodies: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bodies) |b| try out.print(a, "Content-Length: {d}\r\n\r\n{s}", .{ b.len, b });
    return out.items;
}

/// Runs a session; `split` > 0 hands the server at most that many bytes per read.
pub fn run(a: Allocator, input: []const u8, split: usize) !Session {
    var out: std.Io.Writer.Allocating = .init(a);
    var buf: [256]u8 = undefined;
    var tr: testing.Reader = .init(&buf, &.{.{ .buffer = input }});
    if (split > 0) tr.artificial_limit = .limited(split);
    var fixed: std.Io.Reader = .fixed(input);
    const in = if (split > 0) &tr.interface else &fixed;
    var s: Server = .init(testing.allocator, testing.io, in, &out.writer, null);
    defer s.deinit();
    const code = try s.run();
    var msgs: std.ArrayList(Value) = .empty;
    var r: std.Io.Reader = .fixed(out.written());
    while (try protocol.read(&r, a, null)) |body| {
        try msgs.append(a, try std.json.parseFromSliceLeaky(Value, a, body, .{}));
    }
    return .{ .code = code, .raw = out.written(), .msgs = msgs.items };
}

pub fn req(a: Allocator, id: i64, method: []const u8, params: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params });
}

pub fn note(a: Allocator, method: []const u8, params: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params });
}

pub fn json(a: Allocator, s: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, s, .{});
}

pub fn open(a: Allocator, uri: []const u8, text: []const u8) ![]const u8 {
    return note(a, "textDocument/didOpen", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"rite\",\"version\":1,\"text\":{s}}}}}", .{ uri, try json(a, text) }));
}

pub fn change(a: Allocator, uri: []const u8, version: i64, text: []const u8) ![]const u8 {
    return note(a, "textDocument/didChange", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":{d}}},\"contentChanges\":[{{\"text\":{s}}}]}}", .{ uri, version, try json(a, text) }));
}

pub fn at(a: Allocator, id: i64, method: []const u8, uri: []const u8, line: u32, character: u32) ![]const u8 {
    return req(a, id, method, try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":{d},\"character\":{d}}}}}", .{ uri, line, character }));
}

pub const init_utf16 = "{\"capabilities\":{}}";
pub const init_utf8 = "{\"capabilities\":{\"general\":{\"positionEncodings\":[\"utf-16\",\"utf-8\"]}}}";

pub fn range(v: Value) [4]i64 {
    const r = v.object.get("range").?;
    return .{
        protocol.int(protocol.path(r, &.{ "start", "line" })).?,
        protocol.int(protocol.path(r, &.{ "start", "character" })).?,
        protocol.int(protocol.path(r, &.{ "end", "line" })).?,
        protocol.int(protocol.path(r, &.{ "end", "character" })).?,
    };
}

test "lifecycle: before initialize, initialize, unknown methods, shutdown, exit 0" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const input = try frames(a, &.{
        try req(a, 1, "textDocument/hover", "{}"),
        try open(a, "file:///lsp-test/early.rite", "fn main() {}"), // dropped
        "{\"jsonrpc\":\"2.0\",\"id\":\"s-2\",\"method\":\"initialize\",\"params\":" ++ init_utf16 ++ "}",
        try req(a, 3, "initialize", init_utf16),
        try note(a, "initialized", "{}"),
        try req(a, 4, "workspace/symbol", "{}"),
        try note(a, "$/cancelRequest", "{\"id\":4}"),
        try note(a, "$/setTrace", "{\"value\":\"off\"}"),
        try req(a, 5, "$/something", "{}"),
        "{not json",
        "[1,2]",
        // an id that isn't an integer or a string: refused, and it doesn't shut the server down
        "{\"jsonrpc\":\"2.0\",\"id\":[[[1]]],\"method\":\"shutdown\"}",
        try at(a, 6, "textDocument/hover", "file:///lsp-test/never-opened.rite", 0, 0),
        try req(a, 7, "textDocument/hover", "{\"textDocument\":{\"uri\":\"file:///x.rite\"}}"),
        try req(a, 8, "shutdown", "null"),
        try req(a, 9, "textDocument/hover", "{}"),
        try note(a, "exit", "null"),
        try req(a, 10, "shutdown", "null"), // after exit: never read
    });
    const s = try run(a, input, 0);
    try testing.expectEqual(@as(u8, 0), s.code);
    try testing.expectEqual(@as(?i64, -32002), s.errorCode(1));
    // the id is echoed as given (a string here)
    var init_resp: ?Value = null;
    for (s.msgs) |m| if (protocol.str(m.object.get("id"))) |x| if (std.mem.eql(u8, x, "s-2")) {
        init_resp = m;
    };
    const caps = protocol.path(init_resp.?, &.{ "result", "capabilities" }).?;
    try testing.expectEqualStrings("utf-16", protocol.str(caps.object.get("positionEncoding")).?);
    try testing.expectEqual(@as(?i64, 1), protocol.int(protocol.path(caps, &.{ "textDocumentSync", "change" })));
    try testing.expectEqual(@as(?i64, -32600), s.errorCode(3));
    try testing.expectEqual(@as(?i64, -32601), s.errorCode(4));
    try testing.expectEqual(@as(?i64, -32601), s.errorCode(5));
    try testing.expect(s.result(6) == .null);
    try testing.expectEqual(@as(?i64, -32602), s.errorCode(7));
    try testing.expect(s.result(8) == .null);
    try testing.expectEqual(@as(?i64, -32600), s.errorCode(9));
    // the bad JSON, the non-object and the bad id get errors with a null id; the early didOpen published nothing
    var null_ids: usize = 0;
    for (s.msgs) |m| if (m.object.get("id")) |id| if (id == .null) {
        null_ids += 1;
    };
    try testing.expectEqual(@as(usize, 3), null_ids);
    try testing.expectEqual(@as(usize, 0), (try s.published(a, "file:///lsp-test/early.rite")).len);
    for (s.msgs) |m| try testing.expect(m.object.get("id") == null or protocol.int(m.object.get("id")) != 10);
}

test "exit without shutdown is 1; the end of the input is exit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const init_req = try req(a, 1, "initialize", init_utf16);
    try testing.expectEqual(@as(u8, 1), (try run(a, try frames(a, &.{ init_req, try note(a, "exit", "null") }), 0)).code);
    try testing.expectEqual(@as(u8, 1), (try run(a, try frames(a, &.{init_req}), 0)).code);
    try testing.expectEqual(@as(u8, 0), (try run(a, try frames(a, &.{ init_req, try req(a, 2, "shutdown", "null") }), 0)).code);
    try testing.expectEqual(@as(u8, 1), (try run(a, "", 0)).code);
}

const main_uri = "file:///lsp-test/app/main.rite";
const geo_uri = "file:///lsp-test/app/geo.rite";
// CRLF line ends, and `é € 🦀` before the error on line 3 (1, 1 and 2 UTF-16 units; 2, 3 and 4 bytes)
const main_text = "use \"./geo.rite\"\r\n\r\nfn main() {\r\n    print(\"é€🦀 {nope}\")\r\n    let total = geo.double(2)\r\n    print(\"{total}\")\r\n}\r\n";
pub const geo_text = "pub fn double(n: Int) -> Int {\n    return n * 2\n}\n";
const geo_broken = "pub fn triple(n: Int) -> Int {\n    return n * 3\n}\n";

fn docSession(a: Allocator, init: []const u8, split: usize) !Session {
    return run(a, try frames(a, &.{
        try req(a, 1, "initialize", init),
        try note(a, "initialized", "{}"),
        try open(a, geo_uri, geo_text),
        try open(a, main_uri, main_text),
        try at(a, 2, "textDocument/hover", main_uri, 4, 9),
        try at(a, 3, "textDocument/definition", main_uri, 4, 21),
        try req(a, 4, "textDocument/documentSymbol", "{\"textDocument\":{\"uri\":\"" ++ main_uri ++ "\"}}"),
        try at(a, 5, "textDocument/completion", main_uri, 5, 13),
        // the used file loses `double`: main is checked again and gets an error
        try change(a, geo_uri, 2, geo_broken),
        try at(a, 6, "textDocument/hover", geo_uri, 0, 8),
        // a request about main checks it again first (and publishes its diagnostics)
        try at(a, 8, "textDocument/hover", main_uri, 4, 9),
        try note(a, "textDocument/didClose", "{\"textDocument\":{\"uri\":\"" ++ main_uri ++ "\"}}"),
        try req(a, 7, "shutdown", "null"),
        try note(a, "exit", "null"),
    }), split);
}

fn expectDocSession(a: Allocator, s: Session, nope_start: i64) !void {
    try testing.expectEqual(@as(u8, 0), s.code);
    const hover = s.result(2);
    try testing.expectEqualStrings("```rite\nlet total: Int\n```", protocol.str(protocol.path(hover, &.{ "contents", "value" })).?);
    try testing.expectEqualStrings("markdown", protocol.str(protocol.path(hover, &.{ "contents", "kind" })).?);
    try testing.expectEqual([4]i64{ 4, 8, 4, 13 }, range(hover));
    const def = s.result(3);
    try testing.expectEqualStrings(geo_uri, protocol.str(def.object.get("uri")).?);
    try testing.expectEqual([4]i64{ 0, 7, 0, 13 }, range(def));
    const syms = s.result(4).array.items;
    try testing.expectEqual(@as(usize, 1), syms.len);
    try testing.expectEqualStrings("main", protocol.str(syms[0].object.get("name")).?);
    try testing.expectEqual(@as(?i64, 12), protocol.int(syms[0].object.get("kind")));
    try testing.expectEqual([4]i64{ 2, 0, 6, 1 }, range(syms[0]));
    var has_total = false;
    for (s.result(5).array.items) |it| {
        if (std.mem.eql(u8, protocol.str(it.object.get("label")).?, "total")) {
            has_total = true;
            try testing.expectEqualStrings("Int", protocol.str(it.object.get("detail")).?);
            try testing.expectEqual(@as(?i64, 6), protocol.int(it.object.get("kind")));
        }
    }
    try testing.expect(has_total);
    try testing.expectEqualStrings("```rite\npub fn triple(n: Int) -> Int\n```", protocol.str(protocol.path(s.result(6), &.{ "contents", "value" })).?);

    // main: first the unknown `nope` (columns after é € 🦀), then also the missing `double`, then [] on close
    const pubs = try s.published(a, main_uri);
    try testing.expect(pubs.len >= 3);
    const first = pubs[0];
    try testing.expectEqual(@as(usize, 1), first.len);
    const d = first[0];
    try testing.expectEqual([4]i64{ 3, nope_start, 3, nope_start + 4 }, range(d));
    try testing.expectEqual(@as(?i64, 1), protocol.int(d.object.get("severity")));
    try testing.expectEqualStrings("rite", protocol.str(d.object.get("source")).?);
    const code = protocol.str(d.object.get("code")).?;
    try testing.expect(code.len == 4 and code[0] == 'E');
    try testing.expect(std.mem.find(u8, protocol.str(d.object.get("message")).?, "\nfix: ") != null);
    try testing.expectEqual(@as(usize, 2), pubs[pubs.len - 2].len);
    try testing.expectEqual(@as(usize, 0), pubs[pubs.len - 1].len);
    // geo is clean throughout
    for (try s.published(a, geo_uri)) |p| try testing.expectEqual(@as(usize, 0), p.len);
}

test "documents: diagnostics, hover, definition in another open file, symbols, completion, close (UTF-16, CRLF)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // `    print("` is 11 units, then é € 🦀 = 4 units, a space and `{`
    try expectDocSession(a, try docSession(a, init_utf16, 0), 17);
}

test "documents: the same session split into 1-, 2- and 7-byte reads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]usize{ 1, 2, 7 }) |n| try expectDocSession(a, try docSession(a, init_utf16, n), 17);
}

test "documents: UTF-8 positions when the client offers them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const s = try docSession(a, init_utf8, 0);
    const caps = protocol.path(s.result(1), &.{"capabilities"}).?;
    try testing.expectEqualStrings("utf-8", protocol.str(caps.object.get("positionEncoding")).?);
    // 11 bytes, then é € 🦀 = 9 bytes, a space and `{`
    try expectDocSession(a, s, 22);
}

test "an untitled document is checked on its own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const uri = "untitled:Untitled-1";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "use \"./notloaded.rite\"\nfn main() {\n    let x = 1\n    print(\"{x}\")\n}\n"),
        try at(a, 2, "textDocument/hover", uri, 2, 8),
        try req(a, 3, "shutdown", "null"),
    }), 0);
    try testing.expectEqual(@as(u8, 0), s.code);
    try testing.expectEqualStrings("```rite\nlet x: Int\n```", protocol.str(protocol.path(s.result(2), &.{ "contents", "value" })).?);
    const pubs = try s.published(a, uri);
    try testing.expectEqual(@as(usize, 1), pubs.len);
    try testing.expectEqual(@as(usize, 0), pubs[0].len);
}

test "broken code: only the first syntax error is published; the rest of the file still answers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const uri = "file:///lsp-test/broken.rite";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "fn a() {\n    let = 1\n}\n\nfn b() {\n    let = (\n}\n\nfn main() {\n    let n = 2\n    print(\"{n}\")\n}\n"),
        try at(a, 2, "textDocument/hover", uri, 9, 8),
        try req(a, 3, "textDocument/documentSymbol", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\"}}"),
        try req(a, 4, "shutdown", "null"),
    }), 0);
    const pubs = try s.published(a, uri);
    try testing.expectEqual(@as(usize, 1), pubs.len);
    try testing.expectEqual(@as(usize, 1), pubs[0].len);
    try testing.expectEqual([4]i64{ 1, 8, 1, 9 }, range(pubs[0][0]));
    try testing.expectEqualStrings("```rite\nlet n: Int\n```", protocol.str(protocol.path(s.result(2), &.{ "contents", "value" })).?);
    try testing.expectEqual(@as(usize, 3), s.result(3).array.items.len);
}

test "documentSymbol with half a position (a line, no character) answers, and doesn't crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const uri = "file:///lsp-test/half.rite";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "fn main() {}\n"),
        try req(a, 2, "textDocument/documentSymbol", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\"},\"position\":{\"line\":0}}"),
        try req(a, 3, "textDocument/documentSymbol", "{\"textDocument\":{\"uri\":\"" ++ uri ++ "\"},\"position\":{\"character\":4}}"),
        try req(a, 4, "shutdown", "null"),
    }), 0);
    try testing.expectEqual(@as(u8, 0), s.code);
    try testing.expectEqual(@as(usize, 1), s.result(2).array.items.len);
    try testing.expectEqual(@as(usize, 1), s.result(3).array.items.len);
}

test "a frame without a usable Content-Length stops the server (exit 1) instead of leaving it deaf" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const init_req = try req(a, 1, "initialize", init_utf16);
    const later = try frames(a, &.{ try req(a, 2, "shutdown", "null"), try note(a, "exit", "null") });
    for ([_][]const u8{ "Content-Length: abc\r\n\r\n{}", "Content-Length: 1\r\n\r\n{}" }) |bad| {
        const input = try std.mem.concat(a, u8, &.{ try frames(a, &.{init_req}), bad, later });
        const s = try run(a, input, 0);
        try testing.expectEqual(@as(u8, 1), s.code);
        // nothing after the bad frame is read as a message
        for (s.msgs) |m| try testing.expect(protocol.int(m.object.get("id")) != 2);
    }
}

test "a path that isn't UTF-8 goes out as a string with U+FFFD, not as an array of numbers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // a folder named `caf\xe9` (Latin-1); the used file is missing, so the fix names the path
    const uri = "file:///lsp-test/caf%E9/main.rite";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "use \"./missing.rite\"\n\nfn main() {}\n"),
        try at(a, 2, "textDocument/hover", uri, 0, 8),
        try req(a, 3, "shutdown", "null"),
    }), 0);
    const pubs = try s.published(a, uri);
    try testing.expectEqual(@as(usize, 1), pubs.len);
    try testing.expectEqual(@as(usize, 1), pubs[0].len);
    const msg = protocol.str(pubs[0][0].object.get("message")) orelse return error.MessageIsNotAString;
    try testing.expect(std.mem.find(u8, msg, "caf\u{FFFD}") != null);
}

test "a lone surrogate in a change (as JSON.stringify writes it) doesn't drop the change" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const uri = "file:///lsp-test/surrogate.rite";
    const changed = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"" ++ uri ++
        "\",\"version\":2},\"contentChanges\":[{\"text\":\"fn main() {\\n    let y = 2\\n    print(\\\"\\ud83d {y}\\\")\\n}\\n\"}]}}";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "fn main() {\n    let x = 1\n    print(\"{x}\")\n}\n"),
        changed,
        try at(a, 2, "textDocument/hover", uri, 1, 8),
        // the half character counts as one UTF-16 unit: `{y}` is still at column 13
        try at(a, 3, "textDocument/hover", uri, 2, 14),
        try req(a, 4, "shutdown", "null"),
    }), 0);
    for (s.msgs) |m| try testing.expect(m.object.get("error") == null);
    try testing.expectEqualStrings("```rite\nlet y: Int\n```", protocol.str(protocol.path(s.result(2), &.{ "contents", "value" })).?);
    try testing.expectEqualStrings("```rite\nlet y: Int\n```", protocol.str(protocol.path(s.result(3), &.{ "contents", "value" })).?);
}

test "nothing is published after the shutdown response, even for a change read with it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const uri = "file:///lsp-test/late.rite";
    const s = try run(a, try frames(a, &.{
        try req(a, 1, "initialize", init_utf16),
        try open(a, uri, "fn main() {}\n"),
        try change(a, uri, 2, "fn main() { nope }\n"),
        try req(a, 2, "shutdown", "null"),
    }), 0);
    try testing.expectEqual(@as(u8, 0), s.code);
    var after_shutdown = false;
    for (s.msgs) |m| {
        if (protocol.int(m.object.get("id")) == 2) after_shutdown = true;
        if (after_shutdown) try testing.expect(m.object.get("method") == null);
    }
    try testing.expect(after_shutdown);
}

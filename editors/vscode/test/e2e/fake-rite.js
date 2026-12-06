#!/usr/bin/env node
// A stand-in for the rite binary, for the end-to-end test: `lsp` speaks just enough LSP (one
// diagnostic E120 on line 2, hover), `--docs --no-open` prints an address like rite does and
// stays up, a file argument "runs" the file, and no arguments print a usage and exit 64.
"use strict";
const fs = require("node:fs");
const log = process.env.FAKE_RITE_LOG;
const note = (s) => { if (log) fs.appendFileSync(log, s + "\n"); };
const args = process.argv.slice(2);

if (args.length === 0) {
    process.stderr.write("usage: rite run FILE.rite\n       rite lsp\n");
    process.exit(64);
}
if (args[0] === "--docs") {
    note(`docs ${process.pid}`);
    process.stderr.write("rite: the docs are at http://127.0.0.1:7999/index.html\nrite: press Ctrl+C to stop the docs server\n");
    setInterval(() => {}, 1 << 30);
} else if (args[0] === "lsp") {
    note(`lsp ${process.pid}`);
    let buf = Buffer.alloc(0);
    const send = (msg) => {
        const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", ...msg }), "utf8");
        process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`);
        process.stdout.write(body);
    };
    const handle = (m) => {
        if (m.method === "initialize") {
            send({ id: m.id, result: { capabilities: { textDocumentSync: 1, hoverProvider: true }, serverInfo: { name: "fake-rite" } } });
        } else if (m.method === "textDocument/didOpen" || m.method === "textDocument/didChange") {
            const uri = m.params.textDocument.uri;
            send({ method: "textDocument/publishDiagnostics", params: { uri, diagnostics: [
                { range: { start: { line: 1, character: 4 }, end: { line: 1, character: 9 } }, severity: 1, code: "E120", source: "rite", message: "fake error" },
            ] } });
        } else if (m.method === "textDocument/hover") {
            send({ id: m.id, result: { contents: { kind: "markdown", value: "fake hover" } } });
        } else if (m.method === "shutdown") {
            note("shutdown");
            send({ id: m.id, result: null });
        } else if (m.method === "exit") {
            process.exit(0);
        } else if (m.id !== undefined && m.method !== undefined) {
            send({ id: m.id, error: { code: -32601, message: "not handled" } });
        }
    };
    process.stdin.on("data", (chunk) => {
        buf = Buffer.concat([buf, chunk]);
        for (;;) {
            const end = buf.indexOf("\r\n\r\n");
            if (end < 0) return;
            const len = Number(/Content-Length: (\d+)/i.exec(buf.subarray(0, end).toString())[1]);
            if (buf.length < end + 4 + len) return;
            const body = buf.subarray(end + 4, end + 4 + len).toString("utf8");
            buf = buf.subarray(end + 4 + len);
            handle(JSON.parse(body));
        }
    });
    process.stdin.on("end", () => process.exit(0));
} else {
    note(`run ${args.join(" ")}`);
    process.stdout.write(`ran ${args.join(" ")}\n`);
}

// Runs inside an isolated VS Code (see run.sh). Exports `run`, as --extensionTestsPath expects.
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vscode = require("vscode");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, f, ms = 15000) {
    for (const end = Date.now() + ms; Date.now() < end; await sleep(100)) {
        const v = await f();
        if (v) return v;
    }
    throw new Error(`timed out waiting for ${what}`);
}
const logged = () => (fs.existsSync(process.env.FAKE_RITE_LOG) ? fs.readFileSync(process.env.FAKE_RITE_LOG, "utf8") : "");
const opened = () => (fs.existsSync(process.env.OPENED_LOG) ? fs.readFileSync(process.env.OPENED_LOG, "utf8") : "");

exports.run = async function () {
    const uri = vscode.Uri.file(path.join(vscode.workspace.workspaceFolders[0].uri.fsPath, "main.rite"));
    const doc = await vscode.workspace.openTextDocument(uri);
    assert.equal(doc.languageId, "rite");
    const editor = await vscode.window.showTextDocument(doc);

    // diagnostics come from the server found through the ~/.local/bin fallback (rite isn't on PATH)
    const diags = await until("diagnostics", () => vscode.languages.getDiagnostics(uri).length > 0 && vscode.languages.getDiagnostics(uri));
    assert.equal(diags[0].code, "E120");
    console.log("ok diagnostics", diags[0].code, diags[0].message);

    const hovers = await vscode.commands.executeCommand("vscode.executeHoverProvider", uri, new vscode.Position(1, 5));
    assert.ok(hovers.some((h) => h.contents.some((c) => (c.value ?? c) === "fake hover")));
    console.log("ok hover");

    // Explain error on the diagnostic opens errors/E120 through the one docs server
    editor.selection = new vscode.Selection(1, 6, 1, 6);
    await vscode.commands.executeCommand("rite.explainError");
    await until("explain error url", () => opened().includes("http://127.0.0.1:7999/errors/E120"));
    await vscode.commands.executeCommand("rite.openDocs");
    await until("docs home url", () => opened().split("\n").includes("http://127.0.0.1:7999/"));
    assert.equal(logged().split("\n").filter((l) => l.startsWith("docs ")).length, 1, "one docs process");
    console.log("ok docs", JSON.stringify(opened()));

    // restart: a second lsp process starts
    await vscode.commands.executeCommand("rite.restartServer");
    await until("restarted server", () => logged().split("\n").filter((l) => l.startsWith("lsp ")).length === 2);
    console.log("ok restart");

    // run file: a terminal runs the binary on the file
    await vscode.commands.executeCommand("rite.runFile");
    await until("run file", () => logged().includes(`run ${uri.fsPath}`));
    console.log("ok run file");

    // a bad path: no throw, the server stops, highlighting is declarative and stays
    const cfg = vscode.workspace.getConfiguration("rite");
    await cfg.update("path", "/nonexistent/rite", vscode.ConfigurationTarget.Global);
    await until("server stopped", () => logged().split("\n").filter((l) => l === "shutdown").length >= 2);
    await vscode.commands.executeCommand("rite.restartServer");
    await sleep(500);
    console.log("ok bad path (no throw)");
    // a good path again: the server comes back
    await cfg.update("path", process.env.FAKE_RITE_PATH, vscode.ConfigurationTarget.Global);
    await until("server back", () => logged().split("\n").filter((l) => l.startsWith("lsp ")).length === 3);
    console.log("ok path change restarts");
};

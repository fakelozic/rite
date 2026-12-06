// Runs inside an isolated VS Code against the real `rite lsp` (see run.sh real). Exports `run`,
// as --extensionTestsPath expects. Edits stay in memory: the fixture files are never saved.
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
const text = (c) => (typeof c === "string" ? c : c.value);

exports.run = async function () {
    const root = vscode.workspace.workspaceFolders[0].uri.fsPath;
    const main = vscode.Uri.file(path.join(root, "main.rite"));
    const geo = vscode.Uri.file(path.join(root, "geo.rite"));
    await vscode.window.showTextDocument(await vscode.workspace.openTextDocument(main));

    // one error, placed in UTF-16 columns after `é € 🦀`, with its code and fix
    const diags = await until("diagnostics", () => {
        const d = vscode.languages.getDiagnostics(main);
        return d.length > 0 && d;
    });
    assert.equal(diags.length, 1);
    const d = diags[0];
    assert.equal(d.code, "E290");
    assert.equal(d.source, "rite");
    assert.equal(d.severity, vscode.DiagnosticSeverity.Error);
    assert.deepEqual([d.range.start.line, d.range.start.character, d.range.end.character], [3, 17, 21]);
    assert.match(d.message, /\nfix: /);
    console.log("ok diagnostics", d.code, JSON.stringify(d.message));

    const hovers = await vscode.commands.executeCommand("vscode.executeHoverProvider", main, new vscode.Position(4, 9));
    assert.ok(hovers.some((h) => h.contents.some((c) => text(c).includes("let total: Int"))), JSON.stringify(hovers));
    console.log("ok hover");

    const defs = await vscode.commands.executeCommand("vscode.executeDefinitionProvider", main, new vscode.Position(4, 21));
    assert.equal(defs.length, 1);
    const loc = defs[0].targetUri ? { uri: defs[0].targetUri, range: defs[0].targetRange } : defs[0];
    assert.equal(loc.uri.fsPath, geo.fsPath);
    assert.deepEqual([loc.range.start.line, loc.range.start.character], [0, 7]);
    console.log("ok definition in the used file");

    const syms = await vscode.commands.executeCommand("vscode.executeDocumentSymbolProvider", main);
    assert.deepEqual(syms.map((s) => [s.name, s.kind]), [["main", vscode.SymbolKind.Function]]);
    console.log("ok outline");

    const list = await vscode.commands.executeCommand("vscode.executeCompletionItemProvider", main, new vscode.Position(5, 13));
    const labels = new Set(list.items.map((i) => (typeof i.label === "string" ? i.label : i.label.label)));
    for (const want of ["total", "geo", "main", "print", "for"]) assert.ok(labels.has(want), want);
    console.log("ok completion", list.items.length, "items");

    // fixing the text (unsaved) clears the error
    const fix = new vscode.WorkspaceEdit();
    fix.replace(main, d.range, "1");
    assert.ok(await vscode.workspace.applyEdit(fix));
    await until("no diagnostics after the fix", () => vscode.languages.getDiagnostics(main).length === 0);
    console.log("ok edit clears the error");

    // an unsaved edit of the used file reaches main: `double` is gone from geo's buffer
    await vscode.workspace.openTextDocument(geo);
    const rename = new vscode.WorkspaceEdit();
    rename.replace(geo, new vscode.Range(0, 7, 0, 13), "triple");
    assert.ok(await vscode.workspace.applyEdit(rename));
    // main is checked again when it changes or is asked about: ask for a hover
    const back = await until("main sees geo's unsaved edit", async () => {
        await vscode.commands.executeCommand("vscode.executeHoverProvider", main, new vscode.Position(4, 9));
        const d2 = vscode.languages.getDiagnostics(main);
        return d2.length === 1 && d2;
    });
    assert.equal(back[0].range.start.line, 4);
    console.log("ok unsaved edits of a used file", back[0].code);

    // uses.rite uses broken.rite (on disk, never opened, one error) and later.rite (missing)
    const uses = vscode.Uri.file(path.join(root, "uses.rite"));
    const broken = vscode.Uri.file(path.join(root, "broken.rite"));
    await vscode.window.showTextDocument(await vscode.workspace.openTextDocument(uses));
    const missing = await until("E301 for the missing file", () => {
        const d3 = vscode.languages.getDiagnostics(uses);
        return d3.length === 1 && d3;
    });
    assert.equal(missing[0].code, "E301");
    const inBroken = await until("the used file's own error, under its URI", () => {
        const d4 = vscode.languages.getDiagnostics(broken);
        return d4.length === 1 && d4;
    });
    assert.deepEqual([inBroken[0].code, inBroken[0].range.start.line], ["E261", 1]);
    console.log("ok errors in a used file that isn't open", inBroken[0].code);

    // later.rite appears on disk (not in the editor): the file watcher tells the server
    fs.writeFileSync(path.join(root, "later.rite"), "pub fn one() -> Int {\n    return 1\n}\n");
    await until("E301 gone after the file is created on disk", () => vscode.languages.getDiagnostics(uses).length === 0);
    console.log("ok a used file created on disk");
};

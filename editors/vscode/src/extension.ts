// The rite extension's client: starts `rite lsp` for .rite files and adds a few commands.
// Highlighting, snippets and the language configuration are declarative (package.json), so they
// keep working when the binary is missing or the server fails.

import { execFile, spawn, type ChildProcess } from "node:child_process";
import { accessSync, constants, statSync } from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as vscode from "vscode";
import { LanguageClient, type LanguageClientOptions, type ServerOptions } from "vscode-languageclient/node";

let output: vscode.LogOutputChannel | undefined;
let trace: TraceChannel | undefined;
let client: LanguageClient | undefined;
let pending: Promise<void> = Promise.resolve(); // start/stop/restart run one at a time, in order
let warnedFor: string | undefined; // the `rite.path` the "not found" message was shown for
let runTerminal: vscode.Terminal | undefined;
let docs: { proc: ChildProcess; base: Promise<string> } | undefined;
// `.rite` files created, changed or deleted on disk, for the server (a `use` of a file that
// appears later, a `git checkout`); one watcher for every client, disposed with the extension
let riteFiles: vscode.FileSystemWatcher | undefined;

export function activate(context: vscode.ExtensionContext): void {
    output = vscode.window.createOutputChannel("rite", { log: true });
    trace = new TraceChannel();
    riteFiles = vscode.workspace.createFileSystemWatcher("**/*.rite");
    context.subscriptions.push(
        output,
        trace,
        riteFiles,
        vscode.commands.registerCommand("rite.restartServer", () => queue(restart)),
        vscode.commands.registerCommand("rite.runFile", runFile),
        vscode.commands.registerCommand("rite.openDocs", (page?: string) => openDocs(page)),
        vscode.commands.registerCommand("rite.explainError", explainError),
        vscode.workspace.onDidChangeConfiguration((e) => {
            if (e.affectsConfiguration("rite.trace.server")) trace?.refresh();
            if (e.affectsConfiguration("rite.path")) {
                warnedFor = undefined;
                stopDocs(); // the next docs page comes from the new binary
                queue(restart);
            }
        }),
        vscode.window.onDidCloseTerminal((t) => {
            if (t === runTerminal) runTerminal = undefined;
        }),
        // a relative `rite.path` can be used once the workspace is trusted
        vscode.workspace.onDidGrantWorkspaceTrust(() => {
            warnedFor = undefined;
            stopDocs();
            queue(restart);
        }),
    );
    queue(start);
}

export async function deactivate(): Promise<void> {
    stopDocs();
    await queue(stop);
}

function queue(step: () => Promise<void>): Promise<void> {
    pending = pending.then(step).catch((e: unknown) => log(`error: ${String(e)}`));
    return pending;
}

function log(line: string): void {
    output?.info(line);
}

// ---------------------------------------------------------------- the binary

/** The `rite.path` setting as the user wrote it. */
function configuredPath(): string {
    const p = vscode.workspace.getConfiguration("rite").get<string>("path", "rite").trim();
    return p === "" ? "rite" : p;
}

function isExecutableFile(p: string): boolean {
    try {
        accessSync(p, constants.X_OK);
        return statSync(p).isFile();
    } catch {
        return false;
    }
}

/**
 * The folder a relative `rite.path` (`./zig-out/bin/rite`) is resolved against: the first
 * workspace folder on disk, and only in a trusted workspace (otherwise a repository could ship
 * the binary the editor runs). Undefined when there is none.
 */
function relativeBase(): string | undefined {
    if (!vscode.workspace.isTrusted) return undefined;
    return vscode.workspace.workspaceFolders?.find((f) => f.uri.scheme === "file")?.uri.fsPath;
}

/** The `rite.path` value is a relative path (not a bare name, not `~/...`, not absolute). */
function isRelativePath(p: string): boolean {
    return (p.includes("/") || p.includes(path.sep)) && !path.isAbsolute(p) && p !== "~" && !p.startsWith("~/");
}

/**
 * The binary to run, or undefined. A bare name is looked up on PATH; for the default `rite`, a
 * binary in `~/.local/bin` is used when PATH has none (VS Code started from a desktop launcher
 * often has a shorter PATH than a terminal). A leading `~` is expanded. A relative path is
 * resolved against the workspace folder (`relativeBase`), never the extension host's own
 * working folder.
 */
function resolveBinary(): string | undefined {
    const configured = configuredPath();
    let p = configured === "~" || configured.startsWith("~/") ? path.join(os.homedir(), configured.slice(1)) : configured;
    if (p.includes("/") || p.includes(path.sep)) {
        if (!path.isAbsolute(p)) {
            const base = relativeBase();
            if (base === undefined) return undefined;
            p = path.resolve(base, p);
        }
        return isExecutableFile(p) ? p : undefined;
    }
    for (const dir of (process.env["PATH"] ?? "").split(path.delimiter)) {
        if (dir !== "" && isExecutableFile(path.join(dir, p))) return path.join(dir, p);
    }
    if (p === "rite") {
        const fallback = path.join(os.homedir(), ".local", "bin", "rite");
        if (isExecutableFile(fallback)) return fallback;
    }
    return undefined;
}

/**
 * Runs the binary once with no arguments (it prints its usage and exits): "failed" if it doesn't
 * start, "no-lsp" if its usage doesn't mention `rite lsp` (a rite older than the language
 * server), "ok" otherwise.
 */
function probe(bin: string): Promise<"ok" | "no-lsp" | "failed"> {
    return new Promise((resolve) => {
        execFile(bin, [], { timeout: 5000 }, (err, stdout, stderr) => {
            // a non-zero exit code is fine: rite with no arguments exits 64 after the usage
            const started = err === null || (typeof err.code === "number" && err.signal === null && !err.killed);
            if (!started) resolve("failed");
            else resolve(/\brite lsp\b/.test(`${stdout}${stderr}`) ? "ok" : "no-lsp");
        });
    });
}

/**
 * The binary, or undefined after one message (per `rite.path` value) offering to set the path.
 * `needLsp`: the binary must have the `lsp` command (only the language server needs it).
 */
async function binaryOrWarn(needLsp = false): Promise<string | undefined> {
    const bin = resolveBinary();
    const got = bin === undefined ? "failed" : await probe(bin);
    if (bin !== undefined && (got === "ok" || (got === "no-lsp" && !needLsp))) return bin;
    const configured = configuredPath();
    log(`couldn't use rite (rite.path = ${JSON.stringify(configured)}${bin !== undefined ? `, found ${bin}: ${got}` : ""})`);
    if (warnedFor !== configured) {
        warnedFor = configured;
        const msg =
            bin === undefined && isRelativePath(configured) && relativeBase() === undefined
                ? `rite: "rite.path" is a relative path (\`${configured}\`), which is resolved against the workspace folder: that needs a trusted workspace with a folder open. Highlighting still works; trust the workspace, or set an absolute path.`
                : bin === undefined
                ? `rite: couldn't find the rite binary (\`${configured}\`). Highlighting still works; set "rite.path" for errors, hover and completion.`
                : got === "no-lsp"
                  ? `rite: \`${bin}\` has no \`lsp\` command (it is older than the language server). Highlighting still works; update rite, or set "rite.path" to a newer binary.`
                  : `rite: \`${bin}\` didn't run. Highlighting still works; set "rite.path" to a working rite binary.`;
        void vscode.window.showWarningMessage(msg, "Set path").then((pick) => {
            if (pick === "Set path") void vscode.commands.executeCommand("workbench.action.openSettings", "rite.path");
        });
    }
    return undefined;
}

// ---------------------------------------------------------------- the language server

/**
 * The client's trace channel. vscode-languageclient 12 traces only when its trace channel's log
 * level is Trace, and then reads `rite.trace.server` for how much. This channel reports Trace
 * exactly when `rite.trace.server` isn't "off", so the setting alone turns tracing on and off.
 * The messages go to a plain "rite trace" output.
 */
class TraceChannel implements vscode.LogOutputChannel {
    readonly name = "rite trace";
    private readonly out = vscode.window.createOutputChannel(this.name);
    private readonly changed = new vscode.EventEmitter<vscode.LogLevel>();
    readonly onDidChangeLogLevel = this.changed.event;
    logLevel = TraceChannel.level();

    private static level(): vscode.LogLevel {
        const v = vscode.workspace.getConfiguration("rite").get<string>("trace.server", "off");
        return v === "off" ? vscode.LogLevel.Off : vscode.LogLevel.Trace;
    }
    refresh(): void {
        const l = TraceChannel.level();
        if (l !== this.logLevel) this.changed.fire((this.logLevel = l));
    }
    private write(message: string | Error): void {
        if (this.logLevel !== vscode.LogLevel.Off) this.out.appendLine(message instanceof Error ? (message.stack ?? message.message) : message);
    }
    trace(message: string): void { this.write(message); }
    debug(message: string): void { this.write(message); }
    info(message: string): void { this.write(message); }
    warn(message: string): void { this.write(message); }
    error(error: string | Error): void { this.write(error); }
    append(value: string): void { this.out.append(value); }
    appendLine(value: string): void { this.out.appendLine(value); }
    replace(value: string): void { this.out.replace(value); }
    clear(): void { this.out.clear(); }
    show(preserveFocus?: boolean): void;
    show(column?: vscode.ViewColumn, preserveFocus?: boolean): void;
    show(a?: boolean | vscode.ViewColumn, b?: boolean): void {
        this.out.show(typeof a === "boolean" ? a : b);
    }
    hide(): void { this.out.hide(); }
    dispose(): void {
        this.changed.dispose();
        this.out.dispose();
    }
}

async function start(): Promise<void> {
    if (client !== undefined || output === undefined) return;
    const bin = await binaryOrWarn(true);
    if (bin === undefined) return;
    const serverOptions: ServerOptions = { command: bin, args: ["lsp"] };
    const clientOptions: LanguageClientOptions = {
        documentSelector: [{ language: "rite" }],
        ...(riteFiles !== undefined ? { synchronize: { fileEvents: riteFiles } } : {}),
        outputChannel: output,
        ...(trace !== undefined ? { traceOutputChannel: trace } : {}),
    };
    // the id "rite" makes the client read its trace level from `rite.trace.server`
    const c = new LanguageClient("rite", "rite language server", serverOptions, clientOptions);
    client = c;
    log(`starting ${bin} lsp`);
    try {
        await c.start();
    } catch (e) {
        log(`the language server didn't start: ${String(e)}`);
        client = undefined;
        await c.dispose().catch(() => {});
        void vscode.window.showErrorMessage(`rite: the language server didn't start (${bin} lsp). See the "rite" output for details.`);
    }
}

async function stop(): Promise<void> {
    const c = client;
    client = undefined;
    if (c === undefined) return;
    try {
        await c.stop(2000);
    } catch (e) {
        log(`stopping the language server: ${String(e)}`);
    }
}

async function restart(): Promise<void> {
    await stop();
    await start();
}

// ---------------------------------------------------------------- run file

async function runFile(): Promise<void> {
    if (!vscode.workspace.isTrusted) {
        void vscode.window.showWarningMessage("rite: running a file needs a trusted workspace.");
        return;
    }
    const doc = vscode.window.activeTextEditor?.document;
    if (doc === undefined || doc.languageId !== "rite") {
        void vscode.window.showWarningMessage("rite: open a .rite file to run it.");
        return;
    }
    if (doc.uri.scheme !== "file") {
        void vscode.window.showWarningMessage("rite: save the file to disk before running it.");
        return;
    }
    if (doc.isDirty && !(await doc.save())) return;
    const bin = await binaryOrWarn();
    if (bin === undefined) return;
    runTerminal?.dispose(); // a new run replaces the last one
    // the program is the terminal's process, so no shell quoting is involved
    runTerminal = vscode.window.createTerminal({
        name: `rite: ${path.basename(doc.uri.fsPath)}`,
        shellPath: bin,
        shellArgs: [doc.uri.fsPath],
        cwd: path.dirname(doc.uri.fsPath),
    });
    runTerminal.show();
}

// ---------------------------------------------------------------- docs

/**
 * The address of the docs server (`http://127.0.0.1:PORT`), starting the one `rite --docs
 * --no-open` this extension owns if it isn't running. rite prints
 * `rite: the docs are at http://127.0.0.1:PORT/index.html` on stderr once it listens. Its stdin
 * is a pipe that stays open: with `--exit-on-stdin-close` the server stops when the pipe closes,
 * which also happens when the extension host dies without `deactivate` (a crash, kill -9).
 */
function docsBase(bin: string): Promise<string> {
    if (docs !== undefined) return docs.base;
    const proc = spawn(bin, ["--docs", "--no-open", "--exit-on-stdin-close"], { stdio: ["pipe", "ignore", "pipe"] });
    const base = new Promise<string>((resolve, reject) => {
        let seen = "";
        const timer = setTimeout(() => reject(new Error("the docs server didn't print its address")), 10000);
        proc.stderr?.setEncoding("utf8");
        proc.stderr?.on("data", (chunk: string) => {
            log(chunk.trimEnd());
            seen += chunk;
            const m = /http:\/\/127\.0\.0\.1:\d+/.exec(seen);
            if (m !== null) {
                clearTimeout(timer);
                resolve(m[0]);
            }
        });
        proc.on("error", (e) => {
            clearTimeout(timer);
            reject(e);
        });
        proc.on("exit", (code, signal) => {
            clearTimeout(timer);
            reject(new Error(`the docs server exited (${signal ?? `code ${String(code)}`})`));
            if (docs?.proc === proc) docs = undefined;
        });
    });
    docs = { proc, base };
    base.catch(() => {
        if (docs?.proc === proc) stopDocs();
    });
    return base;
}

function stopDocs(): void {
    const d = docs;
    docs = undefined;
    if (d !== undefined && d.proc.exitCode === null && d.proc.signalCode === null) d.proc.kill();
}

/** Opens a docs page (`start`, `errors/E120`, ...; the home page by default) in the browser. */
async function openDocs(page?: string): Promise<void> {
    const bin = await binaryOrWarn();
    if (bin === undefined) return;
    let base: string;
    try {
        base = await docsBase(bin);
    } catch (e) {
        void vscode.window.showErrorMessage(`rite: couldn't start the docs: ${e instanceof Error ? e.message : String(e)}`);
        return;
    }
    const p = typeof page === "string" ? page.replace(/^\/+/, "") : "";
    await vscode.env.openExternal(vscode.Uri.parse(`${base}/${p}`));
}

// ---------------------------------------------------------------- explain error

const codePattern = /^E\d{3}$/;

function codeOf(d: vscode.Diagnostic): string | undefined {
    const c = typeof d.code === "object" ? d.code.value : d.code;
    return typeof c === "string" && codePattern.test(c) ? c : undefined;
}

/** The code of the rite diagnostic under the cursor (else on its line), or undefined. */
function codeAtCursor(): string | undefined {
    const editor = vscode.window.activeTextEditor;
    if (editor === undefined || editor.document.languageId !== "rite") return undefined;
    const pos = editor.selection.active;
    const diags = vscode.languages.getDiagnostics(editor.document.uri).filter((d) => codeOf(d) !== undefined);
    const hit = diags.find((d) => d.range.contains(pos)) ?? diags.find((d) => d.range.start.line <= pos.line && pos.line <= d.range.end.line);
    return hit === undefined ? undefined : codeOf(hit);
}

async function explainError(code?: string): Promise<void> {
    let c = typeof code === "string" ? code : codeAtCursor();
    if (c === undefined) {
        c = await vscode.window.showInputBox({
            title: "rite: Explain error",
            prompt: "No rite error under the cursor. Which error code?",
            placeHolder: "E120",
            validateInput: (v) => (/^[Ee]?\d{3}$/.test(v.trim()) ? undefined : "An error code looks like E120"),
        });
        if (c === undefined) return;
    }
    c = c.trim().toUpperCase();
    if (!c.startsWith("E")) c = `E${c}`;
    await openDocs(`errors/${c}`);
}

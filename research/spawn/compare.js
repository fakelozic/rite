import { openSync, readSync, closeSync } from "node:fs";

function procKiB(key) {
    const fd = openSync("/proc/self/status", "r");
    const buf = Buffer.alloc(8192);
    try {
        const n = readSync(fd, buf, 0, buf.length, null);
        const row = buf.toString("ascii", 0, n).split("\n").find(line => line.startsWith(key));
        if (!row) throw new Error("missing " + key + " in " + n + " bytes of process status");
        return Number(row.slice(key.length).trim().split(/\s+/)[0]);
    } finally {
        closeSync(fd);
    }
}

const [op, rawMiB, rawCount, rawWidth, emitter, bytes] = Bun.argv.slice(2);
const count = Number(rawCount), width = Number(rawWidth);
const paddingBytes = Math.max(0, Number(rawMiB) * 1048576 - procKiB("VmRSS:") * 1024);
const blockSize = Number(rawMiB) === 1024 ? 16 * 1048576 : Math.max(1, paddingBytes);
const pad = [];
for (let base = 0; base < paddingBytes; base += blockSize) {
    const block = Buffer.allocUnsafeSlow(Math.min(blockSize, paddingBytes - base));
    for (let at = 0; at < block.length; at += 4096) block[at] = (at / 4096) & 255;
    pad.push(block);
}
const resident = procKiB("VmRSS:");
const samples = [];
const begin = process.hrtime.bigint();
let value = count;
function check(ok) {
    if (!ok) throw new Error("child exit or output mismatch");
}

if (op === "capture") {
    const p = Bun.spawn([emitter, "emit", bytes], { stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const [out, err, code] = await Promise.all([
        new Response(p.stdout).arrayBuffer(), new Response(p.stderr).arrayBuffer(), p.exited,
    ]);
    value = out.byteLength + err.byteLength;
    check(code === 0 && value === Number(bytes) && new Uint8Array(out)[0] === 120 && new Uint8Array(err).at(-1) === 120);
} else {
    for (let first = 0; first < count; first += width) {
        const pending = [];
        for (let i = 0; i < Math.min(count - first, width); i++) {
            const before = process.hrtime.bigint();
            const p = Bun.spawn(["/bin/true"], { stdin: "ignore", stdout: "ignore", stderr: "ignore" });
            if (width === 1) check(await p.exited === 0);
            else pending.push(p.exited);
            samples.push(process.hrtime.bigint() - before);
        }
        check((await Promise.all(pending)).every(code => code === 0));
    }
}
const elapsed = process.hrtime.bigint() - begin;
samples.sort((a, b) => a < b ? -1 : Number(a > b));
const p50 = samples[Math.floor((count - 1) / 2)] ?? "-";
const p95 = samples[Math.ceil(count * 0.95) - 1] ?? "-";
console.log([elapsed, procKiB("VmHWM:"), resident, p50, p95, value, "-"].join("\t"));
// Keep the parent padding live across the measured operations.
if (pad.length && pad[0][0] !== 0) throw new Error("parent padding mismatch");

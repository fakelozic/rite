import * as fs from "node:fs";

const [op, path, rawArg, rawRepeats] = Bun.argv.slice(2);
const arg = Number(rawArg), repeats = Number(rawRepeats);
const data = op.startsWith("save") ? await Bun.file(path).bytes() : null;

function walk(folder) {
    let count = 0;
    for (const entry of fs.readdirSync(folder, { withFileTypes: true })) {
        const p = folder + "/" + entry.name;
        const st = fs.lstatSync(p);
        count++;
        if (st.isDirectory()) count += walk(p);
    }
    return count;
}

let value = 0, elapsed = 0n;
for (let i = 0; i < repeats; i++) {
    const target = "compare-" + i;
    const t = process.hrtime.bigint();
    if (op === "read") {
        value = (await Bun.file(path).bytes()).length;
    } else if (op === "lines") {
        const reader = Bun.file(path).stream().getReader();
        let count = 0, last;
        for (;;) {
            const { done, value: bytes } = await reader.read();
            if (done) break;
            const block = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            for (let at = 0; (at = block.indexOf(10, at)) >= 0; at++) count++;
            if (block.length) last = block[block.length - 1];
        }
        value = count + Number(last !== undefined && last !== 10);
    } else if (op === "small") {
        value = 0;
        for (let j = 0; j < arg; j++) {
            const p = path + "/f" + String(j).padStart(7, "0");
            value += Number((await Bun.file(p).bytes())[79] === 10);
        }
    } else if (op === "walk") {
        value = walk(path);
    } else if (op === "copy") {
        await Bun.write(target, Bun.file(path));
    } else if (op === "save-plain") {
        await Bun.write(target, data);
    } else if (op === "save-durable") {
        const fd = fs.openSync("compare-stage", "wx", 0o600);
        try {
            fs.writeFileSync(fd, data);
            fs.fsyncSync(fd);
        } finally {
            fs.closeSync(fd);
        }
        fs.renameSync("compare-stage", target);
        const directory = fs.openSync(".", fs.constants.O_DIRECTORY);
        try {
            fs.fsyncSync(directory);
        } finally {
            fs.closeSync(directory);
        }
    } else {
        throw new Error(op);
    }
    elapsed += process.hrtime.bigint() - t;
    if (op === "copy" || op.startsWith("save")) {
        value = fs.statSync(target).size;
        fs.unlinkSync(target);
    }
}
const peak = fs.readFileSync("/proc/self/status", "utf8").match(/^VmHWM:\s+(\d+)/m)[1];
console.log([elapsed, peak, value, 0].join("\t"));

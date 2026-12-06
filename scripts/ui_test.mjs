// UI test for the built-in docs, in a headless browser.
// usage: node scripts/ui_test.mjs DOCS_DIR CHROMIUM_PATH [SHOT_DIR]
// Needs `playwright-core` (no browser download); run from a folder where it is installed.
import { chromium } from "playwright-core";
import { readdirSync, statSync } from "node:fs";
import { join, dirname, resolve } from "node:path";

const [docs, exe, shots] = process.argv.slice(2);
let fails = 0;
const fail = (m) => { console.log("FAIL " + m); fails++; };
const ok = (c, m) => { if (!c) fail(m); };

const pages = [];
(function walk(d) {
  for (const n of readdirSync(d)) {
    const p = join(d, n);
    if (statSync(p).isDirectory()) walk(p); else if (n.endsWith(".html")) pages.push(p);
  }
})(docs);

const browser = await chromium.launch({ executablePath: exe, args: ["--no-sandbox"] });
const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 } });
const page = await ctx.newPage();
const errors = [];
page.on("pageerror", (e) => errors.push(e.message));
page.on("console", (m) => { if (m.type() === "error") errors.push(m.text()); });

// every page loads without script errors, and every internal link and #anchor resolves
const ids = new Map();
const links = [];
for (const p of pages) {
  await page.goto("file://" + p);
  const r = await page.evaluate(() => ({
    ids: [...document.querySelectorAll("[id]")].map((e) => e.id),
    links: [...document.querySelectorAll("a[href]")].map((a) => a.getAttribute("href")),
  }));
  ids.set(resolve(p), new Set(r.ids));
  for (const h of r.links) if (!/^https?:/.test(h)) links.push([p, h]);
}
ok(errors.length === 0, "script errors: " + errors.join(" | "));
for (const [p, h] of links) {
  const [file, anchor] = h.split("#");
  const target = file ? resolve(dirname(p), file) : resolve(p);
  if (!ids.has(target)) { fail(`${p}: link ${h} goes nowhere`); continue; }
  if (anchor && !ids.get(target).has(anchor)) fail(`${p}: link ${h}: no #${anchor}`);
}
console.log(`checked ${pages.length} pages and ${links.length} links`);

// search: "/" opens it, typing finds an error code, Enter goes there
await page.goto("file://" + join(docs, "index.html"));
await page.keyboard.press("/");
ok(await page.isVisible("#search-input"), "/ doesn't open search");
await page.keyboard.type("e142");
const first = await page.textContent("#search-results li:first-child a");
ok(first && first.startsWith("E142"), "search for e142 gives: " + first);
if (shots) await page.screenshot({ path: join(shots, "search.png") });
await Promise.all([page.waitForURL(/E142\.html/, { timeout: 5000 }).catch(() => {}), page.keyboard.press("Enter")]);
ok(page.url().endsWith("errors/E142.html"), "Enter goes to " + page.url());
await page.keyboard.press("/");
await page.keyboard.type("zzqqxx");
ok((await page.textContent("#search-results")).includes("Nothing found"), "no 'Nothing found' message");
await page.keyboard.press("Escape");
ok(!(await page.isVisible("#search")), "Escape doesn't close search");

// theme: system -> light -> dark -> system, and it is remembered
await page.click("#theme-btn");
ok((await page.getAttribute("html", "data-theme")) === "light", "theme button doesn't pick light");
await page.click("#theme-btn");
ok((await page.getAttribute("html", "data-theme")) === "dark", "theme button doesn't pick dark");
await page.reload();
ok((await page.getAttribute("html", "data-theme")) === "dark", "theme isn't remembered");
await page.click("#theme-btn");
ok((await page.getAttribute("html", "data-theme")) === null, "theme doesn't go back to system");

// copy button
await ctx.grantPermissions(["clipboard-read", "clipboard-write"]);
await page.click(".ex .copy");
await page.waitForFunction(() => document.querySelector(".ex .copy").textContent !== "Copy", null, { timeout: 3000 }).catch(() => {});
const said = await page.textContent(".ex .copy");
ok(said === "Copied", "copy button says: " + said);
const clip = await page.evaluate(() => navigator.clipboard.readText());
ok(clip.startsWith("fn "), "clipboard holds: " + clip.slice(0, 40));

// phone: the menu opens and closes
await page.setViewportSize({ width: 390, height: 800 });
await page.goto("file://" + join(docs, "reference.html"));
ok(!(await page.isVisible("#side .search-btn")) || !(await page.evaluate(() => document.getElementById("side").classList.contains("open"))), "drawer open at start");
await page.click("#menu-btn");
ok(await page.evaluate(() => document.getElementById("side").classList.contains("open")), "menu button doesn't open the drawer");
if (shots) { await page.waitForTimeout(300); await page.screenshot({ path: join(shots, "phone-menu.png") }); }
await page.keyboard.press("Escape");
ok(!(await page.evaluate(() => document.getElementById("side").classList.contains("open"))), "Escape doesn't close the drawer");
const overflow = await page.evaluate(() => document.documentElement.scrollWidth > window.innerWidth + 1);
ok(!overflow, "the phone page scrolls sideways");

await browser.close();
console.log(fails ? `ui: ${fails} failed` : "ui: all passed");
process.exit(fails ? 1 : 0);

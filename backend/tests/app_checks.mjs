// Quick checks on the website files. Runs on every commit (see .github/workflows/checks.yml).
// node backend/tests/app_checks.mjs
import fs from "node:fs";
import vm from "node:vm";
const root = new URL("../../", import.meta.url).pathname;
let fails = 0;
const ok = (cond, msg) => { if (cond) console.log("pass: " + msg); else { console.log("::error::" + msg); fails++; } };

const html = fs.readFileSync(root + "index.html", "utf8");
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
ok(scripts.length >= 4, `index.html has its scripts (${scripts.length})`);
scripts.forEach((s, i) => {
  try { new vm.Script(s, { filename: `index.html script ${i + 1}` }); ok(true, `script ${i + 1} has no syntax errors`); }
  catch (e) { ok(false, `script ${i + 1}: ${e.message}`); }
});
// The icon layer also squeezes line breaks out of the layout script as it loads, so it has to work on one line too.
const layout = scripts.find((s) => s.includes("LAYOUT v3")) || "";
ok(layout.length > 0, "layout script found");
try { new vm.Script(layout.replace(/\s+/g, " ")); ok(true, "layout script works with its line breaks squeezed out"); }
catch (e) { ok(false, "layout script breaks when squeezed onto one line (missing semicolon?): " + e.message); }
// The app swaps emoji for icons in the page, including inside scripts that load after it.
// An emoji written directly in the backend-link script gets mangled before it runs, so use \u escapes there.
const back = scripts.find((s) => s.includes("NEXT STOP BACKEND LINK")) || "";
ok(back.length > 0, "backend-link script found");
const emoji = back.match(/\p{Extended_Pictographic}/u);
ok(!emoji, "no emoji written directly in the backend-link script" + (emoji ? ` (found ${emoji[0]})` : ""));
ok(/supabaseUrl:\s*"https:\/\//.test(html), "backend address is set");
ok(/vapidPublic:\s*"B[A-Za-z0-9_-]{80,}"/.test(html), "push public key is set");
ok(!/service_role|sb_secret_/.test(html), "no private keys in the app");
ok(html.includes('rel="manifest"'), "app manifest is linked");

const mf = JSON.parse(fs.readFileSync(root + "manifest.webmanifest", "utf8"));
ok(mf.name && mf.icons && mf.icons.length >= 2, "manifest has a name and icons");
for (const ic of mf.icons) ok(fs.existsSync(root + ic.src), `icon exists: ${ic.src}`);
try { new vm.Script(fs.readFileSync(root + "sw.js", "utf8")); ok(true, "sw.js has no syntax errors"); }
catch (e) { ok(false, "sw.js: " + e.message); }
for (const f of ["privacy.html", "terms.html"]) ok(fs.existsSync(root + f), `${f} is there`);

if (fails) { console.log(`${fails} check(s) failed`); process.exit(1); }
console.log("ALL APP CHECKS PASSED");

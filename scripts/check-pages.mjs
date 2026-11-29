// Checks every web/**/index.html: it has the Content-Security-Policy, loads no scripts from other sites,
// has no inline event handlers, and every inline <script> is allowed by a hash in the policy.
// Run: node scripts/check-pages.mjs   (CI runs it before deploying)
import { readFileSync, readdirSync, statSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";

const pages = [];
(function walk(d) { for (const f of readdirSync(d)) { const p = join(d, f); if (statSync(p).isDirectory()) { if (f !== "vendor") walk(p); } else if (f === "index.html") pages.push(p); } })("web");
let bad = 0;
const fail = (p, msg) => { console.error(`${p}: ${msg}`); bad++; };
for (const p of pages) {
  const html = readFileSync(p, "utf8");
  const csp = html.match(/<meta http-equiv="Content-Security-Policy" content="([^"]+)"/)?.[1];
  if (!csp) { fail(p, "no Content-Security-Policy meta tag"); continue; }
  for (const m of html.matchAll(/<script[^>]*\ssrc="([^"]+)"/g)) if (/^(https?:)?\/\//.test(m[1])) fail(p, `loads a script from another site: ${m[1]}`);
  if (/\son[a-z]+\s*=\s*["']/i.test(html.replace(/<script[\s\S]*?<\/script>/g, ""))) fail(p, "has an inline event handler (onclick=...), which the policy blocks");
  for (const m of html.matchAll(/<script(?![^>]*\ssrc=)[^>]*>([\s\S]*?)<\/script>/g)) {
    if (!m[1].trim()) continue;
    const h = "'sha256-" + createHash("sha256").update(m[1], "utf8").digest("base64") + "'";
    if (!csp.includes(h)) fail(p, `inline script not allowed by the policy; add ${h} to script-src`);
  }
}
// scripts that build HTML strings must not add inline handlers either
(function walk(d) { for (const f of readdirSync(d)) { const p = join(d, f); if (statSync(p).isDirectory()) { if (f !== "vendor") walk(p); } else if (f.endsWith(".js")) {
  const js = readFileSync(p, "utf8");
  for (const m of js.matchAll(/<[a-z][^<>]*\son(click|load|error|change|submit|input|mouseover)\s*=\s*["\\]/gi)) fail(p, `builds an inline ${m[1]} handler: ${m[0].slice(0, 60)}`);
} } })("web");
if (bad) { console.error(`${bad} problem(s)`); process.exit(1); }
console.log(`${pages.length} pages OK`);

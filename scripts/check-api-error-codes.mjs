// Static check for the codes on the gateway's /admin/* and /user/* error answers (#845).
// - The code list (packages/mindstone-gateway/src/api-error-codes.ts, API_ERROR_CODES) and the table under "## Error
//   codes" in docs/gateway/API_REFERENCE.md hold the same rows in the same order: each code with its route family and
//   meaning, word for word.
// - Every generic code (GENERIC_CODES) is on the list.
// - Every code the routes write as a literal is on the list: a `code: "..."` in the files that answer /admin and /user
//   (index.ts only from the admin handlers to the end of their helpers, and its service-token and body checks), a
//   refuse helper's code argument, and the audit reason of an admin write's refuse or refused, which is that answer's
//   code (api-error-codes.ts refusalCode).
// - No code is listed that nothing sends: each one is written somewhere in the gateway's or core's source as a quoted
//   literal outside the list itself, or is a generic code.
//   node scripts/check-api-error-codes.mjs             checks the tree
//   node scripts/check-api-error-codes.mjs --selftest  also shows each check failing on a broken copy
// Prints one line per problem; exit 1 when there is one. Ends with "API error codes check passed." only when it
// reached its end.
import { readFileSync, readdirSync, statSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join, relative } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const gw = join(root, "packages/mindstone-gateway/src");
const read = (path) => readFileSync(path, "utf8");

/** The files that answer /admin and /user requests, whole. */
const ROUTE_FILES = ["user-api.ts", "agents-api.ts", "agents-write.ts", "agent-data-routes.ts", "users-agents-api.ts", "usage-ledger.ts", "admin-api.ts", "identity-signature.ts"];
/** index.ts: the parts that answer /admin and /user, each from a line that starts with the first text to the line before the second. */
const INDEX_PARTS = [
  ["function sendJson(", "function sendHtml("],
  ["function sendIdentityRefusal(", "type GatewayRpcRequest = {"],
  ["async function handlePriceTableRequest(", "function normalizeConfirmation("],
  ["async function readAdminBody(", "\n}\n"],
  ["  if (url.pathname === \"/admin\" || url.pathname.startsWith(\"/admin/\")) {", "  if (req.method === \"GET\" && url.pathname === \"/status\") {"],
];

function sourceTree(dirs) {
  const files = [];
  const walk = (dir) => {
    for (const name of readdirSync(dir)) {
      const path = join(dir, name);
      if (statSync(path).isDirectory()) { if (name !== "node_modules" && name !== "dist") walk(path); }
      else if (name.endsWith(".ts") && !name.endsWith(".d.ts")) files.push(path);
    }
  };
  for (const dir of dirs) walk(dir);
  return files;
}

function indexParts(text) {
  return INDEX_PARTS.map(([start, end]) => {
    const from = text.indexOf(start);
    if (from < 0) return { problem: `index.ts: "${start}" not found` };
    const to = text.indexOf(end, from + start.length);
    if (to < 0) return { problem: `index.ts: "${end}" not found after "${start}"` };
    return { text: text.slice(from, to) };
  });
}

/** The list's rows, in order: `  code: { family: "...", meaning: "..." },` one per line. */
function listRows(text) {
  const body = /export const API_ERROR_CODES[^=]*= \{\n([\s\S]*?)\n\};/.exec(text)?.[1];
  if (body === undefined) return { problem: "api-error-codes.ts: API_ERROR_CODES not found" };
  const rows = [];
  for (const line of body.split("\n")) {
    if (!line.trim() || line.trim().startsWith("//")) continue;
    const m = /^ {2}([a-z][a-z0-9_]*): \{ family: "([^"\\]+)", meaning: "([^"\\]+)" \},$/.exec(line);
    if (!m) return { problem: `api-error-codes.ts: a row isn't written as one line: ${line.trim().slice(0, 120)}` };
    rows.push({ code: m[1], family: m[2], meaning: m[3] });
  }
  return { rows };
}

function genericCodes(text) {
  const body = /export const GENERIC_CODES[^=]*= \{\n([\s\S]*?)\n\};/.exec(text)?.[1];
  if (body === undefined) return { problem: "api-error-codes.ts: GENERIC_CODES not found" };
  const extra = [...text.matchAll(/\?\? \(status < 500 \? "([a-z_]+)" : "([a-z_]+)"\)/g)].flatMap((m) => [m[1], m[2]]);
  return { codes: [...new Set([...[...body.matchAll(/: "([a-z_]+)"/g)].map((m) => m[1]), ...extra])] };
}

/** The table under "## Error codes": `| \`code\` | family | meaning |` rows, in order. */
function docRows(text) {
  const at = text.search(/\n## Error codes/);
  if (at < 0) return { problem: "API_REFERENCE.md: no \"## Error codes\" section" };
  const section = text.slice(at + 1).split(/\n## /)[0];
  const rows = [];
  for (const line of section.split("\n")) {
    const m = /^\| `([a-z][a-z0-9_]*)` \| (.+?) \| (.+?) \|$/.exec(line);
    if (m) rows.push({ code: m[1], family: m[2], meaning: m[3] });
  }
  if (rows.length === 0) return { problem: "API_REFERENCE.md: the Error codes section has no code rows" };
  return { rows };
}

/** Literal codes a route writes in this text: `code: "x"`, a refuse helper's code argument, an admin refusal's audit reason. */
function routeLiterals(text) {
  const out = new Set();
  for (const m of text.matchAll(/\bcode: "([a-z][a-z0-9_]*)"/g)) out.add(m[1]);
  for (const m of text.matchAll(/\b(?:refuse|listRefused)\(\d{3}, "([a-z][a-z0-9_]*)"/g)) out.add(m[1]);
  // A refuse or refused call on one line whose body names no code: its audit object's reason is its answer's code.
  for (const line of text.split("\n")) {
    if (!/\brefused?\(/.test(line) || /\bcode: /.test(line)) continue;
    for (const m of line.matchAll(/\breason: "([a-z][a-z0-9_]*)"/g)) out.add(m[1]);
  }
  return out;
}

export function check(files) {
  const problems = [];
  const list = listRows(files.codes);
  const generic = genericCodes(files.codes);
  const doc = docRows(files.doc);
  for (const part of [list, generic, doc]) if (part.problem) problems.push(part.problem);
  if (problems.length) return problems;

  const listed = new Map(list.rows.map((row) => [row.code, row]));
  if (listed.size !== list.rows.length) problems.push("api-error-codes.ts: a code is listed twice");
  // The doc's table and the list: the same rows, in the same order.
  const width = Math.max(list.rows.length, doc.rows.length);
  for (let i = 0; i < width; i += 1) {
    const a = list.rows[i];
    const b = doc.rows[i];
    if (!a || !b || a.code !== b.code || a.family !== b.family || a.meaning !== b.meaning) {
      problems.push(`row ${i + 1}: the list has ${a ? `${a.code} | ${a.family} | ${a.meaning}` : "nothing"}; API_REFERENCE.md has ${b ? `${b.code} | ${b.family} | ${b.meaning}` : "nothing"}`);
      break;
    }
  }
  for (const code of generic.codes) if (!listed.has(code)) problems.push(`the generic code ${code} isn't on the list`);

  // What the routes write.
  const written = new Map();
  const note = (code, where) => { if (!written.has(code)) written.set(code, where); };
  for (const [name, text] of Object.entries(files.routes)) for (const code of routeLiterals(text)) note(code, name);
  for (const part of indexParts(files.index)) {
    if (part.problem) { problems.push(part.problem); continue; }
    for (const code of routeLiterals(part.text)) note(code, "index.ts");
  }
  for (const [code, where] of written) if (!listed.has(code)) problems.push(`${where} sends ${code}, which isn't on the list`);

  // Nothing listed that nothing sends.
  const elsewhere = files.tree.replace(files.codes, "");
  for (const row of list.rows) {
    if (generic.codes.includes(row.code)) continue;
    if (!elsewhere.includes(`"${row.code}"`) && !elsewhere.includes(`\`${row.code}\``)) problems.push(`${row.code} is listed, but no source sends it`);
  }
  return problems;
}

function loadFiles() {
  const tree = sourceTree([gw, join(root, "packages/mindstone-core/src")]);
  return {
    codes: read(join(gw, "api-error-codes.ts")),
    doc: read(join(root, "docs/gateway/API_REFERENCE.md")),
    index: read(join(gw, "index.ts")),
    routes: Object.fromEntries(ROUTE_FILES.map((name) => [name, read(join(gw, name))])),
    tree: tree.map((path) => `// ${relative(root, path)}\n${read(path)}`).join("\n"),
  };
}

const files = loadFiles();
const problems = check(files);
for (const problem of problems) console.log(`FAIL ${problem}`);
if (problems.length) {
  console.log(`API error codes check failed: ${problems.length} problem(s).`);
  process.exit(1);
}
console.log(`ok: ${listRows(files.codes).rows.length} codes, listed in API_REFERENCE.md in the same order, every code the routes write listed, none unsent`);

if (process.argv.includes("--selftest")) {
  const firstRow = /\n {2}([a-z][a-z0-9_]*): \{ family: "[^"]+", meaning: "([^"]+)" \},/.exec(files.codes);
  const breaks = [
    ["a doc row's meaning reworded", { ...files, doc: files.doc.replace(`| \`${firstRow[1]}\` |`, `| \`${firstRow[1]}\` | x |`) }, "row "],
    ["a doc row missing", { ...files, doc: files.doc.replace(new RegExp(`\\n\\| \`${firstRow[1]}\` \\|[^\\n]*`), "") }, "row "],
    ["a code a route sends, not listed", { ...files, routes: { ...files.routes, "user-api.ts": `${files.routes["user-api.ts"]}\nconst x = { code: "selftest_unlisted" };\n` } }, "selftest_unlisted, which isn't on the list"],
    ["an admin refusal's reason, not listed", { ...files, index: files.index.replace("async function handlePriceTableRequest(", "async function handlePriceTableRequest(\n  refuse(400, { error: \"x\" }, { reason: \"selftest_reason\" });") }, "selftest_reason, which isn't on the list"],
    ["a listed code that nothing sends", { ...files, codes: files.codes.replace("export const API_ERROR_CODES: Readonly<Record<string, ApiErrorCodeEntry>> = {\n", "export const API_ERROR_CODES: Readonly<Record<string, ApiErrorCodeEntry>> = {\n  selftest_unsent: { family: \"x\", meaning: \"x\" },\n"), doc: files.doc }, "selftest_unsent is listed, but no source sends it"],
    ["a generic code not listed", { ...files, codes: files.codes.replace('  503: "service_unavailable",', '  503: "selftest_generic",') }, "the generic code selftest_generic isn't on the list"],
  ];
  let bad = 0;
  for (const [name, broken, expect] of breaks) {
    const found = check(broken);
    if (found.some((problem) => problem.includes(expect))) console.log(`ok selftest: ${name} fails`);
    else { bad += 1; console.log(`FAIL selftest: ${name} passes (${found.join("; ") || "no problem found"})`); }
  }
  if (bad) {
    console.log(`API error codes check failed: ${bad} selftest break(s) not caught.`);
    process.exit(1);
  }
}
console.log("API error codes check passed.");

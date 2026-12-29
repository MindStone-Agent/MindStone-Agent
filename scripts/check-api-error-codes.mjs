// Static check for the codes on the gateway's /admin/* and /user/* error answers (#845).
// - The code list (packages/mindstone-gateway/src/api-error-codes.ts, API_ERROR_CODES) and the table under "## Error
//   codes" in docs/gateway/API_REFERENCE.md hold the same rows in the same order: each code with its route family and
//   meaning, word for word.
// - Every generic code (GENERIC_CODES) is on the list.
// - Every code the routes send is on the list. Read from:
//   - the files that answer /admin and /user (ROUTE_FILES), whole, and index.ts from the admin handlers to the request
//     handler (the admin routes, their constants, helpers and body readers), its service-token and identity checks and
//     the /admin and /user dispatch: each `code: "..."`, each code argument of a refuse helper, each listed code in a
//     constant map (`"...": "<code>"`), and each audit reason of a refuse or refused whose body names no code of its
//     own (that reason is the answer's code: api-error-codes.ts refusalCode);
//   - the core and gateway types whose codes a route passes on as they are (CODE_SOURCES): each error class's code
//     argument (a literal, or each literal of a condition), and the Users' agents switch's refusal codes;
//   - the files whose results the routes answer with (CODE_FILES): each `code:` or `reason:` value, less the `unsent`
//     ones a route maps to another code.
// - Every listed code is one a route sends: it is found in one of those places, or it is a generic code. A word
//   quoted anywhere else in the source doesn't count.
//   node scripts/check-api-error-codes.mjs             checks the tree
//   node scripts/check-api-error-codes.mjs --selftest  also shows each check failing on a broken copy
// Prints one line per problem; exit 1 when there is one. Ends with "API error codes check passed." only when it
// reached its end.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const read = (path) => readFileSync(join(root, path), "utf8");
const GW = "packages/mindstone-gateway/src";
const CORE = "packages/mindstone-core/src";

/** The files that answer /admin and /user requests, whole. */
const ROUTE_FILES = ["user-api.ts", "agents-api.ts", "agents-write.ts", "agent-data-routes.ts", "users-agents-api.ts", "usage-ledger.ts", "admin-api.ts", "identity-signature.ts"].map((name) => `${GW}/${name}`);
/** index.ts: the parts that answer /admin and /user, each from the first text to the second. */
const INDEX_PARTS = [
  ["function sendJson(", "function sendHtml("],
  ["function sendIdentityRefusal(", "type GatewayRpcRequest = {"],
  ["async function handlePriceTableRequest(", "async function handleRequest("],
  ["  if (url.pathname === \"/admin\" || url.pathname.startsWith(\"/admin/\")) {", "  if (req.method === \"GET\" && url.pathname === \"/status\") {"],
];
/**
 * Types whose codes the routes pass on as they are: an error class's code argument (the argument at `arg` of each
 * `new <name>(`), or a function's (`<name>(<status>, "<code>"`). `unsent` names codes the type can hold that no route
 * sends, each with why.
 */
const CODE_SOURCES = [
  // Error classes, thrown in core and in index.ts's admin routes: `new <name>(message, "<code>", status)`.
  { files: [`${CORE}/mcp/registry.ts`, `${GW}/index.ts`], name: "McpRegistryError", arg: 1 },
  { files: [`${CORE}/persona/compose.ts`, `${GW}/index.ts`], name: "PersonaComposeError", arg: 1 },
  { files: [`${CORE}/knowledgebase/documents.ts`, `${CORE}/knowledgebase/shared.ts`, `${GW}/index.ts`], name: "KbDocumentError", arg: 1 },
  { files: [`${CORE}/workflow/validate.ts`, `${GW}/index.ts`], name: "WorkflowWriteError", arg: 1 },
  {
    files: [`${CORE}/channels/approval-actions.ts`, `${GW}/index.ts`],
    name: "ApprovalActionError",
    arg: 1,
    // Thrown only when an option is left out. The admin approve (approveAdminCard) always passes them; the /user
    // approve decides a User agent's memory proposals only, which never reach these checks.
    unsent: ["no_config", "no_personas_dir", "no_persona_references", "no_skills_dir", "no_rename_writer"],
  },
  // The Users' agents switch: `refusal(<status>, "<code>", text)`.
  { files: [`${CORE}/multi-user/switch.ts`], name: "refusal", arg: 1, call: "status" },
  // The identity check's refusals: every code of its union.
  { files: [`${GW}/identity-signature.ts`], union: "IdentityRefusalCode" },
  // A code constant index.ts sends on /user (the agent check).
  { files: [`${GW}/index.ts`], constant: "AGENT_UNAVAILABLE_CODE" },
];
/**
 * Files whose results the routes answer with, code for code: skills, the disabled list, skill defaults, the
 * classification reset, updates and the Teams Admin list. Their `code:` and `reason:` values are sent, so each must
 * be listed; `unsent` names a value a route maps to another code before it answers, with why.
 */
const CODE_FILES = [
  // The uninstall route answers invalid_id as not_found (index.ts, DELETE /admin/skills/<id>).
  { file: `${CORE}/skills/artifacts.ts`, unsent: ["invalid_id"] },
  { file: `${CORE}/skills/disabled.ts` },
  { file: `${CORE}/skills/defaults-note.ts` },
  { file: `${GW}/classification-gate.ts` },
  { file: `${GW}/update-apply.ts` },
  { file: `${CORE}/channels/teams-admin-list.ts` },
];

/** A result file's codes: each `code:` or `reason:` value's literals (not a type's indexed name, `X["reason"]`, or a type's union, `code: "a" | "b"`). */
function resultCodes(text) {
  return [...text.matchAll(/\b(?:code|reason): ([^,;}\n]*)/g)].filter((m) => !m[1].includes('["') && !/^"[a-z][a-z0-9_]*"\s*\|/.test(m[1])).flatMap((m) => quoted(m[1]));
}

function indexParts(text) {
  return INDEX_PARTS.map(([start, end]) => {
    const from = text.indexOf(start);
    if (from < 0) return { problem: `index.ts: "${start.trim()}" not found` };
    const to = text.indexOf(end, from + start.length);
    if (to < 0) return { problem: `index.ts: "${end.trim()}" not found after "${start.trim()}"` };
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

const WORD = /^[a-z][a-z0-9_]*$/;
const quoted = (text) => [...text.matchAll(/"([a-z][a-z0-9_]*)"/g)].map((m) => m[1]);

/** The codes a route writes in this text (see the header). */
function routeLiterals(text) {
  const out = new Set();
  // A code in a body (not a type's field: `readonly code: "..."` or `code: "a" | "b"`): a literal, or each literal of
  // a conditional.
  for (const m of text.matchAll(/(?<!readonly )\bcode: ("[a-z][a-z0-9_]*"(?!\s*\|)|(?:[^,}\n|]|\|\|)*\?[^,}\n]*)/g)) for (const word of quoted(m[1])) out.add(word);
  for (const m of text.matchAll(/\b(?:refuse|listRefused)\(\d{3}, "([a-z][a-z0-9_]*)"/g)) out.add(m[1]);
  // The skill defaults note's refusals: `conflict("<code>", text)`.
  for (const m of text.matchAll(/\bconflict\("([a-z][a-z0-9_]*)"/g)) out.add(m[1]);
  // A refusal a helper returns for a route to send (`{ status, error, reason: "<code>" }`), not an audit line.
  for (const line of text.split("\n")) {
    if (!/\berror: /.test(line) || /\bcode: /.test(line) || /appendAdminAudit|audit\(/.test(line) || /\brefused?\(/.test(line)) continue;
    for (const m of line.matchAll(/\breason: ("[a-z][a-z0-9_]*")/g)) for (const word of quoted(m[1])) out.add(word);
  }
  // A constant map of codes (MCP_CLIENT_FAILURE_CODES): `  key: "code",` lines inside a `..._CODES` object.
  for (const m of text.matchAll(/\n(?:export )?const [A-Z_]*_CODES[^=]*= \{\n([\s\S]*?)\n\};/g)) for (const word of [...m[1].matchAll(/: "([a-z][a-z0-9_]*)",/g)].map((x) => x[1])) out.add(word);
  // A refuse or refused call on one line whose body names no code: its audit object's reason is its answer's code.
  for (const line of text.split("\n")) {
    if (!/\brefused?\(/.test(line) || /\bcode: /.test(line)) continue;
    for (const m of line.matchAll(/\breason: ([^,}]*)/g)) for (const word of quoted(m[1])) out.add(word);
  }
  return out;
}

/** The argument at `index` of the call that opens at `open` (the "("), or undefined: strings, templates and nesting kept whole. */
function argumentAt(text, open, index) {
  const args = [];
  let depth = 0, current = "", i = open + 1, quote = null;
  const templates = [];
  for (; i < text.length; i += 1) {
    const c = text[i];
    if (quote) {
      current += c;
      if (c === "\\") { current += text[i + 1] ?? ""; i += 1; continue; }
      if (quote === "`" && c === "$" && text[i + 1] === "{") { templates.push(depth); quote = null; depth += 1; current += "{"; i += 1; continue; }
      if (c === quote) quote = null;
      continue;
    }
    if (c === '"' || c === "'" || c === "`") { quote = c; current += c; continue; }
    if (c === "(" || c === "[" || c === "{") { depth += 1; current += c; continue; }
    if (c === ")" || c === "]" || c === "}") {
      if (depth === 0) { args.push(current); break; }
      depth -= 1;
      current += c;
      if (c === "}" && templates.length && templates[templates.length - 1] === depth) { templates.pop(); quote = "`"; }
      continue;
    }
    if (c === "," && depth === 0) { args.push(current); current = ""; continue; }
    current += c;
  }
  const arg = args[index]?.trim();
  return arg;
}

/** The codes a code source can send: its literal code arguments (or union members, or constant), less its `unsent` ones. */
function sourceCodes(source, text) {
  const codes = new Set();
  if (source.union) {
    const body = new RegExp(`type ${source.union} =([^;]*);`).exec(text)?.[1] ?? "";
    for (const word of quoted(body)) codes.add(word);
  } else if (source.constant) {
    const value = new RegExp(`const ${source.constant} = "([a-z][a-z0-9_]*)"`).exec(text)?.[1];
    if (value) codes.add(value);
  } else {
    const opener = source.call ? new RegExp(`\\b${source.name}\\(\\d{3}, `, "g") : new RegExp(`\\bnew ${source.name}\\(`, "g");
    for (const m of text.matchAll(opener)) {
      const open = m.index + m[0].indexOf("(");
      const arg = source.call ? `"${/"([a-z][a-z0-9_]*)"/.exec(m[0] + text.slice(m.index + m[0].length, m.index + m[0].length + 80))?.[1] ?? ""}"` : argumentAt(text, open, source.arg);
      const literal = arg && /^"([a-z][a-z0-9_]*)"$/.exec(arg)?.[1];
      if (literal) codes.add(literal);
      // A code written as a condition (`a ? "x" : "y"`): each of its literals.
      else if (arg && arg.includes("?")) for (const word of quoted(arg)) codes.add(word);
    }
  }
  for (const code of source.unsent ?? []) codes.delete(code);
  return codes;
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

  // What the routes send.
  const sent = new Map();
  const note = (code, where) => { if (!sent.has(code)) sent.set(code, where); };
  for (const [name, text] of Object.entries(files.routes)) for (const code of routeLiterals(text)) note(code, name);
  for (const part of indexParts(files.index)) {
    if (part.problem) { problems.push(part.problem); continue; }
    for (const code of routeLiterals(part.text)) note(code, "index.ts");
  }
  for (const source of CODE_SOURCES) {
    const label = source.name ?? source.union ?? source.constant;
    const codes = new Set(source.files.flatMap((file) => [...sourceCodes(source, files.sources[file] ?? "")]));
    if (codes.size === 0) problems.push(`${source.files.join(", ")}: no ${label} code found`);
    for (const code of codes) note(code, label);
  }
  for (const entry of CODE_FILES) {
    for (const code of resultCodes(files.codeFiles[entry.file] ?? "")) if (!(entry.unsent ?? []).includes(code)) note(code, entry.file.split("/").pop());
  }
  for (const [code, where] of sent) if (!listed.has(code)) problems.push(`${where} sends ${code}, which isn't on the list`);

  // Nothing listed that no route sends: found above, or generic.
  for (const row of list.rows) {
    if (!sent.has(row.code) && !generic.codes.includes(row.code)) problems.push(`${row.code} is listed, but no route sends it`);
  }
  return problems;
}

function loadFiles() {
  return {
    codes: read(`${GW}/api-error-codes.ts`),
    doc: read("docs/gateway/API_REFERENCE.md"),
    index: read(`${GW}/index.ts`),
    routes: Object.fromEntries(ROUTE_FILES.map((path) => [path.split("/").pop(), read(path)])),
    sources: Object.fromEntries([...new Set(CODE_SOURCES.flatMap((source) => source.files))].map((file) => [file, read(file)])),
    codeFiles: Object.fromEntries(CODE_FILES.map((entry) => [entry.file, read(entry.file)])),
  };
}

const files = loadFiles();
const problems = check(files);
for (const problem of problems) console.log(`FAIL ${problem}`);
if (problems.length) {
  console.log(`API error codes check failed: ${problems.length} problem(s).`);
  process.exit(1);
}
console.log(`ok: ${listRows(files.codes).rows.length} codes, listed in API_REFERENCE.md in the same order; every code the routes send is listed, and every listed code is sent`);

if (process.argv.includes("--selftest")) {
  const firstRow = /\n {2}([a-z][a-z0-9_]*): \{ family: "[^"]+", meaning: "([^"]+)" \},/.exec(files.codes);
  const addRow = (code) => files.codes.replace("export const API_ERROR_CODES: Readonly<Record<string, ApiErrorCodeEntry>> = {\n", `export const API_ERROR_CODES: Readonly<Record<string, ApiErrorCodeEntry>> = {\n  ${code}: { family: "x", meaning: "x" },\n`);
  const dropFromRoutes = (code) => {
    const strip = (text) => text.split(`"${code}"`).join('"selftest_gone"');
    return {
      ...files,
      index: strip(files.index),
      routes: Object.fromEntries(Object.entries(files.routes).map(([name, text]) => [name, strip(text)])),
      sources: Object.fromEntries(Object.entries(files.sources).map(([name, text]) => [name, strip(text)])),
      codeFiles: Object.fromEntries(Object.entries(files.codeFiles).map(([name, text]) => [name, strip(text)])),
    };
  };
  const breaks = [
    ["a doc row's meaning reworded", { ...files, doc: files.doc.replace(`| \`${firstRow[1]}\` |`, `| \`${firstRow[1]}\` | x |`) }, "row "],
    ["a doc row missing", { ...files, doc: files.doc.replace(new RegExp(`\\n\\| \`${firstRow[1]}\` \\|[^\\n]*`), "") }, "row "],
    ["a code a route sends, not listed", { ...files, routes: { ...files.routes, "user-api.ts": `${files.routes["user-api.ts"]}\nconst x = { code: "selftest_unlisted" };\n` } }, "selftest_unlisted, which isn't on the list"],
    ["an admin refusal's reason, not listed", { ...files, index: files.index.replace("async function handlePriceTableRequest(", "async function handlePriceTableRequest(\n  refuse(400, { error: \"x\" }, { reason: \"selftest_reason\" });") }, "selftest_reason, which isn't on the list"],
    ["a constant body's code past the admin handlers, not listed", { ...files, index: files.index.replace('error: CONFIG_UNREADABLE, code: "config_unreadable" }', 'error: CONFIG_UNREADABLE, code: "selftest_constant" }') }, "selftest_constant, which isn't on the list"],
    ["a code map's code, not listed", { ...files, index: files.index.replace('  timeout: "mcp_timeout",', '  timeout: "selftest_mapped",') }, "selftest_mapped, which isn't on the list"],
    ["a core error class's code, not listed", { ...files, sources: { ...files.sources, [`${CORE}/mcp/registry.ts`]: files.sources[`${CORE}/mcp/registry.ts`] + '\nthrow new McpRegistryError(`x ${"y"}, z`, "selftest_core", 400);\n' } }, "selftest_core, which isn't on the list"],
    ["an identity refusal code, not listed", { ...files, sources: { ...files.sources, [`${GW}/identity-signature.ts`]: files.sources[`${GW}/identity-signature.ts`].replace("export type IdentityRefusalCode =", 'export type IdentityRefusalCode =\n  | "selftest_identity"') } }, "selftest_identity, which isn't on the list"],
    ["a Users' agents refusal code, not listed", { ...files, sources: { ...files.sources, [`${CORE}/multi-user/switch.ts`]: `${files.sources[`${CORE}/multi-user/switch.ts`]}\nreturn refusal(409, "selftest_switch", "x");\n` } }, "selftest_switch, which isn't on the list"],
    ["a listed code that nothing sends", { ...files, codes: addRow("selftest_unsent") }, "selftest_unsent is listed, but no route sends it"],
    ["a listed common word that no route sends any more", dropFromRoutes("running"), "running is listed, but no route sends it"],
    ["a listed word no route sends, quoted elsewhere in a route file", (() => { const broken = dropFromRoutes("running"); return { ...broken, index: broken.index.replace("async function handlePriceTableRequest(", 'async function handlePriceTableRequest(\n  // "running" is a word here, not a code\n  const state = "running";') }; })(), "running is listed, but no route sends it"],
    ["a code a core result sends, not listed", { ...files, codeFiles: { ...files.codeFiles, [`${GW}/classification-gate.ts`]: `${files.codeFiles[`${GW}/classification-gate.ts`]}\nconst r = { ok: false, code: "selftest_result", error: "x" };\n` } }, "selftest_result, which isn't on the list"],
    ["a core error class's code written as a condition, not listed", { ...files, sources: { ...files.sources, [`${CORE}/mcp/registry.ts`]: files.sources[`${CORE}/mcp/registry.ts`] + '\nthrow new McpRegistryError("x", busy ? "selftest_cond" : "registry_unreadable", 409);\n' } }, "selftest_cond, which isn't on the list"],
    ["a generic code not listed", { ...files, codes: files.codes.replace('  503: "service_unavailable",', '  503: "selftest_generic",') }, "the generic code selftest_generic isn't on the list"],
  ];
  let bad = 0;
  for (const [name, broken, expect] of breaks) {
    const found = check(broken);
    if (found.some((problem) => problem.includes(expect))) console.log(`ok selftest: ${name} fails`);
    else { bad += 1; console.log(`FAIL selftest: ${name} passes (${found.slice(0, 3).join("; ") || "no problem found"})`); }
  }
  if (bad) {
    console.log(`API error codes check failed: ${bad} selftest break(s) not caught.`);
    process.exit(1);
  }
}
console.log("API error codes check passed.");

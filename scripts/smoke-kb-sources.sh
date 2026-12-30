#!/usr/bin/env bash
set -euo pipefail

# KB external sources smoke (issue #23):
#   1. unit assertions: external-source config parsing (fail-closed), Obsidian
#      wikilink normalization, deterministic HTML extraction
#   2. end-to-end: a KB mixing a LOCAL source + a FOLDER source (Obsidian-ish
#      fixture outside the KB) + a URL source (local stub doc server):
#      ingest -> citations carry provenance (origin path / URL) + sensitivity;
#      search hits preserve citations (AC2); status shows folder mtime
#      staleness AND url refreshMs staleness; re-ingest refreshes; URLs are
#      fetched at INGEST TIME ONLY (fetch counter); recall documents are
#      labeled REFERENCE MATERIAL, not memory (AC3) and carry origin +
#      sensitivity metadata — asserted on a real mock-routed chat turn
#   Binds stub port base+22 — serialize per smoke protocol (no gateway needed).
#
# Staleness (#479), each row with its FAIL id (scripts/smoke-kb-sources-mutation.sh names them):
#   S1  the first status read, straight after the ingest: nothing is stale. The URL source's refreshMs is 60 s, so CLI
#       start-up time between the ingest and the read can't make it stale.
#   S2  the URL source's stored fetchedAt moved 120 s back (past refreshMs): the URL source reads stale.
#   S2b the stored fetchedAt moved 30 s back (inside refreshMs): the URL source still reads indexed.
#   S2c kb.json's refreshMs raised to 600 s, the stored fetchedAt 120 s back: still indexed. With S2 and S2b, no fixed
#       budget in place of refreshMs survives: one under 120 s fails S2c, one at 120 s or more fails S2.
#   S3  a folder file's mtime set 10 s ahead: that file reads stale, the other folder file and the local file don't.
#   S4  a re-ingest refreshes everything.
# Every file the smoke writes is under its own temporary folder, so two runs at once don't share a file.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-kbsrc-smoke.XXXXXX")"
OUT="${TEMP_RUNTIME}/out"
mkdir -p "${OUT}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
STUB_PORT="$((SMOKE_PORT_BASE + 22))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"

cleanup() {
  if [[ -n "${stub_pid:-}" ]]; then
    kill "${stub_pid}" >/dev/null 2>&1 || true
    wait "${stub_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export STUB_DOC_PORT="${STUB_PORT}"

cd "${PROJECT_ROOT}"

echo "== KB external sources smoke test =="

if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi
./scripts/init-runtime.sh >"${OUT}/init.log"

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
KB_DIR="${RUNTIME_DATA}/knowledgebases"
FIXTURES="${TEMP_RUNTIME}/vault"

# --- 1. Unit assertions ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { extractHtmlText, normalizeWikilinks, parseExternalSources } from "./packages/mindstone-core/src/knowledgebase/sources.ts";

// Config parsing fails closed: bad entries dropped, valid ones normalized.
const parsed = parseExternalSources([
  { id: "notes", type: "folder", path: "/tmp/x", sensitivity: "internal" },
  { id: "docs", type: "url", url: "https://example.com/a", refreshMs: 60000 },
  { id: "bad1", type: "url", url: "ftp://nope" },
  { id: "bad2", type: "folder" },
  { type: "url", url: "https://no-id.example" },
  "not-an-object",
]);
assert.equal(parsed.length, 2);
assert.deepEqual(parsed.map((s) => s.id), ["notes", "docs"]);
assert.equal(parsed[0].sensitivity, "internal");
assert.equal(parsed[1].refreshMs, 60000);
assert.deepEqual(parseExternalSources(undefined), []);
assert.deepEqual(parseExternalSources("garbage"), []);

// Obsidian wikilinks: [[X]] -> X, [[X|Y]] -> Y, ![[embed]] -> embed.
assert.equal(normalizeWikilinks("See [[Reactor Notes]] and [[ops/checklist|the checklist]]."), "See Reactor Notes and the checklist.");
assert.equal(normalizeWikilinks("![[diagram.png]] stays textual"), "diagram.png stays textual");
assert.equal(normalizeWikilinks("no links here"), "no links here");

// HTML extraction: title captured, h2 -> sections, script/nav dropped, entities decoded.
const html = "<html><head><title>T &amp; Co</title><style>x{}</style></head><body><nav>menu</nav><h1>Main</h1><p>Intro &quot;quoted&quot;.</p><h2>Alpha</h2><p>Body A</p><script>evil()</script></body></html>";
const extracted = extractHtmlText(html);
assert.equal(extracted.title, "T & Co");
assert.ok(extracted.markdown.includes("# Main"));
assert.ok(extracted.markdown.includes("## Alpha"));
assert.ok(extracted.markdown.includes('Intro "quoted".'));
assert.ok(!extracted.markdown.includes("evil"));
assert.ok(!extracted.markdown.includes("menu"));
// An element with no closing tag is read as text, and a heading keeps its own line.
assert.ok(extractHtmlText("<body><script>kept text<p>after</p></body>").markdown.includes("kept text"));
assert.deepEqual(extractHtmlText("<p>a</p><h1>Big <b>one</b></h1>tail").markdown.split("\n"), ["a", "# Big one", "tail"]);
// A letter whose lowercase is longer ("İ" is two characters lowercased) shifts nothing (#142 review).
const turkish = extractHtmlText("<title>İstanbul Rehberi</title><body><p>İİİİİİİİ İzmir</p><script>var hidden='SCRIPTBODY';</script><p>Giriş</p></body>");
assert.equal(turkish.title, "İstanbul Rehberi");
assert.ok(turkish.markdown.includes("İİİİİİİİ İzmir") && turkish.markdown.includes("Giriş"), turkish.markdown);
assert.ok(!turkish.markdown.includes("SCRIPTBODY") && !turkish.markdown.includes("<"), turkish.markdown);
// A page built to be slow for a backtracking regex is read in linear time (#142 review):
// each of these, about 5 MB, in well under a second.
for (const [what, page] of [
  ["<title>", "<title>".repeat(700_000)],
  ["<body>", "<body>".repeat(800_000)],
  ["<script>", "<script>".repeat(600_000)],
  ["<", "<".repeat(5_000_000)],
  ["<h1>", "<h1>".repeat(1_200_000)],
  ["</title", "<title>" + "</titl".repeat(800_000)],
]) {
  const started = performance.now();
  extractHtmlText(page);
  const took = performance.now() - started;
  assert.ok(took < 1500, `extracting ${what} x N took ${Math.round(took)} ms`);
}
console.log("kb source parsing + wikilink + html extraction unit assertions passed");
TS

# --- 2. End-to-end ---
node scripts/stub-doc-server.mjs >"${OUT}/stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 20); do
  curl -s "${STUB_URL}/_test/state" >/dev/null 2>&1 && break
  sleep 0.25
done
curl -s "${STUB_URL}/_test/state" >/dev/null 2>&1 || { echo "stub-doc never came up" >&2; exit 1; }

# Seed: mock routing + auto-recall, an Obsidian-ish folder fixture OUTSIDE the
# KB, and a KB with one local source + folder & url external sources.
node <<NODE
const { mkdirSync, readFileSync, writeFileSync } = require("node:fs");
const runtime = \`\${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone\`;
const configPath = \`\${runtime}/config.json\`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.session = { mode: "single", defaultSessionKey: "agent:default:main" };
config.memory = { autoRecall: true };
writeFileSync(configPath, \`\${JSON.stringify(config, null, 2)}\n\`);

const vault = \`\${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/vault\`;
mkdirSync(\`\${vault}/ops\`, { recursive: true });
writeFileSync(\`\${vault}/reactor-notes.md\`, [
  "# Reactor Notes",
  "",
  "Vault-level overview of the Zephyr-9 program. See [[ops/quench-checklist|the quench checklist]].",
  "",
  "## Coil Maintenance",
  "",
  "Superconducting coils need quarterly cryo inspection.",
].join("\n"));
writeFileSync(\`\${vault}/ops/quench-checklist.md\`, [
  "# Quench Checklist",
  "",
  "## Emergency Venting",
  "",
  "Vent helium through the north manifold first.",
].join("\n"));

const kb = \`\${runtime}/knowledgebases/fusion\`;
mkdirSync(\`\${kb}/sources\`, { recursive: true });
writeFileSync(\`\${kb}/kb.json\`, JSON.stringify({
  name: "Fusion Ops",
  description: "Fusion program references",
  externalSources: [
    { id: "vault", type: "folder", path: vault, sensitivity: "internal" },
    { id: "guide", type: "url", url: \`http://127.0.0.1:\${process.env.STUB_DOC_PORT}/guide.html\`, sensitivity: "public", refreshMs: 60000 },
  ],
}, null, 2));
writeFileSync(\`\${kb}/sources/local-intro.md\`, [
  "# Program Intro",
  "",
  "## Charter",
  "",
  "The fusion program charter lives here locally.",
].join("\n"));
NODE

MS="./scripts/mindstone"

# Ingest: local + folder + url sources land in one index.
${MS} kb ingest fusion --json > "${OUT}/ingest.json"
grep -q '"sourceCount": 4' "${OUT}/ingest.json"   # local-intro + 2 vault files + 1 url

# S1: the first status read, straight after the ingest. Nothing is stale, and the aggregate counts agree across
# ingest/status/list (Slate #23 QA fix): external sources count everywhere, not just in the per-source matrix.
${MS} kb status fusion --json > "${OUT}/status-1.json"
node - "${OUT}/status-1.json" <<'NODE'
const s = JSON.parse(require("node:fs").readFileSync(process.argv[2], "utf8"));
const fail = (why) => { console.error(`FAIL S1: ${why}`); process.exit(1); };
if (s.sourceCount !== 4) fail(`status sourceCount must be 4 (local+2 folder+1 url), got ${s.sourceCount}`);
if (s.sources.length !== 4) fail(`status matrix must have 4 rows, got ${s.sources.length}`);
const off = s.sources.filter((x) => x.state !== "indexed");
if (off.length) fail(`nothing should be stale immediately after ingest, got ${JSON.stringify(off)}`);
NODE
${MS} kb list --json | node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  const kbs=JSON.parse(d).knowledgebases;
  const fusion=kbs.find((k)=>k.id==="fusion");
  if (!fusion || fusion.sourceCount !== 4) { console.error("list sourceCount must be 4, got", fusion && fusion.sourceCount); process.exit(1); }
})'

INDEX="${KB_DIR}/fusion/index.json"
# Folder entries: virtual path, absolute origin, sensitivity, wikilink stripped.
grep -q '"sourcePath": "folder:vault/reactor-notes.md"' "${INDEX}"
# origin is the resolve()-normalized absolute path (TMPDIR may carry a
# trailing slash the provider normalizes away) — assert on the suffix.
grep -Eq '"origin": "/.*/vault/reactor-notes\.md"' "${INDEX}"
grep -q '"sensitivity": "internal"' "${INDEX}"
if grep -q '\[\[' "${INDEX}"; then echo "wikilinks must be normalized in indexed text" >&2; exit 1; fi
grep -q 'the quench checklist' "${INDEX}"
# URL entry: citation IS the url, title from <title>, fetchedAt recorded, no script text.
grep -q '"sourcePath": "url:guide"' "${INDEX}"
grep -q "\"citation\": \"http://127.0.0.1:${STUB_PORT}/guide.html § Plasma Startup\"" "${INDEX}"
grep -q '"sourceTitle": "Fusion Reactor Field Guide"' "${INDEX}"
grep -q '"fetchedAt"' "${INDEX}"
grep -q '"sensitivity": "public"' "${INDEX}"
if grep -q 'should never be ingested' "${INDEX}"; then echo "script content leaked into index" >&2; exit 1; fi

# AC2: citations + provenance survive SEARCH.
${MS} kb search fusion "plasma torch dampener" --json > "${OUT}/search-url.json"
grep -q "guide.html § Plasma Startup" "${OUT}/search-url.json"
grep -q '"sensitivity": "public"' "${OUT}/search-url.json"
${MS} kb search fusion "cryo inspection coils" --json > "${OUT}/search-folder.json"
grep -q '"citation": "folder:vault/reactor-notes.md § Coil Maintenance"' "${OUT}/search-folder.json"
grep -q '"sensitivity": "internal"' "${OUT}/search-folder.json"

# Refresh policy (#479): the URL source's age is moved by rewriting its stored fetchedAt, never by waiting, so no
# check here depends on how fast the machine is. The status read compares that time with its own clock.
# set_fetched_age MS: every url:guide entry's fetchedAt becomes MS milliseconds before now.
set_fetched_age() {
  node - "${INDEX}" "$1" <<'NODE'
const fs = require("node:fs");
const [path, age] = [process.argv[2], Number(process.argv[3])];
const index = JSON.parse(fs.readFileSync(path, "utf8"));
const urlEntries = index.entries.filter((entry) => entry.sourcePath === "url:guide");
if (!urlEntries.length || urlEntries.some((entry) => typeof entry.fetchedAt !== "string")) {
  console.error("FAIL setup: url:guide has no entries with a stored fetchedAt to move"); process.exit(1);
}
const at = new Date(Date.now() - age).toISOString();
for (const entry of urlEntries) entry.fetchedAt = at;
fs.writeFileSync(path, JSON.stringify(index, null, 2));
NODE
}
# url_state ROW FILE WANT: the url:guide row of a status read in FILE must have the state WANT.
url_state() {
  node - "$2" "$3" "$1" <<'NODE'
const [file, want, row] = process.argv.slice(2);
const s = JSON.parse(require("node:fs").readFileSync(file, "utf8"));
const got = s.sources.find((x) => x.sourcePath === "url:guide")?.state;
if (got !== want) { console.error(`FAIL ${row}: url:guide must read ${want}, got ${got}`); process.exit(1); }
NODE
}
# S2: fetched 120 s ago, past the 60 s refreshMs: stale.
set_fetched_age 120000
${MS} kb status fusion --json > "${OUT}/status-2.json"
url_state S2 "${OUT}/status-2.json" stale
# S2b: fetched 30 s ago, inside refreshMs: still indexed.
set_fetched_age 30000
${MS} kb status fusion --json > "${OUT}/status-2b.json"
url_state S2b "${OUT}/status-2b.json" indexed
# set_refresh_ms MS: the URL source's refreshMs in kb.json becomes MS.
set_refresh_ms() {
  node - "${KB_DIR}/fusion/kb.json" "$1" <<'NODE'
const fs = require("node:fs");
const [path, ms] = [process.argv[2], Number(process.argv[3])];
const kb = JSON.parse(fs.readFileSync(path, "utf8"));
const guide = kb.externalSources.find((source) => source.id === "guide");
if (!guide) { console.error("FAIL setup: kb.json has no guide source"); process.exit(1); }
guide.refreshMs = ms;
fs.writeFileSync(path, JSON.stringify(kb, null, 2));
NODE
}
# S2c: refreshMs 600 s, fetched 120 s ago: still indexed. Then refreshMs goes back to 60 s.
set_refresh_ms 600000
set_fetched_age 120000
${MS} kb status fusion --json > "${OUT}/status-2c.json"
url_state S2c "${OUT}/status-2c.json" indexed
set_refresh_ms 60000
# S3: a folder file's mtime 10 s ahead of its indexed mtime: that file is stale, and nothing else is.
node -e 'const fs = require("node:fs"); const t = new Date(Date.now() + 10000); fs.utimesSync(process.argv[1], t, t);' "${FIXTURES}/reactor-notes.md"
${MS} kb status fusion --json > "${OUT}/status-3.json"
node - "${OUT}/status-3.json" <<'NODE'
const s = JSON.parse(require("node:fs").readFileSync(process.argv[2], "utf8"));
const by = Object.fromEntries(s.sources.map((x) => [x.sourcePath, x.state]));
const fail = (why) => { console.error(`FAIL S3: ${why}`); process.exit(1); };
if (by["folder:vault/reactor-notes.md"] !== "stale") fail(`folder mtime bump must show stale, got ${by["folder:vault/reactor-notes.md"]}`);
if (by["folder:vault/ops/quench-checklist.md"] !== "indexed") fail(`untouched folder file must stay indexed, got ${by["folder:vault/ops/quench-checklist.md"]}`);
if (by["local-intro.md"] !== "indexed") fail(`local source must stay indexed, got ${by["local-intro.md"]}`);
NODE
# S4: with the URL source made stale again, a re-ingest refreshes both.
set_fetched_age 120000
${MS} kb ingest fusion --json > /dev/null
${MS} kb status fusion --json > "${OUT}/status-4.json"
node - "${OUT}/status-4.json" <<'NODE'
const s = JSON.parse(require("node:fs").readFileSync(process.argv[2], "utf8"));
const off = s.sources.filter((x) => x.state !== "indexed");
if (off.length) { console.error(`FAIL S4: re-ingest must refresh everything, still off: ${JSON.stringify(off)}`); process.exit(1); }
NODE

# URLs are fetched at INGEST TIME ONLY: exactly 2 fetches (two ingests) despite
# searches + status calls in between.
FETCHES="$(curl -s "${STUB_URL}/_test/state" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).fetches))')"
test "${FETCHES}" -eq 2

# AC3: recall documents are labeled reference material with provenance — and
# the label reaches a REAL mock-routed chat turn's recall injection.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" MINDSTONE_AGENT_DATA_DIR="${RUNTIME_DATA}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { defaultAgentPaths, discoverKnowledgebaseRecallDocuments, knowledgebasesForTurn } from "@mindstone-agent/core";
const docs = discoverKnowledgebaseRecallDocuments(knowledgebasesForTurn({ config: undefined, paths: defaultAgentPaths(), audience: "owner", components: {} }), { paths: defaultAgentPaths() });
const urlDoc = docs.find((doc) => doc.metadata?.sourcePath === "url:guide")!;
assert.ok(urlDoc, "url source must produce a recall document");
assert.equal(urlDoc.kind, "kb");
assert.ok(urlDoc.title.startsWith("[KB Fusion Ops]"));
assert.ok(urlDoc.text.includes("Reference material (not memory)"), "AC3 label missing");
assert.ok(urlDoc.text.includes("Sensitivity: public"));
assert.equal(urlDoc.metadata?.origin, `http://127.0.0.1:${process.env.STUB_DOC_PORT}/guide.html`);
assert.equal(urlDoc.path, `http://127.0.0.1:${process.env.STUB_DOC_PORT}/guide.html`, "external recall doc path is its origin");
const folderDoc = docs.find((doc) => String(doc.metadata?.sourcePath ?? "").startsWith("folder:vault/reactor-notes"))!;
assert.equal(folderDoc.metadata?.sensitivity, "internal");
console.log("recall-document labeling assertions passed");
TS
${MS} chat --once "How do I handle plasma startup and the dampener checklist on the Zephyr-9?" > "${OUT}/chat.log"
grep -rq 'memory_recall_injected' "${RUNTIME_DATA}/transcripts/"
# A KB-sourced document (external url source) was among the injected hits.
# (The injected doc TEXT — which carries the reference-material label proven
# above — is transient prompt context and deliberately not persisted.)
grep -rq 'kb:fusion' "${RUNTIME_DATA}/transcripts/"

echo "KB external sources smoke test passed."

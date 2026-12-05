#!/usr/bin/env bash
# The memory index (#317): index search over every row (FTS5 for words, the float32 vector copy for
# meaning), indexing on every write, and the database as a rebuildable index of files and transcripts.
#   Units (no gateway):
#   I1. Past the old 5,000-row window: the oldest of 6,001 rows is found by its words and by its date,
#       through auto-recall and through the memory search tool.
#   I2. A store from before the index (no search tables) is indexed on its first open and found; a second
#       open adds nothing; a build cut off part way is finished by the next open; a process killed while
#       building leaves a store the next open completes.
#   I3. `memory rebuild` gives the same index: chunks per kind and a sample query's top hits (words and
#       meaning) are the same, from a damaged index and from no database at all; vectors are kept; a
#       deleted memory file's source goes; a missing transcript folder is refused when transcripts are held.
#   I4. The doctor counts a memory file that isn't indexed, as a count (no name, no text), and passes once
#       it is indexed.
#   I5. The same top hits without sqlite-vec (vectors compared in JS) and without FTS5 (every row read);
#       sqlite-vec is loaded here.
#   Gateway (mock model, stub embedder):
#   G1. autoRecall false with an embedder: a turn is embedded after the reply, not before it (the embedder
#       takes 3 s; the reply doesn't), and found by vector search.
#   G2. An approved memory write is found by its words at once, before any turn.
#   G3. No embedder (memory skipped), autoRecall false: a turn is indexed by its words, with no vector and
#       no request to an embedder.
# Binds gateway port base+71 and a stub embedder on base+72; serialize per smoke protocol. Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-memory-index-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 71))"
export STUB_PORT="$((SMOKE_PORT_BASE + 72))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export INDEX_TOKEN="memory-index-smoke-service-token" INDEX_ADMIN_TOKEN="memory-index-smoke-admin-token"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL MINDSTONE_SQLITE_VEC_EXTENSION SQLITE_VEC_EXTENSION MINDSTONE_MEMORY_FTS || true
export EMBEDDER_BASE_URL="http://127.0.0.1:${STUB_PORT}/v1"
export OLLAMA_EMBEDDER_BASE_URL="${EMBEDDER_BASE_URL}" OLLAMA_BASE_URL="http://127.0.0.1:${STUB_PORT}"
export STUB_LOG="${TEMP_RUNTIME}/stub.log" STUB_DELAY="${TEMP_RUNTIME}/stub.delay"
cd "${PROJECT_ROOT}"
echo "== Memory index smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# The shared test embedder: a hashed bag of words (texts sharing words are near), the same in the stub and in-process.
cat >"${TEMP_RUNTIME}/embed.mjs" <<'JS'
export const DIMS = 32;
export function embed(text) {
  const vector = new Array(DIMS).fill(0);
  for (const word of String(text).toLowerCase().split(/[^a-z0-9]+/)) {
    if (word.length < 3) continue;
    let hash = 2166136261;
    for (const char of word) hash = Math.imul(hash ^ char.charCodeAt(0), 16777619) >>> 0;
    vector[hash % DIMS] += 1;
  }
  vector[DIMS - 1] += 0.01;
  return vector;
}
// The spec the gateway records for "ollama:stub-embed".
export const provider = { id: "ollama", model: "stub-embed", embedTexts: async (texts) => texts.map(embed) };
JS

# --- Units. A failure is reported at the end, after the gateway checks have run too.
units_failed=""
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
import {
  backfillSqliteMemoryIndex, backfillSqliteMemoryEmbeddings, rebuildSqliteMemoryIndex, sqliteMemoryIndexCoverage, getSqliteMemoryIndexStats,
  runtimePathsFromEnv, sqliteMemoryDatabasePath, SqliteMemoryRecallProvider, recallMindStoneMemory, runMemorySearch,
} from "./packages/mindstone-core/dist/index.js";
const { provider: embedder } = await import(path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "embed.mjs"));
const bad = [];
const tmp = (label) => fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), `msi-${label}-`));
const pathsAt = (root) => runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root });
const source = { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" };
const entry = (id, text, at, role = "user") => JSON.stringify({ id, sessionKey: "agent:console:console:admin:conv-idx", agentId: "default", role, text, timestamp: at, source });
const config = { memory: { vectorStore: "sqlite-vec" } };
const ids = (hits) => hits.map((hit) => hit.chunkId);

// I1. 6,001 rows; the oldest holds the fact. The window kept the newest 5,000.
const root1 = tmp("window");
const paths1 = pathsAt(root1);
fs.mkdirSync(paths1.transcriptDir, { recursive: true });
const lines1 = [entry("old", "The pelican vault phrase is OLDFACT-9154", "2026-01-05T10:00:00.000Z")];
for (let i = 1; i <= 6000; i += 1) lines1.push(entry(`f${i}`, `filler ${i} about the weekly report and the weather`, new Date(Date.UTC(2026, 10, 1) + i * 60_000).toISOString()));
fs.writeFileSync(path.join(paths1.transcriptDir, "window.jsonl"), lines1.join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths1, config });
const sqlite1 = new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths1) });
const recall1 = await recallMindStoneMemory({ agentId: "default", entries: [{ id: "q", sessionKey: "s", agentId: "default", role: "user", text: "what is the pelican vault phrase?", timestamp: new Date().toISOString() }], provider: sqlite1 });
if (!recall1?.hits.some((hit) => hit.text.includes("OLDFACT-9154"))) bad.push("I1 auto-recall by words did not find the oldest of 6,001 rows: " + JSON.stringify(recall1?.hits.map((h) => h.text)));
const tool1 = (params) => runMemorySearch(params, { provider: () => sqlite1, documents: () => [], timeZone: "UTC", now: () => new Date("2026-12-01T00:00:00Z") }).then((r) => r.content[0].text);
let text = await tool1({ query: "pelican vault" });
if (!text.includes("OLDFACT-9154")) bad.push("I1 the search tool by words did not find the oldest of 6,001 rows: " + text.slice(0, 300));
text = await tool1({ kind: "conversation", since: "2026-01-05", until: "2026-01-05" });
if (!text.includes("OLDFACT-9154")) bad.push("I1 the search tool by date did not find the oldest of 6,001 rows: " + text.slice(0, 300));
text = await tool1({ query: "pelican", since: "2026-01-01", until: "2026-01-31" });
if (!text.includes("OLDFACT-9154")) bad.push("I1 the search tool by words and date did not find the oldest row: " + text.slice(0, 300));
// Auto-recall by meaning, after the rows are embedded: the vector path reaches it too.
await backfillSqliteMemoryEmbeddings({ paths: paths1, provider: embedder, batchSize: 512 });
const meaning1 = new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths1), embeddingProvider: embedder });
const recall1v = await recallMindStoneMemory({ agentId: "default", entries: [{ id: "q", sessionKey: "s", agentId: "default", role: "user", text: "pelican vault phrase", timestamp: new Date().toISOString() }], provider: meaning1 });
const top1v = recall1v?.hits.find((hit) => hit.text.includes("OLDFACT-9154"));
if (!top1v || top1v.metadata?.recallMode !== "embedding") bad.push("I1 auto-recall by meaning did not find the oldest row by its vector: " + JSON.stringify(recall1v?.hits.map((h) => [h.text.slice(0, 40), h.metadata?.recallMode])));
fs.rmSync(root1, { recursive: true, force: true });

// I2. A store from before the index: the same tables less the search index.
const root2 = tmp("legacy");
const paths2 = pathsAt(root2);
fs.mkdirSync(paths2.transcriptDir, { recursive: true });
const lines2 = [entry("l0", "LEGACY-ROW the heron map is under the third stone", "2026-02-01T10:00:00.000Z")];
for (let i = 1; i <= 2500; i += 1) lines2.push(entry(`l${i}`, `LEGACY-ROW ${i} ordinary note`, new Date(Date.UTC(2026, 1, 2) + i * 60_000).toISOString()));
fs.writeFileSync(path.join(paths2.transcriptDir, "legacy.jsonl"), lines2.join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths2, config });
const db2path = sqliteMemoryDatabasePath(paths2);
const raw = (sql) => { const db = new DatabaseSync(db2path); try { return db.prepare(sql).all(); } finally { db.close(); } };
const exec = (sql) => { const db = new DatabaseSync(db2path); try { db.exec(sql); } finally { db.close(); } };
const makeLegacy = () => exec("DROP TRIGGER IF EXISTS memory_chunks_search_delete; DROP TABLE IF EXISTS memory_fts; DROP TABLE IF EXISTS memory_search;");
const tableCount = (name) => raw(`SELECT count(*) AS n FROM sqlite_master WHERE name = '${name}'`)[0].n;
// Each open in a process of its own: a process checks a store once.
const openInChild = (env = {}) => JSON.parse(execFileSync(process.execPath, ["--input-type=module", "-e", `
  import { SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
  const hits = await new SqliteMemoryRecallProvider({ databasePath: ${JSON.stringify(db2path)} }).search({ text: "heron map third stone", limit: 3 });
  console.log(JSON.stringify(hits.map((h) => h.text)));
`], { env: { ...process.env, ...env }, encoding: "utf8" }));
makeLegacy();
if (tableCount("memory_search") !== 0) bad.push("I2 control: the legacy store still has its search table");
let found2 = openInChild();
const chunks2 = raw("SELECT count(*) AS n FROM memory_chunks")[0].n;
if (!found2.some((t) => t.includes("heron map"))) bad.push("I2 the first open of a store from before the index did not find its row: " + JSON.stringify(found2));
if (raw("SELECT count(*) AS n FROM memory_search")[0].n !== chunks2) bad.push(`I2 the first open did not index every chunk: ${raw("SELECT count(*) AS n FROM memory_search")[0].n} of ${chunks2}`);
const idsBefore = raw("SELECT group_concat(id) AS ids FROM (SELECT id FROM memory_search ORDER BY id)")[0].ids;
openInChild();
if (raw("SELECT group_concat(id) AS ids FROM (SELECT id FROM memory_search ORDER BY id)")[0].ids !== idsBefore) bad.push("I2 a second open changed the search index (not idempotent)");
// Cut off part way: the first batches committed, the rest not (the oldest row among the missing ones).
exec("DELETE FROM memory_fts WHERE rowid IN (SELECT id FROM memory_search WHERE id % 3 <> 0 OR chunk_id LIKE '%:l0#0'); DELETE FROM memory_search WHERE id % 3 <> 0 OR chunk_id LIKE '%:l0#0';");
found2 = openInChild();
if (!found2.some((t) => t.includes("heron map")) || raw("SELECT count(*) AS n FROM memory_search")[0].n !== chunks2) bad.push("I2 an index build cut off part way was not finished by the next open: " + raw("SELECT count(*) AS n FROM memory_search")[0].n + " of " + chunks2);
// A process killed while it builds: whatever it committed, the next open completes the index.
makeLegacy();
const child = spawn(process.execPath, ["--input-type=module", "-e", `
  import { SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
  await new SqliteMemoryRecallProvider({ databasePath: ${JSON.stringify(db2path)} }).search({ text: "heron", limit: 1 });
`], { stdio: "ignore" });
const exited = new Promise((resolve) => child.on("exit", resolve));
await new Promise((resolve) => setTimeout(resolve, 150));
child.kill("SIGKILL");
await exited;
found2 = openInChild();
if (!found2.some((t) => t.includes("heron map")) || raw("SELECT count(*) AS n FROM memory_search")[0].n !== chunks2) bad.push("I2 after a process was killed while building the index, the next open did not complete it");
// The search rows follow the chunks: a source's delete (cascade) takes its rows and its words.
exec("PRAGMA foreign_keys = ON; DELETE FROM memory_sources WHERE id LIKE 'transcript:legacy.jsonl:l0'");
if (raw("SELECT count(*) AS n FROM memory_search WHERE chunk_id LIKE '%:l0#0'")[0].n !== 0) bad.push("I2 a deleted source's search row was left behind");
if (openInChild().some((t) => t.includes("heron map"))) bad.push("I2 a deleted source is still found by its words");
fs.rmSync(root2, { recursive: true, force: true });

// I3. Rebuild from files gives the same index.
const root3 = tmp("rebuild");
const paths3 = pathsAt(root3);
fs.mkdirSync(paths3.transcriptDir, { recursive: true });
fs.mkdirSync(paths3.memoryDir, { recursive: true });
fs.mkdirSync(paths3.journalDir, { recursive: true });
fs.writeFileSync(path.join(paths3.memoryDir, "garnet_note.md"), "# Garnet note\n\nREBUILD-PROBE the garnet ledger sits in the blue cabinet\n");
fs.writeFileSync(path.join(paths3.memoryDir, "gone_note.md"), "# Gone note\n\nREBUILD-PROBE a note that will be deleted from disk\n");
fs.writeFileSync(path.join(paths3.journalDir, "2026-03-04.md"), "# Journal\n\nREBUILD-PROBE journal about the garnet ledger\n");
fs.writeFileSync(path.join(paths3.transcriptDir, "r.jsonl"), Array.from({ length: 400 }, (_, i) => entry(`r${i}`, `REBUILD-PROBE turn ${i} ${i % 7 === 0 ? "garnet ledger" : "plain"} words`, new Date(Date.UTC(2026, 2, 1) + i * 60_000).toISOString(), i % 2 ? "assistant" : "user")).join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths3, config });
await backfillSqliteMemoryEmbeddings({ paths: paths3, provider: embedder });
const db3path = sqliteMemoryDatabasePath(paths3);
const q3 = (sql) => { const db = new DatabaseSync(db3path); try { return db.prepare(sql).all(); } finally { db.close(); } };
const snapshot = async () => ({
  perKind: JSON.stringify(q3("SELECT kind, count(*) AS n FROM memory_chunks GROUP BY kind ORDER BY kind")),
  searchRows: q3("SELECT count(*) AS n FROM memory_search")[0].n,
  embedded: q3("SELECT count(*) AS n FROM memory_search WHERE embedding IS NOT NULL")[0].n,
  words: ids(await new SqliteMemoryRecallProvider({ databasePath: db3path }).search({ text: "garnet ledger blue cabinet", limit: 10 })).join(","),
  meaning: ids(await new SqliteMemoryRecallProvider({ databasePath: db3path, embeddingProvider: embedder }).search({ text: "garnet ledger blue cabinet", limit: 10 })).join(","),
});
const before3 = await snapshot();
if (!before3.words || !before3.meaning || before3.embedded === 0) bad.push("I3 control: the sample queries found nothing: " + JSON.stringify(before3));
// Damage the index: words and search rows gone, a stray source added.
{ const db = new DatabaseSync(db3path); db.exec("INSERT INTO memory_fts (memory_fts) VALUES ('delete-all'); DELETE FROM memory_search; INSERT INTO memory_sources (id, kind, content_hash, updated_at) VALUES ('memory:stray.md', 'custom', 'x', '2026-01-01');"); db.close(); }
const rebuilt3 = rebuildSqliteMemoryIndex({ paths: paths3, config });
const after3 = await snapshot();
for (const key of Object.keys(before3)) if (before3[key] !== after3[key]) bad.push(`I3 rebuild changed ${key}: ${before3[key]} -> ${after3[key]}`);
if (rebuilt3.sourcesRemoved !== 1 || q3("SELECT count(*) AS n FROM memory_sources WHERE id = 'memory:stray.md'")[0].n !== 0) bad.push("I3 rebuild kept a source no file produces: " + JSON.stringify(rebuilt3));
if (rebuilt3.chunkEmbeddingsKept !== before3.embedded) bad.push(`I3 rebuild kept ${rebuilt3.chunkEmbeddingsKept} vectors of ${before3.embedded}`);
// From no database at all: the same rows per kind and the same top hits by words.
const copy3 = tmp("rebuild-copy");
fs.cpSync(root3, copy3, { recursive: true });
const pathsCopy = pathsAt(copy3);
fs.rmSync(path.dirname(sqliteMemoryDatabasePath(pathsCopy)), { recursive: true, force: true });
rebuildSqliteMemoryIndex({ paths: pathsCopy, config });
let perKindCopy = "no database";
let wordsCopy = "no database";
if (fs.existsSync(sqliteMemoryDatabasePath(pathsCopy))) {
  const dbCopy = new DatabaseSync(sqliteMemoryDatabasePath(pathsCopy));
  perKindCopy = JSON.stringify(dbCopy.prepare("SELECT kind, count(*) AS n FROM memory_chunks GROUP BY kind ORDER BY kind").all());
  dbCopy.close();
  wordsCopy = ids(await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(pathsCopy) }).search({ text: "garnet ledger blue cabinet", limit: 10 })).join(",");
}
if (perKindCopy !== before3.perKind || wordsCopy !== before3.words) bad.push(`I3 a rebuild with no database differs: ${perKindCopy} / ${wordsCopy} vs ${before3.perKind} / ${before3.words}`);
fs.rmSync(copy3, { recursive: true, force: true });
// A memory file deleted on disk: its source goes with the rebuild.
fs.rmSync(path.join(paths3.memoryDir, "gone_note.md"));
rebuildSqliteMemoryIndex({ paths: paths3, config });
if (q3("SELECT count(*) AS n FROM memory_sources WHERE path LIKE '%gone_note.md'")[0].n !== 0) bad.push("I3 a deleted memory file's source survived the rebuild");
// A missing transcript folder while transcripts are held: refused, nothing changed.
fs.renameSync(paths3.transcriptDir, `${paths3.transcriptDir}.away`);
const held3 = q3("SELECT count(*) AS n FROM memory_sources WHERE id LIKE 'transcript:%'")[0].n;
let refused3 = false;
try { rebuildSqliteMemoryIndex({ paths: paths3, config }); } catch (error) { refused3 = /transcript folder is missing/.test(String(error)); }
if (!refused3 || q3("SELECT count(*) AS n FROM memory_sources WHERE id LIKE 'transcript:%'")[0].n !== held3) bad.push("I3 a rebuild with the transcript folder missing was not refused");
fs.renameSync(`${paths3.transcriptDir}.away`, paths3.transcriptDir);

// I5. Without sqlite-vec, and without FTS5: the same top hits (each in a process of its own, as the setting is read per process).
if (getSqliteMemoryIndexStats(paths3).vectorBackend !== "sqlite-vec") bad.push("I5 sqlite-vec is not loaded: " + JSON.stringify(getSqliteMemoryIndexStats(paths3).sqliteVec));
const hitsInChild = (env) => execFileSync(process.execPath, ["--input-type=module", "-e", `
  import { SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
  const { provider } = await import(${JSON.stringify(path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "embed.mjs"))});
  const at = ${JSON.stringify(db3path)};
  const words = await new SqliteMemoryRecallProvider({ databasePath: at }).search({ text: "garnet ledger blue cabinet", limit: 10 });
  const meaning = await new SqliteMemoryRecallProvider({ databasePath: at, embeddingProvider: provider }).search({ text: "garnet ledger blue cabinet", limit: 10 });
  console.log(JSON.stringify({ words: words.map((h) => h.chunkId).join(","), meaning: meaning.map((h) => h.chunkId).join(",") }));
`], { env: { ...process.env, ...env }, encoding: "utf8" });
const withBoth = JSON.parse(hitsInChild({}));
const noVec = JSON.parse(hitsInChild({ MINDSTONE_SQLITE_VEC_EXTENSION: "off" }));
const noFts = JSON.parse(hitsInChild({ MINDSTONE_MEMORY_FTS: "off" }));
if (!withBoth.meaning || noVec.meaning !== withBoth.meaning) bad.push(`I5 vector hits differ without sqlite-vec: ${noVec.meaning} vs ${withBoth.meaning}`);
if (!withBoth.words || noFts.words !== withBoth.words) bad.push(`I5 word hits differ without FTS5: ${noFts.words} vs ${withBoth.words}`);
fs.rmSync(root3, { recursive: true, force: true });

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- I4. The doctor, on this runtime's own config.
node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8")); c.memory = { vectorStore: "sqlite-vec", autoRecall: false }; fs.writeFileSync(p, JSON.stringify(c, null, 2));'
node --input-type=module <<'JS' || fail "I4 doctor checks (see above)"
import fs from "node:fs";
import path from "node:path";
import { backfillSqliteMemoryIndex, getMindStoneDoctorReport, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js";
const paths = runtimePathsFromEnv();
const bad = [];
fs.mkdirSync(paths.memoryDir, { recursive: true });
fs.writeFileSync(path.join(paths.memoryDir, "indexed_note.md"), "# Indexed\n\nDOCTOR-PROBE indexed\n");
backfillSqliteMemoryIndex({ paths, config: { memory: { vectorStore: "sqlite-vec" } } });
const coverage = () => getMindStoneDoctorReport().checks.find((check) => check.id === "memory.sqlite.coverage");
let check = coverage();
if (check?.severity !== "pass") bad.push("I4 control: an index holding every file should pass: " + JSON.stringify(check));
// A file written on disk outside the gateway, with a telling name and text.
fs.writeFileSync(path.join(paths.memoryDir, "private_salary_review.md"), "# Private\n\nDOCTOR-PROBE salary figure 98765\n");
check = coverage();
const detail = JSON.stringify(check);
if (check?.severity !== "warn" || !detail.includes("memory files: 1 not indexed")) bad.push("I4 an unindexed memory file was not counted: " + detail);
if (/private_salary|98765|DOCTOR-PROBE/.test(detail)) bad.push("I4 the doctor named the file or showed its text: " + detail);
backfillSqliteMemoryIndex({ paths, config: { memory: { vectorStore: "sqlite-vec" } } });
if (coverage()?.severity !== "pass") bad.push("I4 once indexed, the check should pass: " + JSON.stringify(coverage()));
fs.rmSync(path.join(paths.memoryDir, "private_salary_review.md"));
fs.rmSync(path.join(paths.memoryDir, "indexed_note.md"));
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("doctor ok");
JS

# --- Gateway. The stub embedder answers after STUB_DELAY ms and logs each request's texts.
echo 0 >"${STUB_DELAY}"
: >"${STUB_LOG}"
node --input-type=module <<'JS' >"${TEMP_RUNTIME}/stub.out" 2>&1 &
import fs from "node:fs";
import { createServer } from "node:http";
const { embed } = await import(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/embed.mjs");
createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"); } catch {}
    const input = Array.isArray(body.input) ? body.input : body.input === undefined ? [] : [body.input];
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ url: req.url, input }) + "\n");
    const delay = Number(fs.readFileSync(process.env.STUB_DELAY, "utf8")) || 0;
    setTimeout(() => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: input.map((text, index) => ({ object: "embedding", index, embedding: embed(text) })), model: body.model }));
    }, delay);
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");
JS
stub_pid=$!
for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:${STUB_PORT}/ready" && break; sleep 0.25; done
: >"${STUB_LOG}"

node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "INDEX_TOKEN" }, admin: { tokenEnv: "INDEX_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "index" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
// G1: automatic recall off, an embedder on.
c.memory = { vectorStore: "sqlite-vec", autoRecall: false, embeddingProvider: "ollama:stub-embed" };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { runtimePathsFromEnv, sqliteMemoryDatabasePath, SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const { provider: embedder } = await import(root + "/embed.mjs");
const paths = runtimePathsFromEnv();
const databasePath = sqliteMemoryDatabasePath(paths);
const configPath = `${root}/mindstone/config.json`;
const setConfig = (change) => { const c = JSON.parse(fs.readFileSync(configPath, "utf8")); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
const auth = { authorization: `Bearer ${process.env.INDEX_TOKEN}` };
const admin = { ...auth, "x-mindstone-admin-token": process.env.INDEX_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
let n = 0;
async function chat(text) {
  n += 1;
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "x-mindstone-conversation-id": `idx-${n}` }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${n}: ${res.status} ${raw.slice(0, 200)}`);
}
// The gateway writes meanwhile: wait for its lock, as it does.
const query = (sql, ...params) => { if (!fs.existsSync(databasePath)) return []; const db = new DatabaseSync(databasePath); try { db.exec("PRAGMA busy_timeout = 5000"); return db.prepare(sql).all(...params); } finally { db.close(); } };
const waitFor = async (check, ms = 15000) => { const end = Date.now() + ms; while (Date.now() < end) { if (check()) return true; await new Promise((r) => setTimeout(r, 200)); } return check(); };
const stubRequests = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));

// G1. The embedder takes 3 s: the reply doesn't wait for it.
fs.writeFileSync(process.env.STUB_DELAY, "3000");
const began = Date.now();
await chat("G1-TURN the cobalt lantern stands by the north gate");
const replyMs = Date.now() - began;
if (replyMs >= 2500) bad.push(`G1 the reply waited for the turn's embedding (${replyMs} ms with a 3 s embedder)`);
const embedded = await waitFor(() => query("SELECT 1 FROM memory_chunks c JOIN memory_search s ON s.chunk_id = c.chunk_id WHERE c.text LIKE '%G1-TURN%' AND c.embedding_json IS NOT NULL AND s.embedding IS NOT NULL AND s.spec = 'ollama:stub-embed'").length > 0);
if (!embedded) bad.push("G1 with autoRecall false and an embedder, the turn was not embedded: " + JSON.stringify(query("SELECT chunk_id, embedding_json IS NOT NULL AS e FROM memory_chunks WHERE text LIKE '%G1-TURN%'")));
fs.writeFileSync(process.env.STUB_DELAY, "0");
const g1 = await new SqliteMemoryRecallProvider({ databasePath, embeddingProvider: embedder }).search({ text: "cobalt lantern north gate", limit: 3 });
if (!g1.some((hit) => hit.text.includes("G1-TURN") && hit.metadata?.recallMode === "embedding")) bad.push("G1 the turn was not found by vector search: " + JSON.stringify(g1.map((h) => [h.text.slice(0, 40), h.metadata?.recallMode])));

// G2. An approved memory write is found at once: no turn in between.
const actions = path.join(root, "mindstone/approvals/actions.json");
fs.mkdirSync(path.dirname(actions), { recursive: true });
const approvalId = "cccccccc-0000-4000-8000-000000000317";
fs.writeFileSync(actions, JSON.stringify({ actions: [{ id: approvalId, kind: "memory_write", summary: "note", createdAt: "2026-12-01T00:00:00.000Z", status: "pending", memory: { path: "notes/g2_saffron.md", content: "# Saffron\n\nG2-MEMORY the saffron kite code is 4417" } }] }, null, 2));
const approved = await fetch(`${process.env.BASE}/admin/approvals/${approvalId}/approve`, { method: "POST", headers: admin, body: "{}" });
if (approved.status !== 200) bad.push(`G2 the approve failed: ${approved.status} ${await approved.text()}`);
const g2 = await new SqliteMemoryRecallProvider({ databasePath }).search({ text: "saffron kite code", limit: 3 });
if (!g2.some((hit) => hit.text.includes("G2-MEMORY"))) bad.push("G2 an approved memory write was not found by its words at once: " + JSON.stringify(g2.map((h) => h.text.slice(0, 40))));

// G3. Memory skipped: no embedder. The turn is indexed by its words only, and nothing reaches the embedder.
setConfig((c) => { c.memory = { vectorStore: "sqlite-vec", autoRecall: false, skipped: true }; });
await new Promise((r) => setTimeout(r, 1500));
const requestsBefore = stubRequests().length;
await chat("G3-TURN the amber falcon nests in the old mill");
const indexed = await waitFor(() => query("SELECT 1 FROM memory_chunks WHERE text LIKE '%G3-TURN%'").length > 0);
if (!indexed) bad.push("G3 with no embedder and autoRecall false, the turn was not indexed");
await new Promise((r) => setTimeout(r, 1000));
if (query("SELECT 1 FROM memory_chunks c JOIN memory_search s ON s.chunk_id = c.chunk_id WHERE c.text LIKE '%G3-TURN%' AND (c.embedding_json IS NOT NULL OR s.embedding IS NOT NULL)").length) bad.push("G3 a turn with no embedder has a vector");
const g3 = await new SqliteMemoryRecallProvider({ databasePath }).search({ text: "amber falcon old mill", limit: 3 });
if (!g3.some((hit) => hit.text.includes("G3-TURN"))) bad.push("G3 the turn was not found by its words: " + JSON.stringify(g3.map((h) => h.text.slice(0, 40))));
const requestsAfter = stubRequests().slice(requestsBefore);
if (requestsAfter.some((request) => JSON.stringify(request.input).includes("G3-TURN"))) bad.push("G3 the turn was sent to an embedder with none configured: " + JSON.stringify(requestsAfter));

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("gateway ok");
JS
[[ -z "${units_failed}" ]] || fail "unit checks (see above)"

echo "PASS: memory index: the oldest of 6,001 rows found by words and by date through auto-recall and the search tool; a store from before the index indexed on first open (idempotent, finished after a cut-off or killed build); rebuild gives the same rows per kind and top hits, keeps vectors, drops sources no file produces, refuses a missing transcript folder; the doctor counts an unindexed memory file without naming it; the same hits without sqlite-vec and without FTS5; with autoRecall off a turn is embedded after the reply and found by vector search; an approved memory write is found at once; with no embedder a turn is indexed by its words only"

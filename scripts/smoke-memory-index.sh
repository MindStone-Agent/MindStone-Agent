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
#   I5. JS fallback: the same top hits without sqlite-vec (vectors compared in JS) and without FTS5 (every
#       row read); sqlite-vec is loaded here.
#   I6. The word index's candidates come in lexicalScore's order (a longer word starting with a query word
#       isn't a match), so thirty such chunks can't take the fact's slots; the same hits as scoring every row.
#   I7. A query of 600 distinct words (over SQLite's 500 compound terms) is found through recall and the tool.
#   I8. A search never throws: an unreadable store gives no hits through the provider, recall and the tool.
#   I9. A tenant query: 40 owner transcripts holding more of the words don't take the tenant fact's 8 slots.
#   I10. A source dated "now" is indexed (as undated) and found; it doesn't fail the index write.
#   I11. maintain merges the word index: a deleted memory file's words leave the file (control first).
#   I12. Extension loading is off on every connection the index opens.
#   I13. A rebuild in batches: writes with the gateway's 500 ms lock wait all get in while it runs.
#   I4 also: a coverage check that can't read the transcripts says so without a path or system error.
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
  indexSqliteMemorySources, maintainSqliteMemoryIndex, MEMORY_GATEWAY_BUSY_TIMEOUT_MS,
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
const rebuilt3 = await rebuildSqliteMemoryIndex({ paths: paths3, config });
const after3 = await snapshot();
for (const key of Object.keys(before3)) if (before3[key] !== after3[key]) bad.push(`I3 rebuild changed ${key}: ${before3[key]} -> ${after3[key]}`);
if (rebuilt3.sourcesRemoved !== 1 || q3("SELECT count(*) AS n FROM memory_sources WHERE id = 'memory:stray.md'")[0].n !== 0) bad.push("I3 rebuild kept a source no file produces: " + JSON.stringify(rebuilt3));
if (rebuilt3.chunkEmbeddingsKept !== before3.embedded) bad.push(`I3 rebuild kept ${rebuilt3.chunkEmbeddingsKept} vectors of ${before3.embedded}`);
// From no database at all: the same rows per kind and the same top hits by words.
const copy3 = tmp("rebuild-copy");
fs.cpSync(root3, copy3, { recursive: true });
const pathsCopy = pathsAt(copy3);
fs.rmSync(path.dirname(sqliteMemoryDatabasePath(pathsCopy)), { recursive: true, force: true });
await rebuildSqliteMemoryIndex({ paths: pathsCopy, config });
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
await rebuildSqliteMemoryIndex({ paths: paths3, config });
if (q3("SELECT count(*) AS n FROM memory_sources WHERE path LIKE '%gone_note.md'")[0].n !== 0) bad.push("I3 a deleted memory file's source survived the rebuild");
// A missing transcript folder while transcripts are held: refused, nothing changed.
fs.renameSync(paths3.transcriptDir, `${paths3.transcriptDir}.away`);
const held3 = q3("SELECT count(*) AS n FROM memory_sources WHERE id LIKE 'transcript:%'")[0].n;
let refused3 = false;
try { await rebuildSqliteMemoryIndex({ paths: paths3, config }); } catch (error) { refused3 = /transcript folder is missing/.test(String(error)); }
if (!refused3 || q3("SELECT count(*) AS n FROM memory_sources WHERE id LIKE 'transcript:%'")[0].n !== held3) bad.push("I3 a rebuild with the transcript folder missing was not refused");
fs.renameSync(`${paths3.transcriptDir}.away`, paths3.transcriptDir);

// I5. JS fallback: without sqlite-vec (vectors compared in JS), and without FTS5 (every row read), the same top hits
// (each in a process of its own, as the setting is read per process).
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
if (noVec.meaning === withBoth.meaning && noFts.words === withBoth.words) console.log("js fallback ok: the same vector hits without sqlite-vec, the same word hits without FTS5");
fs.rmSync(root3, { recursive: true, force: true });

// A search in a process of its own (settings read per process), for any store.
const searchInChild = (databasePath, text, limit, env = {}) => execFileSync(process.execPath, ["--input-type=module", "-e", `
  import { SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
  const hits = await new SqliteMemoryRecallProvider({ databasePath: ${JSON.stringify("__DB__")} }).search({ text: ${JSON.stringify("__TEXT__")}, limit: ${"__LIMIT__"} });
  console.log(hits.map((h) => h.chunkId).join(","));
`.replace("__DB__", databasePath.replace(/\\/g, "\\\\")).replace("__TEXT__", text).replace("__LIMIT__", String(limit))], { env: { ...process.env, ...env }, encoding: "utf8" }).trim();

// I6. The word index's candidates come in lexicalScore's order: a chunk counts the query's own words, never a
// longer word that starts with one ("ledgerman" is not "ledger"). Thirty such chunks can't take the fact's slots.
const root6 = tmp("order");
const paths6 = pathsAt(root6);
fs.mkdirSync(paths6.transcriptDir, { recursive: true });
const lines6 = [entry("a", "zz the kestrel FACT-ONE", "2026-11-01T10:00:00.000Z")];
for (let i = 0; i < 30; i += 1) lines6.push(entry(`o${i}`, `kesington ledgerman harborview ${i}`, "2026-11-01T10:00:00.000Z"));
// I7's chunk: the first 200 of a 600-word query, so its score (1/3) passes recall's threshold.
const long7 = Array.from({ length: 600 }, (_, i) => `lw${i.toString(36)}q`);
lines6.push(entry("long", `LONGFACT ${long7.slice(0, 200).join(" ")}`, "2026-11-01T10:00:00.000Z"));
fs.writeFileSync(path.join(paths6.transcriptDir, "order.jsonl"), lines6.join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths6, config });
const db6 = sqliteMemoryDatabasePath(paths6);
const sqlite6 = new SqliteMemoryRecallProvider({ databasePath: db6 });
const order6 = await sqlite6.search({ text: "kestrel ledger harbor", limit: 8 });
if (!order6.some((h) => h.text.includes("FACT-ONE"))) bad.push("I6 chunks holding longer words that start with the query's took the fact's slots: " + JSON.stringify(order6.map((h) => h.text.slice(0, 30))));
const viaFts6 = searchInChild(db6, "kestrel ledger harbor", 8);
const fullScan6 = searchInChild(db6, "kestrel ledger harbor", 8, { MINDSTONE_MEMORY_FTS: "off" });
if (!viaFts6 || viaFts6 !== fullScan6) bad.push(`I6 the word index's top hits differ from scoring every row: ${viaFts6} vs ${fullScan6}`);

// I7. A query of 600 distinct words (more than SQLite's 500 terms in one compound SELECT): found through recall and the tool.
const longQuery = `what is the LONGFACT ${long7.join(" ")}`;
let recall7;
try {
  recall7 = await recallMindStoneMemory({ agentId: "default", entries: [{ id: "q", sessionKey: "s", agentId: "default", role: "user", text: longQuery, timestamp: new Date().toISOString() }], provider: sqlite6 });
} catch (error) { bad.push("I7 recall threw on a 600-word query: " + String(error)); }
if (!recall7?.hits.some((h) => h.text.includes("LONGFACT"))) bad.push("I7 recall did not find the fact for a 600-word query: " + JSON.stringify(recall7?.hits.map((h) => h.text.slice(0, 30))));
const tool7 = (await runMemorySearch({ query: longQuery }, { provider: () => sqlite6, documents: () => [], timeZone: "UTC", now: () => new Date("2026-12-01T00:00:00Z") })).content[0].text;
if (!tool7.includes("LONGFACT")) bad.push("I7 the search tool did not find the fact for a 600-word query: " + tool7.slice(0, 300));
fs.rmSync(root6, { recursive: true, force: true });

// I8. A search never throws: a store that isn't a database answers with no hits, through recall and the tool.
const root8 = tmp("broken");
const db8 = sqliteMemoryDatabasePath(pathsAt(root8));
fs.mkdirSync(path.dirname(db8), { recursive: true });
fs.writeFileSync(db8, "this is not a sqlite database, just text, long enough to be read as a header and refused");
const broken8 = new SqliteMemoryRecallProvider({ databasePath: db8 });
try {
  const hits8 = await broken8.search({ text: "anything at all", limit: 5 });
  if (hits8.length !== 0) bad.push("I8 an unreadable store returned hits");
  const recall8 = await recallMindStoneMemory({ agentId: "default", entries: [{ id: "q", sessionKey: "s", agentId: "default", role: "user", text: "anything at all", timestamp: new Date().toISOString() }], provider: broken8 });
  if (recall8?.hits?.length) bad.push("I8 recall over an unreadable store returned hits");
  const tool8 = (await runMemorySearch({ query: "anything" }, { provider: () => broken8, documents: () => [], timeZone: "UTC" })).content[0].text;
  if (!tool8.includes("No results")) bad.push("I8 the tool over an unreadable store: " + tool8.slice(0, 200));
} catch (error) { bad.push("I8 a search over an unreadable store threw: " + String(error).slice(0, 200)); }
fs.rmSync(root8, { recursive: true, force: true });

// I9. A tenant query: the owner's unscoped transcripts are left out before ranking, so 40 of them that hold more of
// the query's words can't take the 8 slots from the tenant's own fact.
const root9 = tmp("tenant");
const paths9 = pathsAt(root9);
fs.mkdirSync(paths9.transcriptDir, { recursive: true });
const lines9 = Array.from({ length: 40 }, (_, i) => entry(`own${i}`, `kestrel ledger harbor owner chat ${i}`, "2026-11-01T10:00:00.000Z"));
lines9.push(JSON.stringify({ id: "ten", sessionKey: "app:app1:tenant:A:default", agentId: "default", role: "user", text: "kestrel TENANTFACT", timestamp: "2026-11-01T10:00:00.000Z", source, metadata: { scope: { appId: "app1", tenantId: "A" } } }));
fs.writeFileSync(path.join(paths9.transcriptDir, "tenant.jsonl"), lines9.join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths9, config });
const tenant9 = await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths9) }).search({ text: "kestrel ledger harbor", limit: 8, scope: { appId: "app1", tenantId: "A" } });
if (!tenant9.some((h) => h.text.includes("TENANTFACT"))) bad.push("I9 the tenant's fact lost its slots to the owner's transcripts: " + JSON.stringify(tenant9.map((h) => h.text.slice(0, 30))));
if (tenant9.some((h) => h.text.includes("owner chat"))) bad.push("I9 a tenant query returned the owner's transcripts");
fs.rmSync(root9, { recursive: true, force: true });

// I10. A source date that isn't a date ("now") is stored as none: the index write doesn't fail, and the entry is found.
const root10 = tmp("now");
const paths10 = pathsAt(root10);
fs.mkdirSync(paths10.transcriptDir, { recursive: true });
fs.writeFileSync(path.join(paths10.transcriptDir, "now.jsonl"), [entry("n1", "NOWDATE the walnut gate", "now"), entry("n2", "a dated entry about the walnut", "2026-11-01T10:00:00.000Z")].join("\n") + "\n");
try {
  backfillSqliteMemoryIndex({ paths: paths10, config });
  const now10 = await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths10) }).search({ text: "walnut gate", limit: 5, search: {} });
  const hit10 = now10.find((h) => h.text.includes("NOWDATE"));
  if (!hit10) bad.push("I10 an entry dated 'now' was not found");
  else if (hit10.metadata?.sourceTimestamp !== undefined) bad.push("I10 'now' was stored as a date: " + hit10.metadata.sourceTimestamp);
} catch (error) { bad.push("I10 indexing an entry dated 'now' failed: " + String(error).slice(0, 200)); }
fs.rmSync(root10, { recursive: true, force: true });

// I11. maintain merges the word index before VACUUM: a deleted memory file's words leave the file.
const root11 = tmp("optimize");
const paths11 = pathsAt(root11);
fs.mkdirSync(paths11.memoryDir, { recursive: true });
fs.mkdirSync(paths11.transcriptDir, { recursive: true });
// A word no other word shares a first letter with: FTS5 stores a term after the one before it minus their common prefix.
fs.writeFileSync(path.join(paths11.memoryDir, "erase_me.md"), "# Gone\n\nQZXERASED a note that will be deleted\n");
fs.writeFileSync(path.join(paths11.transcriptDir, "keep.jsonl"), Array.from({ length: 50 }, (_, i) => entry(`k${i}`, `keep note ${i} about the river`, "2026-11-01T10:00:00.000Z")).join("\n") + "\n");
backfillSqliteMemoryIndex({ paths: paths11, config });
const db11 = sqliteMemoryDatabasePath(paths11);
const wordInFile = () => { const db = new DatabaseSync(db11); try { return db.prepare("SELECT count(*) AS n FROM memory_fts_data WHERE instr(block, CAST(? AS BLOB)) > 0").get("qzxerased").n; } finally { db.close(); } };
fs.rmSync(path.join(paths11.memoryDir, "erase_me.md"));
maintainSqliteMemoryIndex({ paths: paths11, optimize: false, vacuum: false });
if (wordInFile() === 0) bad.push("I11 control: the deleted note's word should still be in the index before it is merged");
maintainSqliteMemoryIndex({ paths: paths11 });
if (wordInFile() !== 0) bad.push("I11 after maintain, a deleted memory file's words are still in the word index");
fs.rmSync(root11, { recursive: true, force: true });

// I12. Extension loading is off on every connection the index opens, a vector search's included after its load.
{
  const root12 = tmp("ext");
  const paths12 = pathsAt(root12);
  fs.mkdirSync(paths12.transcriptDir, { recursive: true });
  fs.writeFileSync(path.join(paths12.transcriptDir, "e.jsonl"), entry("e1", "EXTPROBE the copper key", "2026-11-01T10:00:00.000Z") + "\n");
  backfillSqliteMemoryIndex({ paths: paths12, config });
  await backfillSqliteMemoryEmbeddings({ paths: paths12, provider: embedder });
  // A connection made with allowExtension can load until it turns loading off; one never seen turning it off can load.
  const seen = new Set();
  const state = new Map();
  const { exec, enableLoadExtension } = DatabaseSync.prototype;
  DatabaseSync.prototype.exec = function (sql) { seen.add(this); if (!state.has(this)) state.set(this, true); return exec.call(this, sql); };
  DatabaseSync.prototype.enableLoadExtension = function (on) { seen.add(this); state.set(this, Boolean(on)); return enableLoadExtension.call(this, on); };
  try {
    await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths12) }).search({ text: "copper key", limit: 3 });
    await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths12), embeddingProvider: embedder }).search({ text: "copper key", limit: 3 });
  } finally {
    DatabaseSync.prototype.exec = exec;
    DatabaseSync.prototype.enableLoadExtension = enableLoadExtension;
  }
  if (seen.size < 2) bad.push("I12 control: the searches opened " + seen.size + " connections");
  const able = [...state.values()].filter(Boolean).length;
  if (able) bad.push(`I12 ${able} of ${seen.size} connections were left able to load extensions`);
  fs.rmSync(root12, { recursive: true, force: true });
}

// I13. A rebuild in batches: a write with the gateway's short lock wait (500 ms) gets in while a rebuild runs
// in another process, every time, and the rebuilt index is complete.
{
  const root13 = tmp("batches");
  const paths13 = pathsAt(root13);
  fs.mkdirSync(paths13.transcriptDir, { recursive: true });
  fs.writeFileSync(path.join(paths13.transcriptDir, "big.jsonl"), Array.from({ length: 15000 }, (_, i) => entry(`b${i}`, `batch row ${i} about the slate harbor and the tide`, new Date(Date.UTC(2026, 9, 1) + i * 60_000).toISOString())).join("\n") + "\n");
  backfillSqliteMemoryIndex({ paths: paths13, config });
  const child = spawn(process.execPath, ["--input-type=module", "-e", `
    import { rebuildSqliteMemoryIndex, runtimePathsFromEnv } from "./packages/mindstone-core/dist/index.js";
    const paths = runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: ${JSON.stringify(root13)} });
    console.log("rebuilding");
    await rebuildSqliteMemoryIndex({ paths, config: { memory: { vectorStore: "sqlite-vec" } } });
    console.log("rebuilt");
  `], { stdio: ["ignore", "pipe", "inherit"] });
  let out13 = "";
  child.stdout.on("data", (chunk) => { out13 += chunk; });
  const exited13 = new Promise((resolve) => child.on("exit", resolve));
  let done13 = false;
  exited13.then(() => { done13 = true; });
  while (!out13.includes("rebuilding") && !done13) await new Promise((r) => setTimeout(r, 20));
  await new Promise((r) => setTimeout(r, 400));
  // As the gateway does (queueRecallIndex): a write that finds the index locked is retried after a delay.
  // A rare batch can outlast the 500 ms wait on a loaded machine, so one first-try failure is tolerated;
  // none may fail after its retry.
  let attempts = 0;
  let failures = 0;
  let failedAfterRetry = 0;
  let lastError = "";
  const write13 = () => indexSqliteMemorySources({ paths: paths13, config, busyTimeoutMs: MEMORY_GATEWAY_BUSY_TIMEOUT_MS });
  while (!out13.includes("rebuilt") && !done13) {
    attempts += 1;
    try { write13(); } catch (error) {
      failures += 1;
      lastError = String(error).slice(0, 120);
      await new Promise((r) => setTimeout(r, 1000));
      try { write13(); } catch { failedAfterRetry += 1; }
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  await exited13;
  if (attempts < 3) bad.push(`I13 control: only ${attempts} writes were tried while the rebuild ran`);
  if (failures > 1) bad.push(`I13 ${failures} of ${attempts} writes with a 500 ms lock wait failed on their first try while a rebuild ran (${lastError})`);
  if (failedAfterRetry) bad.push(`I13 ${failedAfterRetry} writes still failed after a 1 s retry while a rebuild ran (${lastError})`);
  const db13 = new DatabaseSync(sqliteMemoryDatabasePath(paths13));
  const c13 = db13.prepare("SELECT (SELECT count(*) FROM memory_chunks) AS c, (SELECT count(*) FROM memory_search) AS s").get();
  db13.close();
  if (c13.c !== 15000 || c13.s !== 15000) bad.push("I13 the batched rebuild left an incomplete index: " + JSON.stringify(c13));
  fs.rmSync(root13, { recursive: true, force: true });
}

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
// A check that can't read the transcripts says so in a fixed sentence: the error would name the folder.
fs.mkdirSync(paths.transcriptDir, { recursive: true });
fs.writeFileSync(path.join(paths.transcriptDir, "t.jsonl"), "{}\n");
fs.chmodSync(paths.transcriptDir, 0o000);
let unreadable;
try { unreadable = JSON.stringify(coverage()); } finally { fs.chmodSync(paths.transcriptDir, 0o700); }
if (!unreadable.includes("could not be checked")) bad.push("I4 control: an unreadable transcript folder should make the check fail: " + unreadable);
if (unreadable.includes(process.env.MINDSTONE_AGENT_RUNTIME_DIR) || /EACCES|scandir|permission denied/i.test(unreadable)) bad.push("I4 the doctor's coverage error names a path or the system error: " + unreadable);
fs.rmSync(path.join(paths.transcriptDir, "t.jsonl"));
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

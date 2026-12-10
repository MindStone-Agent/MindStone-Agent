#!/usr/bin/env node
// Memory index query latency (#317): keyword search, vector search, a filtered listing and auto-recall
// end to end, on a synthetic store of N chunks (default 50,000) with D-dimension vectors (default 768).
// Not a smoke: it asserts nothing; it prints timings, and whether an old fact (the first row written)
// was found by each query, so a faster run that finds less is visible.
//
//   node scripts/bench-memory-index.mjs [--core <path to mindstone-core dist/index.js>] [--build-core <path>] [--rows 50000] [--dims 768] [--runs 7]
//
// --build-core: build and embed the store with another checkout's core (origin/main, say), then query it
// with --core: the first query's time then includes building the search index on a store made before it
// (the migration on first open). "firstMs" is that first run; the median and slowest are the runs after it.
// To compare against another checkout (origin/main, say), build it and pass its core with --core: the
// script uses only API both have (backfillSqliteMemoryIndex, backfillSqliteMemoryEmbeddings,
// SqliteMemoryRecallProvider, recallMindStoneMemory). The store is made the same way each time: one
// transcript of N owner turns of ~40 words from a fixed 2,000-word vocabulary (seeded, so every run
// writes the same text), vectors from a deterministic hashed bag-of-words embedder (no network).
// Each query runs once to warm up, then --runs times; the median and the slowest are printed.
// Environment knobs this checkout reads: MINDSTONE_SQLITE_VEC_EXTENSION=off (vectors compared in JS),
// MINDSTONE_MEMORY_FTS=off (word search without FTS5).
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
};
const corePath = path.resolve(option("--core", "packages/mindstone-core/dist/index.js"));
const ROWS = Number(option("--rows", "50000"));
const DIMS = Number(option("--dims", "768"));
const RUNS = Number(option("--runs", "7"));
const core = await import(pathToFileURL(corePath).href);
const buildCorePath = path.resolve(option("--build-core", corePath));
const buildCore = buildCorePath === corePath ? core : await import(pathToFileURL(buildCorePath).href);

// Seeded text, the same on every run.
let seed = 0x9e3779b9;
const random = () => {
  seed = (seed + 0x6d2b79f5) >>> 0;
  let t = seed;
  t = Math.imul(t ^ (t >>> 15), t | 1);
  t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};
const syllables = ["ka", "lo", "mi", "ra", "te", "su", "no", "vi", "da", "pe", "zu", "ho", "ri", "ga", "be", "fo"];
const vocabulary = Array.from({ length: 2000 }, () => Array.from({ length: 2 + Math.floor(random() * 3) }, () => syllables[Math.floor(random() * syllables.length)]).join(""));
const sentence = () => Array.from({ length: 40 }, () => vocabulary[Math.floor(random() * vocabulary.length)]).join(" ");

// A hashed bag of words: texts sharing words are near, as with a real embedder; no network.
const embed = (text) => {
  const vector = new Array(DIMS).fill(0);
  for (const word of text.toLowerCase().split(/[^a-z0-9]+/)) {
    if (!word) continue;
    let hash = 2166136261;
    for (const char of word) hash = Math.imul(hash ^ char.charCodeAt(0), 16777619) >>> 0;
    vector[hash % DIMS] += 1;
    vector[(hash >>> 8) % DIMS] += 0.5;
  }
  return vector;
};
const embedder = { id: "bench", model: `bag-of-words-${DIMS}`, embedTexts: async (texts) => texts.map(embed) };

const root = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), "mindstone-bench-memory-"));
const paths = core.runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root });
fs.mkdirSync(paths.transcriptDir, { recursive: true });
const FACT = "The quartz harbor gate code is OLDFACT-7731";
const start = Date.UTC(2026, 0, 5, 10, 0, 0);
const entry = (index, text) => JSON.stringify({
  id: `e${index}`,
  sessionKey: "agent:console:console:admin:bench",
  agentId: "default",
  role: index % 2 ? "assistant" : "user",
  text,
  timestamp: new Date(start + index * 60_000).toISOString(),
  source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" },
});
const lines = [entry(0, FACT)];
for (let index = 1; index < ROWS; index += 1) lines.push(entry(index, sentence()));
fs.writeFileSync(path.join(paths.transcriptDir, "bench.jsonl"), `${lines.join("\n")}\n`);

const timed = async (fn) => {
  const began = performance.now();
  const value = await fn();
  return { ms: performance.now() - began, value };
};
const config = { memory: { vectorStore: "sqlite-vec" } };
const built = await timed(() => buildCore.backfillSqliteMemoryIndex({ paths, config }));
const embedded = await timed(() => buildCore.backfillSqliteMemoryEmbeddings({ paths, provider: embedder, batchSize: 256 }));
const databasePath = core.sqliteMemoryDatabasePath(paths);
const words = new core.SqliteMemoryRecallProvider({ databasePath });
const meaning = new core.SqliteMemoryRecallProvider({ databasePath, embeddingProvider: embedder });
const found = (hits) => hits.some((hit) => String(hit.text).includes("OLDFACT-7731"));

const queries = {
  "keyword search (no embedder, limit 24)": () => words.search({ text: "quartz harbor gate code", limit: 24 }),
  "vector search (embedder, limit 24)": () => meaning.search({ text: "quartz harbor gate code", limit: 24 }),
  "filtered listing (no query, kind + first hour, limit 200)": () => meaning.search({ text: "", limit: 200, search: { browse: true, kinds: ["transcript"], since: "2026-01-05T00:00:00.000Z", until: "2026-01-05T11:00:00.000Z", timeZone: "UTC" } }),
  "auto-recall end to end (embedder)": async () => (await core.recallMindStoneMemory({ agentId: "default", entries: [{ id: "q", sessionKey: "s", agentId: "default", role: "user", text: "what was the quartz harbor gate code?", timestamp: new Date().toISOString() }], provider: meaning }))?.hits ?? [],
};

const results = [];
for (const [name, run] of Object.entries(queries)) {
  // The first run also builds the search index on a store made before it (#317): reported apart.
  const first = await timed(run);
  const times = [];
  let last = first.value;
  for (let index = 0; index < RUNS; index += 1) {
    const measured = await timed(run);
    times.push(measured.ms);
    last = measured.value;
  }
  times.sort((a, b) => a - b);
  results.push({ query: name, firstMs: first.ms, medianMs: times[Math.floor(times.length / 2)], maxMs: times[times.length - 1], hits: last.length, oldFactFound: found(last) });
}

const stats = core.getSqliteMemoryIndexStats(paths);
console.log(JSON.stringify({
  core: corePath,
  buildCore: buildCorePath,
  rows: ROWS,
  dims: DIMS,
  runs: RUNS,
  node: process.version,
  vectorBackend: stats.vectorBackend,
  chunks: stats.chunks,
  databaseBytes: stats.bloat?.databaseBytes,
  buildMs: Math.round(built.ms),
  embedMs: Math.round(embedded.ms),
  results: results.map((result) => ({ ...result, firstMs: Math.round(result.firstMs * 10) / 10, medianMs: Math.round(result.medianMs * 10) / 10, maxMs: Math.round(result.maxMs * 10) / 10 })),
}, null, 2));
fs.rmSync(root, { recursive: true, force: true });

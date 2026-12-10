#!/usr/bin/env node
// Does experiential weighting rank known-useful memories higher on logged turns? (#199: "a change ships only if it
// beats the current ranking on logged turns".) Read only; it writes nothing. The PM runs it on the dev stack.
//
//   node scripts/eval-weighting-ranking.mjs --useful useful.json [--json] [--min-turns 10]
//
// It replays every logged auto-recall turn of the recall-usage log (<dataDir>/logs/recall-usage.jsonl: one line per
// ranked candidate with its similarity, kind, path, chunk id and whether it was injected) through the SCRI ranker
// twice, on the same candidates:
//   - "then": each memory's weighting fields as they were when the turn ran, rebuilt from the weight-change log
//     (<dataDir>/logs/memory-weights.jsonl: every change carries its new total or value, so a memory's value at any
//     time is the last entry before it, or the first entry's total less its delta before that);
//   - "now": the same fields as they are at the end of the log.
// Everything else is held equal (the similarity, the kind, the path, the clock used for recency), so the difference
// is the weighting alone. For each turn that had a known-useful memory among its candidates it reports that memory's
// rank then and now, whether it was inside the turn's injected cut (as many as were injected that turn), and the
// turns where a not-useful memory displaced a useful one.
//
// --useful: a JSON array of memory ids (or chunk ids) the PM judged useful, or of { "query": "...", "memoryId": "..." }
// to judge per turn. Without it, the memories the agent marked with memory_feedback (helped or prevented) are taken
// as useful; that is circular (the same signal on both sides) and the report says so: use it only as a smoke.
//
// Verdict: BEATS when, over the turns with a useful candidate, the mean useful rank improves (falls), no useful
// memory falls out of an injected cut it was in, and at least --min-turns (default 10) such turns were logged;
// otherwise DOES NOT BEAT (or TOO FEW TURNS). Caveat: the log holds only what the ranker saw after the similarity
// gate, and recency here uses one clock for both sides.
import { existsSync, readFileSync } from "node:fs";
import { experientialLogPath, rankMemoryHitsWithScri, recallUsageLogPath, runtimePathsFromEnv, memoryIdOfChunk } from "../packages/mindstone-core/dist/index.js";

const args = process.argv.slice(2);
const arg = (name) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : undefined; };
const minTurns = Number(arg("min-turns") ?? 10);
const paths = runtimePathsFromEnv();
const readJsonl = (file) => (existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).flatMap((l) => { try { return [JSON.parse(l)]; } catch { return []; } }) : []);

const weightLog = readJsonl(experientialLogPath(paths)).sort((a, b) => a.ts.localeCompare(b.ts));
const usage = readJsonl(recallUsageLogPath()).filter((l) => l.path === "auto");
if (usage.length === 0) { console.log(`No auto-recall turns in ${recallUsageLogPath()}.`); process.exit(2); }

// Each memory's field history: [ts, field, value] in order.
const FIELDS = ["hits", "prevented", "last_applied", "critical", "evergreen", "half_life_days"];
const history = new Map();
for (const entry of weightLog) {
  const list = history.get(entry.memoryId) ?? [];
  for (const field of FIELDS) {
    const change = entry.changes?.[field];
    if (!change) continue;
    const value = "total" in change ? change.total : change.value;
    const before = "total" in change && typeof change.delta === "number" ? change.total - change.delta : undefined;
    list.push({ ts: entry.ts, field, value, before });
  }
  history.set(entry.memoryId, list);
}
function fieldsAt(memoryId, ts) {
  const list = history.get(memoryId);
  if (!list) return {};
  const out = {};
  for (const field of FIELDS) {
    const changes = list.filter((c) => c.field === field);
    if (changes.length === 0) continue;
    const last = ts === undefined ? changes.at(-1) : changes.filter((c) => c.ts <= ts).at(-1);
    const value = last ? last.value : changes[0].before;
    if (value !== undefined && value !== null) out[field] = value;
  }
  return out;
}

// Useful labels.
let useful;
let circular = false;
if (arg("useful")) {
  const raw = JSON.parse(readFileSync(arg("useful"), "utf8"));
  useful = (query, memoryId) => raw.some((u) => (typeof u === "string" ? memoryIdOfChunk(u) === memoryId : memoryIdOfChunk(u.memoryId) === memoryId && (u.query === undefined || u.query === query)));
} else {
  circular = true;
  const marked = new Set(weightLog.filter((e) => e.source === "agent").map((e) => e.memoryId));
  useful = (_query, memoryId) => marked.has(memoryId);
}

// Turns: the candidates logged together (same ts and query).
const turns = new Map();
for (const line of usage) {
  const k = `${line.ts}|${line.query}`;
  const t = turns.get(k) ?? { ts: line.ts, query: line.query, candidates: [] };
  t.candidates.push(line);
  turns.set(k, t);
}

const rank = (turn, when) => {
  const hits = turn.candidates.map((c) => {
    const memoryId = memoryIdOfChunk(c.chunk_id);
    return { id: memoryId, chunkId: c.chunk_id, sourceId: memoryId, ordinal: 0, kind: c.source_type, text: c.chunk_id, score: c.similarity, metadata: { relativePath: c.source_path, ...fieldsAt(memoryId, when === "then" ? turn.ts : undefined) } };
  });
  return rankMemoryHitsWithScri(hits, { dedupAgainstActiveContext: false }).hits.map((h) => h.sourceId);
};

let considered = 0, improved = 0, worsened = 0, droppedOut = 0, enteredCut = 0, sumThen = 0, sumNow = 0, usefulCount = 0;
const rows = [];
for (const turn of turns.values()) {
  const usefulIds = [...new Set(turn.candidates.map((c) => memoryIdOfChunk(c.chunk_id)))].filter((id) => useful(turn.query, id));
  if (usefulIds.length === 0) continue;
  considered += 1;
  const cut = turn.candidates.filter((c) => c.injected).length;
  const then = rank(turn, "then");
  const now = rank(turn, "now");
  for (const id of usefulIds) {
    const a = then.indexOf(id) + 1;
    const b = now.indexOf(id) + 1;
    usefulCount += 1;
    sumThen += a;
    sumNow += b;
    if (b < a) improved += 1;
    if (b > a) worsened += 1;
    if (a <= cut && b > cut) droppedOut += 1;
    if (a > cut && b <= cut) enteredCut += 1;
    rows.push({ ts: turn.ts, memoryId: id, rankThen: a, rankNow: b, cut });
  }
}
const meanThen = usefulCount ? sumThen / usefulCount : 0;
const meanNow = usefulCount ? sumNow / usefulCount : 0;
const verdict = considered < minTurns ? "TOO FEW TURNS" : meanNow < meanThen && droppedOut === 0 ? "BEATS" : "DOES NOT BEAT";
const report = { turns: turns.size, turnsWithUseful: considered, usefulCandidates: usefulCount, meanRankThen: meanThen, meanRankNow: meanNow, improved, worsened, enteredCut, droppedOutOfCut: droppedOut, verdict, circularLabels: circular };
if (args.includes("--json")) {
  console.log(JSON.stringify({ ...report, rows }, null, 2));
} else {
  console.log(`Logged auto-recall turns: ${turns.size}; with a useful candidate: ${considered}; useful candidates: ${usefulCount}`);
  if (circular) console.log("  (labels: the memories the agent marked with memory_feedback; circular, a smoke only: pass --useful)");
  console.log(`  mean useful rank then ${meanThen.toFixed(2)}, now ${meanNow.toFixed(2)}; improved ${improved}, worsened ${worsened}; entered the injected cut ${enteredCut}, fell out of it ${droppedOut}`);
  console.log(`  verdict: ${verdict}${verdict === "TOO FEW TURNS" ? ` (needs ${minTurns})` : ""}`);
}
process.exit(verdict === "BEATS" ? 0 : 1);

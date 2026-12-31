#!/usr/bin/env node
// The use check's trial counts (#199 part 1): read-only, from one install's data dir, for a time window.
//
//   node scripts/report-use-check-trial.mjs --data <dataDir> --from <iso> --to <iso> [--sample 30 --seed <n>] [--gateway-log <file>]
//
// Reads, and writes nothing:
//   <dataDir>/logs/recall-usage.jsonl   one line per ranked recall candidate (core memory/recall-usage.ts)
//   <dataDir>/logs/memory-weights.jsonl one line per weight change (core memory/experiential-weights.ts, appendLog)
//   <dataDir>/transcripts/*.jsonl       each conversation's entries: the turn's recall and memory-tool events, its reply,
//                                       and the use check's own event
// Prints counts and ids only: no chat, memory, query or reply text (the recall log's `query` is not read). A memory
// id can still be words of the owner's choosing: an owner's memory file is named by its path (memory:memory/<name>.md),
// so a labeler's brief and the report treat ids as the owner's text. It reads the default agent's data dir; a User
// agent's store (<dataDir>/agents/<id>/) is out of its reach.
//
// The join (a turn is a run id):
//   - the use check's hit names the reply's entry id (`turnId`, gateway experiential-weighting.ts, recordAutomaticUse
//     and the event's turnId), and the reply's entry carries the run id (gateway index.ts, the assistant entry);
//   - a memory read's and memory_feedback's lines name the owner's message's entry id; a user entry carries no run id
//     (core transcript/store.ts, createTranscriptEntry), so it belongs to the run of the next entry in the same
//     conversation that has one;
//   - the turn's shown set: the ids on its `memory_recall_injected` event (gateway index.ts) and on its
//     `memory_tool_found` events (what the memory search showed or the memory read opened; written from #879 on).
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const args = process.argv.slice(2);
const arg = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] !== undefined ? args[i + 1] : fallback;
};
const data = arg("data");
const from = Date.parse(arg("from", ""));
const to = Date.parse(arg("to", ""));
const sampleSize = Number(arg("sample", "30"));
const seed = Number(arg("seed", "1"));
const gatewayLog = arg("gateway-log");
if (!data || !Number.isFinite(from) || !Number.isFinite(to) || !(to > from) || !Number.isInteger(sampleSize) || sampleSize < 0 || !Number.isInteger(seed)) {
  console.error("usage: node scripts/report-use-check-trial.mjs --data <dataDir> --from <iso> --to <iso> [--sample 30 --seed <n>] [--gateway-log <file>]");
  process.exit(2);
}
const inWindow = (ts) => {
  const t = Date.parse(ts ?? "");
  return Number.isFinite(t) && t >= from && t < to;
};

let unreadable = 0;
const jsonl = (file) => {
  if (!existsSync(file)) return [];
  const out = [];
  for (const line of readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue;
    try {
      out.push(JSON.parse(line));
    } catch {
      unreadable += 1;
    }
  }
  return out;
};

// --- The transcripts: runs, their shown sets, the reply's entry id, and the use check's events. ---
const runs = new Map();
const runOf = (runId, sessionKey) => {
  let run = runs.get(runId);
  if (!run) {
    run = { runId, sessionKey, shown: new Set(), injected: [], tools: { search: 0, read: 0 }, toolIds: new Set(), readIds: new Set(), feedbackIds: new Set(), assistantId: undefined, assistantTs: undefined, checks: [] };
    runs.set(runId, run);
  }
  return run;
};
const runOfReply = new Map();
const runOfMessage = new Map();
let toolEvents = 0;
const transcriptDir = join(data, "transcripts");
const files = existsSync(transcriptDir) ? readdirSync(transcriptDir).filter((f) => f.endsWith(".jsonl")).sort() : [];
for (const file of files) {
  const waiting = [];
  for (const entry of jsonl(join(transcriptDir, file))) {
    if (entry?.role === "user" && typeof entry.id === "string") waiting.push(entry.id);
    if (typeof entry?.runId !== "string") continue;
    for (const id of waiting.splice(0)) runOfMessage.set(id, entry.runId);
    const run = runOf(entry.runId, file);
    const meta = entry.metadata ?? {};
    if (entry.role === "assistant" && typeof entry.id === "string") {
      run.assistantId = entry.id;
      run.assistantTs = entry.timestamp;
      runOfReply.set(entry.id, entry.runId);
    }
    if (meta.event === "memory_recall_injected" && Array.isArray(meta.hits)) {
      for (const hit of meta.hits) {
        if (typeof hit?.id === "string") {
          run.shown.add(hit.id);
          run.injected.push(hit.id);
        }
        if (typeof hit?.chunkId === "string") run.shown.add(hit.chunkId);
      }
    }
    if (meta.event === "memory_tool_found" && Array.isArray(meta.ids)) {
      toolEvents += 1;
      const tool = meta.tool === "read" ? "read" : "search";
      for (const id of meta.ids) {
        if (typeof id !== "string") continue;
        run.shown.add(id);
        run.toolIds.add(id);
        run.tools[tool] += 1;
        if (tool === "read") run.readIds.add(id);
      }
    }
    if (meta.event === "agent_memory_feedback" && typeof meta.memoryId === "string") run.feedbackIds.add(meta.memoryId);
    if (meta.event === "memory_experiential_weighting") run.checks.push({ ts: entry.timestamp, meta });
  }
}
// A chunk's id is its document's id and "#<ordinal>" (core sqlite-memory.ts); only that suffix is cut, so a "#" in a
// file's own name stays.
const base = (id) => String(id).replace(/#\d+$/, "");
const shownIn = (run, memoryId, chunkId) => {
  if (!run) return false;
  if (run.shown.has(memoryId) || (chunkId && run.shown.has(chunkId))) return true;
  for (const id of run.shown) if (base(id) === memoryId) return true;
  return false;
};
const windowRuns = [...runs.values()].filter((run) => inWindow(run.assistantTs));

// --- The recall-usage log: auto-recall turns and what they injected. ---
const recall = jsonl(join(data, "logs", "recall-usage.jsonl")).filter((row) => row?.path === "auto" && inWindow(row.ts));
const recallTurns = new Map();
for (const row of recall) {
  const turn = recallTurns.get(row.ts) ?? { injected: 0 };
  if (row.injected === true) turn.injected += 1;
  recallTurns.set(row.ts, turn);
}
const injectedRows = recall.filter((row) => row.injected === true);

// --- The weight log: hits by source and reason; the use check's hits. ---
const weights = jsonl(join(data, "logs", "memory-weights.jsonl")).filter((line) => inWindow(line?.ts));
const hitLines = weights.filter((line) => (line.changes?.hits?.delta ?? 0) > 0);
const bySource = new Map();
for (const line of hitLines) {
  const key = `${line.source ?? "?"}/${line.reason ?? "-"}`;
  bySource.set(key, (bySource.get(key) ?? 0) + 1);
}
const useHits = hitLines.filter((line) => line.source === "auto" && line.reason === "decision_used_and_depended");
const readLines = weights.filter((line) => line.source === "auto" && line.reason === "memory_read");
const agentLines = weights.filter((line) => line.source === "agent");
const sameRunMessage = (lines, memoryId, runId) => lines.some((line) => line.memoryId === memoryId && runOfMessage.get(line.turnId) === runId);

const out = [];
const p = (line) => out.push(line);
p(`use check trial report: window ${new Date(from).toISOString()} to ${new Date(to).toISOString()}`);
p("note: memory ids can be file names the owner chose (memory:memory/<name>.md): treat them as the owner's text");
p(`turns: auto-recall ${recallTurns.size}; with an injected memory ${[...recallTurns.values()].filter((t) => t.injected > 0).length}`);
p(`injected: lines ${injectedRows.length}; distinct ids ${new Set(injectedRows.map((row) => row.source_path ?? row.chunk_id)).size}`);
p(`shown by the memory tools: search ${windowRuns.reduce((n, r) => n + r.tools.search, 0)}; read ${windowRuns.reduce((n, r) => n + r.tools.read, 0)}${toolEvents ? "" : " (no memory_tool_found event in the transcripts: search and read shown sets aren't recorded before #879)"}`);
for (const [key, n] of [...bySource].sort()) p(`hits: ${key} ${n}`);

// Pass-bar item 1: every use-check hit joined to its turn's shown set.
const joined = useHits.map((line) => {
  const runId = runOfReply.get(line.turnId);
  const run = runId ? runs.get(runId) : undefined;
  return { line, runId, run, shown: shownIn(run, line.memoryId, line.chunkId) };
});
const notShown = joined.filter((j) => !j.shown);
p(`use-check hits: ${useHits.length}; joined to a shown set ${joined.length - notShown.length}; NOT-SHOWN ${notShown.length}`);
for (const j of notShown) p(`NOT-SHOWN memory=${j.line.memoryId} turn=${j.line.turnId ?? "none"} run=${j.runId ?? "none"}${j.run ? ` shown=${j.run.shown.size}` : " (no reply entry with that id)"}`);

// EW2: distinct shown memories that gained a use-check hit on a turn with no memory read and no memory_feedback for them.
const ew2 = new Set();
for (const j of joined) {
  if (!j.shown || !j.run) continue;
  const { memoryId } = j.line;
  if (sameRunMessage(readLines, memoryId, j.runId) || j.run.readIds.has(memoryId)) continue;
  if (sameRunMessage(agentLines, memoryId, j.runId) || j.run.feedbackIds.has(memoryId)) continue;
  ew2.add(memoryId);
}
p(`EW2: ${ew2.size} distinct memories`);

// Health, from the use check's own events (and the gateway's log when one is given).
const checks = windowRuns.flatMap((run) => run.checks.map((c) => ({ ...c, run })));
const outcomes = new Map();
for (const c of checks) outcomes.set(c.meta.outcome, (outcomes.get(c.meta.outcome) ?? 0) + 1);
const sum = (f) => checks.reduce((n, c) => n + (Number(f(c.meta)) || 0), 0);
const pct = (values, q) => {
  if (!values.length) return "n/a";
  const sorted = [...values].sort((a, b) => a - b);
  return String(sorted[Math.min(sorted.length - 1, Math.ceil(q * sorted.length) - 1)]);
};
const checked = checks.filter((c) => c.meta.outcome === "checked");
const own = checked.map((c) => c.meta.durationMs).filter((v) => typeof v === "number");
const after = checked.map((c) => Date.parse(c.ts) - Date.parse(c.run.assistantTs)).filter((v) => Number.isFinite(v));
let maxInFlight = 0;
const byConversation = new Map();
for (const c of checked) {
  const list = byConversation.get(c.run.sessionKey) ?? [];
  list.push([Date.parse(c.run.assistantTs), Date.parse(c.ts)]);
  byConversation.set(c.run.sessionKey, list);
}
for (const intervals of byConversation.values()) {
  for (const [start] of intervals) maxInFlight = Math.max(maxInFlight, intervals.filter(([s, e]) => s <= start && start < e).length);
}
p(`health: events ${checks.length} (${[...outcomes].sort().map(([k, n]) => `${k} ${n}`).join(", ") || "none"}); requests ${sum((m) => m.requests)}; errors ${sum((m) => m.counts?.errors)}; timeouts ${sum((m) => m.counts?.timeouts)}`);
// The denominator: every turn the check was due on, and what became of it. A turn replaced by a newer one of its
// conversation (skipped_superseded) or dropped at the queue's cap (skipped_queue) was not checked: both count here,
// beside the requests that timed out. Both fail closed (no hit); a replaced turn's reads count as reads, and a dropped
// turn's reads are not counted.
const outcomeCount = (outcome) => outcomes.get(outcome) ?? 0;
const queueDropped = outcomeCount("skipped_queue");
const replaced = outcomeCount("skipped_superseded");
p(`coverage: checks due ${checks.length}: checked ${checked.length}; replaced by a newer turn (skipped_superseded) ${replaced}; dropped at the queue cap (skipped_queue) ${queueDropped}; other skips ${checks.length - checked.length - replaced - queueDropped}; requests timed out ${sum((m) => m.counts?.timeouts)}`);
p(`health: max checks pending per conversation ${maxInFlight} (from reply to the check's event)`);
p(`health: check time ms p50 ${pct(own, 0.5)} p95 ${pct(own, 0.95)}; reply to event ms p50 ${pct(after, 0.5)} p95 ${pct(after, 0.95)}`);
if (gatewayLog) {
  const text = existsSync(gatewayLog) ? readFileSync(gatewayLog, "utf8") : undefined;
  const failures = text === undefined ? "not found" : String((text.match(/the automatic use check failed|a use the decision model found could not be recorded|the use check could not be recorded/g) ?? []).length);
  p(`health: gateway log failure lines ${failures}`);
} else {
  p("health: gateway log not given (the lines above come from the check's own events)");
}

// Seeded samples, ids only. Each sample has its own generator (the seed, and the seed + 1), so one doesn't shift when
// the other's list changes; the lists sort by code unit, not by the host's locale, so a seed gives the same sample on
// any machine.
const generator = (start) => {
  let a = start >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
};
const sample = (list, rng) => {
  const copy = [...list];
  for (let i = copy.length - 1; i > 0; i -= 1) {
    const j = Math.floor(rng() * (i + 1));
    [copy[i], copy[j]] = [copy[j], copy[i]];
  }
  return copy.slice(0, sampleSize);
};
const byKey = (key) => (x, y) => (key(x) < key(y) ? -1 : key(x) > key(y) ? 1 : 0);
const hitKeys = joined.map((j) => ({ memoryId: j.line.memoryId, turnId: j.line.turnId ?? "none", runId: j.runId ?? "none", ts: j.line.ts })).sort(byKey((h) => `${h.ts}\u0000${h.memoryId}`));
for (const [i, h] of sample(hitKeys, generator(seed)).entries()) p(`sample-hit ${i + 1} memory=${h.memoryId} turn=${h.turnId} run=${h.runId}`);
const pairs = windowRuns.flatMap((run) => [...new Set([...run.injected, ...run.toolIds].map(base))].map((memoryId) => ({ memoryId, runId: run.runId, turnId: run.assistantId }))).sort(byKey((s) => `${s.runId}\u0000${s.memoryId}`));
for (const [i, s] of sample(pairs, generator(seed + 1)).entries()) p(`sample-shown ${i + 1} memory=${s.memoryId} turn=${s.turnId} run=${s.runId}`);
if (unreadable) p(`unreadable lines skipped: ${unreadable}`);
console.log(out.join("\n"));

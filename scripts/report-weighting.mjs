#!/usr/bin/env node
// Experiential weighting's fire rate (#188): after a journey on a stack, how often each source wrote the fields SCRI
// ranking reads, and how many memories now carry hits or prevented. Read only; it writes nothing.
//
//   node scripts/report-weighting.mjs [--since 2026-12-01T00:00:00Z] [--json]
//
// Run it on the stack's host with the stack's runtime environment (MINDSTONE_AGENT_RUNTIME_DIR or
// MINDSTONE_AGENT_DATA_DIR), after `npm run build`. It reads:
//   - the weight-change log (<dataDir>/logs/memory-weights.jsonl): per source (agent: memory_feedback helped or
//     prevented; auto: memory_read or the decision model's both-yes; owner: settings) how many changes, and how many
//     distinct memories got hits or prevented from each;
//   - the stores the ranker reads: every memory file's front matter (memory files and learned memories, the agent's
//     own saves included) and the weights sidecar (<dataDir>/memory-weights/state.json: transcript chunks and local
//     documents), for how many memories have hits > 0 or prevented > 0 now.
// If the use counts come out near 0 after a journey where the agent read or relied on memories, the definition of a
// use (or the tool's when-to-use line) is wrong: that is what this report is for.
import { existsSync, readFileSync } from "node:fs";
import { discoverFileMemoryDocuments, experientialLogPath, experientialStatePath, loadMindStoneConfig, parseMarkdown, resolveConfigPath, runtimePathsFromEnv } from "../packages/mindstone-core/dist/index.js";

const args = process.argv.slice(2);
const arg = (name) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : undefined; };
const since = arg("since") ? Date.parse(arg("since")) : undefined;
if (arg("since") && !Number.isFinite(since)) throw new Error("--since is an ISO date or date-time");
const paths = runtimePathsFromEnv();
const loaded = loadMindStoneConfig(resolveConfigPath(process.env, paths));
const config = loaded.error ? undefined : loaded.config;

// The log.
const lines = existsSync(experientialLogPath(paths)) ? readFileSync(experientialLogPath(paths), "utf8").split("\n").filter(Boolean).flatMap((l) => { try { return [JSON.parse(l)]; } catch { return []; } }) : [];
const inRange = lines.filter((l) => since === undefined || Date.parse(l.ts) >= since);
const key = (l) => (l.source === "auto" ? `auto:${l.reason ?? "?"}` : l.source === "agent" ? `agent:${l.changes?.prevented ? "prevented" : "helped"}` : l.source);
const bySource = {};
for (const l of inRange) {
  const s = (bySource[key(l)] ??= { changes: 0, hitsBumps: 0, preventedBumps: 0, memories: new Set() });
  s.changes += 1;
  if ((l.changes?.hits?.delta ?? 0) > 0) s.hitsBumps += 1;
  if ((l.changes?.prevented?.delta ?? 0) > 0) s.preventedBumps += 1;
  s.memories.add(l.memoryId);
}

// The stores.
const num = (v) => (v !== undefined && v !== null && String(v).trim() !== "" && Number.isFinite(Number(v)) ? Number(v) : 0);
let files = 0, filesWithHits = 0, filesWithPrevented = 0, learned = 0, learnedWithHits = 0;
for (const doc of discoverFileMemoryDocuments({ config, paths })) {
  if (!doc.path || !(doc.id.startsWith("memory:") || doc.id.startsWith("learned:") || doc.id.startsWith("journal:"))) continue;
  let fm = {};
  try { fm = parseMarkdown(readFileSync(doc.path, "utf8")).frontmatter; } catch { continue; }
  files += 1;
  if (doc.id.startsWith("learned:")) { learned += 1; if (num(fm.hits) > 0) learnedWithHits += 1; }
  if (num(fm.hits) > 0) filesWithHits += 1;
  if (num(fm.prevented) > 0) filesWithPrevented += 1;
}
let sidecar = 0, sidecarWithHits = 0, sidecarWithPrevented = 0;
if (existsSync(experientialStatePath(paths))) {
  try {
    const state = JSON.parse(readFileSync(experientialStatePath(paths), "utf8"));
    for (const entry of Object.values(state.memories ?? {})) {
      if (!entry.fields) continue;
      sidecar += 1;
      if (num(entry.fields.hits) > 0) sidecarWithHits += 1;
      if (num(entry.fields.prevented) > 0) sidecarWithPrevented += 1;
    }
  } catch { /* unreadable: reported as none */ }
}

const report = {
  since: since === undefined ? null : new Date(since).toISOString(),
  log: { entries: inRange.length, bySource: Object.fromEntries(Object.entries(bySource).map(([k, v]) => [k, { changes: v.changes, hitsBumps: v.hitsBumps, preventedBumps: v.preventedBumps, memories: v.memories.size }])) },
  stores: {
    memoryFiles: { total: files, withHits: filesWithHits, withPrevented: filesWithPrevented, learned, learnedWithHits },
    sidecar: { memoriesWithFields: sidecar, withHits: sidecarWithHits, withPrevented: sidecarWithPrevented },
  },
};
if (args.includes("--json")) {
  console.log(JSON.stringify(report, null, 2));
} else {
  console.log(`Experiential weighting fire rate${report.since ? ` since ${report.since}` : ""} (${paths.dataDir})`);
  console.log(`  weight log: ${report.log.entries} changes`);
  const sources = Object.entries(report.log.bySource);
  if (sources.length === 0) console.log("    (none)");
  for (const [k, v] of sources) console.log(`    ${k.padEnd(34)} ${String(v.changes).padStart(5)} changes, ${v.hitsBumps} hits +1, ${v.preventedBumps} prevented +1, ${v.memories} distinct memories`);
  console.log(`  memory files (front matter): ${files}, with hits > 0: ${filesWithHits}, with prevented > 0: ${filesWithPrevented} (learned: ${learned}, with hits > 0: ${learnedWithHits})`);
  console.log(`  sidecar (transcript chunks, local documents): ${sidecar} with fields, hits > 0: ${sidecarWithHits}, prevented > 0: ${sidecarWithPrevented}`);
  if (inRange.length === 0) console.log("  No weight changes: if the journey read or relied on memories, the definition of a use (or memory_feedback's when-to-use line) is not firing.");
}

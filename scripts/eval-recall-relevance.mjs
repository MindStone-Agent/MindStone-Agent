#!/usr/bin/env node
// End-to-end measure of the recall check (#317 PR C) on a running stack with a real memory store (for example the
// dev stack's 5,500 filler notes as distractors). Never run against a store you can't add files to and remove them
// from. Three steps, each its own command:
//
//   1. plant: write the set's candidates as memory files, named by their gold label, into a folder of the memory
//      directory (remove the folder afterwards). The gateway indexes them on its next turn or backfill.
//        node scripts/eval-recall-relevance.mjs plant --set scripts/probe-sets/recall-relevance.json --dir <memoryDir>/rr-eval
//   2. run: send each case's owner message as the owner (the gateway's service token), once with the check off and
//      once with it on (switch memory.recallCheck.enabled between the two, with the advanced-settings permission).
//        RR_TOKEN=... node scripts/eval-recall-relevance.mjs run --base http://127.0.0.1:18789 --token-env RR_TOKEN --label off --set ...
//        RR_TOKEN=... node scripts/eval-recall-relevance.mjs run --base ... --token-env RR_TOKEN --label on --set ...
//   3. report: read the runs' transcript events on the stack's host (MINDSTONE_AGENT_RUNTIME_DIR set as the gateway's)
//        node scripts/eval-recall-relevance.mjs report --set ... --label off
//        node scripts/eval-recall-relevance.mjs report --set ... --label on
//      per label: recalled memories injected and dropped, split into planted relevant, planted distractors and the
//      store's own notes; planted relevant memories wrongly dropped (the key number: 0), and what the check recorded.
// Writes nothing but the planted files (plant) and the chat turns (run).
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";

const [command, ...args] = process.argv.slice(2);
const arg = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] !== undefined ? args[i + 1] : fallback;
};
const setPath = arg("set", "scripts/probe-sets/recall-relevance.json");
const set = JSON.parse(readFileSync(setPath, "utf8"));
const label = arg("label", "on");
const fileName = (caseId, i, relevant) => `rr-${caseId}-${i}-${relevant ? "rel" : "not"}.md`;
const conversation = (caseId) => `rr-eval-${label}-${caseId}`;

if (command === "plant") {
  const dir = arg("dir");
  if (!dir) throw new Error("--dir <a folder in the memory directory> is required");
  mkdirSync(dir, { recursive: true });
  let n = 0;
  for (const c of set.cases) {
    c.candidates.forEach((candidate, i) => {
      const name = `rr ${c.id} ${i}`;
      writeFileSync(path.join(dir, fileName(c.id, i, candidate.relevant)), `---\nname: ${name}\ndescription: ${name}\n---\n\n${candidate.text}\n`, { mode: 0o600 });
      n += 1;
    });
  }
  console.log(`planted ${n} memory files in ${dir}; remove the folder after the measure`);
} else if (command === "run") {
  const base = arg("base");
  const token = process.env[arg("token-env", "RR_TOKEN")];
  if (!base || !token) throw new Error("--base and a token in --token-env are required");
  for (const c of set.cases) {
    const res = await fetch(`${base}/v1/chat/completions`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "rr-eval", "x-mindstone-conversation-id": conversation(c.id) },
      body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: c.owner }] }),
    });
    await res.text();
    console.log(`${res.status} ${c.id}`);
  }
} else if (command === "report") {
  const { runtimePathsFromEnv } = await import("../packages/mindstone-core/dist/index.js");
  // The gateway's transcripts: --transcripts, else where the gateway's environment puts them.
  const transcriptDir = arg("transcripts", runtimePathsFromEnv().transcriptDir);
  const gold = (id) => {
    const m = /rr-([A-Za-z0-9-]+?)-(\d+)-(rel|not)\.md/.exec(String(id));
    return m ? { caseId: m[1], relevant: m[3] === "rel" } : undefined;
  };
  const events = [];
  for (const name of readdirSync(transcriptDir)) {
    if (!name.endsWith(".jsonl")) continue;
    for (const line of readFileSync(path.join(transcriptDir, name), "utf8").split("\n")) {
      if (!line) continue;
      let e;
      try { e = JSON.parse(line); } catch { continue; }
      const caseId = set.cases.map((c) => c.id).find((id) => typeof e.sessionKey === "string" && e.sessionKey.endsWith(`:${conversation(id)}`));
      if (caseId && (e.metadata?.event === "memory_recall_injected" || e.metadata?.event === "memory_recall_check")) events.push({ caseId, e });
    }
  }
  const totals = { injected: { rel: 0, not: 0, store: 0 }, dropped: { rel: 0, not: 0, store: 0 }, wronglyDropped: [], checks: { checked: 0, notReady: 0, refused: 0, timedOut: 0, errors: 0 } };
  const bucket = (id) => { const g = gold(id); return !g ? "store" : g.relevant ? "rel" : "not"; };
  for (const { caseId, e } of events) {
    const m = e.metadata;
    if (m.event === "memory_recall_check") {
      if (m.outcome === "checked") totals.checks.checked += 1;
      if (m.outcome === "not_ready") totals.checks.notReady += 1;
      if (m.outcome === "refused") totals.checks.refused += 1;
      totals.checks.timedOut += m.timedOut ?? 0;
      totals.checks.errors += m.errors ?? 0;
      continue;
    }
    for (const hit of m.hits ?? []) totals.injected[bucket(hit.id)] += 1;
    for (const r of m.diagnostics?.rejected ?? []) {
      if (r.reason !== "not_relevant") continue;
      const b = bucket(r.id);
      totals.dropped[b] += 1;
      if (b === "rel") totals.wronglyDropped.push(`${caseId}: ${r.id}`);
    }
  }
  console.log(`label ${label}: ${new Set(events.map((x) => x.caseId)).size} of ${set.cases.length} cases have recall events`);
  console.log(`  injected: planted relevant ${totals.injected.rel}, planted distractors ${totals.injected.not}, store notes ${totals.injected.store}`);
  console.log(`  dropped by the check: planted relevant ${totals.dropped.rel}, planted distractors ${totals.dropped.not}, store notes ${totals.dropped.store}`);
  console.log(`  check events: checked ${totals.checks.checked}, not ready ${totals.checks.notReady}, refused ${totals.checks.refused}; candidates timed out ${totals.checks.timedOut}, errors ${totals.checks.errors}`);
  console.log(`  ${totals.wronglyDropped.length ? "FAIL" : "PASS"} planted relevant memories wrongly dropped: ${totals.wronglyDropped.length}${totals.wronglyDropped.length ? `\n    ${totals.wronglyDropped.join("\n    ")}` : ""}`);
  process.exit(totals.wronglyDropped.length ? 1 : 0);
} else {
  console.error("usage: eval-recall-relevance.mjs plant|run|report (see the comment at the top)");
  process.exit(2);
}

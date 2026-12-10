#!/usr/bin/env node
// End-to-end measure of the recall check (#317 PR C) on a running stack with a real memory store (for example the
// dev stack's 5,500 filler notes as distractors). Never run against a store you can't add files to and remove them
// from. Three steps, each its own command:
//
//   1. plant: write the set's candidates as memory files, named by their gold label, into a folder of the memory
//      directory (remove the folder afterwards). The gateway indexes them on its next turn or backfill.
//        node scripts/eval-recall-relevance.mjs plant --set scripts/probe-sets/recall-relevance.json --dir <memoryDir>/rr-eval
//   2. run: send each case's owner message as the owner, once with the check off and once with it on (switch
//      memory.recallCheck.enabled between the two, with the advanced-settings permission). The off and on runs use
//      separate conversations (rr-eval-off-<case>, rr-eval-on-<case>).
//        RR_TOKEN=... node scripts/eval-recall-relevance.mjs run --base http://127.0.0.1:18789 --token-env RR_TOKEN --label off --set ...
//        RR_TOKEN=... node scripts/eval-recall-relevance.mjs run --base ... --token-env RR_TOKEN --label on --set ...
//   3. report: read the runs' transcript events on the stack's host (the gateway's environment, or --transcripts)
//        node scripts/eval-recall-relevance.mjs report --set ... --label off
//        node scripts/eval-recall-relevance.mjs report --set ... --label on
//      per label: recalled memories injected and dropped, split into planted relevant, planted distractors and the
//      store's own notes; planted relevant memories wrongly dropped (the key number: 0), and what the check recorded.
//      The off report FAILS on any check event, and when a case with planted relevant memories recorded no recall.
//
// What it writes: the planted files (plant), and the run's chat turns, which are stored and indexed like any other:
// their transcripts become recall candidates for later turns (the off run's replies can be recalled in the on run),
// counted under "store notes". The turns are sent with the service token alone, with no Console role or user
// headers, so the agent's save tools (memory_save, working_note_add) are not offered on them. Implicit learning and
// the working note's background updates still follow the stack's config: keep memory.implicitLearning.enabled off
// (the default) for the measure; report counts any memory_decision, working_note_update or agent save events in
// the run's conversations and warns when there are some.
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
      // The service token alone: no Console role or user headers, so no save tools on these turns.
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json", "x-mindstone-conversation-id": conversation(c.id) },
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
  const sideEffects = [];
  for (const name of readdirSync(transcriptDir)) {
    if (!name.endsWith(".jsonl")) continue;
    for (const line of readFileSync(path.join(transcriptDir, name), "utf8").split("\n")) {
      if (!line) continue;
      let e;
      try { e = JSON.parse(line); } catch { continue; }
      const caseId = set.cases.map((c) => c.id).find((id) => typeof e.sessionKey === "string" && e.sessionKey.endsWith(`:${conversation(id)}`));
      if (!caseId) continue;
      const event = e.metadata?.event;
      if (event === "memory_recall_injected" || event === "memory_recall_check") events.push({ caseId, e });
      if (["memory_decision", "working_note_update", "agent_memory_save", "agent_working_note_add"].includes(event)) sideEffects.push(`${caseId}: ${event}`);
    }
  }
  const totals = { injected: { rel: 0, not: 0, store: 0 }, dropped: { rel: 0, not: 0, store: 0 }, wronglyDropped: [], checks: { events: 0, withChecked: 0, checked: 0, allNoKept: 0, skipped: 0, notReady: 0, refused: 0, timedOut: 0, errors: 0 } };
  const bucket = (id) => { const g = gold(id); return !g ? "store" : g.relevant ? "rel" : "not"; };
  for (const { caseId, e } of events) {
    const m = e.metadata;
    if (m.event === "memory_recall_check") {
      // Drops are counted from the check's own record: a turn whose every memory was dropped has no injected event.
      totals.checks.events += 1;
      if (m.outcome === "checked") totals.checks.checked += 1;
      if (m.outcome === "all_no_kept") totals.checks.allNoKept += 1;
      if (m.outcome === "skipped") totals.checks.skipped += 1;
      if (m.outcome === "not_ready") totals.checks.notReady += 1;
      if (m.outcome === "refused") totals.checks.refused += 1;
      if ((m.checked ?? 0) > 0) totals.checks.withChecked += 1;
      totals.checks.timedOut += m.timedOut ?? 0;
      totals.checks.errors += m.errors ?? 0;
      for (const d of m.droppedIds ?? []) {
        const b = bucket(d.id);
        totals.dropped[b] += 1;
        if (b === "rel") totals.wronglyDropped.push(`${caseId}: ${d.id}`);
      }
      continue;
    }
    for (const hit of m.hits ?? []) totals.injected[bucket(hit.id)] += 1;
  }
  const cases = set.cases.length;
  const failures = [];
  if (label === "on") {
    if (totals.checks.events === 0) failures.push("no memory_recall_check event: the check did not run (is memory.recallCheck.enabled true, and a decision model set?)");
    else if (totals.checks.withChecked === 0) failures.push("no turn has checked > 0: nothing was asked (not ready, refused or skipped every time)");
    if (totals.checks.events !== cases) failures.push(`${totals.checks.events} check events for ${cases} cases (every case's turn must record one)`);
  } else {
    if (totals.checks.events > 0) failures.push(`${totals.checks.events} check events in the off run: the check was on`);
    // The baseline must have recalled: every case with a planted relevant memory needs a memory_recall_injected event.
    const injectedCases = new Set(events.filter((x) => x.e.metadata.event === "memory_recall_injected").map((x) => x.caseId));
    const missing = set.cases.filter((c) => c.candidates.some((x) => x.relevant) && !injectedCases.has(c.id)).map((c) => c.id);
    if (missing.length) failures.push(`nothing recorded: no memory_recall_injected event for ${missing.length} case(s) with planted relevant memories (is auto-recall on, and the planted folder indexed?): ${missing.slice(0, 8).join(", ")}${missing.length > 8 ? ", ..." : ""}`);
  }
  if (totals.wronglyDropped.length) failures.push(`planted relevant memories wrongly dropped: ${totals.wronglyDropped.length}\n    ${totals.wronglyDropped.join("\n    ")}`);
  console.log(`label ${label}: ${new Set(events.map((x) => x.caseId)).size} of ${cases} cases have recall events`);
  console.log(`  injected: planted relevant ${totals.injected.rel}, planted distractors ${totals.injected.not}, store notes ${totals.injected.store}`);
  console.log(`  dropped by the check: planted relevant ${totals.dropped.rel}, planted distractors ${totals.dropped.not}, store notes ${totals.dropped.store}`);
  console.log(`  check events ${totals.checks.events}: checked ${totals.checks.checked}, all no kept ${totals.checks.allNoKept}, skipped ${totals.checks.skipped}, not ready ${totals.checks.notReady}, refused ${totals.checks.refused}; candidates timed out ${totals.checks.timedOut}, errors ${totals.checks.errors}`);
  if (sideEffects.length) console.log(`  WARNING: the run's turns had background effects (learning, the note or saves): ${sideEffects.length}; keep implicit learning off for the measure`);
  for (const f of failures) console.log(`  FAIL ${f}`);
  if (!failures.length) console.log("  PASS");
  process.exit(failures.length ? 1 : 0);
} else {
  console.error("usage: eval-recall-relevance.mjs plant|run|report (see the comment at the top)");
  process.exit(2);
}

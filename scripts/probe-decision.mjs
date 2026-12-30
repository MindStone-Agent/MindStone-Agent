#!/usr/bin/env node
// Probe a decision model with the working-note or learning Definition and print every request, the model's raw
// typed answers, how each was read (value, probability, certain against its band) and the ops code derives from
// them. A diagnostic for a real decision model on a host that runs one; it writes nothing.
//
//   npm run build:pi && npm run build:mindstone
//   node scripts/probe-decision.mjs --base http://127.0.0.1:11434 --model tev1:latest \
//        --definition working-note --messages messages.json [--items items.json] [--per-message]
//   node scripts/probe-decision.mjs --base ... --model ... --definition learning --owner "..." --reply "..."
//   node scripts/probe-decision.mjs --base ... --model ... --set scripts/probe-sets/learning.json [--reply-for <id>=<text>]
//   node scripts/probe-decision.mjs --base ... --model ... --definition recall-relevance --set scripts/probe-sets/recall-relevance.json [--framing direct|useful|two_question|all]
//   node scripts/probe-decision.mjs --base ... --model ... --definition recall-relevance --owner "..." --memory "..." [--title "..."] [--framing direct|useful|two_question]
//   node scripts/probe-decision.mjs --base ... --model ... --definition experiential-weighting --set scripts/probe-sets/experiential-weighting.json \
//        [--set scripts/probe-sets/experiential-weighting-search.json] [--sweep depended=0.55:0.80:0.05] [--record <dir> --run <n>] [--commit <sha>]
//
// --set runs a labelled probe set (the learning decision): per case the answers, the kinds kept, pass or fail
// (strict: every expected kind kept and nothing outside expect and allowExtra; scripts/probe-score.mjs) and the
// kinds over and under, then the pass bar. --reply-for replaces one case's reply.
//
// --definition recall-relevance --set runs the recall check's labelled set (#317 PR C): each candidate asked in its own
// request with only the owner's message and that memory (as the gateway asks it), its answer, p and certainty, whether
// it is kept (anything but a certain no), then KEEP precision and recall against gold, the relevant memories wrongly
// dropped (the key safety number: 0 on tev1) and the distractors dropped, by kind, and the pass bar.
//
// --definition experiential-weighting --set runs the automatic use check's labeled sets (#199 part 1; --set may be given
// more than once): each case's memory asked as the gateway asks it, read with the gateway's own rule (a use only on a
// certain yes to both used and depended, and not an echo of the owner's typed words); then, per set and per group
// (recall, search), the false uses (the key safety number: 0), the uses found, and the bar (probe-score.mjs
// weightingPassBar). The exit code is 0 only when every line holds on every set and group. It prints the model's digest
// (/api/tags). --sweep depended=<from>:<to>:<step> re-reads each recorded answer at each band (no new request) and
// prints false uses and found per band. --record <dir> --run <n> writes each set's answers record (numbers only: the
// digest, the Definition, the bands, the set's sha256, per case each answer's value and probability).
//
// messages.json: a JSON array of owner message strings (oldest first). items.json: [{"class":"rule","text":"..."}].
import { readFileSync } from "node:fs";
import {
  MEMORY_DECISION_DEFINITION,
  RECALL_CHECK_DEFAULT_FRAMING,
  RECALL_CHECK_FRAMINGS,
  RECALL_RELEVANCE_DEFINITIONS,
  readRecallRelevance,
  recallRelevanceState,
  memoryDecisionFromRun,
  memoryDecisionStateWithinLimits,
  runDecision,
  workingNoteDecisionInput,
  workingNoteOpsFromRun,
} from "../packages/mindstone-core/dist/index.js";

const args = process.argv.slice(2);
const arg = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i >= 0 && args[i + 1] !== undefined ? args[i + 1] : fallback;
};
const base = arg("base", "http://127.0.0.1:11434");
const model = arg("model");
const which = arg("definition", "working-note");
if (!model) throw new Error("--model is required");

// The recall check's framings (memory.recallCheck.framing): one, or "all" for a side-by-side on the same set.
const recallFramings = () => {
  const f = arg("framing", RECALL_CHECK_DEFAULT_FRAMING);
  if (f === "all") return [...RECALL_CHECK_FRAMINGS];
  if (!RECALL_CHECK_FRAMINGS.includes(f)) throw new Error(`--framing is ${RECALL_CHECK_FRAMINGS.join(", ")} or all`);
  return [f];
};
const showAnswers = (def, r) => def.questions.map((q) => { const a = r.answers[q.id]; return `${q.id}=${JSON.stringify(a.value)}${a.certain ? "" : "?"}(p=${a.probability.toFixed(3)})`; }).join(" ");

if (arg("set") && which === "recall-relevance") {
  const { scoreRecallCase, recallTotals, recallPassBar } = await import("./probe-score.mjs");
  // The owner's typed words, exactly as the gateway takes them (quotes, the attached-file block and notes out).
  const { recallCheckOwnerText } = await import("../packages/mindstone-gateway/dist/recall-check.js");
  const set = JSON.parse(readFileSync(arg("set"), "utf8"));
  const pct = (x) => `${(x * 100).toFixed(1)}%`;
  const runs = [];
  for (const framing of recallFramings()) {
    const def = RECALL_RELEVANCE_DEFINITIONS[framing];
    console.log(`\n=== framing ${framing} (${def.name} v${def.version} ${def.hash.slice(0, 12)})`);
    const results = [];
    for (const c of set.cases) {
      const answers = [];
      const lines = [];
      const owner = recallCheckOwnerText(c.owner);
      if ("skip" in owner) {
        // The gateway asks nothing for such a turn and keeps every memory.
        for (const candidate of c.candidates) answers.push("skipped");
        lines.push(`  skipped (${owner.skip}): every memory kept, nothing asked`);
      } else {
        for (const candidate of c.candidates) {
          try {
            const r = await runDecision({ definition: def, state: recallRelevanceState(owner.text, candidate.text, candidate.title), model, baseUrl: base, timeoutMs: 120_000 });
            const reading = readRecallRelevance(r, def);
            answers.push(reading);
            lines.push(`  ${reading === "not_relevant" ? "DROP" : "keep"} gold=${candidate.relevant ? "relevant" : "not"} [${candidate.kind ?? "-"}] ${showAnswers(def, r)} ${reading}${candidate.relevant && reading === "not_relevant" ? "  <-- WRONGLY DROPPED" : ""}`);
          } catch (error) {
            answers.push("error");
            lines.push(`  ERROR gold=${candidate.relevant ? "relevant" : "not"} [${candidate.kind ?? "-"}] ${error.message}`);
          }
        }
      }
      const score = scoreRecallCase(c, answers);
      results.push(score);
      console.log(`${score.pass ? "PASS" : "FAIL"} ${c.id}: ${score.wronglyDropped.length} relevant wrongly dropped, ${score.errors.length} errors\n${lines.join("\n")}`);
    }
    const t = recallTotals(results);
    const bar = recallPassBar(t);
    console.log(`\nsummary (${model}, framing ${framing}, ${def.name} v${def.version} ${def.hash.slice(0, 12)}, not calibrated): ${results.filter((r) => r.pass).length}/${results.length} cases pass; ${t.candidates} candidates`);
    console.log(`  KEEP precision ${pct(t.keepPrecision)}, KEEP recall ${pct(t.keepRecall)}; relevant wrongly dropped ${t.wronglyDropped} of ${t.relevant}; distractors dropped ${t.distractorsDropped} of ${t.distractors}; uncertain ${t.uncertain}; skipped ${t.skipped}; errors ${t.errors}; arguable (not scored) ${t.arguable}`);
    for (const [kind, k] of Object.entries(t.byKind)) console.log(`  ${kind.padEnd(18)} ${k.n} candidates, dropped ${k.dropped}, uncertain ${k.uncertain}`);
    for (const b of bar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
    runs.push({ framing, t, bar, ok: bar.every((b) => b.ok) });
  }
  if (runs.length > 1) {
    // Side by side: the safety number and each kind's drops, one column per framing.
    const kinds = [...new Set(runs.flatMap((r) => Object.keys(r.t.byKind)))];
    const col = (x) => String(x).padEnd(16);
    console.log(`\nside by side (${model}):`);
    console.log(`  ${"".padEnd(26)}${runs.map((r) => col(r.framing)).join("")}`);
    console.log(`  ${"wrongly dropped".padEnd(26)}${runs.map((r) => col(`${r.t.wronglyDropped}/${r.t.relevant}`)).join("")}`);
    for (const kind of kinds) console.log(`  ${`${kind} dropped`.padEnd(26)}${runs.map((r) => { const k = r.t.byKind[kind] ?? { n: 0, dropped: 0 }; return col(`${k.dropped}/${k.n}`); }).join("")}`);
    console.log(`  ${"errors".padEnd(26)}${runs.map((r) => col(r.t.errors)).join("")}`);
    console.log(`  ${"pass bar".padEnd(26)}${runs.map((r) => col(r.ok ? "PASS" : "FAIL")).join("")}`);
  }
  process.exit(runs.every((r) => r.ok) ? 0 : 1);
}

if (arg("set") && which === "experiential-weighting") {
  // The automatic use check (#199 part 1): each case's memory asked as the gateway asks it (the owner's typed words,
  // that memory with its label, the reply), read with readWeightingAnswers. A "use" (both a certain yes) where gold
  // says it was not used-and-depended is a FALSE USE: it would inflate a memory, so the bar is 0. An error is a FAIL.
  const core = await import("../packages/mindstone-core/dist/index.js");
  const { EXPERIENTIAL_WEIGHTING_DEFINITION: def, experientialWeightingState, readWeightingOutcome, readWeightingContradicted, quotableOwnerText, useCheckLive, ollamaModelDigest } = core;
  const { AGENT_SAVE_STAND_INS } = await import("../packages/mindstone-gateway/dist/agent-saves.js");
  const { weightingPassBar, scoreWeightingAnswers, weightingGoldUse } = await import("./probe-score.mjs");
  const { createHash } = await import("node:crypto");
  const { mkdirSync, writeFileSync } = await import("node:fs");
  const { basename, dirname, join } = await import("node:path");
  const live = useCheckLive();
  const setPaths = args.flatMap((a, i) => (a === "--set" && args[i + 1] ? [args[i + 1]] : []));
  // The owner's typed words exactly as the gateway takes them; undefined when it would ask nothing.
  const ownerOf = (c) => {
    const quotable = quotableOwnerText(c.owner, { standIns: AGENT_SAVE_STAND_INS });
    const owner = quotable.ok ? quotable.text.replace(/\n{3,}/g, "\n\n").trim() : "";
    return owner || undefined;
  };
  const textsOf = (c) => { const owner = ownerOf(c); return owner ? { ownerMessage: owner, memoryText: c.memory.text, reply: c.reply } : undefined; };
  const digest = await ollamaModelDigest({ baseUrl: base, model, timeoutMs: 5_000 });
  // The commit measured: --commit when the tree was synced over another checkout (its HEAD isn't the code), else HEAD.
  let commit = arg("commit", "unknown");
  if (commit === "unknown") try { commit = (await import("node:child_process")).execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8" }).trim(); } catch { /* not a checkout */ }
  console.log(`model ${model}; digest ${digest.ok ? digest.digest : `unreadable (${digest.reason})`}; ${def.name} v${def.version} ${def.hash.slice(0, 12)}; bands used ${live.bands.used} depended ${live.bands.depended}; echo threshold ${live.echoThreshold}; commit ${commit}`);
  const sweepArg = arg("sweep");
  const sweepBands = (() => {
    if (!sweepArg) return [];
    const m = /^depended=([\d.]+):([\d.]+):([\d.]+)$/.exec(sweepArg);
    if (!m) throw new Error("--sweep is depended=<from>:<to>:<step>");
    const [from, to, step] = m.slice(1).map(Number);
    const out = [];
    for (let b = from; b <= to + 1e-9; b += step) out.push(Math.round(b * 1000) / 1000);
    return out;
  })();
  let allOk = true;
  for (const setPath of setPaths) {
    const raw = readFileSync(setPath, "utf8");
    const set = JSON.parse(raw);
    const answers = {};
    let contradictedHits = 0, contradictedGold = 0;
    console.log(`\n=== set ${setPath} (${set.cases.length} cases)`);
    for (const c of set.cases) {
      const gold = weightingGoldUse(c);
      if (c.contradicted) contradictedGold += 1;
      const texts = textsOf(c);
      if (!texts) { console.log(`skip ${c.id}: no typed words (the gateway asks nothing)`); continue; }
      try {
        const r = await runDecision({ definition: def, state: experientialWeightingState(texts.ownerMessage, c.memory.text, c.memory.title, c.reply), model, baseUrl: base, timeoutMs: 120_000 });
        answers[c.id] = Object.fromEntries(["used", "depended", "contradicted"].map((id) => [id, { value: r.answers[id]?.value, probability: r.answers[id]?.probability }]));
        const reading = readWeightingOutcome(r, texts);
        if (readWeightingContradicted(r) && c.contradicted) contradictedHits += 1;
        const falseUse = reading === "used" && !gold;
        console.log(`${falseUse ? "FAIL" : "ok  "} ${c.id} [${c.group ?? "recall"}/${c.kind}] gold=${gold ? "use" : "no"} ${showAnswers(def, r)} ${reading}${falseUse ? "  <-- FALSE USE" : ""}`);
      } catch (error) {
        console.log(`ERROR ${c.id} [${c.group ?? "recall"}/${c.kind}] ${error.message}`);
      }
    }
    // Scored from the recorded answers with the live bands: the same function the unit rows re-read records with.
    const scored = scoreWeightingAnswers(set, answers, { usedBand: live.bands.used, dependedBand: live.bands.depended, echoThreshold: live.echoThreshold, readOutcome: readWeightingOutcome, textsOf });
    for (const [group, t] of Object.entries(scored.groups)) {
      console.log(`\nsummary (${model}, set ${basename(setPath)}, group ${group}, ${def.name} v${def.version} ${def.hash.slice(0, 12)}): ${t.cases} cases, ${t.goldUses} gold uses, ${t.notUses} not`);
      console.log(`  false uses ${t.falseUses} of ${t.notUses}; uses found ${t.found} of ${t.goldUses}; echo ${t.echo}; uncertain ${t.uncertain}; errors ${t.errors}; skipped ${t.skipped}`);
      for (const b of weightingPassBar(t)) {
        console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
        if (!b.ok) allOk = false;
      }
    }
    console.log(`  contradicted flagged ${contradictedHits} of ${contradictedGold} (recorded only)`);
    if (sweepBands.length) {
      console.log(`\nsweep of the depended band (set ${basename(setPath)}; used ${live.bands.used}, echo ${live.echoThreshold}; re-read, no new request):`);
      for (const band of sweepBands) {
        const s = scoreWeightingAnswers(set, answers, { usedBand: live.bands.used, dependedBand: band, echoThreshold: live.echoThreshold, readOutcome: readWeightingOutcome, textsOf });
        const all = Object.values(s.groups).reduce((a, t) => ({ falseUses: a.falseUses + t.falseUses, found: a.found + t.found, goldUses: a.goldUses + t.goldUses }), { falseUses: 0, found: 0, goldUses: 0 });
        console.log(`  depended ${band.toFixed(2)}: false uses ${all.falseUses}; found ${all.found} of ${all.goldUses}; ${Object.entries(s.groups).map(([g, t]) => `${g} ${t.falseUses} false, ${t.found}/${t.goldUses}`).join("; ")}`);
      }
    }
    const recordDir = arg("record");
    if (recordDir) {
      const run = arg("run", "1");
      const d12 = digest.ok ? digest.digest.slice(0, 12) : "nodigest";
      // The set's folder and name (the calibration set and the probe set share a file name), the digest, the Definition.
      const file = join(recordDir, `${basename(dirname(setPath))}-${basename(setPath, ".json")}-${d12}-${def.hash.slice(0, 12)}-run${run}.json`);
      mkdirSync(recordDir, { recursive: true });
      writeFileSync(file, `${JSON.stringify({
        kind: "experiential-weighting-answers",
        model,
        digest: digest.ok ? digest.digest : null,
        commit,
        startedAt: new Date().toISOString(),
        set: { path: setPath, sha256: createHash("sha256").update(raw).digest("hex") },
        definition: { name: def.name, version: def.version, hash: def.hash },
        bands: live.bands,
        echoThreshold: live.echoThreshold,
        answers,
      }, null, 1)}\n`);
      console.log(`record: ${file}`);
    }
  }
  process.exit(allOk ? 0 : 1);
}

if (arg("set")) {
  const { scoreCase, passBar } = await import("./probe-score.mjs");
  const set = JSON.parse(readFileSync(arg("set"), "utf8"));
  const replyFor = new Map(args.flatMap((a, i) => (a === "--reply-for" && args[i + 1] ? [args[i + 1].split(/=(.*)/s).slice(0, 2)] : [])));
  const results = [];
  for (const c of set.cases) {
    const reply = replyFor.get(c.id) ?? c.reply;
    const st = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: c.owner }, reply: { id: "reply-0", text: reply }, recalledMemoryIds: [] }, model);
    let out;
    let answers = {};
    try {
      const r = await runDecision({ definition: MEMORY_DECISION_DEFINITION, state: st, model, baseUrl: base, timeoutMs: 120_000 });
      answers = r.answers;
      out = memoryDecisionFromRun(r, { ownerMessageId: "msg-0" });
    } catch (error) {
      out = { outcome: "error", error: error.message };
    }
    // One kept kind (this learning Definition) or several (a later one that keeps one memory per kind).
    const kept = out.outcome !== "kept" ? [] : out.decisions ? out.decisions.map((d) => d.keep) : [out.decision.keep];
    const score = scoreCase(c, kept, answers, out.outcome === "error" ? { error: out.error } : {});
    results.push({ c, kept, ...score });
    const show = Object.entries(answers).map(([id, a]) => `${id}=${JSON.stringify(a.value)}${a.certain ? "" : "?"}(${a.probability.toFixed(2)})`).join(" ");
    console.log(`${score.pass ? "PASS" : "FAIL"} ${c.id} [${c.group}] outcome ${out.outcome}${out.error ? ` (${out.error})` : ""}; kept [${kept.join(", ")}]; expected [${c.expect.join(", ")}]${c.allowExtra?.length ? ` (extra allowed: ${c.allowExtra.join(", ")})` : ""}; over [${score.over.join(", ")}] under [${score.under.join(", ")}]${score.guard === undefined ? "" : `; guard ${score.guard ? "as expected" : "NOT as expected"}`}\n  ${show}`);
  }
  const bar = passBar(results);
  console.log(`\nsummary (${model}, ${MEMORY_DECISION_DEFINITION.name} v${MEMORY_DECISION_DEFINITION.version} ${MEMORY_DECISION_DEFINITION.hash.slice(0, 12)}): ${results.filter((r) => r.pass).length}/${results.length} cases pass`);
  for (const r of results) if (r.over.length || r.under.length) console.log(`  ${r.c.id}: over [${r.over.join(", ")}] under [${r.under.join(", ")}]`);
  for (const b of bar) console.log(`  ${b.ok ? "PASS" : "FAIL"} ${b.label} (${b.n})`);
  process.exit(bar.every((b) => b.ok) ? 0 : 1);
}

const exchanges = [];
const fetchImpl = async (url, init) => {
  const body = JSON.parse(String(init.body));
  const response = await fetch(url, init);
  const text = await response.clone().text();
  exchanges.push({ status: response.status, questions: Object.keys(body.questions), state: Object.keys(body.state), response: text });
  return response;
};

let definition;
let state;
let derive;
if (which === "working-note") {
  const texts = JSON.parse(readFileSync(arg("messages"), "utf8"));
  const items = arg("items") ? JSON.parse(readFileSync(arg("items"), "utf8")).map((item, j) => ({ id: `item-${j}`, ...item })) : [];
  const messages = texts.map((text, i) => ({ id: `msg-${i}`, text }));
  const input = workingNoteDecisionInput({ messages, items, model });
  if (!input) throw new Error("the slice does not fit the protocol's limits");
  ({ definition, state } = input);
  derive = (run) => workingNoteOpsFromRun(run, { messages: input.messages, items });
} else if (which === "learning") {
  state = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: arg("owner", "") }, reply: { id: "reply-0", text: arg("reply", "") }, recalledMemoryIds: [] }, model);
  if (!state) throw new Error("the turn does not fit the protocol's limits");
  definition = MEMORY_DECISION_DEFINITION;
  derive = (run) => memoryDecisionFromRun(run, { ownerMessageId: "msg-0" });
} else if (which === "recall-relevance") {
  const { recallCheckOwnerText } = await import("../packages/mindstone-gateway/dist/recall-check.js");
  const owner = recallCheckOwnerText(arg("owner", ""));
  if ("skip" in owner) throw new Error(`the gateway would skip this message (${owner.skip}): nothing is asked`);
  state = recallRelevanceState(owner.text, arg("memory", ""), arg("title"));
  const framing = recallFramings();
  if (framing.length !== 1) throw new Error("--framing all is for --set; name one framing for a single memory");
  definition = RECALL_RELEVANCE_DEFINITIONS[framing[0]];
  derive = (run) => ({ framing: framing[0], reading: readRecallRelevance(run, definition), kept: readRecallRelevance(run, definition) !== "not_relevant" });
} else {
  throw new Error("--definition is working-note, learning or recall-relevance");
}

if (which === "working-note" && args.includes("--per-message")) {
  // Comparison: each message asked alone (its own one-message Definition). Version 2 already asks each message in
  // its own request (group m<i>); this also leaves the items' close questions out.
  const texts = JSON.parse(readFileSync(arg("messages"), "utf8"));
  for (const [i, text] of texts.entries()) {
    const one = workingNoteDecisionInput({ messages: [{ id: `msg-${i}`, text }], items: [], model });
    const r = await runDecision({ definition: one.definition, state: one.state, model, baseUrl: base, timeoutMs: 120_000 });
    const show = (id) => { const a = r.answers[id]; return a ? `${JSON.stringify(a.value)} p=${a.probability.toFixed(3)}${a.certain ? "" : " UNCERTAIN"}` : "-"; };
    console.log(`alone msg-${i}: rule ${show("m0_rule")}; decision ${show("m0_decision")}; task ${show("m0_task")}; fact ${show("m0_fact")}; importance ${show("m0_importance")}; own ${show("m0_own")}`);
  }
  process.exit(0);
}
const run = await runDecision({ definition, state, model, baseUrl: base, timeoutMs: 120_000, fetchImpl });
console.log(`definition ${run.definition.name} v${run.definition.version} ${run.definition.hash}; ${run.requests} request(s), ${run.durationMs} ms; allCertain=${run.allCertain}${which === "working-note" ? " (not a gate: rules are gated per item)" : ""}`);
for (const [i, ex] of exchanges.entries()) console.log(`\nrequest ${i + 1}: HTTP ${ex.status}; questions ${ex.questions.join(", ")}; state ${ex.state.join(", ")}\n  raw: ${ex.response}`);
console.log("\nanswers (value, probability, band, certain):");
for (const question of definition.questions) {
  const a = run.answers[question.id];
  console.log(`  ${question.id.padEnd(18)} ${(question.isolated ? "alone" : question.group ? `group ${question.group}` : "shared").padEnd(10)} ${a ? `${JSON.stringify(a.value).padEnd(14)} p=${a.probability.toFixed(3)} band=${question.abstainBelow} ${a.certain ? "certain" : "UNCERTAIN"}` : "(no answer)"}`);
}
console.log("\nderived:", JSON.stringify(derive(run), null, 2));

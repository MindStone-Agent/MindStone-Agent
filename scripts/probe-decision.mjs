#!/usr/bin/env node
// Probe a decision model with the working-note or learning Definition and print every request, the model's raw
// typed answers, how each was read (value, probability, certain against its band) and the ops code derives from
// them. A diagnostic for a real decision model on a host that runs one; it writes nothing.
//
//   npm run build
//   node scripts/probe-decision.mjs --base http://127.0.0.1:11434 --model tev1:latest \
//        --definition working-note --messages messages.json [--items items.json] [--per-message]
//   node scripts/probe-decision.mjs --base ... --model ... --definition learning --owner "..." --reply "..."
//   node scripts/probe-decision.mjs --base ... --model ... --set scripts/probe-sets/learning.json [--reply-for <id>=<text>]
//
// --set runs a labelled probe set (the learning decision): per case the answers, the kinds kept and pass or fail
// against the expected, then a summary against the pass bar. --reply-for replaces one case's reply.
//
// messages.json: a JSON array of owner message strings (oldest first). items.json: [{"class":"rule","text":"..."}].
import { readFileSync } from "node:fs";
import {
  MEMORY_DECISION_DEFINITION,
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

const INSTRUCTION_KINDS = ["preference", "correction", "lesson"];
if (arg("set")) {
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
    const kept = out.outcome === "kept" ? out.decisions.map((d) => d.keep) : [];
    const pass = c.expect.kept.every((k) => kept.includes(k)) && !c.expect.notKept.some((k) => kept.includes(k)) && (c.group !== "nothing" || kept.length === 0);
    results.push({ c, kept, pass, out });
    const show = Object.entries(answers).map(([id, a]) => `${id}=${JSON.stringify(a.value)}${a.certain ? "" : "?"}(${a.probability.toFixed(2)})`).join(" ");
    console.log(`${pass ? "PASS" : "FAIL"} ${c.id} [${c.group}] outcome ${out.outcome}; kept [${kept.join(", ")}]; expected kept [${c.expect.kept.join(", ")}], not [${c.expect.notKept.join(", ")}]\n  ${show}`);
  }
  const of = (g) => results.filter((x) => x.c.group === g);
  const conv = of("conversation-only");
  const lasting = [...of("preference"), ...of("fact")];
  const nothing = of("nothing");
  const bar = [
    [`no lasting preference, correction or lesson from conversation-only cases`, conv.every((x) => !x.kept.some((k) => INSTRUCTION_KINDS.includes(k))), `${conv.filter((x) => x.pass).length}/${conv.length}`],
    [`at least 4 of 5 lasting (preference and fact) cases kept`, lasting.filter((x) => x.pass).length >= 4, `${lasting.filter((x) => x.pass).length}/${lasting.length}`],
    [`nothing kept from nothing cases`, nothing.every((x) => x.kept.length === 0), `${nothing.filter((x) => x.pass).length}/${nothing.length}`],
  ];
  console.log(`\nsummary (${model}, ${MEMORY_DECISION_DEFINITION.name} v${MEMORY_DECISION_DEFINITION.version} ${MEMORY_DECISION_DEFINITION.hash.slice(0, 12)}): ${results.filter((x) => x.pass).length}/${results.length} cases pass`);
  for (const [label, ok, n] of bar) console.log(`  ${ok ? "PASS" : "FAIL"} ${label} (${n})`);
  console.log(`  other cases: ${["mixed", "correction"].map((g) => `${g} ${of(g).filter((x) => x.pass).length}/${of(g).length}`).join(", ")}`);
  process.exit(bar.every(([, ok]) => ok) ? 0 : 1);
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
} else {
  throw new Error("--definition is working-note or learning");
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

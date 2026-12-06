#!/usr/bin/env node
// Probe a decision model with the working-note or learning Definition and print every request, the model's raw
// typed answers, how each was read (value, probability, certain against its band) and the ops code derives from
// them. A diagnostic for a real decision model on a host that runs one; it writes nothing.
//
//   npm run build
//   node scripts/probe-decision.mjs --base http://127.0.0.1:11434 --model tev1:latest \
//        --definition working-note --messages messages.json [--items items.json] [--per-message]
//   node scripts/probe-decision.mjs --base ... --model ... --definition learning --owner "..." --reply "..."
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
  // Comparison: each message asked alone (its own one-message Definition), to see whether the shared
  // request's other messages change the answers.
  const texts = JSON.parse(readFileSync(arg("messages"), "utf8"));
  for (const [i, text] of texts.entries()) {
    const one = workingNoteDecisionInput({ messages: [{ id: `msg-${i}`, text }], items: [], model });
    const r = await runDecision({ definition: one.definition, state: one.state, model, baseUrl: base, timeoutMs: 120_000 });
    const show = (id) => { const a = r.answers[id]; return a ? `${JSON.stringify(a.value)} p=${a.probability.toFixed(3)}${a.certain ? "" : " UNCERTAIN"}` : "-"; };
    console.log(`alone msg-${i}: class ${show("m0_class")}; importance ${show("m0_importance")}; own ${show("m0_own")}`);
  }
  process.exit(0);
}
const run = await runDecision({ definition, state, model, baseUrl: base, timeoutMs: 120_000, fetchImpl });
console.log(`definition ${run.definition.name} v${run.definition.version} ${run.definition.hash}; ${run.requests} request(s), ${run.durationMs} ms; allCertain=${run.allCertain}`);
for (const [i, ex] of exchanges.entries()) console.log(`\nrequest ${i + 1}: HTTP ${ex.status}; questions ${ex.questions.join(", ")}; state ${ex.state.join(", ")}\n  raw: ${ex.response}`);
console.log("\nanswers (value, probability, band, certain):");
for (const question of definition.questions) {
  const a = run.answers[question.id];
  console.log(`  ${question.id.padEnd(18)} ${a ? `${JSON.stringify(a.value).padEnd(14)} p=${a.probability.toFixed(3)} band=${question.abstainBelow} ${a.certain ? "certain" : "UNCERTAIN"}` : "(no answer)"}`);
}
console.log("\nderived:", JSON.stringify(derive(run), null, 2));

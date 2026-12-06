#!/usr/bin/env bash
# The recall check (#317 PR C): before an owner's turn, the decision model (a stub here, typed questions over
# /v1/systemone) is asked of each auto-recalled memory "is this memory relevant to this turn?", one request per
# memory; a certain no leaves it out of the prompt, anything else keeps it; a hard budget bounds the wait.
#   Units (no gateway):
#   U1. The Definition: one yes/no in its own group, needs owner_message and memory, version 1, not calibrated.
#   U2. Off by default: recallCheckOn and recallCheckSettings with no flag, the flag with no decision model, a
#       refused model; on with both.
#   U3. checkRecallRelevance: each candidate its own request whose state is only the owner's message and that
#       memory; a certain no dropped; yes and uncertain kept; an error kept; a request over the limits kept unsent.
#   U4. The budget: a decision that never answers is kept (timed out), and the check returns within the budget.
#   U5. recallMindStoneMemory: no check, a check that drops nothing and a check that throws give exactly today's
#       result; a drop leaves that memory out of the prompt and names it not_relevant in the diagnostics.
#   U6. recallCheckForTurn: off, a non-owner, a tenant and a delegated child get no check; a refused model
#       records refused and keeps all; a model not validated yet is warmed and keeps all.
#   U7. The admin setting: turning it on needs the advanced permission, off is free.
#   U8. The probe set: every case well formed, no candidate repeated, both labels in every case except the
#       no-relevant one; probe-decision.mjs --definition recall-relevance --set scores a gold stub as passing and a
#       stub that drops a relevant memory as failing (the wrongly dropped count).
#   Gateway (token auth, pi-session, a stub with chat and decision models, recall by words over local documents):
#   G1. Off by default: no decision request at all, every recalled memory in the prompt; doctor says off.
#   G2. Turned on, first turn: the model is probed in the background, recall unfiltered (not_ready).
#   G3. On: each candidate its own request with only its state; the certain no is out of the prompt, yes and
#       uncertain in; one memory_recall_check event with counts, the Definition hash and "not calibrated", and no
#       memory text; usage ledger rows under recall_relevance; the recall event names the drop not_relevant.
#   G4. The prompt with the check on and every answer yes is byte-identical to the prompt with it off.
#   G5. An error keeps the memory; G6. a slow answer past the budget keeps it and the reply doesn't wait.
#   G7. The agent's own mindstone_memory_search results are not filtered (and ask the decision model nothing).
#   G8. A chat model in the decision slot is refused (all kept, then refused, no check request); a non-Ollama
#       provider is refused by config.
#   G9. Through the admin API: on needs the advanced permission, off is free; doctor says on, not calibrated.
# Binds gateway port base+95; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-recall-relevance-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 95))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-} ${gold_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export RC_TOKEN="recall-check-smoke-service-token" RC_ADMIN_TOKEN="recall-check-smoke-admin-token"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
cd "${PROJECT_ROOT}"
echo "== Recall relevance smoke test =="
if [[ "${RC_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- Units. A failure is reported at the end, after the gateway checks have run too.
units_failed=""
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  RECALL_RELEVANCE_DEFINITION, RECALL_CHECK_BUDGET_MS, recallCheckOn, recallCheckSettings, checkRecallRelevance, recallRelevanceState,
  recallMindStoneMemory, createLocalMemoryRecallProvider, upsertIsolatedProvider,
} from "./packages/mindstone-core/dist/index.js";
import { recallCheckForTurn } from "./packages/mindstone-gateway/dist/recall-check.js";
import { isAdvancedChange } from "./packages/mindstone-gateway/dist/admin-api.js";
const bad = [];
const tmp = (label) => fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), `rrc-${label}-`));

// U1.
const q = RECALL_RELEVANCE_DEFINITION.questions;
if (RECALL_RELEVANCE_DEFINITION.name !== "recall_relevance" || RECALL_RELEVANCE_DEFINITION.version !== 1 || RECALL_RELEVANCE_DEFINITION.calibrated !== false || !/^[0-9a-f]{64}$/.test(RECALL_RELEVANCE_DEFINITION.hash)) bad.push("U1 the Definition's name, version, calibration or hash");
if (q.length !== 1 || q[0].id !== "relevant" || q[0].type !== "noul" || q[0].group !== "candidate" || q[0].needs.join() !== "owner_message,memory" || !(q[0].abstainBelow > 0.5)) bad.push("U1 the question: " + JSON.stringify(q));

// U2.
const agentDir = tmp("agent");
upsertIsolatedProvider(agentDir, "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "x" });
upsertIsolatedProvider(agentDir, "plain", { name: "Plain", baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "x" });
const pi = { agentDir };
if (recallCheckOn({}) || recallCheckOn({ memory: {} }) || recallCheckOn({ memory: { recallCheck: {} } })) bad.push("U2 on by default");
if (recallCheckSettings({ routing: { backgroundDecisionModel: "stub/decider", pi } }).on) bad.push("U2 a decision model alone turned it on");
if (recallCheckSettings({ memory: { recallCheck: { enabled: true } } }).on) bad.push("U2 the flag with no decision model turned it on");
const refusedU2 = recallCheckSettings({ routing: { backgroundDecisionModel: "plain/decider", pi }, memory: { recallCheck: { enabled: true } } });
if (refusedU2.on || !refusedU2.refused) bad.push("U2 a non-Ollama provider should be refused: " + JSON.stringify(refusedU2));
const onU2 = recallCheckSettings({ routing: { backgroundDecisionModel: "stub/decider", pi }, memory: { recallCheck: { enabled: true } } });
if (!onU2.on || onU2.decision?.model !== "decider" || onU2.decision?.baseUrl !== "http://127.0.0.1:9") bad.push("U2 on: " + JSON.stringify(onU2));

// U3. A fake decide: answers by the marker in the memory it was given.
const run = (value, p, certain) => ({ answers: { relevant: { type: "noul", value, probability: p, certain } }, requests: 1 });
const asked = [];
const fakeDecide = async ({ state }) => {
  asked.push(state);
  const m = /RC-[A-Z]+/.exec(state.memory)?.[0];
  if (m === "RC-ERR") throw new Error("boom");
  if (m === "RC-NO") return run(false, 0.97, true);
  if (m === "RC-UNSURE") return run(false, 0.65, false);
  return run(true, 0.95, true);
};
const cands = [["a", "first RC-YES note"], ["b", "second RC-NO note"], ["c", "third RC-UNSURE note"], ["d", "fourth RC-ERR note"], ["e", "fifth note " + "x".repeat(70_000) + " RC-NO"]].map(([key, text]) => ({ key, text }));
const KEY = "sk-proj-RECALLCHECKUNITKEY0011223344";
const r3 = await checkRecallRelevance({ ownerMessage: "what about the notes? my key " + KEY, candidates: cands, decide: fakeDecide, model: "decider" });
if ([...r3.drop].join() !== "b") bad.push("U3 only the certain no is dropped: " + [...r3.drop].join());
if (r3.answers.join() !== "relevant,not_relevant,uncertain,error,relevant" && r3.answers.join() !== "relevant,not_relevant,uncertain,error,not_relevant") bad.push("U3 the answers: " + r3.answers.join());
// The long one is cut to fit, so it is asked (and its marker is cut off: answered yes, kept).
if (r3.summary.candidates !== 5 || r3.summary.dropped !== 1 || r3.summary.keptUncertain !== 1 || r3.summary.errors !== 1 || r3.summary.timedOut !== 0 || r3.summary.calibrated !== false || r3.summary.calibration !== "not calibrated" || r3.summary.definition.hash !== RECALL_RELEVANCE_DEFINITION.hash) bad.push("U3 the summary: " + JSON.stringify(r3.summary));
if (asked.length !== 5) bad.push(`U3 one request per candidate: ${asked.length}`);
for (const [i, state] of asked.entries()) {
  if (Object.keys(state).sort().join() !== "memory,owner_message") bad.push("U3 the state's keys: " + Object.keys(state).join());
  const mine = cands.find((c) => state.memory.startsWith(c.text.slice(0, 12)));
  const others = cands.filter((c) => c !== mine && state.memory.includes(c.text.slice(0, 12)));
  if (!mine || others.length) bad.push(`U3 request ${i}: the state holds another candidate or none of its own`);
  if (JSON.stringify(state).includes(KEY)) bad.push("U3 a key reached the state unmasked");
  if (state.memory.length > 2100 || state.owner_message.length > 2100) bad.push("U3 the state is not bounded");
}
const exact = recallRelevanceState("the message", "the memory");
if (exact.owner_message !== "the message" || exact.memory !== "the memory") bad.push("U3 recallRelevanceState: " + JSON.stringify(exact));

// U4. The budget.
const never = () => new Promise(() => {});
const t4 = Date.now();
const r4 = await checkRecallRelevance({ ownerMessage: "m", candidates: [{ key: "a", text: "RC-NO one" }, { key: "b", text: "RC-NO two" }, { key: "c", text: "RC-NO three" }], decide: never, model: "decider", budgetMs: 300 });
const took4 = Date.now() - t4;
if (took4 > 1000 || r4.drop.size !== 0 || r4.summary.timedOut !== 3 || r4.summary.checked !== 0) bad.push(`U4 a decision that never answers: ${took4} ms, ${JSON.stringify(r4.summary)}`);
if (RECALL_CHECK_BUDGET_MS !== 3000) bad.push("U4 the documented budget is 3 s: " + RECALL_CHECK_BUDGET_MS);
// Slow answers after the budget are ignored: still kept.
const slow = async ({ state }) => { await new Promise((r) => setTimeout(r, 500)); return run(false, 0.97, true); };
const r4b = await checkRecallRelevance({ ownerMessage: "m", candidates: [{ key: "a", text: "x" }], decide: slow, model: "decider", budgetMs: 100 });
await new Promise((r) => setTimeout(r, 600));
if (r4b.drop.size !== 0 || r4b.summary.timedOut !== 1) bad.push("U4 a late certain no still dropped: " + JSON.stringify(r4b.summary));

// U5. recallMindStoneMemory with and without a check.
const docs = [
  { id: "d-yes", kind: "memory", title: "Yes", text: "The harbor gate code is RC-YES 4471." },
  { id: "d-no", kind: "memory", title: "No", text: "The harbor cafe sells RC-NO pastries." },
  { id: "d-unsure", kind: "memory", title: "Unsure", text: "The harbor master RC-UNSURE retires soon." },
];
const entries = [{ id: "u1", role: "user", text: "What is the harbor gate code?", ts: new Date().toISOString() }];
const base5 = { agentId: "default", entries, provider: createLocalMemoryRecallProvider(docs), config: { minScore: 0.1, maxResults: 8 } };
const plain = await recallMindStoneMemory(base5);
const strip = (r) => JSON.stringify({ ...r, check: undefined });
const keepAll = async ({ candidates }) => ({ drop: new Set(), summary: { outcome: "checked", candidates: candidates.length } });
const withNone = await recallMindStoneMemory({ ...base5, check: keepAll });
if (strip(withNone) !== strip(plain) || withNone.check?.candidates !== 3) bad.push("U5 a check that drops nothing changed recall");
const throws = await recallMindStoneMemory({ ...base5, check: async () => { throw new Error("check down"); } });
if (JSON.stringify(throws) !== JSON.stringify(plain)) bad.push("U5 a check that throws changed recall");
const realCheck = async ({ query, candidates }) => {
  const r = await checkRecallRelevance({ ownerMessage: query, candidates, decide: fakeDecide, model: "decider" });
  return { drop: r.drop, summary: r.summary };
};
const dropped = await recallMindStoneMemory({ ...base5, check: realCheck });
if (dropped.promptText?.includes("RC-NO") || !dropped.promptText?.includes("RC-YES") || !dropped.promptText?.includes("RC-UNSURE") || dropped.hits.length !== 2) bad.push("U5 the drop: " + dropped.promptText);
if (!dropped.diagnostics.rejected.some((r) => r.id === "d-no" && r.reason === "not_relevant")) bad.push("U5 the drop is not in the diagnostics: " + JSON.stringify(dropped.diagnostics.rejected));
if (dropped.check?.dropped !== 1) bad.push("U5 the record: " + JSON.stringify(dropped.check));

// U6. recallCheckForTurn.
const config6 = { routing: { backgroundDecisionModel: "stub/decider", pi }, memory: { recallCheck: { enabled: true } } };
const gateCalls = [];
const fakeGate = (validated = true, refusal) => ({
  refusal: () => refusal,
  validated: () => validated,
  warm: (t) => { gateCalls.push(["warm", t.model]); },
  decide: async (input) => { gateCalls.push(["decide", input.definition.name, Object.keys(input.state).sort().join()]); return { ...run(false, 0.97, true), definition: input.definition, model: input.target.name, allCertain: true, calibrated: false, durationMs: 1 }; },
});
if (recallCheckForTurn({ config: {}, audience: "owner", delegateChild: false }, { gate: fakeGate() })) bad.push("U6 off, yet a check");
if (recallCheckForTurn({ config: config6, audience: "non_owner", delegateChild: false }, { gate: fakeGate() })) bad.push("U6 a non-owner turn got a check");
if (recallCheckForTurn({ config: config6, audience: "tenant", delegateChild: false }, { gate: fakeGate() })) bad.push("U6 a tenant run got a check");
if (recallCheckForTurn({ config: config6, audience: "owner", delegateChild: true }, { gate: fakeGate() })) bad.push("U6 a delegated child got a check");
const one = [{ key: "k", text: "RC-NO memory" }];
const cRef = await recallCheckForTurn({ config: { ...config6, routing: { ...config6.routing, backgroundDecisionModel: "plain/decider" } }, audience: "owner", delegateChild: false }, { gate: fakeGate() })?.({ query: "q", candidates: one });
if (cRef?.summary.outcome !== "refused" || cRef.drop.size) bad.push("U6 refused by config: " + JSON.stringify(cRef?.summary));
const cHeld = await recallCheckForTurn({ config: config6, audience: "owner", delegateChild: false }, { gate: fakeGate(true, { reason: "a chat model" }) })({ query: "q", candidates: one });
if (cHeld.summary.outcome !== "refused" || cHeld.drop.size) bad.push("U6 refused by the gate: " + JSON.stringify(cHeld.summary));
gateCalls.length = 0;
const cCold = await recallCheckForTurn({ config: config6, audience: "owner", delegateChild: false }, { gate: fakeGate(false) })({ query: "q", candidates: one });
if (cCold.summary.outcome !== "not_ready" || cCold.drop.size || gateCalls.map((c) => c[0]).join() !== "warm") bad.push("U6 not validated: " + JSON.stringify(cCold.summary) + " " + JSON.stringify(gateCalls));
gateCalls.length = 0;
const cOn = await recallCheckForTurn({ config: config6, audience: "owner", delegateChild: false }, { gate: fakeGate() })({ query: "q", candidates: one });
if (cOn.summary.outcome !== "checked" || [...cOn.drop].join() !== "k" || cOn.summary.model !== "stub/decider" || gateCalls.join("|") !== "decide,recall_relevance,memory,owner_message") bad.push("U6 on: " + JSON.stringify(cOn.summary) + " " + JSON.stringify(gateCalls));

// U7.
if (!isAdvancedChange("memory.recallCheck.enabled", { memory: { recallCheck: { enabled: true } } }, {})) bad.push("U7 turning it on should need the permission");
if (isAdvancedChange("memory.recallCheck.enabled", { memory: { recallCheck: { enabled: false } } }, { memory: { recallCheck: { enabled: true } } })) bad.push("U7 turning it off should be free");
if (isAdvancedChange("memory.recallCheck.enabled", { memory: { recallCheck: { enabled: true } } }, { memory: { recallCheck: { enabled: true } } })) bad.push("U7 leaving it on should be free");

// U8. The probe set, well formed.
const set = JSON.parse(fs.readFileSync("scripts/probe-sets/recall-relevance.json", "utf8"));
const texts = new Set();
let total = 0;
for (const c of set.cases) {
  if (!c.id || !c.owner || !Array.isArray(c.candidates) || c.candidates.length < 3) bad.push(`U8 case ${c.id} is malformed`);
  for (const cand of c.candidates) {
    total += 1;
    if (typeof cand.text !== "string" || typeof cand.relevant !== "boolean" || !cand.why || !cand.kind) bad.push(`U8 case ${c.id}: a candidate is malformed`);
    if (texts.has(cand.text)) bad.push(`U8 case ${c.id}: a candidate is repeated`);
    texts.add(cand.text);
  }
  if (c.id !== "no-relevant" && !(c.candidates.some((x) => x.relevant) && c.candidates.some((x) => !x.relevant))) bad.push(`U8 case ${c.id} lacks one of the labels`);
}
if (set.cases.length < 40 || total < 200) bad.push(`U8 the set's size: ${set.cases.length} cases, ${total} candidates`);
if (!set.cases.some((c) => c.candidates.some((x) => x.kind === "implied" && x.relevant))) bad.push("U8 no relevant-by-implication case");

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# U8 (continued): probe-decision.mjs --set against stubs that answer from the gold labels.
probe_failed=""
node --input-type=module >"${TEMP_RUNTIME}/gold.json" <<'JS' &
import fs from "node:fs";
import { startSystemOneStub } from "./scripts/stub-systemone.mjs";
const set = JSON.parse(fs.readFileSync("scripts/probe-sets/recall-relevance.json", "utf8"));
const gold = new Map(set.cases.flatMap((c) => c.candidates.map((x) => [x.text, x.relevant])));
// "gold": the answers follow the labels. "spoil": one relevant memory (boat-haulout's first) answered a certain no.
const { port } = await startSystemOneStub({
  needs: (id) => (id === "relevant" ? ["owner_message", "memory"] : undefined),
  answer: ({ model, state }) => {
    const relevant = gold.get(state.memory);
    if (relevant === undefined) return { noul: 0.5 };
    if (model === "spoil" && state.memory.startsWith("The sailboat Kestrel is hauled out")) return { noul: 0.02 };
    return { noul: relevant ? 0.97 : 0.03 };
  },
  isDecisionModel: () => true,
});
process.stdout.write(JSON.stringify({ port }) + "\n");
JS
gold_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/gold.json" ]] && break; sleep 0.1; done
GOLD_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/gold.json")"
if ! node scripts/probe-decision.mjs --base "http://127.0.0.1:${GOLD_PORT}" --model gold --definition recall-relevance --set scripts/probe-sets/recall-relevance.json >"${TEMP_RUNTIME}/probe-gold.txt" 2>&1; then
  echo "FAIL U8 the gold stub should pass the probe set:"; tail -n 12 "${TEMP_RUNTIME}/probe-gold.txt"; probe_failed=1
fi
grep -q "relevant wrongly dropped 0 of" "${TEMP_RUNTIME}/probe-gold.txt" || { echo "FAIL U8 the gold summary"; tail -n 8 "${TEMP_RUNTIME}/probe-gold.txt"; probe_failed=1; }
if node scripts/probe-decision.mjs --base "http://127.0.0.1:${GOLD_PORT}" --model spoil --definition recall-relevance --set scripts/probe-sets/recall-relevance.json >"${TEMP_RUNTIME}/probe-spoil.txt" 2>&1; then
  echo "FAIL U8 a stub that drops a relevant memory should fail the probe set"; probe_failed=1
fi
grep -q "relevant wrongly dropped 1 of" "${TEMP_RUNTIME}/probe-spoil.txt" && grep -q "WRONGLY DROPPED" "${TEMP_RUNTIME}/probe-spoil.txt" || { echo "FAIL U8 the spoiled summary should count one wrongly dropped"; tail -n 8 "${TEMP_RUNTIME}/probe-spoil.txt"; probe_failed=1; }
kill "${gold_pid}" >/dev/null 2>&1 || true; wait "${gold_pid}" 2>/dev/null || true; gold_pid=""

# --- Gateway.
export STUB_RC_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_RC_RECORD}"
export STUB_RC_SLOW_MS=8000
node scripts/stub-recall-check.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const a = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] }, { replace: true });
const b = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "plain", { name: "Plain chat server", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] });
if (!a.wrote || !b.wrote) { console.error("could not register the stub providers"); process.exit(1); }'
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "RC_TOKEN" }, admin: { tokenEnv: "RC_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/chat", backgroundDecisionModel: "stub/decider", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/chat" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
const doc = (id, text) => ({ id, kind: "memory", title: id, text });
// Recall by words over local documents (no embedder, no index, no memory files): each test has its own word.
c.memory = { ...(c.memory ?? {}), autoRecall: true, vectorStore: "memory", files: { enabled: false }, index: { enabled: false }, recall: { minScore: 0.1, maxResults: 8, maxPromptTokens: 4000 },
  localDocuments: [
    // No word of three letters or more is shared across groups ("the" included), so each query recalls only its own.
    doc("harbor-yes", "Harbor gate code is 4471 RC-YES."), doc("harbor-no", "Harbor cafe sells almond pastries RC-NO."), doc("harbor-unsure", "Harbor master retires in spring RC-UNSURE."),
    doc("meadow-one", "Meadow path floods after rain RC-YES."), doc("meadow-two", "Meadow fence sticks during winter RC-YES."),
    doc("orchard-err", "Orchard ladder sits in shed RC-ERR."), doc("orchard-yes", "Orchard apples ripen in September RC-YES."),
    doc("glacier-slow", "Glacier tour leaves at dawn RC-SLOW."), doc("glacier-yes", "Glacier hut sleeps six RC-YES."),
    doc("lantern-no", "Lantern festival tickets sold out RC-NO."), doc("lantern-yes", "Lantern batteries are size AA RC-YES."),
  ] };
delete c.memory.embeddingProvider;
delete c.memory.recallCheck;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
import { runtimePathsFromEnv, RECALL_RELEVANCE_DEFINITION } from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const paths = runtimePathsFromEnv();
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
const auth = { authorization: `Bearer ${process.env.RC_TOKEN}` };
const admin = { ...auth, "x-mindstone-admin-token": process.env.RC_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const records = () => fs.readFileSync(process.env.STUB_RC_RECORD, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
let n = 0;
async function chat(text) {
  n += 1;
  const conv = `rc-${n}`;
  const before = records().length;
  const started = Date.now();
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "x-mindstone-conversation-id": conv }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${n}: ${res.status} ${raw.slice(0, 300)}`);
  const ms = Date.now() - started;
  const sent = records().slice(before);
  const chats = sent.filter((r) => r.role === "chat" && r.user.includes(text.slice(0, 20)));
  return { conv, ms, sent, checks: sent.filter((r) => r.role === "check"), probes: sent.filter((r) => r.role === "probe"), system: chats[0]?.system ?? "", chats };
}
const entriesOf = (conv) => {
  const out = [];
  for (const name of fs.readdirSync(paths.transcriptDir)) {
    if (!name.endsWith(".jsonl")) continue;
    for (const line of fs.readFileSync(path.join(paths.transcriptDir, name), "utf8").split("\n").filter(Boolean)) {
      const e = JSON.parse(line);
      if (typeof e.sessionKey === "string" && e.sessionKey.endsWith(`:${conv}`)) out.push(e);
    }
  }
  return out;
};
const eventOf = (conv, name) => entriesOf(conv).filter((e) => e.metadata?.event === name).at(-1);
const recallBlock = (system) => { const i = system.indexOf("Relevant MindStone memory follows"); return i < 0 ? "" : system.slice(i); };
const waitFor = async (pred, ms = 5000) => { const until = Date.now() + ms; while (Date.now() < until) { if (pred()) return true; await sleep(100); } return false; };
const doctor = () => { try { return execFileSync("./scripts/mindstone", ["doctor"], { encoding: "utf8", env: process.env }); } catch (error) { return String(error.stdout ?? ""); } };
const ledger = (purpose) => {
  const db = `${root}/mindstone/usage/usage.sqlite`;
  if (!fs.existsSync(db)) return 0;
  const d = new DatabaseSync(db, { readOnly: true });
  const row = d.prepare("SELECT COUNT(*) AS n FROM usage_calls WHERE purpose = ?").get(purpose);
  d.close();
  return row?.n ?? 0;
};
// A turn that leaves the decision model validated (its probe answered) before the next check.
async function warm() {
  const probesBefore = records().filter((r) => r.role === "probe").length;
  await chat("warm the meadow path");
  if (!(await waitFor(() => records().filter((r) => r.role === "probe").length > probesBefore))) bad.push("warm: no probe was sent");
  await sleep(300);
}

// G1. Off by default.
const g1 = await chat("What is the harbor gate code?");
if (g1.sent.some((r) => ["check", "probe", "show", "tags"].includes(r.role))) bad.push("G1 off by default: a decision request: " + JSON.stringify(g1.sent.map((r) => r.role)));
for (const m of ["RC-YES", "RC-NO", "RC-UNSURE"]) if (!recallBlock(g1.system).includes(m)) bad.push(`G1 off: ${m} should be in the prompt`);
if (eventOf(g1.conv, "memory_recall_check")) bad.push("G1 off: a recall check event");
const off1 = doctor().replace(/\n\s+/g, " ");
if (!/The recall check is off[^|]*memory\.recallCheck\.enabled is not true/.test(off1)) bad.push("G1 doctor should say off: " + off1.split("\n").filter((l) => l.includes("recall check")).join(" | "));
const meadowOff = await chat("Tell me about the meadow");

// G2. Turned on: the first turn finds the model not validated, probes it in the background, keeps everything.
setConfig((c) => { c.memory.recallCheck = { enabled: true }; });
const g2 = await chat("What is the harbor gate code?");
const e2 = eventOf(g2.conv, "memory_recall_check");
if (e2?.metadata?.outcome !== "not_ready" || g2.checks.length) bad.push("G2 the first turn: " + JSON.stringify(e2?.metadata) + " checks " + g2.checks.length);
if (!recallBlock(g2.system).includes("RC-NO")) bad.push("G2 not ready: everything should be kept");
if (!(await waitFor(() => records().some((r) => r.role === "probe")))) bad.push("G2 no background probe");
await sleep(300);

// G3. On.
const ledgerBefore = ledger("recall_relevance");
const g3 = await chat("What is the harbor gate code?");
const block3 = recallBlock(g3.system);
if (block3.includes("RC-NO") || !block3.includes("RC-YES") || !block3.includes("RC-UNSURE")) bad.push("G3 the prompt: " + block3.slice(0, 400));
if (g3.checks.length !== 3) bad.push(`G3 one request per candidate: ${g3.checks.length}`);
for (const r of g3.checks) {
  const keys = Object.keys(r.state ?? {}).sort().join();
  const markers = String(r.state?.memory ?? "").match(/RC-[A-Z]+/g) ?? [];
  if (keys !== "memory,owner_message" || markers.length !== 1 || r.questionIds?.join() !== "relevant" || r.rejected || !String(r.state.owner_message).includes("harbor gate code")) bad.push("G3 a request's state: " + JSON.stringify(r));
}
const e3 = eventOf(g3.conv, "memory_recall_check")?.metadata;
if (!e3 || e3.outcome !== "checked" || e3.candidates !== 3 || e3.checked !== 3 || e3.dropped !== 1 || e3.keptRelevant !== 1 || e3.keptUncertain !== 1 || e3.timedOut !== 0 || e3.errors !== 0 || e3.calibrated !== false || e3.calibration !== "not calibrated" || e3.definition?.hash !== RECALL_RELEVANCE_DEFINITION.hash || e3.purpose !== "recall_relevance" || e3.model !== "stub/decider" || e3.budgetMs !== 3000) bad.push("G3 the event: " + JSON.stringify(e3));
const e3all = JSON.stringify(eventOf(g3.conv, "memory_recall_check"));
if (/harbor|RC-|pastries|4471/.test(e3all)) bad.push("G3 the event holds memory text: " + e3all);
const inj3 = eventOf(g3.conv, "memory_recall_injected")?.metadata;
if (!inj3?.diagnostics?.rejected?.some((r) => r.id === "harbor-no" && r.reason === "not_relevant") || inj3.hits?.some((h) => h.id === "harbor-no")) bad.push("G3 the recall event: " + JSON.stringify(inj3?.diagnostics));
if (!(await waitFor(() => ledger("recall_relevance") - ledgerBefore === 3, 3000))) bad.push(`G3 ledger rows: ${ledger("recall_relevance") - ledgerBefore}`);

// G4. Every answer yes: the prompt is byte-identical to the prompt with the check off.
const meadowOn = await chat("Tell me about the meadow");
if (meadowOn.checks.length !== 2) bad.push(`G4 the meadow turn's checks: ${meadowOn.checks.length}`);
if (!recallBlock(meadowOff.system) || recallBlock(meadowOn.system) !== recallBlock(meadowOff.system)) bad.push("G4 the recall block differs:\n" + recallBlock(meadowOff.system) + "\n---\n" + recallBlock(meadowOn.system));

// G5. An error keeps the memory.
const g5 = await chat("Where is the orchard ladder?");
const e5 = eventOf(g5.conv, "memory_recall_check")?.metadata;
if (!recallBlock(g5.system).includes("RC-ERR") || !recallBlock(g5.system).includes("RC-YES") || e5?.errors < 1 || e5?.dropped !== 0) bad.push("G5 an error: " + JSON.stringify(e5));
await warm();

// G6. A slow answer past the budget: kept, and the reply doesn't wait for it.
const g6 = await chat("When does the glacier tour leave?");
const e6 = eventOf(g6.conv, "memory_recall_check")?.metadata;
if (g6.ms > 6500) bad.push(`G6 the reply waited for the slow answer: ${g6.ms} ms`);
if (!recallBlock(g6.system).includes("RC-SLOW") || e6?.timedOut !== 1 || e6?.dropped !== 0 || !(e6?.durationMs <= 3600)) bad.push("G6 the budget: " + JSON.stringify(e6) + ` ${g6.ms} ms`);
await sleep(5500);
await warm();

// G7. The agent's own memory search: not filtered, no decision request for it.
const g7 = await chat('M-CALL mindstone_memory_search {"query":"lantern"}');
const toolOut = g7.chats.flatMap((c) => c.toolMessages).join("\n");
if (!toolOut.includes("RC-NO") || !toolOut.includes("RC-YES")) bad.push("G7 the search tool's result was filtered: " + toolOut.slice(0, 400));
if (g7.checks.length !== 2 || g7.checks.some((r) => !/lantern/i.test(r.state.memory))) bad.push(`G7 decision requests: ${g7.checks.length} (only the two auto-recall candidates)`);
if (recallBlock(g7.system).includes("RC-NO")) bad.push("G7 auto-recall should still drop the certain no");

// G8. Refusals.
setConfig((c) => { c.routing.backgroundDecisionModel = "stub/chat"; });
const g8a = await chat("What is the harbor gate code?");
await waitFor(() => records().filter((r) => r.role === "show").length > 0, 3000);
await sleep(500);
const g8b = await chat("What is the harbor gate code?");
const e8b = eventOf(g8b.conv, "memory_recall_check")?.metadata;
if (g8a.checks.length || g8b.checks.length || e8b?.outcome !== "refused" || !recallBlock(g8b.system).includes("RC-NO")) bad.push("G8 a chat model in the slot: " + JSON.stringify(e8b) + ` checks ${g8a.checks.length + g8b.checks.length}`);
setConfig((c) => { c.routing.backgroundDecisionModel = "plain/decider"; });
const g8c = await chat("What is the harbor gate code?");
const e8c = eventOf(g8c.conv, "memory_recall_check")?.metadata;
if (g8c.sent.some((r) => r.role !== "chat") || e8c?.outcome !== "refused" || !recallBlock(g8c.system).includes("RC-NO")) bad.push("G8 a non-Ollama provider: " + JSON.stringify(e8c));
setConfig((c) => { c.routing.backgroundDecisionModel = "stub/decider"; });

// G9. The admin API and doctor.
const patch = (body) => fetch(`${process.env.BASE}/admin/config/memory`, { method: "PATCH", headers: admin, body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
const grant = (on) => fetch(`${process.env.BASE}/admin/permissions/advanced`, { method: "POST", headers: admin, body: JSON.stringify(on ? { enabled: true, confirm: "enable advanced settings" } : { enabled: false }) }).then((r) => r.status);
const on9 = doctor().replace(/\n\s+/g, " ");
if (!/The recall check is on[^|]*decision model stub\/decider, not calibrated/.test(on9)) bad.push("G9 doctor should say on: " + on9.split("\n").filter((l) => l.includes("recall check")).join(" | "));
const off9 = await patch({ recallCheck: { enabled: false } });
if (off9.status !== 200 || readConfig().memory.recallCheck?.enabled !== false) bad.push("G9 turning it off should be free: " + JSON.stringify(off9));
const deny9 = await patch({ recallCheck: { enabled: true } });
if (deny9.status !== 403 || readConfig().memory.recallCheck?.enabled === true) bad.push("G9 turning it on without the permission should be refused: " + JSON.stringify(deny9));
if (await grant(true) !== 200) bad.push("G9 could not grant the permission");
const allow9 = await patch({ recallCheck: { enabled: true } });
if (allow9.status !== 200 || readConfig().memory.recallCheck?.enabled !== true) bad.push("G9 turning it on with the permission: " + JSON.stringify(allow9));
await grant(false);

const rejected = records().filter((r) => r.rejected);
if (rejected.length) bad.push("the stub refused requests: " + JSON.stringify(rejected));
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("gateway ok");
JS

if [[ -n "${units_failed}" || -n "${probe_failed}" ]]; then echo "FAIL: unit checks (see above)" >&2; exit 1; fi
echo "Recall relevance smoke test passed."

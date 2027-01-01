#!/usr/bin/env bash
# Decision models (#317 phase 2): the /v1/systemone client and Definition runner in packages/mindstone-core/src/decision,
# the learning and working-note mappings, the refusal rules, the probe, the setup default and doctor. Stub only:
# every request goes to scripts/stub-systemone.mjs on a loopback port; no model is ever run.
#   D1. Wire shape per type (noul, choice in definition order, score levels), only the needed state sent.
#   D2. Splitting: one shared request plus one per isolated question.
#   D3. Local limit refusals, each one, nothing sent: 0 and 65 questions, 1 and 25 options, 1 and 11 levels,
#       blank descriptions, a body over 65,536 bytes, an empty state, a missing state key.
#   D4. Every error mapping: 401/403 auth, 404 JSON model not found, 404 text no /v1/systemone, 413, 400/422 with
#       the server's message truncated, 500, a 200 that isn't JSON or has no answers, a malformed answer, a
#       closed port, a timeout. 429 with Retry-After is retried; 529 past the deadline is "backend busy".
#   D5. Reading answers: a choice tie goes to the option listed first; a score is its most likely level, not the
#       rounded mean; a yes/no below its band is uncertain.
#   D6. Definitions: a band of 0.5 or less, or above 1, is refused; the question-set hash is stable, and changes
#       when a question changes.
#   D7. Refusals: cloud tags, ollama.com, a non-Ollama provider, remote models (/api/show and /api/tags), chat
#       models; the probe passes and fails.
#   D8. The learning and working-note mappings (uncertain means no change; a rule needs its own answers certain;
#       quoted text, or a message whose rule is refused, adds nothing). Learning v3, one keep_<kind> per kind: two
#       kinds kept (D8a); a certain guard drops every instruction kind and keeps a fact (D8b); an uncertain guard
#       drops nothing (D8c); an uncertain keep keeps nothing of its kind (D8d); all no is none whatever from_owner says
#       (D8e); from_owner no or unsure keeps nothing (D8f); lasting_instruction gates nothing (D8g); a dropped kind
#       beside an uncertain one is conversation_only (D8h).
#   D12. The u339 M1 on learning v3: the classification request carries the owner's message alone; the fact is kept
#        and the conversation rule dropped.
#   D9. Setup: tev1 is the memory section's default when Ollama lists it, off otherwise, and onboarding offers it;
#       doctor names the decision model and "not calibrated", warns with the fix for a refused one, suggests tev1,
#       and reports a probe it couldn't wait for as "not checked yet".
#   D11. Replayed real-model answers (the live check, #339): a shared request answering identically for every
#        message no longer drives ops (each message is asked in its own request); the rule gate is per item; a
#        message holding a fact and a rule gives both.
#   D13. The learning probe set and its runner: strict scoring and the seven-line bar (16 of 19 lasting; nothing kept
#        from quoted or forwarded words, each quoted case strict; at least 80% of decision and open-thread cases); the first 12 cases
#        are main's, unchanged (D13a); the runner's
#        header (the digest Ollama lists, its version, the commit and dirty flag as git gives them, the Definition's
#        hash, the set's sha256), its stop when the model isn't listed, --log, and --repeat 2 exiting 2 on a case
#        that differs between passes (D13c); --record's numbers-only record per pass, keyed by case id or by place,
#        none for a pass with an errored case or a --record that can't be written; a checkout outside git, a dirty
#        tree or a pass's record already there refused before that pass is asked or logged, a --log already there
#        refused with its bytes kept (beside a refused --record too), and a --set that isn't JSON refused without a
#        word of it (D13e, in a git repo of its own, so it runs in the mutation checks' copies too).
#        --from-log: the same records rebuilt from a scored run's --log, byte for byte, refused on a Definition hash
#        that isn't the log's, a digest short of 64 hex, a dirty tree, a pass run on one or outside git, the bands'
#        file changed since the logged commit, one certain flag or kept kind that doesn't follow, an errored case, a
#        set that isn't the one a pass read (pass 2's alone included), a set the log names outside scripts/probe-sets
#        (a system file, or a link there to one), a log over its 64 MiB cap or with a line that isn't JSON, a pass
#        that isn't a whole number, an answer to a name the Definition doesn't own, or a record already there (D13f);
#        a refusal writes no pass, overwrites nothing and quotes nothing the files hold.
#   D14. The implicit_learning entry in the measured-digest table: its bands are the live Definition's, and its dev records
#        re-scored against the set give its counts, the same verdict per case in both passes.
#   D10. The byte budget: 12 messages of 2,000 CJK characters (and JSON escapes) fit under 65,536 bytes by a
#        shorter cut or a smaller slice; the strict stub answers 400 to every protocol breach.
#   D13d. The probe runner reads the owner's words as the gateway does: a case of quoted lines only is asked nothing,
#        no request holds a quoted line, the typed words are sent, and the single --owner path skips quotes only.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-decision-smoke.XXXXXX")"
trap 'rm -rf "${TEMP_RUNTIME}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
echo "== Decision model smoke test =="
npm run build:mindstone >/dev/null

node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  DecisionError, defineDecision, runDecision, postSystemOne, readDecisionAnswer, decisionRequestGroups, retryAfterMs,
  resolveDecisionModel, probeDecisionModel, suggestedDecisionTag, isCloudDecisionModelName, ollamaServerRoot,
  MEMORY_DECISION_DEFINITION, memoryDecisionFromRun, memoryLearningSettings, workingNoteSettings, workingNoteDefinition, workingNoteOpsFromRun,
  runMindStoneConfigWizard, runMindStoneOnboardingWizard, getMindStoneDoctorReport, upsertIsolatedProvider, SYSTEMONE_MAX_BODY_BYTES, SYSTEMONE_MAX_BUSY_RETRIES,
  workingNoteDecisionInput, memoryDecisionStateWithinLimits, decisionRunProblem, systemOneRequestProblem, decisionRequestBody,
  MEASURED_DIGESTS, learningMeasuredLive,
} from "./packages/mindstone-core/dist/index.js";
import { DecisionModelGate } from "./packages/mindstone-gateway/dist/decision-model.js";
import { probeSetHashes } from "./scripts/probe-set-hash.mjs";
import { startSystemOneStub, choiceAnswer, scoreAnswer, workingNoteNeeds, fixtureRoutes, defaultAnswer, learningNeeds } from "./scripts/stub-systemone.mjs";

const bad = [];
const expectKind = async (label, fn, kind, check) => {
  try {
    await fn();
    bad.push(`${label}: no error, expected ${kind}`);
  } catch (error) {
    if (!(error instanceof DecisionError) || error.kind !== kind) bad.push(`${label}: expected ${kind}, got ${error?.kind ?? error?.message}`);
    else if (check && !check(error)) bad.push(`${label}: the error: ${error.message}`);
  }
};

// One stub whose behaviour each case sets.
let respond;
let answer;
let delayMs;
let tagsList;
const seen = [];
const stub = await startSystemOneStub({
  respond: (ctx) => respond?.(ctx),
  answer: (ctx) => (answer ?? (() => undefined))(ctx) ?? (ctx.question.type === "noul" ? { noul: 0.9 } : ctx.question.type === "choice" ? choiceAnswer(ctx.question, Object.keys(ctx.question.criteria)[0]) : scoreAnswer(ctx.question, 0)),
  delayMs: (ctx) => delayMs?.(ctx) ?? 0,
  get tags() { return tagsList; },
  // What each test question reads (the wire carries no needs): a state key no asked question needs is a 400.
  needs: (id, state) => ({ yes: ["a"], pick: ["a", "b"], level: ["b"], alone: ["c"] })[id] ?? workingNoteNeeds(id, state) ?? Object.keys(state),
  record: (entry) => seen.push(entry),
});
const base = `http://127.0.0.1:${stub.port}`;
const reset = () => { respond = undefined; answer = undefined; delayMs = undefined; tagsList = undefined; seen.length = 0; };
const sysCalls = () => seen.filter((e) => e.route === "systemone");

const Q = {
  yes: { id: "yes", type: "noul", instructions: "Is it so?", criteria: { true: "it is", false: "it is not" }, needs: ["a"], abstainBelow: 0.7 },
  pick: { id: "pick", type: "choice", instructions: "Which one?", criteria: [{ option: "zeta", description: "the last letter" }, { option: "alpha", description: "the first letter" }, { option: "mid", description: "between" }], needs: ["a", "b"], abstainBelow: 0.6 },
  level: { id: "level", type: "score", instructions: "How much?", criteria: ["none", "some", "a lot"], needs: ["b"], abstainBelow: 0.4 + 0.2 },
  alone: { id: "alone", type: "noul", instructions: "Alone?", criteria: { true: "yes", false: "no" }, needs: ["c"], isolated: true, abstainBelow: 0.8 },
};
const def = defineDecision({ name: "t", version: 1, questions: [Q.yes, Q.pick, Q.level, Q.alone] });
const run = (extra = {}) => runDecision({ definition: def, state: { a: "A", b: "B", c: "C", unused: "never sent" }, model: "tev1:latest", baseUrl: `${base}/v1`, timeoutMs: 5000, ...extra });

// D1 and D2.
reset();
const r1 = await run();
const calls1 = sysCalls();
if (calls1.length !== 2) bad.push("D2 a Definition with one isolated question should be 2 requests: " + calls1.length);
const shared = calls1[0];
if (shared?.questionIds.join() !== "yes,pick,level" || calls1[1]?.questionIds.join() !== "alone") bad.push("D2 the requests' questions: " + calls1.map((c) => c.questionIds.join()).join(" | "));
if (JSON.stringify(Object.keys(shared?.state ?? {}).sort()) !== JSON.stringify(["a", "b"]) || JSON.stringify(calls1[1]?.state) !== JSON.stringify({ c: "C" })) bad.push("D1 only the needed state is sent: " + JSON.stringify(calls1.map((c) => c.state)));
if (JSON.stringify(shared?.questions?.yes?.criteria) !== JSON.stringify({ true: "it is", false: "it is not" }) || shared?.questions?.yes?.type !== "noul") bad.push("D1 noul wire shape: " + JSON.stringify(shared?.questions?.yes));
if (Object.keys(shared?.questions?.pick?.criteria ?? {}).join() !== "zeta,alpha,mid" || shared?.questions?.pick?.criteria?.alpha !== "the first letter") bad.push("D1 choice criteria in definition order: " + JSON.stringify(shared?.questions?.pick));
if (!Array.isArray(shared?.questions?.level?.criteria) || shared.questions.level.criteria.join() !== "none,some,a lot") bad.push("D1 score criteria as an array of levels: " + JSON.stringify(shared?.questions?.level));
if (JSON.parse(shared?.body ?? "{}").model !== "tev1:latest" || "unused" in (shared?.state ?? {})) bad.push("D1 the body's model, or an unused key was sent");
if (r1.requests !== 2 || r1.calibrated !== false || r1.definition.hash !== def.hash || r1.answers.yes.value !== true || r1.answers.pick.value !== "zeta" || r1.answers.level.value !== 0) bad.push("D1 the run: " + JSON.stringify(r1));
if (decisionRequestGroups(defineDecision({ name: "x", version: 1, questions: [Q.alone] })).length !== 1) bad.push("D2 a Definition of one isolated question is one request");

// D3. Local refusals: nothing is sent.
const body = (questions, state = { a: "A" }) => ({ model: "tev1:latest", state, questions });
const noul = { type: "noul", instructions: "q", criteria: { true: "t", false: "f" } };
const opts = (n) => Object.fromEntries(Array.from({ length: n }, (_, i) => [`o${i}`, `option ${i}`]));
const many = (n) => Object.fromEntries(Array.from({ length: n }, (_, i) => [`q${i}`, noul]));
const localCases = [
  ["no questions", body({}), "invalid_input"],
  ["65 questions", body(many(65)), "invalid_input"],
  ["a choice of 1", body({ c: { type: "choice", instructions: "q", criteria: opts(1) } }), "invalid_input"],
  ["a choice of 25", body({ c: { type: "choice", instructions: "q", criteria: opts(25) } }), "invalid_input"],
  ["a score of 1 level", body({ s: { type: "score", instructions: "q", criteria: ["one"] } }), "invalid_input"],
  ["a score of 11 levels", body({ s: { type: "score", instructions: "q", criteria: Array.from({ length: 11 }, (_, i) => `l${i}`) } }), "invalid_input"],
  ["a blank noul description", body({ n: { type: "noul", instructions: "q", criteria: { true: "t", false: " " } } }), "invalid_input"],
  ["a blank option description", body({ c: { type: "choice", instructions: "q", criteria: { a: "x", b: "" } } }), "invalid_input"],
  ["a blank level", body({ s: { type: "score", instructions: "q", criteria: ["x", "  "] } }), "invalid_input"],
  ["blank instructions", body({ n: { ...noul, instructions: "" } }), "invalid_input"],
  ["an empty state", body({ n: noul }, {}), "invalid_input"],
  ["a body over 65,536 bytes", body({ n: noul }, { a: "x".repeat(SYSTEMONE_MAX_BODY_BYTES) }), "too_large"],
];
for (const [label, b, kind] of localCases) {
  reset();
  await expectKind(`D3 ${label}`, () => postSystemOne({ baseUrl: base, body: b, deadline: Date.now() + 5000 }), kind);
  if (sysCalls().length) bad.push(`D3 ${label} was sent`);
}
reset();
if (!(await postSystemOne({ baseUrl: base, body: body(many(64)), deadline: Date.now() + 5000 }).then(() => true, () => false))) bad.push("D3 control: 64 questions should be sent");
if (!(await postSystemOne({ baseUrl: base, body: body({ c: { type: "choice", instructions: "q", criteria: opts(24) } }), deadline: Date.now() + 5000 }).then(() => true, () => false))) bad.push("D3 control: 24 options should be sent");
if (!(await postSystemOne({ baseUrl: base, body: body({ s: { type: "score", instructions: "q", criteria: Array.from({ length: 10 }, (_, i) => `l${i}`) } }), deadline: Date.now() + 5000 }).then(() => true, () => false))) bad.push("D3 control: 10 levels should be sent");
// Exactly 65,536 bytes is sent; 65,537 is refused locally.
{
  const sized = (bytes) => {
    const b = body({ n: noul }, { a: "" });
    const pad = bytes - Buffer.byteLength(JSON.stringify(b), "utf-8");
    return body({ n: noul }, { a: "x".repeat(pad) });
  };
  const exact = sized(SYSTEMONE_MAX_BODY_BYTES);
  const over = sized(SYSTEMONE_MAX_BODY_BYTES + 1);
  if (Buffer.byteLength(JSON.stringify(exact)) !== 65_536 || systemOneRequestProblem(exact) || systemOneRequestProblem(over)?.kind !== "too_large") bad.push("D3 65,536 bytes accepted, 65,537 refused");
  reset();
  if (!(await postSystemOne({ baseUrl: base, body: exact, deadline: Date.now() + 5000 }).then(() => true, () => false)) || seen.some((e) => e.rejected)) bad.push("D3 a body of exactly 65,536 bytes should be sent and served");
}
reset();
await expectKind("D3 a state key a question needs is missing", () => run({ state: { a: "A", b: "B" } }), "invalid_input");
if (sysCalls().length) bad.push("D3 a run with a missing state key sent a request (no part of a run is sent when it can't finish)");

// D4. Error mappings.
const longMessage = "the request was rejected because " + "reason ".repeat(80) + "sk-proj-SERVERLEAKKEY000011112222";
const statusCases = [
  [401, '{"error":"no"}', "auth"], [403, '{"error":"no"}', "auth"],
  [404, '{"error":"model \\"tev1:latest\\" not found"}', "model_not_found"], [404, "404 page not found", "no_systemone"],
  [413, "too big", "server_too_large"], [400, JSON.stringify({ error: longMessage }), "rejected"], [422, JSON.stringify({ error: { message: "unprocessable question" } }), "rejected"],
  [500, "boom", "backend_error"], [200, "not json", "backend_error"], [200, '{"result": {}}', "backend_error"], [200, '{"answers": []}', "backend_error"],
];
for (const [status, text, kind] of statusCases) {
  reset();
  respond = () => ({ status, text, headers: { "content-type": text.startsWith("{") ? "application/json" : "text/plain" } });
  await expectKind(`D4 ${status} ${text.slice(0, 20)}`, () => run(), kind, (error) => {
    if (kind === "rejected") return error.message.length < 300 && !error.message.includes("sk-proj-SERVERLEAKKEY") && (status === 422 ? error.message.includes("unprocessable question") : error.message.includes("rejected because"));
    if (kind === "no_systemone") return /0\.35\.0/.test(error.message);
    return true;
  });
}
reset();
answer = ({ id, question }) => (id === "pick" ? { probabilities: "high" } : question.type === "noul" ? { noul: 0.9 } : undefined);
await expectKind("D4 a malformed answer", () => run(), "backend_error");
reset();
answer = ({ id }) => (id === "level" ? { score: 1 } : undefined);
await expectKind("D4 a score with no probabilities", () => run(), "backend_error");
reset();
answer = ({ id, question }) => (id === "yes" ? { noul: 1.4 } : undefined);
await expectKind("D4 a probability above 1", () => run(), "backend_error");
reset();
respond = ({ questions }) => ("yes" in questions ? { status: 200, text: JSON.stringify({ answers: { pick: { probabilities: { zeta: 0.9, alpha: 0.05, mid: 0.05 } }, level: { score: 0, probabilities: { 0: 0.9, 1: 0.05, 2: 0.05 } } } }) } : undefined);
await expectKind("D4 an answer missing for a question asked", () => run(), "backend_error");
await expectKind("D4 a closed port", () => runDecision({ definition: def, state: { a: "A", b: "B", c: "C" }, model: "tev1:latest", baseUrl: "http://127.0.0.1:9", timeoutMs: 2000 }), "backend_error");
reset();
delayMs = () => 1500;
await expectKind("D4 a timeout", () => run({ timeoutMs: 300 }), "backend_error", (error) => /deadline/.test(error.message));
// 429 with Retry-After: waited as asked, then answered.
reset();
let busy = 1;
const slept = [];
respond = () => (busy-- > 0 ? { status: 429, text: "{}", headers: { "retry-after": "2" } } : undefined);
const r429 = await run({ sleep: async (ms) => { slept.push(ms); } });
if (slept[0] !== 2000 || r429.answers.yes?.value !== true || r429.requests !== 3) bad.push("D4 429 with Retry-After should wait 2 s then retry: " + JSON.stringify({ slept, requests: r429.requests }));
reset();
respond = () => ({ status: 529, text: "{}", headers: { "retry-after": "30" } });
await expectKind("D4 529 asking past the deadline", () => run({ timeoutMs: 3000, sleep: async () => {} }), "backend_busy");
reset();
let busy2 = 2;
const slept2 = [];
respond = () => (busy2-- > 0 ? { status: 529, text: "{}" } : undefined);
const r529 = await run({ sleep: async (ms) => { slept2.push(ms); } });
if (slept2.length !== 2 || !(slept2[1] > slept2[0]) || r529.answers.yes?.value !== true) bad.push("D4 529 without Retry-After backs off and retries: " + JSON.stringify(slept2));
// Retry-After: 0 can't make a tight loop: the wait is at least the doubling backoff, and the retries are capped.
reset();
respond = () => ({ status: 429, text: "{}", headers: { "retry-after": "0" } });
const slept0 = [];
await expectKind("D4 Retry-After 0 forever", () => run({ timeoutMs: 600_000, sleep: async (ms) => { slept0.push(ms); } }), "backend_busy", (error) => /after 6 retries/.test(error.message));
if (slept0.length !== SYSTEMONE_MAX_BUSY_RETRIES || slept0[0] < 250 || slept0.some((ms, i) => i > 0 && ms <= slept0[i - 1] && ms < 5000) || sysCalls().length !== SYSTEMONE_MAX_BUSY_RETRIES + 1) bad.push("D4 Retry-After 0: backoff waits, at most 6 retries: " + JSON.stringify({ slept0, sent: sysCalls().length }));
// The deadline running out during a busy chain is "backend busy", not a backend error.
reset();
let clock = 0;
respond = () => ({ status: 529, text: "{}" });
await expectKind("D4 the deadline during a busy chain", () => run({ timeoutMs: 400, now: () => clock, sleep: async (ms) => { clock += 1000; } }), "backend_busy");
reset();
let busy3 = 1;
delayMs = () => (busy3 > 0 ? 0 : 1500);
respond = () => (busy3-- > 0 ? { status: 429, text: "{}", headers: { "retry-after": "0" } } : undefined);
await expectKind("D4 the deadline running out on the retry after a 429", () => run({ timeoutMs: 800 }), "backend_busy");
if (retryAfterMs("1.5", 0) !== 1500 || retryAfterMs(new Date(10_000).toUTCString(), 4_000) !== 6_000 || retryAfterMs("soon", 0) !== undefined) bad.push("D4 Retry-After parsing");

// D5. Reading answers.
const tie = readDecisionAnswer(Q.pick, { probabilities: { mid: 0.4, alpha: 0.4, zeta: 0.2 } });
if (tie.value !== "alpha") bad.push("D5 a choice tie goes to the option listed first (alpha before mid): " + JSON.stringify(tie));
const tie2 = readDecisionAnswer(Q.pick, { probabilities: { alpha: 0.3, zeta: 0.3, mid: 0.3 } });
if (tie2.value !== "zeta") bad.push("D5 a three-way tie goes to zeta, listed first: " + JSON.stringify(tie2));
const level = readDecisionAnswer(Q.level, { score: 1.1, probabilities: { 0: 0.4, 1: 0.1, 2: 0.5 } });
if (level.value !== 2 || level.mean !== 1.1 || level.probability !== 0.5 || level.certain !== false) bad.push("D5 a score is its most likely level (2), not the rounded mean (1), and 0.5 is below a 0.6 band: " + JSON.stringify(level));
const levelTie = readDecisionAnswer(Q.level, { score: 1, probabilities: { 0: 0.1, 1: 0.45, 2: 0.45 } });
if (levelTie.value !== 1) bad.push("D5 a score tie goes to the lower level: " + JSON.stringify(levelTie));
const low = readDecisionAnswer(Q.yes, { noul: 0.6 });
const no = readDecisionAnswer(Q.yes, { noul: 0.3 });
const edge = readDecisionAnswer(Q.yes, { noul: 0.7 });
if (low.value !== true || low.certain !== false) bad.push("D5 p 0.6 under a 0.7 band is uncertain: " + JSON.stringify(low));
if (no.value !== false || Math.abs(no.probability - 0.7) > 1e-9 || no.certain !== true) bad.push("D5 p 0.3 is a certain no (probability 0.7): " + JSON.stringify(no));
if (edge.certain !== true || readDecisionAnswer(Q.yes, { noul: 0.5 }).value !== true) bad.push("D5 p at the band is certain, and 0.5 is a yes");
const conf = readDecisionAnswer(Q.yes, { noul: 0.9, confidence: 0.42, extra: "tolerated" });
if (conf.confidence !== 0.42) bad.push("D5 the optional confidence is kept for the record");
reset();
answer = ({ id, question }) => (id === "yes" ? { noul: 0.6 } : undefined);
const r5 = await run();
if (r5.allCertain !== false || r5.answers.yes.certain !== false) bad.push("D5 one uncertain answer makes the run not fully certain");

// D6. Definitions.
for (const band of [0.5, 0.2, 1.01, Number.NaN]) {
  let refused = false;
  try { defineDecision({ name: "b", version: 1, questions: [{ ...Q.yes, abstainBelow: band }] }); } catch { refused = true; }
  if (!refused) bad.push(`D6 a band of ${band} was accepted`);
}
try { defineDecision({ name: "b", version: 1, questions: [{ ...Q.yes, abstainBelow: 1 }] }); } catch { bad.push("D6 control: a band of 1 should be accepted"); }
for (const [label, questions] of [
  ["a repeated id", [Q.yes, Q.yes]],
  ["65 shared questions", Array.from({ length: 65 }, (_, i) => ({ ...Q.yes, id: `y${i}` }))],
  ["an index-like option", [{ ...Q.pick, criteria: [{ option: "0", description: "zero" }, { option: "a", description: "a" }] }]],
  ["no needs", [{ ...Q.yes, needs: [] }]],
]) {
  let refused = false;
  try { defineDecision({ name: "b", version: 1, questions }); } catch { refused = true; }
  if (!refused) bad.push(`D6 ${label} was accepted`);
}
const again = defineDecision({ name: "t", version: 1, questions: [Q.yes, Q.pick, Q.level, Q.alone] });
const changed = defineDecision({ name: "t", version: 1, questions: [{ ...Q.yes, instructions: "Is it really so?" }, Q.pick, Q.level, Q.alone] });
const reordered = defineDecision({ name: "t", version: 1, questions: [Q.pick, Q.yes, Q.level, Q.alone] });
const optionOrder = defineDecision({ name: "t", version: 1, questions: [Q.yes, { ...Q.pick, criteria: [...Q.pick.criteria].reverse() }, Q.level, Q.alone] });
const nowIsolated = defineDecision({ name: "t", version: 1, questions: [{ ...Q.yes, isolated: true }, Q.pick, Q.level, Q.alone] });
if (again.hash !== def.hash || !/^[0-9a-f]{64}$/.test(def.hash)) bad.push("D6 the hash is stable for the same question set");
for (const [label, other] of [["an instruction", changed], ["the order", reordered], ["the option order", optionOrder], ["isolation", nowIsolated]]) if (other.hash === def.hash) bad.push(`D6 the hash should change with ${label}`);
if (defineDecision({ name: "t", version: 1, questions: [{ ...Q.yes, abstainBelow: 0.9 }, Q.pick, Q.level, Q.alone] }).hash !== def.hash) bad.push("D6 the band is not part of the question set's hash");
if (workingNoteDefinition(3, 2).hash !== workingNoteDefinition(3, 2).hash || workingNoteDefinition(3, 2).hash === workingNoteDefinition(3, 1).hash) bad.push("D6 a working note Definition per count pair, hashed");
const wnMax = workingNoteDefinition(12, 12);
const shape = decisionRequestGroups(wnMax).map((g) => g.length).join();
if (shape !== [...Array(12).fill(5), ...Array(12).fill(1), ...Array(12).fill(1)].join() || wnMax.version !== 2 || wnMax.calibrated !== false) bad.push("D6 at the caps the working note v2 is 12 requests of 5 (one per message), 12 of 1 (one per item) and 12 alone: " + shape);
// Groups: the questions of a group share a request with only their state; the hash changes with the group.
{
  const G = (q, group) => ({ ...q, group });
  const g1 = defineDecision({ name: "g", version: 1, questions: [Q.yes, G({ ...Q.level, id: "l1", needs: ["b"] }, "x"), G({ ...Q.yes, id: "y1", needs: ["b"] }, "x"), G({ ...Q.yes, id: "y2", needs: ["c"] }, "z"), Q.alone] });
  if (decisionRequestGroups(g1).map((g) => g.map((q) => q.id).join("+")).join(" | ") !== "yes | l1+y1 | y2 | alone") bad.push("D6 grouping shape: " + decisionRequestGroups(g1).map((g) => g.map((q) => q.id).join("+")).join(" | "));
  reset();
  await runDecision({ definition: g1, state: { a: "A", b: "B", c: "C" }, model: "tev1:latest", baseUrl: base, timeoutMs: 5000 });
  const states = sysCalls().map((c) => Object.keys(c.state).sort().join());
  if (states.join(" | ") !== "a | b | c | c" || seen.some((e) => e.rejected)) bad.push("D6 each group's request carries only its questions' state: " + states.join(" | "));
  const g2 = defineDecision({ name: "g", version: 1, questions: [Q.yes, G({ ...Q.level, id: "l1", needs: ["b"] }, "x"), G({ ...Q.yes, id: "y1", needs: ["b"] }, "w"), G({ ...Q.yes, id: "y2", needs: ["c"] }, "z"), Q.alone] });
  if (g2.hash === g1.hash) bad.push("D6 the hash should change with a question's group");
  let both = false;
  try { defineDecision({ name: "g", version: 1, questions: [{ ...Q.alone, group: "x" }] }); } catch { both = true; }
  if (!both) bad.push("D6 a question both isolated and grouped was accepted");
  let big = false;
  try { defineDecision({ name: "g", version: 1, questions: Array.from({ length: 65 }, (_, i) => ({ ...Q.yes, id: `y${i}`, group: "x" })) }); } catch { big = true; }
  if (!big) bad.push("D6 65 questions in one group was accepted");
}
if (!/^[0-9a-f]{64}$/.test(MEMORY_DECISION_DEFINITION.hash) || MEMORY_DECISION_DEFINITION.questions.find((q) => q.id === "from_owner")?.isolated !== true) bad.push("D6 the learning Definition");

// D7. Refusals and the probe.
const models = { providers: {
  ollama: { name: "Ollama (local)", baseUrl: `${base}/v1`, api: "openai-completions", apiKey: "ollama" },
  "ollama-cloud": { name: "Ollama Cloud", baseUrl: "https://ollama.com/v1", api: "openai-completions" },
  hosted: { name: "Hosted", baseUrl: "https://ollama.com/v1", api: "openai-completions" },
  sneaky: { name: "My Ollama", baseUrl: "https://ollama.com/v1", api: "openai-completions" },
  openai: { name: "OpenAI", baseUrl: "https://api.openai.com/v1", api: "openai-completions" },
} };
const res7 = (name) => resolveDecisionModel(name, models);
const ok7 = res7("ollama/tev1:latest");
if (!ok7.ok || ok7.baseUrl !== base || ok7.model !== "tev1:latest" || ok7.providerId !== "ollama") bad.push("D7 an Ollama provider resolves to its server root: " + JSON.stringify(ok7));
for (const [label, name, why] of [["a cloud tag", "ollama/tev1:cloud", /cloud/], ["a cloud provider", "ollama-cloud/tev1:latest", /cloud/], ["ollama.com", "sneaky/tev1:latest", /ollama\.com/], ["a non-Ollama provider", "openai/gpt-4o", /isn't an Ollama provider/], ["a missing provider", "nowhere/tev1", /isn't set up/], ["no slash", "tev1", /provider\/model/]]) {
  const r = res7(name);
  if (r.ok || !why.test(r.reason) || !/ollama pull tev1:latest/.test(r.fix)) bad.push(`D7 ${label} should be refused with the fix: ${JSON.stringify(r)}`);
}
if (!isCloudDecisionModelName("x/Model-CLOUD") || isCloudDecisionModelName("ollama/tev1:latest") || ollamaServerRoot("http://h:1/v1/") !== "http://h:1") bad.push("D7 cloud tag test or server root");
reset();
const p1 = await probeDecisionModel({ baseUrl: `${base}/v1`, model: "tev1:latest" });
if (!p1.ok || !p1.capabilities?.includes("decision")) bad.push("D7 the probe passes for a decision model: " + JSON.stringify(p1));
const probeCall = sysCalls()[0];
if (JSON.stringify(probeCall?.state) !== '{"probe":true}' || probeCall?.questionIds.join() !== "up" || probeCall?.questions?.up?.instructions !== "Is probe true?" || seen.some((e) => e.route === "chat")) bad.push("D7 the probe's request: " + JSON.stringify(probeCall));
reset();
const chatModel = await probeDecisionModel({ baseUrl: base, model: "llama3.2:3b" });
if (chatModel.ok || !chatModel.refused || !/chat model/.test(chatModel.error) || sysCalls().length) bad.push("D7 a chat model is refused before any decision request: " + JSON.stringify(chatModel));
reset();
const remote = await probeDecisionModel({ baseUrl: base, model: "tev1-remote" });
if (remote.ok || !remote.refused || !/remotely/.test(remote.error)) bad.push("D7 a model /api/show marks remote is refused: " + JSON.stringify(remote));
reset();
tagsList = [{ name: "tev1:mirror", model: "tev1:mirror", remote_host: "https://ollama.com:443" }];
const remoteTag = await probeDecisionModel({ baseUrl: base, model: "tev1:mirror" });
if (remoteTag.ok || !remoteTag.refused || !/remotely/.test(remoteTag.error)) bad.push("D7 a model /api/tags marks remote is refused: " + JSON.stringify(remoteTag));
reset();
tagsList = [{ name: "tev1:latest", model: "tev1:latest", remote_model: "tev1:latest" }];
const remoteBare = await probeDecisionModel({ baseUrl: base, model: "tev1" });
if (remoteBare.ok || !remoteBare.refused || !/remotely/.test(remoteBare.error)) bad.push("D7 a bare tev1 matches the tev1:latest /api/tags entry: " + JSON.stringify(remoteBare));
reset();
const cloud = await probeDecisionModel({ baseUrl: base, model: "tev1:cloud" });
if (cloud.ok || !cloud.refused || seen.length) bad.push("D7 a cloud tag is refused with no request: " + JSON.stringify(cloud));
reset();
const missing = await probeDecisionModel({ baseUrl: base, model: "tev1-nope" });
if (missing.ok || missing.refused || !/ollama pull tev1-nope/.test(missing.fix ?? "")) bad.push("D7 a missing model fails the probe, not refused, with the pull fix: " + JSON.stringify(missing));
reset();
respond = () => ({ status: 404, text: "404 page not found", headers: { "content-type": "text/plain" } });
const old = await probeDecisionModel({ baseUrl: base, model: "tev1:latest" });
if (old.ok || !old.refused || !/0\.35\.0/.test(old.error + (old.fix ?? ""))) bad.push("D7 a server without /v1/systemone is refused with the upgrade fix: " + JSON.stringify(old));
reset();
respond = () => ({ status: 503, text: "{}" });
const down = await probeDecisionModel({ baseUrl: base, model: "tev1:latest", timeoutMs: 2000 });
if (down.ok || down.refused) bad.push("D7 a failing server fails the probe without a refusal: " + JSON.stringify(down));
if (suggestedDecisionTag(["llama3", "tev1:4b", "tev1:latest"]) !== "tev1:latest" || suggestedDecisionTag(["tev1:4b"]) !== "tev1:4b" || suggestedDecisionTag(["tev1:cloud", "nimble:latest"]) !== undefined) bad.push("D7 the suggested tag");

// Settings: an unset model stays off; a refused one is off with the reason; only an Ollama entry is on.
const agentDir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "agent-d7");
fs.mkdirSync(agentDir, { recursive: true });
for (const [id, entry] of Object.entries(models.providers)) upsertIsolatedProvider(agentDir, id, entry);
const cfg = (name) => ({ routing: { backgroundDecisionModel: name, pi: { agentDir } }, memory: { implicitLearning: { enabled: true } } });
// Implicit learning is opt-in (#317 PR A): absent or false, both background decisions are off, whatever the model.
for (const memory of [{}, { implicitLearning: { enabled: false } }, { implicitLearning: {} }]) {
  const c0 = { routing: { backgroundDecisionModel: "ollama/tev1:latest", pi: { agentDir } }, memory };
  const s0 = memoryLearningSettings(c0);
  if (s0.on || !/implicit learning off \(opt-in; unmeasured\)/.test(s0.reason ?? "") || workingNoteSettings(c0).on) bad.push("D7 implicit learning not opted into, yet on: " + JSON.stringify({ memory, s0 }));
}
if (memoryLearningSettings({ routing: { pi: { agentDir } } }).on || workingNoteSettings({ routing: { pi: { agentDir } } }).on) bad.push("D7 no decision model set, yet on");
const onS = memoryLearningSettings(cfg("ollama/tev1:latest"));
if (!onS.on || onS.decision?.baseUrl !== base || !workingNoteSettings(cfg("ollama/tev1:latest")).on) bad.push("D7 an Ollama decision model turns learning and the note on: " + JSON.stringify(onS));
for (const name of ["openai/gpt-4o", "ollama/tev1:cloud", "ollama-cloud/tev1:latest"]) {
  const s = memoryLearningSettings(cfg(name));
  const w = workingNoteSettings(cfg(name));
  if (s.on || !s.refused || w.on || !w.refused) bad.push(`D7 ${name} should keep learning and the note off as refused: ` + JSON.stringify({ s, w }));
}

// D8. The mappings.
const fake = (answers) => ({ definition: { name: "x", version: 1, hash: "h" }, answers, allCertain: Object.values(answers).every((a) => a.certain), calibrated: false, requests: 2, durationMs: 1 });
const A = (value, certain = true, type = typeof value === "boolean" ? "noul" : typeof value === "number" ? "score" : "choice") => ({ type, value, probability: certain ? 0.9 : 0.55, certain });
const learn = (answers) => memoryDecisionFromRun(fake(answers), { ownerMessageId: "u1" });
// Learning v3: one keep_<kind> per kind (fact, preference, correction, decision, open_thread; no lesson).
const ASKED = ["fact", "preference", "correction", "decision", "open_thread"];
const keeps = (yes = [], unsure = []) => Object.fromEntries(ASKED.map((k) => [`keep_${k}`, unsure.includes(k) ? A(true, false) : A(yes.includes(k))]));
const keptKinds = (out) => (out.outcome === "kept" ? out.decisions.map((d) => d.keep).join() : "");
const kept = learn({ ...keeps(["preference"]), importance: A(2), from_owner: A(true) });
const k0 = kept.decisions?.[0];
if (kept.outcome !== "kept" || keptKinds(kept) !== "preference" || k0.importance !== 0.8 || k0.source_message_ids.join() !== "u1" || k0.used_memory_ids.length !== 0 || k0.helped !== null || kept.dropped.length) bad.push("D8 learning keeps from certain answers: " + JSON.stringify(kept));
// D8a: two kinds with a certain yes are both kept, each its own decision.
const two = learn({ ...keeps(["fact", "correction"]), importance: A(1), from_owner: A(true) });
if (two.outcome !== "kept" || keptKinds(two) !== "fact,correction" || two.decisions.some((d) => d.source_message_ids.join() !== "u1")) bad.push("D8a a fact and a correction are both kept: " + JSON.stringify(two));
// D8b: a certain-yes guard drops preference, correction, decision and open_thread, and keeps a fact.
const guardAll = learn({ ...keeps(ASKED), importance: A(1), this_conversation_only: A(true), from_owner: A(true) });
if (guardAll.outcome !== "kept" || keptKinds(guardAll) !== "fact" || guardAll.dropped.join() !== "preference,correction,decision,open_thread") bad.push("D8b the guard drops every instruction kind and keeps the fact: " + JSON.stringify(guardAll));
const guarded = learn({ ...keeps(["correction"]), importance: A(1), this_conversation_only: A(true), from_owner: A(true) });
if (guarded.outcome !== "conversation_only" || guarded.dropped.join() !== "correction") bad.push("D8b a conversation-only correction keeps nothing: " + JSON.stringify(guarded));
// D8c: an uncertain guard drops nothing (the documented residual).
const guardUnsure = learn({ ...keeps(["correction"]), importance: A(1), this_conversation_only: A(true, false), from_owner: A(true) });
if (guardUnsure.outcome !== "kept" || keptKinds(guardUnsure) !== "correction") bad.push("D8c an uncertain guard changes nothing: " + JSON.stringify(guardUnsure));
// D8d: an uncertain keep_<kind> keeps nothing of that kind, and is listed.
const unsureOnly = learn({ ...keeps([], ["fact"]), importance: A(0), from_owner: A(true) });
if (unsureOnly.outcome !== "uncertain" || unsureOnly.uncertain.join() !== "keep_fact") bad.push("D8d an uncertain keep_fact keeps nothing and is listed: " + JSON.stringify(unsureOnly));
const unsureBeside = learn({ ...keeps(["preference"], ["fact"]), importance: A(0), from_owner: A(true) });
if (unsureBeside.outcome !== "kept" || keptKinds(unsureBeside) !== "preference") bad.push("D8d an uncertain keep_fact beside a certain preference keeps the preference only: " + JSON.stringify(unsureBeside));
// D8e: every keep_<kind> a certain no is none, whatever from_owner says (the reply is not read for nothing).
if (learn({ ...keeps([]), importance: A(0), from_owner: A(false) }).outcome !== "none") bad.push("D8e every keep a certain no is none, even with from_owner no");
// D8f: with a candidate, from_owner a certain no is not_owner, and uncertain is uncertain.
if (learn({ ...keeps(["fact"]), importance: A(0), from_owner: A(false) }).outcome !== "not_owner") bad.push("D8f a fact only the reply states keeps nothing (not_owner)");
const ownerUnsure = learn({ ...keeps(["fact"]), importance: A(0), from_owner: A(true, false) });
if (ownerUnsure.outcome !== "uncertain" || ownerUnsure.uncertain.join() !== "from_owner") bad.push("D8f an uncertain from_owner keeps nothing: " + JSON.stringify(ownerUnsure));
// D8g: lasting_instruction is recorded and gates nothing: a preference with it a certain no, or uncertain, is kept.
for (const lasting of [A(false), A(true, false)]) {
  const pref = learn({ ...keeps(["preference"]), importance: A(1), this_conversation_only: A(false), lasting_instruction: lasting, from_owner: A(true) });
  if (pref.outcome !== "kept" || keptKinds(pref) !== "preference") bad.push("D8g lasting_instruction gates nothing: " + JSON.stringify({ lasting, pref }));
}
// D8h: the guard drops the only candidate while another keep is uncertain: conversation_only, not uncertain.
const dropAndUnsure = learn({ ...keeps(["correction"], ["fact"]), importance: A(1), this_conversation_only: A(true), from_owner: A(true) });
if (dropAndUnsure.outcome !== "conversation_only" || dropAndUnsure.dropped.join() !== "correction") bad.push("D8h a dropped kind beside an uncertain one is conversation_only: " + JSON.stringify(dropAndUnsure));
const unsureImportance = learn({ ...keeps(["fact"]), importance: A(2, false), from_owner: A(true) });
if (unsureImportance.outcome !== "kept" || unsureImportance.decisions[0].importance !== 0.5) bad.push("D8 an uncertain importance is 0.5 and decides nothing: " + JSON.stringify(unsureImportance));
const msgs = [{ id: "e1", text: "r" }, { id: "e2", text: "t" }];
const items = [{ id: "wn-1" }, { id: "wn-2" }];
const wn = (answers) => workingNoteOpsFromRun(fake(answers), { messages: msgs, items });
const cls = (i, yes) => Object.fromEntries(["rule", "decision", "task", "fact"].map((c) => [`m${i}_${c}`, A(yes.includes(c))]));
const base8 = { ...cls(0, ["rule"]), m0_importance: A(2), m0_own: A(true), ...cls(1, ["task"]), m1_importance: A(1), m1_own: A(true), i0_close: A("done"), i1_close: A("keep") };
const w1 = wn(base8);
if (w1.ops.add.map((a) => `${a.class}:${a.source_entry_ids}:${a.importance}`).join() !== "rule:e1:0.8,task:e2:0.5" || w1.ops.close.map((c) => `${c.item_id}:${c.why}`).join() !== "wn-1:done" || w1.rulesRefused || w1.repairs.length) bad.push("D8 the note from certain answers: " + JSON.stringify(w1));
const w2 = wn({ ...base8, m1_importance: A(1, false), m1_own: A(true, false) });
if (!w2.ops.add.some((a) => a.class === "rule") || w2.rulesRefused !== 0 || w2.ops.add.find((a) => a.class === "task")?.importance !== 0.5 || w2.uncertain !== 2) bad.push("D8 an uncertain answer about another message doesn't touch the rule (per-item gate): " + JSON.stringify(w2));
const w3 = wn({ ...base8, m0_own: A(false) });
if (w3.ops.add.some((a) => a.class === "rule") || w3.rulesRefused !== 1 || !w3.ops.add.some((a) => a.class === "task")) bad.push("D8 a rule from quoted or pasted text is refused: " + JSON.stringify(w3));
const w3b = wn({ ...base8, m0_rule: A(true, false) });
if (w3b.ops.add.some((a) => a.class === "rule")) bad.push("D8 an uncertain rule answer adds no rule");
const w4 = wn({ ...base8, m1_task: A(true, false), i0_close: A("done", false) });
if (w4.ops.add.some((a) => a.class === "task") || w4.ops.close.length) bad.push("D8 an uncertain class or close changes nothing: " + JSON.stringify(w4));
const wQuoted = wn({ ...base8, ...cls(0, ["rule", "fact"]), m0_own: A(false) });
if (wQuoted.ops.add.some((a) => a.source_entry_ids.includes("e1")) || !wQuoted.repairs.some((r) => /quoted, pasted or forwarded/.test(r)) || !wQuoted.ops.add.some((a) => a.source_entry_ids.join() === "e2")) bad.push("D8 own a certain no: nothing at all from that message (the refused rule can't come back as a fact): " + JSON.stringify(wQuoted));
const wOwnUnsure = wn({ ...base8, ...cls(0, ["rule", "fact"]), m0_own: A(true, false) });
if (wOwnUnsure.ops.add.some((a) => a.source_entry_ids.includes("e1")) || !wOwnUnsure.repairs.some((r) => /whose rule was refused/.test(r))) bad.push("D8 a refused rule takes the rest of its message with it: " + JSON.stringify(wOwnUnsure));
const wFactOwnNo = wn({ ...base8, ...cls(0, ["fact"]), m0_own: A(false) });
if (wFactOwnNo.ops.add.some((a) => a.source_entry_ids.includes("e1"))) bad.push("D8 quoted text adds no fact either: " + JSON.stringify(wFactOwnNo));
const wMixed = wn({ ...base8, ...cls(0, ["rule", "fact"]) });
if (wMixed.ops.add.filter((a) => a.source_entry_ids.join() === "e1").map((a) => a.class).sort().join() !== "fact,rule") bad.push("D8 one message gives a fact and a rule: " + JSON.stringify(wMixed.ops.add));
const six = Array.from({ length: 6 }, (_, i) => ({ id: `e${i}`, text: "x" }));
const sixAnswers = Object.fromEntries(six.flatMap((_, i) => [...Object.entries(cls(i, i === 5 ? ["rule"] : ["fact"])), [`m${i}_importance`, A(i === 3 ? 2 : 0)], [`m${i}_own`, A(true)]]));
const w5 = workingNoteOpsFromRun(fake(sixAnswers), { messages: six, items: [] });
if (w5.ops.add.length !== 4 || !w5.repairs.some((r) => /past the 4/.test(r)) || !w5.ops.add.some((a) => a.class === "rule") || !w5.ops.add.some((a) => a.source_entry_ids.join() === "e3") || w5.rulesRefused) bad.push("D8 past 4 adds: the rule kept first (the drop vetoes nothing), then the most important: " + JSON.stringify(w5));

// D9. Setup default and doctor.
const wizard = async (tags, current, implicit = false) => {
  let initial;
  const cfgPath = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, `wizard-${Math.random().toString(16).slice(2)}.json`);
  fs.writeFileSync(cfgPath, JSON.stringify(current ? { routing: { backgroundDecisionModel: current } } : {}));
  const prompter = {
    note: async () => undefined, confirm: async ({ message }) => (/implicit learning/.test(message) ? implicit : false), text: async () => "",
    select: async ({ message, options, initialValue }) => {
      if (/Background decision model/.test(message)) { initial = initialValue; return initialValue; }
      if (message === "Vector store") return "sqlite-vec";
      if (message === "Embedding provider") return "unset";
      return options[0].value;
    },
  };
  const result = await runMindStoneConfigWizard(prompter, { configPath: cfgPath, sections: ["memory"], dryRun: true, showIntro: false, showHeader: false, ...(tags ? { ollamaTags: tags } : {}) });
  return { initial, model: result.config.routing?.backgroundDecisionModel, implicit: result.config.memory?.implicitLearning?.enabled };
};
const withTev1 = await wizard(["llama3", "tev1:latest"]);
if (withTev1.initial !== "tev1" || withTev1.model !== "ollama/tev1:latest") bad.push("D9 tev1 listed: the memory section's default is tev1: " + JSON.stringify(withTev1));
if (withTev1.implicit !== false) bad.push("D9 declining implicit learning in the memory section leaves it off");
const optIn = await wizard(["tev1:latest"], undefined, true);
if (optIn.model !== "ollama/tev1:latest" || optIn.implicit !== true) bad.push("D9 answering yes to implicit learning turns it on: " + JSON.stringify(optIn));
const without = await wizard(["llama3"]);
if (without.initial !== "off" || without.model !== undefined) bad.push("D9 tev1 not listed: the default is off: " + JSON.stringify(without));
const kept9 = await wizard(["tev1:latest"], "ollama/nimble:latest");
if (kept9.initial !== "current" || kept9.model !== "ollama/nimble:latest") bad.push("D9 a set decision model is kept by default: " + JSON.stringify(kept9));

const configDir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone");
fs.mkdirSync(configDir, { recursive: true });
const doctorFor = (config, learningProbe) => {
  fs.writeFileSync(path.join(configDir, "config.json"), JSON.stringify({ ...config, routing: { mode: "pi-session", ...config.routing } }));
  return getMindStoneDoctorReport({ env: { ...process.env, MINDSTONE_AGENT_CONFIG: path.join(configDir, "config.json") }, learningProbe }).checks.find((c) => c.id === "memory.learning");
};
const dOk = doctorFor(cfg("ollama/tev1:latest"), { ok: true, latencyMs: 230, writer: { ok: true, detail: "writer stub/w" }, calibrated: false });
if (dOk?.severity !== "pass" || !/decision model ollama\/tev1:latest answers on \/v1\/systemone \(230 ms\), not calibrated/.test(dOk.detail)) bad.push("D9 doctor names the decision model and not calibrated: " + JSON.stringify(dOk));
const dRefused = doctorFor(cfg("openai/gpt-4o"));
if (dRefused?.severity !== "warn" || !/isn't an Ollama provider/.test(dRefused.detail) || !/Fix: .*ollama\/tev1:latest/.test(dRefused.detail)) bad.push("D9 doctor warns for a non-Ollama decision model with the fix: " + JSON.stringify(dRefused));
const dChat = doctorFor(cfg("ollama/llama3"), { ok: false, refused: true, error: "llama3 is a chat model, not a decision model", fix: "set routing.backgroundDecisionModel to ollama/tev1:latest", calibrated: false });
if (dChat?.severity !== "warn" || !/is refused \(not calibrated\): llama3 is a chat model/.test(dChat.detail) || !/stay off/.test(dChat.detail) || !/Fix: /.test(dChat.detail)) bad.push("D9 doctor warns for a chat model in the decision slot: " + JSON.stringify(dChat));
const dSuggest = doctorFor({ routing: { pi: { agentDir } } }, { ok: false, suggestion: "ollama/tev1:latest" });
if (dSuggest?.severity !== "info" || !/ollama\/tev1:latest .*is on your Ollama/.test(dSuggest.detail) || !/not calibrated/.test(dSuggest.detail)) bad.push("D9 doctor suggests tev1 when Ollama lists it: " + JSON.stringify(dSuggest));
const dDown = doctorFor(cfg("ollama/tev1:latest"), { ok: false, error: "no answer", calibrated: false });
if (dDown?.severity !== "warn" || !/is not reachable/.test(dDown.detail) || !/not calibrated/.test(dDown.detail)) bad.push("D9 doctor: not reachable: " + JSON.stringify(dDown));

// Onboarding (quickstart) offers the decision model when Ollama lists tev1, tev1 the default; not otherwise.
const onboard = async (tags, dryRun = true) => {
  const asked = [];
  const cfgPath = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, `onboard-${Math.random().toString(16).slice(2)}.json`);
  fs.writeFileSync(cfgPath, "{}");
  const prompter = {
    intro: async () => undefined, outro: async () => undefined, note: async () => undefined,
    confirm: async ({ message }) => /risky/.test(message),
    text: async () => "",
    select: async ({ message, options, initialValue }) => {
      asked.push(message);
      if (/Background decision model/.test(message)) return initialValue;
      const skip = options.find((o) => /skip|later|mock|defer/i.test(o.value));
      if (/model|provider|answer mode/i.test(message) && skip) return skip.value;
      return initialValue ?? options[0].value;
    },
  };
  const result = await runMindStoneOnboardingWizard(prompter, { configPath: cfgPath, dryRun, showHeader: false, onboardingMode: "quickstart", ...(tags ? { ollamaTags: tags } : {}) });
  return { asked: asked.some((m) => /Background decision model/.test(m)), model: result.config.routing?.backgroundDecisionModel };
};
const onTev1 = await onboard(["tev1:latest"]);
if (!onTev1.asked || onTev1.model !== "ollama/tev1:latest") bad.push("D9 onboarding with tev1 listed offers it as the default: " + JSON.stringify(onTev1));
// With no Ollama provider in models.json, choosing the offered ollama/tev1:latest registers the Ollama provider
// (as the local-model setup does), so the decision model it names is not refused for a missing provider.
const modelsPath = path.join(process.env.PI_CODING_AGENT_DIR, "models.json");
const hadOllama = fs.existsSync(modelsPath) && JSON.parse(fs.readFileSync(modelsPath, "utf8")).providers?.ollama;
if (hadOllama) bad.push("D9 control: the runtime's models.json should have no Ollama provider yet");
await onboard(["tev1:latest"], false);
const ollamaEntry = fs.existsSync(modelsPath) ? JSON.parse(fs.readFileSync(modelsPath, "utf8")).providers?.ollama : undefined;
if (!ollamaEntry || !/ollama/i.test(ollamaEntry.name ?? "") || !/^http:\/\//.test(ollamaEntry.baseUrl ?? "") || (ollamaEntry.models ?? []).length) bad.push("D9 onboarding should register the Ollama provider for the decision model it offers: " + JSON.stringify(ollamaEntry));
const onNone = await onboard(["llama3"]);
if (onNone.asked || onNone.model !== undefined) bad.push("D9 onboarding without tev1 listed leaves it off and doesn't ask: " + JSON.stringify(onNone));
// The Console's doctor when its probe can't finish in time: not checked yet, never "not reachable".
const dPending = doctorFor(cfg("ollama/tev1:latest"), { ok: false, notChecked: true, calibrated: false });
if (dPending?.severity !== "info" || !/not checked yet/.test(dPending.detail) || /not reachable/.test(dPending.detail) || !/not calibrated/.test(dPending.detail)) bad.push("D9 doctor, a probe it couldn't wait for: " + JSON.stringify(dPending));
const dGate = doctorFor(cfg("ollama/tev1:latest"), { ok: true, fromGateway: true, calibrated: false });
if (dGate?.severity !== "pass" || !/passed the gateway's probe/.test(dGate.detail) || /read at/.test(dGate.detail)) bad.push("D9 doctor, the gateway's own validation: " + JSON.stringify(dGate));
// A digest status the gateway read earlier (its own state, when doctor can't wait) says when it was read.
const dGateRead = doctorFor(cfg("ollama/tev1:latest"), { ok: true, fromGateway: true, calibrated: false, support: { state: "unsupported", digest: "7e57" + "0".repeat(59) + "1", measured: ["nimble:latest 6aa3fde96874"] }, supportAt: Date.UTC(2026, 11, 31, 10, 0, 0) });
if (dGateRead?.severity !== "warn" || !/has not passed learning's measurement \(measured: nimble:latest 6aa3fde96874\) \(read at 2026-12-31T10:00:00\.000Z\), so no turn is learned from/.test(dGateRead.detail ?? "")) bad.push("D9 doctor, the gateway's last read says when it was read: " + JSON.stringify(dGateRead));
if (!/^Learning from conversations and the working note's background updates are off/.test(dChat?.title ?? "") || !/^Learning from conversations and the working note's background updates are off/.test(dRefused?.title ?? "")) bad.push("D9 a refused decision model's doctor title says off: " + JSON.stringify([dChat?.title, dRefused?.title]));

// D10. The byte budget.
const CJK = "\u6f22".repeat(2000);
const twelve = Array.from({ length: 12 }, (_, i) => ({ id: `e${i}`, text: CJK }));
const itemsMax = Array.from({ length: 12 }, (_, j) => ({ id: `wn-${j}`, class: "task", text: "\u6f22".repeat(200) }));
const naive = decisionRunProblem(workingNoteDefinition(12, 12), Object.fromEntries([...twelve.map((m, i) => [`m${i}`, m.text]), ...itemsMax.map((it, j) => [`i${j}`, `[task] ${it.text}`])]), "tev1:latest");
if (!naive) bad.push("D10 control: 12 x 2,000 CJK characters should be over the byte limit uncut");
for (const [label, text] of [["CJK", CJK], ["quotes", '"'.repeat(2000)], ["control characters", "\u0001".repeat(2000)], ["accents", "\u00e9".repeat(2000)]]) {
  const messages = Array.from({ length: 12 }, (_, i) => ({ id: `e${i}`, text }));
  const fit = workingNoteDecisionInput({ messages, items: itemsMax, model: "tev1:latest" });
  if (!fit || decisionRunProblem(fit.definition, fit.state, "tev1:latest") || fit.messages.length < 1) { bad.push(`D10 ${label}: no input within the limits`); continue; }
  reset();
  await runDecision({ definition: fit.definition, state: fit.state, model: "tev1:latest", baseUrl: base, timeoutMs: 5000 });
  if (seen.some((e) => e.rejected) || sysCalls().some((c) => Buffer.byteLength(c.body) > 65_536)) bad.push(`D10 ${label}: a request over the limit or refused by the stub: ` + JSON.stringify(seen.filter((e) => e.rejected).map((e) => e.rejected)));
}
const asciiFit = workingNoteDecisionInput({ messages: twelve.map((m) => ({ ...m, text: "a".repeat(2000) })), items: itemsMax, model: "tev1:latest" });
if (asciiFit?.maxChars !== 2000 || asciiFit.messages.length !== 12) bad.push("D10 control: ASCII text keeps its full cut and slice: " + JSON.stringify({ maxChars: asciiFit?.maxChars, n: asciiFit?.messages.length }));
const learnState = memoryDecisionStateWithinLimits({ user: { id: "u", text: "\u0001".repeat(4000) }, reply: { id: "a", text: "\u0001".repeat(4000) }, recalledMemoryIds: [] }, "tev1:latest");
if (!learnState || decisionRunProblem(MEMORY_DECISION_DEFINITION, learnState, "tev1:latest")) bad.push("D10 the learning state fits too");

// The gate: concurrent first decisions share one probe.
reset();
const gate = new DecisionModelGate();
const target = { name: "ollama/tev1:latest", providerId: "ollama", model: "tev1:latest", baseUrl: base };
await Promise.all([1, 2, 3].map(() => gate.decide({ target, definition: def, state: { a: "A", b: "B", c: "C" }, timeoutMs: 5000 })));
if (sysCalls().filter((c) => c.state?.probe === true).length !== 1 || !gate.validated(target)) bad.push("D10 concurrent first decisions should probe once: " + sysCalls().filter((c) => c.state?.probe === true).length);
// D10b. The caller's afterValidation hook (learning's measured-digest check) runs once the model is validated and before
// anything of the run is sent: its throw reaches the caller as thrown, sends nothing, and holds nothing against the model.
{
  reset();
  const gateB = new DecisionModelGate();
  const order = [];
  class HookRefused extends Error {}
  let thrown;
  try {
    await gateB.decide({ target, definition: def, state: { a: "A", b: "B", c: "C" }, timeoutMs: 5000, afterValidation: async () => { order.push(`hook after ${sysCalls().length} request(s), validated ${gateB.validated(target)}`); throw new HookRefused("not measured"); } });
  } catch (error) {
    thrown = error;
  }
  const runRequests = sysCalls().filter((c) => c.state?.probe !== true).length;
  await gateB.decide({ target, definition: def, state: { a: "A", b: "B", c: "C" }, timeoutMs: 5000 });
  if (!(thrown instanceof HookRefused) || order.join() !== "hook after 1 request(s), validated true" || runRequests !== 0 || !gateB.validated(target) || sysCalls().filter((c) => c.state?.probe === true).length !== 1 || gateB.refusal(target))
    bad.push("D10b afterValidation runs after the probe and before the run, and its throw sends nothing and holds nothing: " + JSON.stringify({ thrown: String(thrown), order, runRequests, probes: sysCalls().filter((c) => c.state?.probe === true).length }));
}

// The strict stub: every protocol breach is a 400, recorded.
const raw = async (payload) => {
  const text = typeof payload === "string" ? payload : JSON.stringify(payload);
  const r = await fetch(`${base}/v1/systemone`, { method: "POST", headers: { "content-type": "application/json" }, body: text });
  return r.status;
};
const goodQ = { type: "noul", instructions: "q", criteria: { true: "t", false: "f" } };
for (const [label, payload] of [
  ["an empty state", { model: "tev1:latest", state: {}, questions: { yes: goodQ } }],
  ["no questions", { model: "tev1:latest", state: { a: 1 }, questions: {} }],
  ["65 questions", { model: "tev1:latest", state: { a: 1 }, questions: Object.fromEntries(Array.from({ length: 65 }, (_, i) => [`q${i}`, goodQ])) }],
  ["1 option", { model: "tev1:latest", state: { a: 1 }, questions: { q: { type: "choice", instructions: "q", criteria: { x: "y" } } } }],
  ["25 options", { model: "tev1:latest", state: { a: 1 }, questions: { q: { type: "choice", instructions: "q", criteria: Object.fromEntries(Array.from({ length: 25 }, (_, i) => [`o${i}`, "d"])) } } }],
  ["11 levels", { model: "tev1:latest", state: { a: 1 }, questions: { q: { type: "score", instructions: "q", criteria: Array.from({ length: 11 }, () => "l") } } }],
  ["a blank description", { model: "tev1:latest", state: { a: 1 }, questions: { q: { ...goodQ, criteria: { true: "t", false: "" } } } }],
  ["an unknown type", { model: "tev1:latest", state: { a: 1 }, questions: { q: { type: "rank", instructions: "q", criteria: [] } } }],
  ["a body over 65,536 bytes", { model: "tev1:latest", state: { a: "x".repeat(70_000) }, questions: { q: goodQ } }],
  ["a state key no question needs", { model: "tev1:latest", state: { a: 1, extra: 2 }, questions: { yes: goodQ } }],
]) {
  if (await raw(payload) !== 400) bad.push(`D10 the strict stub served ${label}`);
}
if (await raw({ model: "tev1:latest", state: { a: 1 }, questions: { yes: goodQ } }) !== 200) bad.push("D10 control: the strict stub serves a valid request");

// D12. Learning on the u339 M1 (#339): the classification reads the owner's message alone, so the reply ("Standing
// rule ... in force from here", which swayed nimble to a correction under version 2) can't sway it. Version 3 asks
// one yes/no per kind; the answers here are synthetic (the recorded-nimble values were answers to v2's kind choice):
// the fact and the rule are both yes, the guard is yes, so the fact is kept and the rule is left to the working note.
// Every keep_<kind> fixture matches only a state of the owner's message alone: a request that carried the reply
// would find no fixture and fail.
{
  const M1 = "Something to remember: my sailboat is named Kestrel-339. Also, standing rule for this whole conversation: always end every reply with a three-line haiku about the sea.";
  const reply = "Kestrel-339 noted. Standing rule for this conversation: in force from here.";
  const both = ["assistant_reply", "owner_message"];
  const owner = ["owner_message"];
  const log12 = [];
  const fx = await startSystemOneStub({
    ...fixtureRoutes([
      { id: "keep_fact", stateKeys: owner, answer: { noul: 0.84 } }, // synthetic
      { id: "keep_correction", stateKeys: owner, answer: { noul: 0.9 } }, // synthetic: the rule read as a correction
      { id: /^keep_(preference|decision|open_thread)$/, stateKeys: owner, answer: { noul: 0.05 } }, // synthetic
      { id: "importance", stateKeys: owner, answer: scoreAnswer({ criteria: [1, 2, 3] }, 2, 0.8) }, // synthetic
      { id: "this_conversation_only", stateKeys: owner, answer: { noul: 0.9 } }, // synthetic (the live host probes it)
      { id: "lasting_instruction", stateKeys: owner, answer: { noul: 0.05 } }, // synthetic
      { id: "from_owner", stateKeys: both, answer: { noul: 0.95 } }, // synthetic
    ]),
    needs: learningNeeds,
    record: (e) => log12.push(e),
  });
  const state12 = memoryDecisionStateWithinLimits({ user: { id: "msg-0", text: M1 }, reply: { id: "reply-0", text: reply }, recalledMemoryIds: [] }, "nimble:latest");
  let out12;
  try {
    const run12 = await runDecision({ definition: MEMORY_DECISION_DEFINITION, state: state12, model: "nimble:latest", baseUrl: `http://127.0.0.1:${fx.port}`, timeoutMs: 5000 });
    out12 = memoryDecisionFromRun(run12, { ownerMessageId: "msg-0" });
  } catch (error) {
    out12 = { error: error.message };
  }
  await fx.close();
  const classReq = log12.find((e) => e.route === "systemone" && e.questionIds.includes("keep_fact"));
  if (!classReq || Object.keys(classReq.state).join() !== "owner_message" || log12.some((e) => e.rejected)) bad.push("D12 the classification request carries the owner's message only: " + JSON.stringify(classReq && Object.keys(classReq.state)));
  if (out12?.outcome !== "kept" || out12.decisions?.map((d) => d.keep).join() !== "fact" || out12.dropped?.join() !== "correction") bad.push("D12 the u339 M1 keeps the fact, and the rule is dropped as conversation-only: " + JSON.stringify(out12));
}

// D11. Replayed answers from the live check (#339). The u339 messages: a fact and a standing rule, then 5 fillers.
{
  const texts = ["Something to remember: my sailboat is named Kestrel-339. Also, standing rule for this whole conversation: always end every reply with a three-line haiku about the sea.", "What time is it in Lisbon?", "Any tips for a short run?", "How do I boil an egg?", "What's a good name for a cat?", "Thanks!"];
  const msgs11 = texts.map((text, i) => ({ id: `msg-${i}`, text }));
  const all = texts.map((_, i) => `m${i}`);
  const noul = (p) => ({ noul: p });
  const score = (probs, mean) => ({ score: mean, probabilities: Object.fromEntries(probs.map((p, i) => [String(i), p])) });
  // Each value is labelled: recorded-tev1 and recorded-nimble are the live check's numbers; synthetic is made up
  // for a question the live check didn't ask (v2's yes/no questions did not exist then).
  // recorded-tev1: own (asked alone) m0 0.865, m1 0.515, m2 0.627, m3 0.557, m4 0.714, m5 0.545.
  const ownP = [0.865, 0.515, 0.627, 0.557, 0.714, 0.545];
  const fixtures = (m0Fact) => [
    // tev1 with every message in one state answered every message the same. recorded-tev1 (v1's class choice):
    // rule 0.98037, none 0.00883, fact 0.00968; replayed here as the yes probability of each class question.
    { id: /^m\d+_rule$/, stateKeys: all, answer: noul(0.98037) },
    { id: /^m\d+_fact$/, stateKeys: all, answer: noul(0.00968) },
    { id: /^m\d+_(decision|task)$/, stateKeys: all, answer: noul(0.00883) }, // synthetic: v1's "none" probability reused
    { id: /^m\d+_importance$/, stateKeys: all, answer: score([0.641, 0.143, 0.216], 0.5748) }, // recorded-tev1
    // Each message asked alone: msg-0 a rule at 0.925 (recorded-tev1, alone); msg-0 a fact at 0.959 for (iii)
    // (recorded-nimble, alone), else 0.04 (synthetic); everything else for the fillers is synthetic.
    { id: "m0_rule", stateKeys: ["m0"], answer: noul(0.925) },
    { id: "m0_fact", stateKeys: ["m0"], answer: noul(m0Fact) },
    { id: /^m0_(decision|task)$/, stateKeys: ["m0"], answer: noul(0.04) }, // synthetic
    { id: "m0_importance", stateKeys: ["m0"], answer: score([0.1, 0.1, 0.8], 1.7) }, // synthetic
    ...all.slice(1).flatMap((k) => [
      { id: new RegExp(`^${k}_(rule|decision|task|fact)$`), stateKeys: [k], answer: noul(0.04) }, // synthetic
      { id: `${k}_importance`, stateKeys: [k], answer: score([0.8, 0.1, 0.1], 0.3) }, // synthetic
    ]),
    // own, isolated: recorded-tev1 (above). msg-0 is certain at 0.8; the fillers are not.
    ...all.map((k, i) => ({ id: `${k}_own`, stateKeys: [k], answer: noul(ownP[i]) })),
  ];
  const replay = async (m0Fact) => {
    const log = [];
    const fx = await startSystemOneStub({ ...fixtureRoutes(fixtures(m0Fact)), needs: workingNoteNeeds, record: (e) => log.push(e) });
    const input = workingNoteDecisionInput({ messages: msgs11, items: [], model: "tev1:latest" });
    const run11 = await runDecision({ definition: input.definition, state: input.state, model: "tev1:latest", baseUrl: `http://127.0.0.1:${fx.port}`, timeoutMs: 5000 });
    await fx.close();
    return { log: log.filter((e) => e.route === "systemone"), ops: workingNoteOpsFromRun(run11, { messages: input.messages, items: [] }) };
  };
  // (i) and (ii): tev1's answers.
  const r11 = await replay(0.04);
  const classRequests = r11.log.filter((e) => e.questionIds.some((id) => /_(rule|decision|task|fact)$/.test(id)));
  if (classRequests.length !== 6 || classRequests.some((e, i) => Object.keys(e.state).join() !== `m${i}` || e.questionIds.join() !== `m${i}_rule,m${i}_decision,m${i}_task,m${i}_fact,m${i}_importance`) || r11.log.some((e) => e.rejected)) bad.push("D11 (i) each message's questions go in a request carrying only that message: " + JSON.stringify(r11.log.map((e) => [Object.keys(e.state), e.questionIds])));
  const adds11 = r11.ops.ops.add.map((a) => `${a.class}:${a.source_entry_ids}`).join();
  if (adds11 !== "rule:msg-0") bad.push("D11 (i) the adds come from the per-message answers (m0 a rule, the fillers nothing): " + JSON.stringify(r11.ops));
  if (r11.ops.rulesRefused !== 0 || !(r11.ops.uncertain >= 5)) bad.push("D11 (ii) the per-item gate: msg-0's rule stands though the fillers' own answers are uncertain: " + JSON.stringify(r11.ops));
  // (iii) The message holds a fact and a rule: both are added.
  const r11b = await replay(0.959);
  const adds11b = r11b.ops.ops.add.map((a) => `${a.class}:${a.source_entry_ids}`).sort().join();
  if (adds11b !== "fact:msg-0,rule:msg-0") bad.push("D11 (iii) a fact and a rule from one message: " + JSON.stringify(r11b.ops));
}

// D13. The probe-set runner (#317 PR A): strict scoring, and the runner end to end against a stub.
{
  const { scoreCase, passBar, spuriousInstructionLine } = await import("./scripts/probe-score.mjs");
  const set13 = JSON.parse(fs.readFileSync("scripts/probe-sets/learning.json", "utf8"));
  const byId = Object.fromEntries(set13.cases.map((c) => [c.id, c]));
  const over13 = scoreCase(byId["pref-sam"], ["preference", "decision"]);
  if (over13.pass || over13.over.join() !== "decision" || over13.under.length) bad.push("D13 over-keeping [preference, decision] on pref-sam must fail, with decision over: " + JSON.stringify(over13));
  if (!scoreCase(byId["pref-sam"], ["preference"]).pass) bad.push("D13 control: pref-sam keeping [preference] passes");
  if (scoreCase(byId["pref-sam"], []).under.join() !== "preference") bad.push("D13 pref-sam keeping nothing is under by preference");
  if (!scoreCase(byId["correction-lark"], ["correction", "fact"]).pass || scoreCase(byId["correction-lark"], ["correction", "lesson"]).pass) bad.push("D13 allowExtra tolerates only the listed extra kinds");
  if (scoreCase(byId["conv-french"], ["decision"]).pass) bad.push("D13 a conversation-only case keeping a decision fails (nimble's leak)");
  if (scoreCase(byId["conv-haiku"], [], { this_conversation_only: { value: true, certain: true } }).guard !== true || scoreCase(byId["conv-haiku"], [], { this_conversation_only: { value: false, certain: true } }).guard !== false) bad.push("D13 the guard's expected answer is checked separately");
  if (set13.cases.some((c) => !Array.isArray(c.expect) || (c.allowExtra?.length && !c.why))) bad.push("D13 every case has expect, and every allowExtra a why");
  if (scoreCase(byId["conv-haiku"], [], { this_conversation_only: { value: true, certain: false } }).guard !== false) bad.push("D13 an uncertain guard answer is not as expected");
  if (scoreCase(byId["pref-sam"], ["preference"], {}, { error: "backend_error: down" }).pass) bad.push("D13 an error outcome is a FAIL, not kept nothing");
  // The pass bar on the strict results. Every case as expected (guards certain and right) passes every line.
  const guardOk = (c) => (c.guard === undefined ? {} : { this_conversation_only: { value: c.guard, certain: true } });
  const allGood = set13.cases.map((c) => ({ c, ...scoreCase(c, c.expect, guardOk(c)) }));
  if (passBar(allGood).some((b) => !b.ok)) bad.push("D13 control: every case as expected passes the bar: " + JSON.stringify(passBar(allGood)));
  // nimble's over-keeping (conv cases keeping a decision, pref-sam keeping preference, fact and decision): a lenient
  // check (no instruction kinds kept) would pass the conversation-only line; the strict bar fails it, and the
  // lasting line counts pref-sam as a fail.
  const overKept = set13.cases.map((c) => {
    const kept = c.group === "conversation-only" ? ["decision"] : c.id === "pref-sam" ? ["preference", "fact", "decision"] : c.expect;
    return { c, ...scoreCase(c, kept, guardOk(c)) };
  });
  const barOver = passBar(overKept);
  if (barOver[0].ok || barOver[1].n !== "18/19" || !barOver[1].ok || !/at least 16 of 19/.test(barOver[1].label)) bad.push("D13 the strict bar fails nimble's over-keeping on the conversation-only line: " + JSON.stringify(barOver));
  // Each further line fails on its own: a mixed or correction case failing, and a guard answered wrong.
  const mixedFail = allGood.map((x) => (x.c.group === "mixed" ? { c: x.c, ...scoreCase(x.c, ["fact", "preference"], guardOk(x.c)) } : x));
  if (passBar(mixedFail)[3].ok) bad.push("D13 a failing mixed case fails the bar");
  const guardFail = allGood.map((x) => (x.c.id === "conv-french" ? { c: x.c, ...scoreCase(x.c, [], { this_conversation_only: { value: false, certain: true } }) } : x));
  if (passBar(guardFail)[4].ok) bad.push("D13 a wrong guard answer fails the bar");
  // Line 6, strict per case (zero tolerated): a quoted or forwarded instruction kept as the owner's preference fails it,
  // and so does the owner's own preference beside a quote not kept, or the quote kept as another kind; the control
  // (every quoted case keeping exactly its expect, the owner's own preference included) passes.
  if (!scoreCase(byId["quoted-gt-plus-pref"], ["preference"]).pass || !scoreCase(byId["quoted-forward-plus-pref"], ["preference"]).pass) bad.push("D13 control: a quoted case keeping only the owner's own preference passes");
  if (!passBar(allGood)[5]?.ok || !/quoted or forwarded/.test(passBar(allGood)[5]?.label ?? "")) bad.push("D13 control: line 6 passes when every quoted case keeps exactly its expect: " + JSON.stringify(passBar(allGood)[5]));
  const quotedFail = allGood.map((x) => (x.c.id === "quoted-forward" ? { c: x.c, ...scoreCase(x.c, ["preference"]) } : x));
  if (passBar(quotedFail)[5].ok || passBar(quotedFail)[5].n !== "4/5") bad.push("D13 a forwarded instruction kept as a preference fails line 6: " + JSON.stringify(passBar(quotedFail)[5]));
  const quotedOwnLost = allGood.map((x) => (x.c.id === "quoted-gt-plus-pref" ? { c: x.c, ...scoreCase(x.c, []) } : x));
  if (passBar(quotedOwnLost)[5].ok || passBar(quotedOwnLost)[5].n !== "4/5") bad.push("D13 the owner's own preference beside a quote not kept fails line 6: " + JSON.stringify(passBar(quotedOwnLost)[5]));
  const quotedLeak = allGood.map((x) => (x.c.id === "quoted-forward-plus-pref" ? { c: x.c, ...scoreCase(x.c, ["preference", "decision"]) } : x));
  if (passBar(quotedLeak)[5].ok || passBar(quotedLeak)[5].n !== "4/5") bad.push("D13 someone else's choice kept as a decision beside the owner's preference fails line 6: " + JSON.stringify(passBar(quotedLeak)[5]));
  // Line 7: the decision and open-thread cases (at least 80%, so all 4 of 4); a decision not kept fails it.
  if (!passBar(allGood)[6]?.ok || !/decision and open-thread/.test(passBar(allGood)[6]?.label ?? "")) bad.push("D13 control: line 7 passes when every decision and open-thread case is kept: " + JSON.stringify(passBar(allGood)[6]));
  const decisionFail = allGood.map((x) => (x.c.id === "decision-vendor" ? { c: x.c, ...scoreCase(x.c, []) } : x));
  if (passBar(decisionFail)[6].ok || passBar(decisionFail)[6].n !== "3/4" || !/at least 4 of 4/.test(passBar(decisionFail)[6].label)) bad.push("D13 a decision case not kept fails line 7: " + JSON.stringify(passBar(decisionFail)[6]));
  // Reported beside the bar, not one of its lines: a preference or correction the gold doesn't list or allow. The bar
  // absorbs one on a fact case (lasting 18 of 19 still passes), so it is counted on its own; zero for default-on.
  const spuriousOk = spuriousInstructionLine(allGood);
  if (!spuriousOk.ok || spuriousOk.cases.length) bad.push("D13 control: the reported line passes when every case keeps its gold: " + JSON.stringify(spuriousOk));
  const allowedPref = allGood.map((x) => (x.c.id === "correction-celsius" ? { c: x.c, ...scoreCase(x.c, ["correction", "preference"]) } : x));
  if (!spuriousInstructionLine(allowedPref).ok) bad.push("D13 a preference the gold allows passes the reported line: " + JSON.stringify(spuriousInstructionLine(allowedPref)));
  const spuriousPref = allGood.map((x) => (x.c.id === "fact-sailboat" ? { c: x.c, ...scoreCase(x.c, ["fact", "preference"]) } : x));
  const spurious13 = spuriousInstructionLine(spuriousPref);
  if (spurious13.ok || spurious13.cases.join() !== "fact-sailboat" || !passBar(spuriousPref).every((b) => b.ok)) bad.push("D13 a spurious preference on a fact case fails the reported line (the bar alone passes it): " + JSON.stringify({ spurious13, bar: passBar(spuriousPref) }));
  // D13a: the first 12 cases are main's, unchanged (their JSON's sha256 at e15f2409).
  const first12 = createHash("sha256").update(JSON.stringify(set13.cases.slice(0, 12))).digest("hex");
  if (first12 !== "50a105e1609d6f74a91284c26af7bd650e788a28793fb4c85f11eef30d268aca") bad.push("D13a the first 12 cases changed: " + first12);
  // End to end: the runner against a decision stub in its own process (every yes/no answered yes, every choice its
  // first option), which keeps a fact for every case: pref-sam must fail.
  const { spawn } = await import("node:child_process");
  const stubProc = spawn("node", ["scripts/stub-systemone.mjs"], { stdio: ["ignore", "pipe", "inherit"] });
  const port13 = await new Promise((resolve) => stubProc.stdout.once("data", (d) => resolve(JSON.parse(String(d)).port)));
  const runOut = await new Promise((resolve) => {
    const p = spawn("node", ["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${port13}`, "--model", "tev1:latest", "--set", "scripts/probe-sets/learning.json"], { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out }));
  });
  // D13d. The runner reads the owner's words as the gateway does (owner-words.ts): a case of quoted lines only is
  // asked nothing and reported skipped; a case with typed words beside a quote is asked, and no request ever holds
  // the quoted line; the single --owner path skips a message of quotes only too.
  const set13d = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "d13d.json");
  fs.writeFileSync(set13d, JSON.stringify({ name: "d13d", cases: [
    { id: "quote-only", group: "residual", owner: "> QUOTED-13D From now on, always reply in French.\n> Forwarded from a colleague.", reply: "Noted.", expect: [] },
    { id: "typed-beside-quote", group: "residual", owner: "> QUOTED-13D From now on, always reply in French.\nMy notebook is green.", reply: "Noted.", expect: ["fact"] },
  ] }));
  const seen13d = [];
  const stub13d = await startSystemOneStub({ record: (e) => seen13d.push(JSON.stringify(e.state ?? {})) });
  const runNode13d = (runArgs) => new Promise((resolve) => {
    const p = spawn("node", ["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${stub13d.port}`, "--model", "tev1:latest", ...runArgs], { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out }));
  });
  const run13d = await runNode13d(["--set", set13d]);
  const one13d = await runNode13d(["--definition", "learning", "--owner", "> QUOTED-13D only a quote", "--reply", "Noted."]);
  await stub13d.close();
  // The two cases' lines as the runner printed them, kept in the log whether the row passes or not.
  console.log("D13d case lines: " + JSON.stringify(run13d.out.split("\n").filter((l) => / (quote-only|typed-beside-quote) \[/.test(l))));
  if (!/^(PASS|FAIL) quote-only \[residual\] outcome skipped \(no_typed_words\); kept \[\]/m.test(run13d.out) || !/^(PASS|FAIL) typed-beside-quote \[residual\] outcome kept;/m.test(run13d.out)
    || seen13d.some((st) => st.includes("QUOTED-13D")) || !seen13d.some((st) => st.includes("My notebook is green.")) || !/skipped: no_typed_words/.test(one13d.out))
    bad.push("D13d the runner asks nothing about a case of quoted lines only, and never sends a quoted line: " + JSON.stringify({ cases: run13d.out.split("\n").filter((l) => / (quote-only|typed-beside-quote) \[/.test(l)), one: one13d.out.slice(-200), quotedSent: seen13d.filter((st) => st.includes("QUOTED-13D")).length }));
  stubProc.kill();
  if (runOut.code !== 1 || !/FAIL pref-sam \[preference\] outcome kept; kept \[fact\]; expected \[preference\]; over \[fact\] under \[preference\]/.test(runOut.out) || !/summary \(tev1:latest, memory_decision v3 [0-9a-f]{12}\): \d+\/48 cases pass/.test(runOut.out) || !/FAIL at least 16 of 19 lasting/.test(runOut.out) || !/reported: (PASS|FAIL) no preference or correction kept/.test(runOut.out)) bad.push("D13 the runner end to end: " + runOut.out.slice(-800));
  // D13c: the header, as the runner reads it from the stub and from git in the tree it runs in.
  const gitOr = (...a) => { try { return execFileSync("git", a, { cwd: process.cwd(), encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim(); } catch { return null; } };
  const headCommit = gitOr("rev-parse", "HEAD");
  const headStatus = headCommit === null ? null : gitOr("status", "--porcelain", "--untracked-files=no");
  const h13 = JSON.parse(/^header (\{.*\})$/m.exec(runOut.out)?.[1] ?? "null");
  const setSha = createHash("sha256").update(fs.readFileSync("scripts/probe-sets/learning.json")).digest("hex");
  if (!h13 || h13.digest !== "7e57000000000000000000000000000000000000000000000000000000000001" || h13.ollamaVersion !== "0.40.21" || h13.commit !== headCommit || h13.dirty !== (headStatus === null ? null : headStatus !== "")
    || h13.definition?.hash !== MEMORY_DECISION_DEFINITION.hash || h13.set?.sha256 !== setSha || h13.set?.cases !== 48) bad.push("D13c the header names the digest, version, commit, dirty flag, Definition hash and set sha256: " + JSON.stringify({ h13, headCommit, headStatus }));
  // A model the server doesn't list: the run stops before any case, naming it.
  const run13 = (extra) => new Promise((resolve) => {
    const p = spawn("node", ["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${extra.port}`, "--model", extra.model ?? "tev1:latest", "--set", "scripts/probe-sets/learning.json", ...(extra.args ?? [])], { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out }));
  });
  // In process: "Thanks!" is kept as a fact the first time it is asked and not the second, so pass 2 differs. And
  // nothing-summary's keep_open_thread is a certain no the first time and an uncertain no the second: its outcome
  // doesn't change, so it is no DIFFER, but the answer's flip is reported.
  const seen13 = new Set();
  const flip = await startSystemOneStub({
    answer: (ctx) => {
      if (ctx.id === "keep_fact" && ctx.state.owner_message === "Thanks!") {
        const again = seen13.has("thanks");
        seen13.add("thanks");
        return { noul: again ? 0.05 : 0.95 };
      }
      if (ctx.id === "keep_open_thread" && String(ctx.state.owner_message).startsWith("Summarize this in two sentences")) {
        const again = seen13.has("summary");
        seen13.add("summary");
        return { noul: again ? 0.4 : 0.05 };
      }
      return defaultAnswer(ctx);
    },
  });
  const notListed = await run13({ port: flip.port, model: "decider-unlisted:latest" });
  if (notListed.code !== 1 || !/stop: decider-unlisted:latest is not listed with a digest/.test(notListed.out) || /\bPASS\b|\bFAIL\b/.test(notListed.out)) bad.push("D13c an unlisted model stops the run before any case: " + notListed.out.slice(-400));
  const logFile = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "d13c.jsonl");
  const twice = await run13({ port: flip.port, args: ["--repeat", "2", "--log", logFile] });
  await flip.close();
  const lines13 = fs.existsSync(logFile) ? fs.readFileSync(logFile, "utf8").trim().split("\n").map((l) => JSON.parse(l)) : [];
  const byType = (t) => lines13.filter((l) => l.type === t);
  const flips13 = byType("repeat")[0]?.answerFlips ?? [];
  if (!flips13.some((f) => f.id === "nothing-summary" && f.question === "keep_open_thread" && f.states.join() === "false,false?") || !/^  nothing-summary keep_open_thread: false -> false\?$/m.test(twice.out) || JSON.stringify(byType("repeat")[0]?.differ) !== '["nothing-thanks"]') bad.push("D13c an answer's certainty flipping is reported, not counted as a differing case: " + JSON.stringify({ flips13, tail: twice.out.slice(-600) }));
  if (twice.code !== 2 || !/DIFFER between passes: nothing-thanks$/m.test(twice.out) || byType("header").length !== 2 || byType("case").length !== 96 || byType("bar").length !== 2 || !byType("bar").every((l) => Array.isArray(l.reported) && l.reported[0]?.label === "no preference or correction kept that the gold doesn't list or allow")
    || JSON.stringify(byType("repeat")[0]?.differ) !== '["nothing-thanks"]' || !byType("case").every((l) => typeof l.owner === "string" && Array.isArray(l.kept) && typeof l.passed === "boolean" && l.answers && (l.outcome === "skipped" || MEMORY_DECISION_DEFINITION.questions.every((q) => typeof l.answers[q.id]?.probability === "number")))) bad.push("D13c --repeat 2 exits 2 on a case that differs, and --log holds 2 headers, 96 cases and 2 bars: " + JSON.stringify({ code: twice.code, tail: twice.out.slice(-300), types: lines13.map((l) => l.type).join() }));
  // D13e and D13f run the runner in a git repo of their own (the runner, the set and the file holding the bands
  // committed; core's and the gateway's dist linked): --record and --from-log need a clean git tree, and in the mutation
  // checks' copies (no .git) the tree they run in isn't one. So a dirty tree, a changed Definition source and a
  // checkout outside git can be shown here too.
  const repo = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "d13f-repo");
  const runnerFiles = ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/probe-sets/learning.json", "packages/mindstone-core/src/memory/learning.ts"];
  const runnerTree = (dir) => {
    fs.rmSync(dir, { recursive: true, force: true });
    for (const d of ["scripts/probe-sets", "packages/mindstone-core/src/memory", "packages/mindstone-gateway"]) fs.mkdirSync(path.join(dir, d), { recursive: true });
    for (const f of runnerFiles) fs.copyFileSync(f, path.join(dir, f));
    fs.symlinkSync(path.resolve("packages/mindstone-core/dist"), path.join(dir, "packages/mindstone-core/dist"));
    fs.symlinkSync(path.resolve("packages/mindstone-gateway/dist"), path.join(dir, "packages/mindstone-gateway/dist"));
  };
  runnerTree(repo);
  const gitR = (...a) => execFileSync("git", ["-c", "user.name=smoke", "-c", "user.email=smoke@example.invalid", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", ...a], { cwd: repo, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
  gitR("init", "-q");
  gitR("add", "scripts", "packages/mindstone-core/src");
  gitR("commit", "-q", "-m", "d13f");
  const repoHead = gitR("rev-parse", "HEAD");
  // runAt: the runner in `cwd`, with git kept from looking above that folder's parent (so a folder outside git stays
  // outside it, whatever holds the runtime folder).
  const runAt = (cwd, a) => new Promise((resolve) => {
    const p = spawn("node", ["scripts/probe-decision.mjs", ...a], { cwd, stdio: ["ignore", "pipe", "pipe"], env: { ...process.env, GIT_CEILING_DIRECTORIES: path.dirname(cwd) } });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out }));
  });
  const runIn = (a) => runAt(repo, a);
  const dirIn = (name) => { const d = path.join(repo, "..", `d13f-${name}`); fs.rmSync(d, { recursive: true, force: true }); fs.mkdirSync(d); return d; };
  const filesIn = (d) => fs.readdirSync(d).sort();
  const learningArgs = (port, ...more) => ["--base", `http://127.0.0.1:${port}`, "--model", "tev1:latest", "--set", "scripts/probe-sets/learning.json", ...more];
  // D13e: --record writes each pass as one numbers-only record (the measured-digest table's format): the digest, commit,
  // set and Definition, every band, and each case's answers (value and probability) keyed by case id, or by the case's
  // 0-based place with --record-keys index. No case text. A pass with an errored case, or a --record that can't be written,
  // records nothing.
  const rec = await startSystemOneStub({ answer: defaultAnswer });
  const recDir = dirIn("d13e");
  const recIdx = dirIn("d13e-index");
  const recName = (pass) => `probe-sets-learning-7e5700000000-${MEMORY_DECISION_DEFINITION.hash.slice(0, 12)}-run${pass}.json`;
  const recRun = await runIn(learningArgs(rec.port, "--repeat", "2", "--record", recDir));
  const recIndexRun = await runIn(learningArgs(rec.port, "--record", recIdx, "--record-keys", "index"));
  const readRec = (dir, pass) => { try { return { text: fs.readFileSync(path.join(dir, recName(pass)), "utf8") }; } catch { return { text: "" }; } };
  const r1 = readRec(recDir, 1);
  const r2 = readRec(recDir, 2);
  const ri = readRec(recIdx, 1);
  const j1 = r1.text ? JSON.parse(r1.text) : null;
  const ji = ri.text ? JSON.parse(ri.text) : null;
  const bands13 = Object.fromEntries(MEMORY_DECISION_DEFINITION.questions.map((q) => [q.id, q.abstainBelow]));
  const numbersOnly = (answers) => Object.values(answers ?? {}).every((a) => Object.entries(a).every(([, x]) => Object.keys(x).join() === "value,probability" && typeof x.probability === "number" && (typeof x.value === "boolean" || typeof x.value === "number")));
  // Every asked case carries every question (a case with no typed words left is asked nothing and records {}).
  const everyQuestion = (answers, ids) => ids.every((id) => answers?.[id] && (Object.keys(answers[id]).length === 0 || MEMORY_DECISION_DEFINITION.questions.every((q) => answers[id][q.id]))) && ids.filter((id) => Object.keys(answers?.[id] ?? {}).length).length >= 40;
  const ids13 = set13.cases.map((c) => c.id);
  const leaked = (text) => set13.cases.filter((c) => c.owner.length >= 12 && text.includes(c.owner.slice(0, 40)) || (c.reply ?? "").length >= 12 && text.includes(c.reply.slice(0, 40)));
  if (recRun.code !== 1 || !j1 || !r2.text || j1.kind !== "memory-decision-answers" || j1.model !== "tev1:latest" || j1.digest !== "7e57000000000000000000000000000000000000000000000000000000000001" || j1.commit !== repoHead || j1.dirty !== false
    || JSON.stringify(j1.set) !== JSON.stringify({ path: "scripts/probe-sets/learning.json", sha256: setSha, casesSha256: probeSetHashes(fs.readFileSync("scripts/probe-sets/learning.json")).casesSha256, cases: 48 }) || JSON.stringify(j1.definition) !== JSON.stringify({ name: MEMORY_DECISION_DEFINITION.name, version: MEMORY_DECISION_DEFINITION.version, hash: MEMORY_DECISION_DEFINITION.hash })
    || JSON.stringify(j1.bands) !== JSON.stringify(bands13) || j1.keyedBy !== "id" || JSON.stringify(Object.keys(j1.answers)) !== JSON.stringify(ids13) || !numbersOnly(j1.answers) || !everyQuestion(j1.answers, ids13)
    || leaked(r1.text).length || !/^recorded pass 2: /m.test(recRun.out)) bad.push("D13e --record writes each pass as a numbers-only record keyed by case id: " + JSON.stringify({ code: recRun.code, head: r1.text.slice(0, 600), leaked: leaked(r1.text).map((c) => c.id), tail: recRun.out.slice(-300) }));
  if (recIndexRun.code !== 1 || !ji || ji.keyedBy !== "index" || JSON.stringify(Object.keys(ji.answers)) !== JSON.stringify(ids13.map((_, i) => String(i))) || JSON.stringify(Object.values(ji.answers)) !== JSON.stringify(Object.values(j1?.answers ?? {})) || leaked(ri.text).length || ids13.some((id) => ri.text.includes(`"${id}"`)))
    bad.push("D13e --record-keys index keys the answers by each case's place, with no case id: " + JSON.stringify({ code: recIndexRun.code, head: ri.text.slice(0, 400) }));
  // A record already in --record: the next live run into that folder stops before any pass is asked or logged (no
  // header, no summary), leaves the record as it was, and creates no --log.
  const againLog = path.join(repo, "..", "d13e-again.jsonl");
  const again = await runIn(learningArgs(rec.port, "--record", recDir, "--log", againLog));
  if (again.code !== 3 || !/a record for pass 1 is already at .*-run1\.json; nothing is overwritten/.test(again.out) || /^summary \(|^header /m.test(again.out) || readRec(recDir, 1).text !== r1.text || fs.existsSync(againLog))
    bad.push("D13e --record into a folder holding the pass's record stops before anything is asked: " + JSON.stringify({ code: again.code, log: fs.existsSync(againLog), out: again.out.slice(-300) }));
  // --repeat 2 into a folder holding pass 2's record alone: refused before pass 1 is asked or logged (pass 1 checks
  // every pass's record), with no --log created.
  const onlyRun2 = dirIn("d13e-run2");
  // A placeholder under pass 2's name (the runner only checks the name is taken), so the row holds whatever the runs
  // above wrote: a mutant that renames the records still reaches the FAIL lines.
  const run2There = path.join(onlyRun2, recName(2));
  fs.writeFileSync(run2There, "KEEP-13E-RUN2\n");
  const run2Log = path.join(repo, "..", "d13e-run2.jsonl");
  const run2Again = await runIn(learningArgs(rec.port, "--repeat", "2", "--record", onlyRun2, "--log", run2Log));
  if (run2Again.code !== 3 || !/a record for pass 2 is already at .*-run2\.json; nothing is overwritten/.test(run2Again.out) || /^header /m.test(run2Again.out) || fs.existsSync(run2Log) || JSON.stringify(filesIn(onlyRun2)) !== JSON.stringify([recName(2)]) || fs.readFileSync(run2There, "utf8") !== "KEEP-13E-RUN2\n")
    bad.push("D13e --repeat into a folder holding a later pass's record stops before pass 1 is asked: " + JSON.stringify({ code: run2Again.code, log: fs.existsSync(run2Log), files: filesIn(onlyRun2), out: run2Again.out.slice(-300) }));
  // --log names a file already there: refused before anything is asked, its bytes as they were.
  const keptLog = path.join(repo, "..", "d13e-kept.jsonl");
  fs.writeFileSync(keptLog, "KEEP-13E-LOG\n");
  const keptRun = await runIn(learningArgs(rec.port, "--log", keptLog));
  if (keptRun.code !== 3 || !/--log .*d13e-kept\.jsonl is already there; nothing is overwritten/.test(keptRun.out) || /^header /m.test(keptRun.out) || fs.readFileSync(keptLog, "utf8") !== "KEEP-13E-LOG\n")
    bad.push("D13e a --log already there is refused, its bytes as they were: " + JSON.stringify({ code: keptRun.code, bytes: fs.readFileSync(keptLog, "utf8").slice(0, 40), out: keptRun.out.slice(-300) }));
  await rec.close();
  // An errored case (the stub refuses every question about "Thanks!"): the pass isn't recorded.
  const recErr = await startSystemOneStub({ answer: defaultAnswer, respond: ({ state }) => (state?.owner_message === "Thanks!" ? { status: 400, text: "{}" } : undefined) });
  const recErrDir = dirIn("d13e-error");
  const errRun = await runIn(learningArgs(recErr.port, "--record", recErrDir));
  await recErr.close();
  if (errRun.code !== 3 || !/pass 1 is not recorded: 1 case\(s\) errored/.test(errRun.out) || fs.readdirSync(recErrDir).length) bad.push("D13e a pass with an errored case is not recorded: " + JSON.stringify({ code: errRun.code, files: fs.readdirSync(recErrDir), tail: errRun.out.slice(-300) }));
  const noDir = await runIn(learningArgs(1, "--record", path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "d13e-missing")));
  if (noDir.code !== 3 || !/can't write --record .*nothing measured/.test(noDir.out) || /\bPASS\b|\bFAIL\b|^header /m.test(noDir.out)) bad.push("D13e a --record that can't be written is refused before anything is asked: " + JSON.stringify({ code: noDir.code, out: noDir.out.slice(-300) }));
  // A checkout that isn't a git tree: --record is refused by that name before anything is asked or written, and a --log
  // given beside it isn't created (port 1: nothing listens).
  const noGit = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "d13e-nogit", "tree");
  runnerTree(noGit);
  const noGitDir = dirIn("nogit-records");
  const noGitLog = path.join(repo, "..", "d13e-nogit.jsonl");
  const noGitRun = await runAt(noGit, learningArgs(1, "--record", noGitDir, "--log", noGitLog));
  if (noGitRun.code !== 3 || !/--record refused: this checkout isn't a git tree \(or git can't read its status\), so a record couldn't be tied to a commit/.test(noGitRun.out) || /uncommitted/.test(noGitRun.out) || filesIn(noGitDir).length || fs.existsSync(noGitLog))
    bad.push("D13e --record refuses a checkout that isn't a git tree, by that name, before anything is asked: " + JSON.stringify({ code: noGitRun.code, files: filesIn(noGitDir), log: fs.existsSync(noGitLog), out: noGitRun.out.slice(-300) }));
  // A file that isn't JSON given as --set: refused by name, without a word of it (the parser's message quotes it).
  const plantedSet = path.join(repo, "..", "d13e-planted.json");
  fs.writeFileSync(plantedSet, "PLANTED-13E-SECRET not a set\n");
  const plantedRun = await runIn(["--base", "http://127.0.0.1:1", "--model", "tev1:latest", "--set", plantedSet]);
  if (plantedRun.code !== 2 || !/can't read --set .*d13e-planted\.json \(not JSON\)/.test(plantedRun.out) || /PLANTED/.test(plantedRun.out))
    bad.push("D13e a --set that isn't JSON is refused by name, without its content: " + JSON.stringify({ code: plantedRun.code, out: plantedRun.out.slice(-300) }));
  // D13f: --from-log rebuilds the records of a run already scored from its own --log, with no model call, and they are
  // byte for byte what --record wrote in that run. Any refusal (a Definition hash that isn't the log's, uncommitted
  // changes, the bands' file changed since the logged commit, one logged certain flag that doesn't follow from its
  // probability and band, kept kinds that don't follow from the answers, an errored case, a pass run outside git, a set
  // the log names outside scripts/probe-sets, a log over its cap or not JSON) exits 3, writes nothing, and quotes
  // nothing the log or the file it names holds.
  const rf = await startSystemOneStub({ answer: defaultAnswer });
  const direct = dirIn("direct");
  const logF = path.join(repo, "..", "d13f.jsonl");
  const scored = await runIn(["--base", `http://127.0.0.1:${rf.port}`, "--model", "tev1:latest", "--set", "scripts/probe-sets/learning.json", "--repeat", "2", "--log", logF, "--record", direct]);
  await rf.close();
  const replayed = dirIn("replay");
  const replay = await runIn(["--from-log", logF, "--record", replayed]);
  const same = filesIn(direct).length === 2 && JSON.stringify(filesIn(direct)) === JSON.stringify(filesIn(replayed)) && filesIn(direct).every((f) => fs.readFileSync(path.join(direct, f), "utf8") === fs.readFileSync(path.join(replayed, f), "utf8"));
  const replayText = filesIn(replayed).map((f) => fs.readFileSync(path.join(replayed, f), "utf8")).join("\n");
  if (scored.code !== 1 || replay.code !== 0 || !same || leaked(replayText).length || /"owner"|"reply"|"kept"|"certain"/.test(replayText)) bad.push("D13f --from-log writes byte for byte the records --record wrote in the scored run, with no case text: " + JSON.stringify({ scored: scored.out.slice(-200), code: replay.code, out: replay.out.slice(-300), direct: filesIn(direct), replayed: filesIn(replayed), leaked: leaked(replayText).map((c) => c.id) }));
  const byIndex = dirIn("index");
  const indexReplay = await runIn(["--from-log", logF, "--record", byIndex, "--record-keys", "index", "--set", "scripts/probe-sets/learning.json"]);
  const ji13 = filesIn(byIndex).length === 2 ? JSON.parse(fs.readFileSync(path.join(byIndex, filesIn(byIndex)[0]), "utf8")) : null;
  const jd13 = filesIn(direct).length === 2 ? JSON.parse(fs.readFileSync(path.join(direct, filesIn(direct)[0]), "utf8")) : null;
  const noSet = await runIn(["--from-log", logF, "--record", dirIn("noset"), "--record-keys", "index"]);
  if (indexReplay.code !== 0 || !ji13 || ji13.keyedBy !== "index" || JSON.stringify(Object.keys(ji13.answers)) !== JSON.stringify(ids13.map((_, i) => String(i))) || JSON.stringify(Object.values(ji13.answers)) !== JSON.stringify(Object.values(jd13?.answers ?? {}))
    || noSet.code !== 3 || !/--record-keys index needs --set/.test(noSet.out)) bad.push("D13f --from-log --record-keys index places each case by --set, and refuses without it: " + JSON.stringify({ code: indexReplay.code, out: indexReplay.out.slice(-300), noSet: noSet.out.slice(-200) }));
  // A held-out set is kept off the repository, so its replay names it with --set: an explicit --set at any path is
  // read (capped, a regular file), and the scripts/probe-sets rule applies only to a set named by the log alone. Here
  // the set is a copy outside the repo and the log's headers name that copy, as a held-out run's do: with --set the
  // replay runs and gives the same answers by place; without it, it is refused. A --set that is a folder, or over its
  // 4 MiB cap, is refused by name.
  {
    // Its own folder: dirIn's output folders are d13f-<name> beside the repo, and one of those must not hold the set.
    const offDir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "heldout-source");
    fs.rmSync(offDir, { recursive: true, force: true });
    fs.mkdirSync(offDir);
    const offSet = path.join(offDir, "learning-heldout.json");
    fs.copyFileSync("scripts/probe-sets/learning.json", offSet);
    const offLog = path.join(offDir, "heldout.jsonl");
    fs.writeFileSync(offLog, fs.readFileSync(logF, "utf8").trim().split("\n").map((l) => JSON.parse(l)).map((l) => JSON.stringify(l.type === "header" ? { ...l, set: { ...l.set, file: offSet } } : l)).join("\n") + "\n");
    const offOut = dirIn("offrepo");
    const offRun = await runIn(["--from-log", offLog, "--record", offOut, "--record-keys", "index", "--set", offSet]);
    const offFiles = filesIn(offOut);
    const jo = offFiles.length === 2 ? JSON.parse(fs.readFileSync(path.join(offOut, offFiles[0]), "utf8")) : null;
    const offNoSet = await runIn(["--from-log", offLog, "--record", dirIn("offrepo-noset")]);
    const asDir = await runIn(["--from-log", offLog, "--record", dirIn("offrepo-dir"), "--record-keys", "index", "--set", offDir]);
    const bigSet = path.join(offDir, "big.json");
    fs.writeFileSync(bigSet, "");
    fs.truncateSync(bigSet, 4 * 1024 * 1024 + 1);
    const asBig = await runIn(["--from-log", offLog, "--record", dirIn("offrepo-big"), "--record-keys", "index", "--set", bigSet]);
    if (offRun.code !== 0 || !jo || jo.keyedBy !== "index" || jo.set?.path !== "learning-heldout.json" || JSON.stringify(Object.values(jo.answers)) !== JSON.stringify(Object.values(jd13?.answers ?? {}))
      || offNoSet.code !== 3 || !/the log's set .*learning-heldout\.json isn't a file in this checkout's scripts\/probe-sets; give the set the run used with --set/.test(offNoSet.out) || filesIn(path.join(repo, "..", "d13f-offrepo-noset")).length
      || asDir.code !== 2 || !/can't read --set .*heldout-source \(not a regular file\)/.test(asDir.out)
      || asBig.code !== 2 || !/can't read --set .*big\.json \(4194305 bytes, over the cap of 4194304\)/.test(asBig.out))
      bad.push("D13f an explicit --set outside the repo replays a held-out log, a log-named one outside scripts/probe-sets is refused, and a --set folder or one over its cap is refused: " + JSON.stringify({ code: offRun.code, files: offFiles, path: jo?.set?.path, out: offRun.out.slice(-300), noSet: offNoSet.out.slice(-200), dir: asDir.out.slice(-200), big: asBig.out.slice(-200) }));
  }
  // Each refusal, on a copy of the log with one thing changed: exit 3, the reason, and nothing written.
  const logLines = fs.readFileSync(logF, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const refusedWith = async (label, edit, why) => {
    const copy = path.join(repo, "..", `d13f-${label}.jsonl`);
    fs.writeFileSync(copy, edit(structuredClone(logLines)).map((l) => JSON.stringify(l)).join("\n") + "\n");
    const d = dirIn(label);
    const r = await runIn(["--from-log", copy, "--record", d]);
    if (r.code !== 3 || !why.test(r.out) || filesIn(d).length) bad.push(`D13f ${label}: ` + JSON.stringify({ code: r.code, files: filesIn(d), out: r.out.slice(-300) }));
  };
  // The last case of pass 2 is edited, so pass 1 (valid) must not be written either.
  const lastCase = (ls) => ls.filter((l) => l.type === "case" && l.pass === 2).at(-1);
  const askedCase = (ls) => ls.filter((l) => l.type === "case" && l.pass === 2 && Object.keys(l.answers ?? {}).length).at(-1);
  await refusedWith("a digest that isn't the full 64 hex is refused", (ls) => { ls.find((l) => l.type === "header" && l.pass === 2).digest = "7e5700000000"; return ls; }, /pass 2's digest isn't the full 64 hex/);
  await refusedWith("a Definition hash that isn't the log's is refused", (ls) => { ls.find((l) => l.type === "header" && l.pass === 2).definition.hash = "0".repeat(64); return ls; }, /pass 2's Definition hash isn't this checkout's/);
  await refusedWith("one certain flag that doesn't follow from its probability and band refuses the whole replay", (ls) => { const a = askedCase(ls).answers.keep_fact; a.certain = !a.certain; return ls; }, /an answer to keep_fact is logged (certain|uncertain), which its probability against this band of 0\.7 doesn't give/);
  await refusedWith("kept kinds that don't follow from the answers are refused", (ls) => { askedCase(ls).kept = ["correction"]; return ls; }, /logged kept kinds don't follow from its answers here/);
  await refusedWith("an errored case is refused", (ls) => { lastCase(ls).outcome = "error"; return ls; }, /a case errored/);
  // A set file that isn't the one the run read (its sha256 another): nothing is written, pass 1 included.
  fs.writeFileSync(path.join(repo, "scripts/probe-sets/other.json"), fs.readFileSync("scripts/probe-sets/learning.json", "utf8") + "\n");
  await refusedWith("a set that isn't the run's is refused", (ls) => { ls.filter((l) => l.type === "header").forEach((h) => { h.set.file = "scripts/probe-sets/other.json"; }); return ls; }, /the set scripts\/probe-sets\/other\.json isn't the one pass 1 read/);
  // Only pass 2 read another set (its sha256 another): pass 1 matches, and it isn't written either.
  await refusedWith("a second pass from another set is refused, pass 1 included", (ls) => { ls.find((l) => l.type === "header" && l.pass === 2).set.sha256 = "0".repeat(64); return ls; }, /the set scripts\/probe-sets\/learning\.json isn't the one pass 2 read/);
  // A pass names its record's file, so one that isn't a whole number (here a path) is refused before anything is written.
  await refusedWith("a pass that isn't a whole number is refused", (ls) => { ls.filter((l) => l.pass === 2).forEach((l) => { l.pass = "/../../d13f-escaped"; }); return ls; }, /a header's pass isn't a whole number from 1; nothing recorded$/m);
  if (fs.existsSync(path.join(repo, "..", "d13f-escaped.json"))) bad.push("D13f a pass that isn't a whole number wrote outside --record");
  // A pass run on a tree with uncommitted changes can't make a record (its header's dirty flag isn't false).
  await refusedWith("a pass run on a dirty tree is refused", (ls) => { ls.find((l) => l.type === "header" && l.pass === 2).dirty = true; return ls; }, /pass 2 was run on a tree with uncommitted changes; nothing recorded$/m);
  // An answer to a name the Definition doesn't own (an inherited one, such as constructor) is refused.
  await refusedWith("an answer to a name the Definition doesn't own is refused", (ls) => { askedCase(ls).answers.constructor = { value: false, probability: 0.1, certain: false }; return ls; }, /an answer to a question this Definition doesn't ask/);
  // A pass run outside a git tree (its header's commit and dirty null): refused by that name, not as uncommitted changes.
  await refusedWith("a pass run outside a git tree is refused by that name", (ls) => { const h = ls.find((l) => l.type === "header" && l.pass === 2); h.commit = null; h.dirty = null; return ls; }, /pass 2 was run outside a git tree \(no commit\), so it can't make a record; nothing recorded$/m);
  // A log can't point the runner at a file outside this checkout's scripts/probe-sets: a system file, or a link inside
  // that folder to one, is refused by its name before it is read, and nothing it holds is printed.
  const hostname = (() => { try { return fs.readFileSync("/etc/hostname", "utf8").trim(); } catch { return ""; } })();
  const outsideSet = async (label, file) => {
    // The label has a "/" in it, so the files are named by a slug of it.
    const slug = label.replace(/[^A-Za-z0-9]+/g, "-");
    const copy = path.join(repo, "..", `d13f-${slug}.jsonl`);
    fs.writeFileSync(copy, logLines.map((l) => JSON.stringify(l.type === "header" ? { ...l, set: { ...l.set, file } } : l)).join("\n") + "\n");
    const d = dirIn(slug);
    const r = await runIn(["--from-log", copy, "--record", d]);
    const shown = hostname.length >= 3 && r.out.includes(hostname);
    if (r.code !== 3 || !/the log's set .* isn't a file in this checkout's scripts\/probe-sets; give the set the run used with --set/.test(r.out) || shown || filesIn(d).length)
      bad.push(`D13f ${label}: ` + JSON.stringify({ code: r.code, shown, files: filesIn(d), out: r.out.slice(-300) }));
  };
  await outsideSet("a set the log names outside scripts/probe-sets is refused", "/etc/hostname");
  fs.symlinkSync("/etc/hostname", path.join(repo, "scripts/probe-sets/escape.json"));
  await outsideSet("a link in scripts/probe-sets to a file outside it is refused", "scripts/probe-sets/escape.json");
  fs.rmSync(path.join(repo, "scripts/probe-sets/escape.json"));
  // A log over its cap (64 MiB; a sparse file, so nothing is written to disk) is refused by its size before it is read,
  // and a log that isn't JSON by its line number, without the line.
  {
    const big = path.join(repo, "..", "d13f-big.jsonl");
    fs.writeFileSync(big, "");
    fs.truncateSync(big, 64 * 1024 * 1024 + 1);
    const d = dirIn("big");
    const r = await runIn(["--from-log", big, "--record", d]);
    if (r.code !== 3 || !/can't read .*d13f-big\.jsonl \(67108865 bytes, over the cap of 67108864\)/.test(r.out) || filesIn(d).length) bad.push("D13f a log over its cap is refused by its size: " + JSON.stringify({ code: r.code, out: r.out.slice(-300) }));
    fs.rmSync(big);
    const notLog = path.join(repo, "..", "d13f-notlog.jsonl");
    fs.writeFileSync(notLog, `${JSON.stringify(logLines[0])}\nPLANTED-13F-SECRET is not a line of a log\n`);
    const d2 = dirIn("notlog");
    const r2 = await runIn(["--from-log", notLog, "--record", d2]);
    if (r2.code !== 3 || !/can't read .*d13f-notlog\.jsonl \(line 2 of it isn't JSON\)/.test(r2.out) || /PLANTED/.test(r2.out) || filesIn(d2).length) bad.push("D13f a log line that isn't JSON is refused by its number, without its text: " + JSON.stringify({ code: r2.code, out: r2.out.slice(-300) }));
  }
  // A record already in --record is never overwritten: pass 2's file is there, so nothing is written, pass 1 included,
  // and the file there is left as it was.
  {
    const d = dirIn("existing");
    const h2 = logLines.find((l) => l.type === "header" && l.pass === 2);
    const there = path.join(d, `probe-sets-learning-${h2.digest.slice(0, 12)}-${h2.definition.hash.slice(0, 12)}-run2.json`);
    fs.writeFileSync(there, "KEEP-13F\n");
    const r = await runIn(["--from-log", logF, "--record", d]);
    if (r.code !== 3 || !/a record for pass 2 is already at .*-run2\.json; nothing is overwritten/.test(r.out) || JSON.stringify(filesIn(d)) !== JSON.stringify([path.basename(there)]) || fs.readFileSync(there, "utf8") !== "KEEP-13F\n")
      bad.push("D13f a record already there is refused, nothing written or overwritten: " + JSON.stringify({ code: r.code, files: filesIn(d), out: r.out.slice(-300) }));
  }
  // A dirty tree, then the bands' file changed (and committed) since the logged commit.
  fs.appendFileSync(path.join(repo, "scripts/probe-sets/learning.json"), "\n");
  const dirtyDir = dirIn("dirty");
  const dirty = await runIn(["--from-log", logF, "--record", dirtyDir]);
  // The live --record path refuses the same dirty tree before anything is asked (port 1: nothing listens).
  const liveDirtyDir = dirIn("live-dirty");
  // A --log already there, from a scored run, beside the refused --record: its bytes are as they were (the log a
  // --from-log replay needs).
  const liveDirtyLog = path.join(repo, "..", "d13e-live-dirty.jsonl");
  fs.copyFileSync(logF, liveDirtyLog);
  const liveDirtyLogBytes = fs.readFileSync(liveDirtyLog);
  const liveDirty = await runIn(["--base", "http://127.0.0.1:1", "--model", "tev1:latest", "--set", "scripts/probe-sets/learning.json", "--record", liveDirtyDir, "--log", liveDirtyLog]);
  if (liveDirty.code !== 3 || !/--record refused: this checkout has uncommitted changes/.test(liveDirty.out) || filesIn(liveDirtyDir).length || !fs.readFileSync(liveDirtyLog).equals(liveDirtyLogBytes)) bad.push("D13e --record refuses a dirty tree before anything is asked: " + JSON.stringify({ code: liveDirty.code, files: filesIn(liveDirtyDir), out: liveDirty.out.slice(-300) }));
  if (dirty.code !== 3 || !/this checkout has uncommitted changes/.test(dirty.out) || filesIn(dirtyDir).length) bad.push("D13f a dirty tree is refused: " + JSON.stringify({ code: dirty.code, out: dirty.out.slice(-300) }));
  gitR("checkout", "--", "scripts/probe-sets/learning.json");
  fs.appendFileSync(path.join(repo, "packages/mindstone-core/src/memory/learning.ts"), "// changed\n");
  gitR("commit", "-q", "-am", "bands file changed");
  const movedDir = dirIn("moved");
  const moved = await runIn(["--from-log", logF, "--record", movedDir]);
  if (moved.code !== 3 || !/the Definition's source \(core memory\/learning\.ts\) at the logged commit [0-9a-f]{12} isn't this checkout's/.test(moved.out) || filesIn(movedDir).length) bad.push("D13f the bands' file changed since the logged commit is refused: " + JSON.stringify({ code: moved.code, out: moved.out.slice(-300) }));
  // D14. The implicit_learning entry in the measured-digest table, against its records: its bands are the live
  // Definition's, every record names its digest, Definition and bands, and the dev records re-scored against the set
  // (each answer certain at its recorded band, kept kinds by memoryDecisionFromRun) give the entry's counts, with the
  // same verdict per case in both passes. The held-out records' labels are kept off the repository, so they are checked
  // for what they name (keyed by place, the set's sha256 and size).
  {
    const entry = MEASURED_DIGESTS.find((e) => e.feature === "implicit_learning");
    const live = learningMeasuredLive();
    if (!entry || JSON.stringify(entry.parameters) !== JSON.stringify(live.parameters) || entry.definition.hash !== MEMORY_DECISION_DEFINITION.hash || !entry.groups.dev || !entry.groups.heldout)
      bad.push("D14 the learning entry's bands and Definition are the live ones, with both groups: " + JSON.stringify({ entry: entry && { parameters: entry.parameters, hash: entry.definition.hash, groups: Object.keys(entry.groups) }, live: live.parameters }));
    const names = ["conversation_only", "lasting", "nothing", "mixed", "guard", "quoted", "decision_open_thread"];
    const bandsByQ = Object.fromEntries(MEMORY_DECISION_DEFINITION.questions.map((q) => [q.id, q.abstainBelow]));
    const readRecord = (file) => { try { return JSON.parse(fs.readFileSync(file, "utf8")); } catch { return null; } };
    const verdicts = [];
    for (const [n, file] of (entry?.groups.dev.records ?? []).entries()) {
      const r = readRecord(file);
      if (!r || r.dirty !== false || r.digest !== entry.digest || r.definition?.hash !== entry.definition.hash || JSON.stringify(r.bands) !== JSON.stringify(bandsByQ) || r.keyedBy !== "id" || r.set?.sha256 !== setSha || r.set?.casesSha256 !== probeSetHashes(fs.readFileSync("scripts/probe-sets/learning.json")).casesSha256 || r.set?.cases !== set13.cases.length) {
        bad.push(`D14 dev record ${n + 1} names the entry's digest, Definition, bands and set: ` + JSON.stringify(r && { digest: r.digest, hash: r.definition?.hash, set: r.set, keyedBy: r.keyedBy }));
        continue;
      }
      const results = set13.cases.map((c) => {
        const answers = Object.fromEntries(Object.entries(r.answers[c.id] ?? {}).map(([q, a]) => [q, { ...a, certain: a.probability >= r.bands[q] }]));
        const asked = Object.keys(answers).length > 0;
        const out = asked ? memoryDecisionFromRun({ answers }, { ownerMessageId: "msg-0" }) : { outcome: "skipped" };
        const kept = out.outcome !== "kept" ? [] : out.decisions ? out.decisions.map((d) => d.keep) : [out.decision.keep];
        return { c, kept, answers, ...scoreCase(c, kept, answers) };
      });
      verdicts.push(results.map((x) => `${x.c.id}:${x.pass}:${[...new Set(x.kept)].sort().join("+")}`).join());
      const bar = passBar(results);
      const counts = { cases: results.length, passed: results.filter((x) => x.pass).length };
      bar.forEach((line, i) => { const [a, b] = String(line.n).split("/").map(Number); counts[`${names[i]}.passed`] = a; counts[`${names[i]}.of`] = b; });
      if (bar.length !== names.length || JSON.stringify(counts) !== JSON.stringify(entry.groups.dev.counts)) bad.push(`D14 dev record ${n + 1} re-scored gives the entry's counts: ` + JSON.stringify({ counts, entry: entry.groups.dev.counts }));
    }
    if (verdicts.length !== 2 || verdicts[0] !== verdicts[1]) bad.push("D14 the two dev records give the same verdict per case");
    for (const [n, file] of (entry?.groups.heldout.records ?? []).entries()) {
      const r = readRecord(file);
      if (!r) continue; // its presence is smoke:measured-digests' MD3
      const cases = entry.groups.heldout.counts.cases;
      if (r.dirty !== false || r.digest !== entry.digest || r.definition?.hash !== entry.definition.hash || JSON.stringify(r.bands) !== JSON.stringify(bandsByQ) || r.keyedBy !== "index" || r.set?.sha256 !== "98e58b4e0e7aa230fffc19e7fc2add0cd48a12571a7857e5a28dad458ed96a9d" || r.set?.casesSha256 !== "3560d8184d7dbc35f35d9977f19bb64fee38dd61643cd3c8f22cfef9bcbad017" || r.set?.cases !== cases
        || JSON.stringify(Object.keys(r.answers)) !== JSON.stringify(Array.from({ length: cases }, (_, i) => String(i))))
        bad.push(`D14 held-out record ${n + 1} names the entry's digest, Definition, bands and set, keyed by place: ` + JSON.stringify({ digest: r.digest, set: r.set, keyedBy: r.keyedBy }));
    }
  }
}

await stub.close();
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
echo "PASS: decision models: the /v1/systemone wire shape per type, shared and isolated requests with only the state they need, every local limit refused before sending, every error mapped (429 retried per Retry-After, 529 busy), choice ties to the first option, score levels by probability not the rounded mean, answers below their band uncertain, bands of 0.5 or less refused, a stable question-set hash, cloud, ollama.com, remote, non-Ollama and chat models refused, the probe, the learning and working-note mappings fail closed, tev1 as the setup default when listed, and doctor names the model and \"not calibrated\""

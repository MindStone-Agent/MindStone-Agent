#!/usr/bin/env bash
# The session-end review (#317 phase 2, PR 3): a conversation idle 30 minutes after its last trusted owner
# turn, with 4+ trusted owner messages since its last review, is reviewed once by the background decision
# model (structured output only): lessons become learned memories (What I learned, undo), what helped and
# what didn't is recorded as ids and codes, and skill ideas go to the Approvals page, never installed.
#   Units (no gateway):
#   U1. parseSessionReviewDecision: valid; refused answers (prose, an array, broken JSON, a list that isn't
#       one); a lesson or skill idea citing only a reply is refused and counted; reply ids are dropped from a
#       lesson's sources; an unknown memory id is null; a bad code drops the entry; caps; repairs name no id.
#   U2. buildSessionReviewSlice: the newest 40 messages or 24,000 characters; missing messages counted.
#   U3. The marker (injected clock): due only with 4+ turns and 30 idle minutes; retract; finish keeps a turn
#       recorded meanwhile; 3 failed attempts drop the turns; 0600; corrupt set aside; a copied file ignored.
#   U4. Settings: on only with a decision model, off with learning off or the review off; the admin category.
#   U5. The queue (injected clock, a fake model): a lesson citing an owner correction is written (source
#       session_review), listed and undoable; a reply-only lesson refused; the writers never see a reply; a
#       skill idea lands on Approvals as a card, not installed; the cap; dedupe; the live-config recheck
#       (learning off, the review off: no call); a failure backs off (no sweep in the pause, turns kept,
#       given up after 3); no prose in the event; the sweep timer starts and stops.
#   Gateway (token auth, pi-session, a stub with chat and decider models, a 300 ms sweep for the test):
#   G1. 4+ trusted owner messages, idle (the marker's last turn time moved back 31 minutes): one review; a
#       lesson from the owner's correction in What I learned, undoable; the skill idea a card on Approvals,
#       not installed, approving it still needs the advanced permission; helped and didn't-help as ids and
#       codes; the event holds no prose; the decision saw the replies, the writers never did.
#   G2. Not idle yet, or fewer than 4 messages: no review.
#   G3. A Console user's conversation, connector turns, a tenant run and an owner's scoped run: never recorded.
#   G4. Dedupe and repairs: the same lesson text twice is written once; an invented id is repaired; a
#       drafted skill that fails the Approvals validator makes no card.
#   G5. Learning off or the review off: no call; on again, the review runs (the live config is read).
#   G6. Settings through the admin API: off is free, back on needs the permission. G7. doctor.
#   G8. A failing decision model: a failed event with the pause, the turns kept, no sweep in the pause.
#   G9. The sweep timer stops when the gateway closes (an in-process gateway).
# Binds gateway ports base+95 and base+96; the model stub picks a free port.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-session-review-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 95))"
INPROC_PORT="$((SMOKE_PORT_BASE + 96))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SR_TOKEN="session-review-smoke-service-token" SR_ADMIN_TOKEN="session-review-smoke-admin-token"
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
cd "${PROJECT_ROOT}"
echo "== Session review smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# --- Units. A failure is reported at the end, after the gateway checks have run too.
units_failed=""
node --input-type=module <<'JS' || units_failed=1
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  parseSessionReviewDecision, buildSessionReviewSlice, recordSessionReviewTurn, readSessionReviewMarker, retractSessionReviewTurns,
  finishSessionReview, failSessionReviewAttempt, sessionReviewDue, dueSessionReviews, sessionReviewFile, sessionReviewSettings,
  sessionReviewDecisionPrompt, SESSION_REVIEW_SCHEMA, SESSION_REVIEW_IDLE_MS, SESSION_REVIEW_MAX_MESSAGES, SESSION_REVIEW_MAX_CHARS,
  SESSION_REVIEW_MAX_ATTEMPTS, MAX_PENDING_COMPONENTS, ApprovalStore, listLearnedMemories, undoLearnedMemory, learnedMemoryFiles, runtimePathsFromEnv,
} from "./packages/mindstone-core/dist/index.js";
import { SessionReviewQueue, SESSION_REVIEW_ORIGIN } from "./packages/mindstone-gateway/dist/session-review.js";
import { isAdvancedChange } from "./packages/mindstone-gateway/dist/admin-api.js";
const bad = [];
const tmp = (label) => fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), `mssr-${label}-`));
const pathsAt = (root) => runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root });
const KEY = "sk-proj-UNITSRKEY00001111222233334444";
const MIN = 60_000;

// U1.
const allowed = { ownerMessageIds: ["u1", "u2", "u3"], messageIds: ["u1", "a1", "u2", "a2", "u3", "a3"], memoryIds: ["m1"] };
const valid = { lessons: [{ source_message_ids: ["u2"], importance: 0.8 }], helped: [{ message_id: "a1", memory_id: "m1", note_code: "used_memory" }], didnt_help: [{ message_id: "a2", memory_id: null, note_code: "owner_corrected" }], skill_ideas: [{ source_message_ids: ["u3"], kind: "procedure" }] };
const ok = parseSessionReviewDecision(JSON.stringify(valid), allowed);
if (!ok.ok || ok.decision.lessons.length !== 1 || ok.decision.helped[0]?.memory_id !== "m1" || ok.decision.didnt_help[0]?.note_code !== "owner_corrected" || ok.decision.skill_ideas[0]?.kind !== "procedure" || ok.repairs.length) bad.push("U1 a valid answer: " + JSON.stringify(ok));
for (const [label, text] of [["prose", "add a lesson please"], ["an array", JSON.stringify([valid])], ["broken JSON", '{"lessons": [{"source'], ["lessons not a list", JSON.stringify({ ...valid, lessons: "u2" })], ["helped not a list", JSON.stringify({ ...valid, helped: {} })]]) {
  const r = parseSessionReviewDecision(text, allowed);
  if (r.ok) bad.push(`U1 ${label} was accepted`);
  else if (/please|source/.test(r.error)) bad.push(`U1 ${label}: the error quotes the answer: ${r.error}`);
}
const replyOnly = parseSessionReviewDecision(JSON.stringify({ ...valid, lessons: [{ source_message_ids: ["a2"], importance: 0.9 }], skill_ideas: [{ source_message_ids: ["a3"], kind: "template" }] }), allowed);
if (!replyOnly.ok || replyOnly.decision.lessons.length !== 0 || replyOnly.refused.lessons !== 1 || replyOnly.decision.skill_ideas.length !== 0 || replyOnly.refused.skillIdeas !== 1) bad.push("U1 a lesson or skill idea citing only a reply must be refused: " + JSON.stringify(replyOnly));
const mixed = parseSessionReviewDecision(JSON.stringify({ ...valid, lessons: [{ source_message_ids: ["a2", "u2", "zz-invented"], importance: 7 }] }), allowed);
if (!mixed.ok || mixed.decision.lessons[0]?.source_message_ids.join() !== "u2" || mixed.decision.lessons[0]?.importance !== 1) bad.push("U1 a lesson's reply and invented ids should be dropped, importance clamped: " + JSON.stringify(mixed));
if (mixed.ok && (mixed.repairs.join(" ").includes("zz-") || !mixed.repairs.some((r) => /replies, not owner messages/.test(r)) || !mixed.repairs.some((r) => /doesn't have/.test(r)))) bad.push("U1 the repairs must be named by count, without ids: " + JSON.stringify(mixed.repairs));
const signals = parseSessionReviewDecision(JSON.stringify({ ...valid, helped: [{ message_id: "a1", memory_id: "m-invented", note_code: "answered" }, { message_id: "zz", memory_id: null, note_code: "answered" }, { message_id: "a1", memory_id: null, note_code: "magic" }] }), allowed);
if (!signals.ok || signals.decision.helped.length !== 1 || signals.decision.helped[0].memory_id !== null || !signals.repairs.some((r) => /code outside/.test(r))) bad.push("U1 helped: an unknown memory id is null, an unknown message or a bad code drops the entry: " + JSON.stringify(signals));
const many = parseSessionReviewDecision(JSON.stringify({ lessons: Array.from({ length: 7 }, () => ({ source_message_ids: ["u1"], importance: 0.4 })), skill_ideas: Array.from({ length: 5 }, () => ({ source_message_ids: ["u1"], kind: "other" })) }), allowed);
if (!many.ok || many.decision.lessons.length !== 4 || many.decision.skill_ideas.length !== 2 || many.decision.helped.length !== 0) bad.push("U1 caps (4 lessons, 2 skill ideas) and missing lists: " + JSON.stringify(many.ok && { l: many.decision.lessons.length, s: many.decision.skill_ideas.length }));
const schemaFields = JSON.stringify(SESSION_REVIEW_SCHEMA);
if (/"text"|"note"\b|"reason"|"summary"|"description"/.test(schemaFields)) bad.push("U1 the schema has a prose field: " + schemaFields);

// U2.
{
  const entries = [];
  const turns = [];
  for (let i = 0; i < 30; i += 1) {
    entries.push({ id: `u${i}`, role: "user", text: `owner ${i}` }, { id: `a${i}`, role: "assistant", text: `reply ${i}` });
    turns.push({ userId: `u${i}`, replyId: `a${i}`, at: "2026-12-01T00:00:00.000Z" });
  }
  turns.push({ userId: "gone", replyId: "gone-a", at: "2026-12-01T00:00:00.000Z" });
  const s = buildSessionReviewSlice(turns, entries);
  if (s.messages.length !== SESSION_REVIEW_MAX_MESSAGES || s.messages[0].id !== "u10" || s.messages.at(-1).id !== "a29" || s.droppedForBound !== 10 || s.missing !== 1) bad.push("U2 the newest 40 messages, oldest first: " + JSON.stringify({ n: s.messages.length, first: s.messages[0]?.id, last: s.messages.at(-1)?.id, dropped: s.droppedForBound, missing: s.missing }));
  const big = Array.from({ length: 10 }, (_, i) => ({ id: `b${i}`, role: "user", text: "x".repeat(5000) }));
  const sb = buildSessionReviewSlice(big.map((e) => ({ userId: e.id, replyId: "none", at: "x" })), big);
  const chars = sb.messages.reduce((n, m) => n + m.text.length, 0);
  if (chars > SESSION_REVIEW_MAX_CHARS || sb.messages.length < 4 || sb.messages.at(-1).id !== "b9") bad.push("U2 the character bound: " + JSON.stringify({ chars, n: sb.messages.length }));
  const masked = buildSessionReviewSlice([{ userId: "k", replyId: "ka", at: "x" }], [{ id: "k", role: "user", text: `my key ${KEY}` }, { id: "ka", role: "assistant", text: `noted ${KEY}` }]);
  if (JSON.stringify(masked).includes(KEY)) bad.push("U2 a key reached the slice unmasked");
  const prompt = sessionReviewDecisionPrompt({ messages: s.messages.slice(0, 2), learnedIds: ["L1"] });
  if (!prompt.includes("[owner message id=u10]") || !prompt.includes("[assistant reply id=a10]") || !prompt.includes("- L1")) bad.push("U2 the decision prompt: " + prompt);
}

// U3.
{
  const root = tmp("u3");
  const paths = pathsAt(root);
  const t0 = new Date("2026-12-01T10:00:00.000Z");
  const key = "agent:console:console:admin:u3";
  for (let i = 0; i < 3; i += 1) recordSessionReviewTurn(key, { userId: `u${i}`, replyId: `a${i}`, agentId: "default", runId: `r${i}`, now: new Date(t0.getTime() + i * MIN) }, paths);
  let m = readSessionReviewMarker(key, paths);
  if (sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS)) bad.push("U3 three turns must not be due");
  recordSessionReviewTurn(key, { userId: "u3", replyId: "a3", agentId: "default", runId: "r3", now: new Date(t0.getTime() + 3 * MIN) }, paths);
  m = readSessionReviewMarker(key, paths);
  if (sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS - 1000)) bad.push("U3 four turns not yet idle 30 minutes must not be due");
  if (!sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS)) bad.push("U3 four turns idle 30 minutes must be due");
  if (dueSessionReviews(paths, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS).join() !== key) bad.push("U3 the sweep should find the conversation due");
  if ((fs.statSync(sessionReviewFile(key, paths)).mode & 0o777) !== 0o600) bad.push("U3 the marker is not 0600");
  retractSessionReviewTurns(key, ["u1"], paths);
  m = readSessionReviewMarker(key, paths);
  if (m.turns.some((t) => t.userId === "u1") || !m.retracted?.includes("u1")) bad.push("U3 a taken-back turn should leave and be remembered: " + JSON.stringify(m));
  const read = m.turns.map((t) => t.userId);
  recordSessionReviewTurn(key, { userId: "u9", replyId: "a9", agentId: "default", runId: "r9", now: new Date(t0.getTime() + 50 * MIN) }, paths);
  finishSessionReview(key, read, paths, new Date(t0.getTime() + 51 * MIN));
  m = readSessionReviewMarker(key, paths);
  if (m.turns.map((t) => t.userId).join() !== "u9" || !m.lastReviewAt) bad.push("U3 finish keeps only the turn recorded meanwhile: " + JSON.stringify(m));
  for (let i = 1; i <= SESSION_REVIEW_MAX_ATTEMPTS; i += 1) {
    const a = failSessionReviewAttempt(key, ["u9"], paths);
    if (a.attempts !== i || a.gaveUp !== (i === SESSION_REVIEW_MAX_ATTEMPTS)) bad.push(`U3 attempt ${i}: ${JSON.stringify(a)}`);
  }
  if (readSessionReviewMarker(key, paths).turns.length !== 0) bad.push("U3 after 3 failed attempts the turns should be dropped");
  // A copied marker under another name is never reviewed; a corrupt one is set aside.
  for (let i = 0; i < 4; i += 1) recordSessionReviewTurn(key, { userId: `c${i}`, replyId: `ca${i}`, agentId: "default", runId: "rc", now: t0 }, paths);
  fs.copyFileSync(sessionReviewFile(key, paths), sessionReviewFile("another-conversation", paths));
  if (dueSessionReviews(paths, t0.getTime() + SESSION_REVIEW_IDLE_MS).length !== 1) bad.push("U3 a copied marker was counted as due");
  fs.writeFileSync(sessionReviewFile("corrupt-one", paths), "{ broken");
  if (readSessionReviewMarker("corrupt-one", paths) !== undefined || fs.existsSync(sessionReviewFile("corrupt-one", paths))) bad.push("U3 a corrupt marker should be set aside");
  fs.rmSync(root, { recursive: true, force: true });
}

// U4.
const on = { routing: { backgroundDecisionModel: "stub/d" } };
if (!sessionReviewSettings(on).on) bad.push("U4 on with a decision model");
for (const [label, config] of [["no decision model", {}], ["learning off", { ...on, memory: { learning: { enabled: false } } }], ["review off", { ...on, memory: { sessionReview: { enabled: false } } }], ["memory files off", { ...on, memory: { files: { enabled: false } } }]]) {
  if (sessionReviewSettings(config).on) bad.push(`U4 ${label} should turn the review off`);
}
if (!/learning off turns the session review off/.test(sessionReviewSettings({ ...on, memory: { learning: { enabled: false } } }).reason ?? "")) bad.push("U4 the learning-off reason");
if (isAdvancedChange("memory.sessionReview.enabled", { memory: { sessionReview: { enabled: false } } }, { memory: {} })) bad.push("U4 turning the review off should be free");
if (!isAdvancedChange("memory.sessionReview.enabled", { memory: { sessionReview: { enabled: true } } }, { memory: { sessionReview: { enabled: false } } })) bad.push("U4 turning the review back on should need the permission");

// U5. The queue, with a fake model and an injected clock.
function reviewAnswer(user) {
  const msgs = [...user.matchAll(/^\[(owner message|assistant reply) id=([^\] ]+)[^\]]*\]\n([^\n]*)/gm)].map((m) => ({ role: m[1] === "owner message" ? "owner" : "assistant", id: m[2], text: m[3] }));
  const out = { lessons: [], helped: [], didnt_help: [], skill_ideas: [] };
  msgs.forEach((m, i) => {
    if (m.role !== "owner") return;
    const after = msgs.slice(i + 1).find((x) => x.role === "assistant");
    const before = msgs.slice(0, i).reverse().find((x) => x.role === "assistant");
    if (/SR-CORRECT/.test(m.text)) { out.lessons.push({ source_message_ids: [m.id], importance: 0.8 }); if (before) out.didnt_help.push({ message_id: before.id, memory_id: null, note_code: "owner_corrected" }); }
    if (/SR-DUP/.test(m.text)) out.lessons.push({ source_message_ids: [m.id], importance: 0.5 });
    if (/SR-REPLYLESSON/.test(m.text) && after) out.lessons.push({ source_message_ids: [after.id], importance: 0.9 });
    if (/SR-SKILL/.test(m.text)) out.skill_ideas.push({ source_message_ids: [m.id], kind: "procedure" });
  });
  return JSON.stringify(out);
}
function fakeModel(state) {
  return async (req) => {
    state.calls.push(req);
    if (state.fail) throw new Error(`stub down ${KEY}`);
    if (req.system.startsWith("You review one finished")) return { text: reviewAnswer(req.user), model: req.model, usage: { total_tokens: 9 }, structured: Boolean(req.jsonSchema) };
    if (req.system.startsWith("You write one short lesson")) {
      if (/SR-DUP/.test(req.user)) return { text: "I should keep DUPTEXT short.", model: req.model, structured: false };
      return { text: `I should LESSON ${/SR-[A-Z]+/.exec(req.user)?.[0]} use metric units; key ${KEY}`, model: req.model, structured: false };
    }
    if (req.system.startsWith("You draft one skill")) return { text: JSON.stringify({ id: `sr-unit-${state.calls.length}`, label: "Weekly report", description: "Drafts the weekly report", whenToUse: ["Fridays"], outputs: ["A draft"], safetyNotes: ["Ask first"], instructions: "1. Gather.\n2. Draft." }), model: req.model, structured: false };
    throw new Error("unexpected call: " + req.system.slice(0, 40));
  };
}
function conversation(root, key, texts, t0) {
  const entries = [];
  texts.forEach((text, i) => {
    const u = { id: `${key}-u${i}`, role: "user", text, sessionKey: key };
    const a = { id: `${key}-a${i}`, role: "assistant", text: `CHAT-OK reply-planted ${i}`, sessionKey: key };
    entries.push(u, a);
    recordSessionReviewTurn(key, { userId: u.id, replyId: a.id, agentId: "default", runId: `run-${i}`, now: new Date(t0 + i * MIN) }, pathsAt(root));
  });
  return entries;
}
{
  const root = tmp("u5");
  const paths = pathsAt(root);
  const prevRuntime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
  process.env.MINDSTONE_AGENT_RUNTIME_DIR = root;
  const t0 = Date.parse("2026-12-01T10:00:00.000Z");
  const clock = { t: t0 };
  const state = { calls: [], fail: false };
  const events = [];
  const indexed = [];
  const store = new ApprovalStore({ paths });
  const live = { config: { routing: { backgroundDecisionModel: "stub/d" } } };
  const transcripts = {};
  const q = new SessionReviewQueue({
    call: fakeModel(state), appendEvent: (e) => events.push(e), readEntries: (k) => transcripts[k] ?? [], indexWritten: () => indexed.push(1),
    liveConfig: () => live.config, paths: () => paths, approvals: () => store, skillExists: () => false, now: () => clock.t,
  });
  const K = "agent:console:console:admin:u5";
  transcripts[K] = conversation(root, K, ["plan the week", "SR-CORRECT no, metric units, not imperial", "SR-SKILL every Friday draft my weekly report", "SR-REPLYLESSON ok"], t0);
  clock.t = t0 + 3 * MIN + SESSION_REVIEW_IDLE_MS - 1000;
  if (q.sweep() !== 0) bad.push("U5 a conversation not yet idle was queued");
  clock.t = t0 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
  if (q.sweep() !== 1) bad.push("U5 the idle conversation was not queued");
  await q.idle();
  const ev = events.filter((e) => e.metadata.event === "session_review");
  const m5 = ev[0]?.metadata;
  if (ev.length !== 1 || m5.outcome !== "reviewed" || m5.lessons?.length !== 1 || m5.lessonCounts?.refused !== 1 || m5.lessons[0].source_message_ids.join() !== `${K}-u1`) bad.push("U5 one review, one lesson from the owner's correction, the reply-only lesson refused: " + JSON.stringify(m5));
  const decisionReq = state.calls.find((c) => c.system.startsWith("You review"));
  if (!decisionReq?.jsonSchema || decisionReq.jsonSchema.name !== "session_review" || !decisionReq.user.includes("reply-planted")) bad.push("U5 the decision should be structured and see the replies");
  const writerReqs = state.calls.filter((c) => !c.system.startsWith("You review"));
  if (!writerReqs.length || writerReqs.some((c) => /reply-planted|CHAT-OK/.test(c.user))) bad.push("U5 a writer saw a reply: " + JSON.stringify(writerReqs.map((c) => c.user)));
  const learned = listLearnedMemories({ config: live.config, paths }).items;
  const lessonId = m5?.lessons?.[0]?.id;
  const item = learned.find((i) => i.id === lessonId);
  if (!item || item.kind !== "lesson" || !item.lesson || !/I should LESSON SR-CORRECT/.test(item.excerpt) || item.excerpt.includes(KEY)) bad.push("U5 the lesson in What I learned: " + JSON.stringify(learned));
  const lessonFile = lessonId ? fs.readFileSync(learnedMemoryFiles(live.config, lessonId, paths).file, "utf8") : "";
  if (!/^source: session_review$/m.test(lessonFile) || !/^kind: lesson$/m.test(lessonFile) || lessonFile.includes(KEY)) bad.push("U5 the lesson file's frontmatter: " + lessonFile);
  if (indexed.length !== 1) bad.push("U5 the lesson should be indexed at once: " + indexed.length);
  const undo = lessonId ? undoLearnedMemory({ config: live.config, paths, id: lessonId }) : { ok: false };
  if (!undo.ok || listLearnedMemories({ config: live.config, paths }).items.some((i) => i.id === lessonId)) bad.push("U5 the lesson could not be undone: " + JSON.stringify(undo));
  const cards = store.pending().filter((a) => a.connectorId === SESSION_REVIEW_ORIGIN);
  if (cards.length !== 1 || cards[0].kind !== "skill_install" || !/session review/.test(cards[0].summary) || m5?.skillIdeas?.[0]?.approvalId !== cards[0].id) bad.push("U5 the skill idea should be one skill_install card: " + JSON.stringify(cards));
  if (fs.existsSync(path.join(root, "mindstone", "skills", cards[0]?.skill?.id ?? "x"))) bad.push("U5 the skill idea was installed");
  if (!events.some((e) => e.metadata.event === "approval_proposed" && e.metadata.approvalId === cards[0]?.id)) bad.push("U5 the card's approval_proposed event");
  const flat = JSON.stringify(ev);
  if (/metric|LESSON|weekly|Friday|reply-planted|sk-proj/.test(flat)) bad.push("U5 the event holds prose: " + flat.slice(0, 500));
  if (readSessionReviewMarker(K, paths).turns.length !== 0) bad.push("U5 the reviewed turns should leave the marker");
  if (q.sweep() !== 0) bad.push("U5 a reviewed conversation was queued again");

  // Dedupe: the same lesson text twice in one review is written once.
  const KD = "agent:console:console:admin:u5d";
  const t1 = t0 + 100 * MIN;
  transcripts[KD] = conversation(root, KD, ["SR-DUP keep it short", "SR-DUP really, keep it short", "fine", "ok"], t1);
  clock.t = t1 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
  q.sweep(); await q.idle();
  const md = events.filter((e) => e.metadata.event === "session_review").at(-1)?.metadata;
  if (md?.lessonCounts?.written !== 1 || md.lessonCounts.deduped !== 1) bad.push("U5 dedupe: " + JSON.stringify(md?.lessonCounts));

  // The cap: with MAX_PENDING_COMPONENTS session-review cards waiting, no new one.
  for (let i = 0; i < MAX_PENDING_COMPONENTS; i += 1) store.propose({ kind: "skill_install", connectorId: SESSION_REVIEW_ORIGIN, agentId: "default", summary: "x", skill: { id: `pre-${i}`, label: "x", description: "x", whenToUse: [], outputs: [], safetyNotes: [] } });
  const KC = "agent:console:console:admin:u5c";
  const t2 = t0 + 200 * MIN;
  transcripts[KC] = conversation(root, KC, ["SR-SKILL draft my standup notes each morning", "a", "b", "c"], t2);
  clock.t = t2 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
  const callsBeforeCap = state.calls.length;
  q.sweep(); await q.idle();
  const mc = events.filter((e) => e.metadata.event === "session_review").at(-1)?.metadata;
  if (mc?.skillCounts?.capped !== 1 || mc.skillIdeas.length !== 0 || state.calls.slice(callsBeforeCap).some((c) => c.system.startsWith("You draft one skill"))) bad.push("U5 the pending-card cap: " + JSON.stringify(mc?.skillCounts));

  // The live-config recheck: learning off, or the review off, means no call (queued before, off after).
  for (const [label, config] of [["learning off", { routing: { backgroundDecisionModel: "stub/d" }, memory: { learning: { enabled: false } } }], ["review off", { routing: { backgroundDecisionModel: "stub/d" }, memory: { sessionReview: { enabled: false } } }]]) {
    const KL = `agent:console:console:admin:u5-${label.replace(" ", "-")}`;
    const t3 = clock.t + 10 * MIN;
    transcripts[KL] = conversation(root, KL, ["a", "b", "c", "d"], t3);
    clock.t = t3 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
    const before = state.calls.length;
    live.config = config;
    if (q.sweep() !== 0) bad.push(`U5 ${label}: the sweep queued a review`);
    live.config = { routing: { backgroundDecisionModel: "stub/d" } };
    q.enqueue(KL);
    live.config = config;
    await q.idle();
    if (state.calls.length !== before) bad.push(`U5 ${label}: a call was made (the live config was not read)`);
    live.config = { routing: { backgroundDecisionModel: "stub/d" } };
    q.sweep(); await q.idle();
    if (state.calls.length === before) bad.push(`U5 ${label} control: on again, the review should run`);
  }

  // Failures back off: the turns stay, no sweep in the pause, given up after 3.
  const KF = "agent:console:console:admin:u5f";
  const t4 = clock.t + 10 * MIN;
  transcripts[KF] = conversation(root, KF, ["a", "b", "c", "d"], t4);
  clock.t = t4 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
  state.fail = true;
  q.sweep(); await q.idle();
  const mf = events.filter((e) => e.metadata.event === "session_review").at(-1)?.metadata;
  if (mf?.outcome !== "failed" || !(mf.pausedForMs > 0) || mf.attempts !== 1 || readSessionReviewMarker(KF, paths).turns.length !== 4) bad.push("U5 a failure: " + JSON.stringify(mf));
  if (JSON.stringify(mf ?? {}).includes(KEY)) bad.push("U5 the failure's error was not masked");
  const callsInPause = state.calls.length;
  clock.t += 1000;
  if (q.sweep() !== 0 || state.calls.length !== callsInPause) bad.push("U5 a review was queued during the pause");
  clock.t += 31_000;
  q.sweep(); await q.idle();
  clock.t += 61_000;
  q.sweep(); await q.idle();
  const mg = events.filter((e) => e.metadata.event === "session_review").at(-1)?.metadata;
  if (mg?.attempts !== SESSION_REVIEW_MAX_ATTEMPTS || mg.gaveUp !== true || readSessionReviewMarker(KF, paths).turns.length !== 0) bad.push("U5 after 3 failures the turns are dropped: " + JSON.stringify(mg));
  state.fail = false;

  // The sweep timer.
  q.startSweep(60_000);
  if (!q.sweeping) bad.push("U5 the sweep timer did not start");
  q.stopSweep();
  if (q.sweeping) bad.push("U5 the sweep timer did not stop");
  if (prevRuntime === undefined) delete process.env.MINDSTONE_AGENT_RUNTIME_DIR; else process.env.MINDSTONE_AGENT_RUNTIME_DIR = prevRuntime;
  fs.rmSync(root, { recursive: true, force: true });
}

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("units ok");
JS

# --- Gateway.
export STUB_SR_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_SR_RECORD}"
node scripts/stub-session-review.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }, { id: "decider" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
node -e '
const fs = require("fs"); const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR; const p = root + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "SR_TOKEN" }, admin: { tokenEnv: "SR_ADMIN_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/chat", backgroundDecisionModel: "stub/decider", pi: { agentDir: root + "/pi-agent", gatewayBuiltinTools: [], noSkills: true, noContextFiles: true } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? {}), id: "default", defaultModel: "stub/chat" } };
c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
c.memory = { ...(c.memory ?? {}), vectorStore: "sqlite-vec", autoRecall: true };
delete c.memory.embeddingProvider;
c.channels = { ...(c.channels ?? {}), loopback: { enabled: true, allowedSenders: ["owner1"], ownerSenders: ["owner1"], pollMs: 100 } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
# A 300 ms sweep for the test (the default is 5 minutes); idle time is simulated by moving a marker's last
# turn time back.
MINDSTONE_SESSION_REVIEW_SWEEP_MS=300 ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "gateway checks (see above)"
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { runtimePathsFromEnv, sessionReviewFile, sessionReviewDir, readSessionReviewMarker, learnedMemoryFiles, sqliteMemoryDatabasePath, SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const paths = runtimePathsFromEnv();
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const bad = [];
const FAKE_KEY = "sk-proj-SRFAKEKEY000011112222333344";
const auth = { authorization: `Bearer ${process.env.SR_TOKEN}` };
const admin = { ...auth, "x-mindstone-admin-token": process.env.SR_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const records = () => fs.readFileSync(process.env.STUB_SR_RECORD, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const reviews = () => records().filter((r) => r.role === "review");
async function chat(conv, text, role = "admin") {
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}`, "x-mindstone-conversation-id": conv }, body: JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`chat ${conv}: ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
async function appRun(body, text) {
  const res = await fetch(`${process.env.BASE}/agents/default/runs`, { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify({ ...body, input: text }) });
  const raw = await res.text();
  if (res.status !== 200) throw new Error(`app run: ${res.status} ${raw.slice(0, 300)}`);
  return JSON.parse(raw);
}
const entriesOf = (match) => {
  const out = [];
  for (const name of fs.readdirSync(paths.transcriptDir)) {
    if (!name.endsWith(".jsonl")) continue;
    for (const line of fs.readFileSync(path.join(paths.transcriptDir, name), "utf8").split("\n").filter(Boolean)) {
      const e = JSON.parse(line);
      if (match(e)) out.push(e);
    }
  }
  return out;
};
const ofConv = (conv) => (e) => typeof e.sessionKey === "string" && e.sessionKey.endsWith(`:${conv}`);
const userEntries = (conv) => entriesOf(ofConv(conv)).filter((e) => e.role === "user");
const replyEntries = (conv) => entriesOf(ofConv(conv)).filter((e) => e.role === "assistant");
const sessionOf = (conv) => userEntries(conv)[0]?.sessionKey;
const reviewEvents = (conv) => entriesOf(ofConv(conv)).filter((e) => e.metadata?.event === "session_review");
// Idle time, simulated: the marker's last eligible turn moves back 31 minutes.
const backdate = (conv) => {
  const file = sessionReviewFile(sessionOf(conv), paths);
  const m = JSON.parse(fs.readFileSync(file, "utf8"));
  m.lastEligibleAt = new Date(Date.now() - 31 * 60_000).toISOString();
  fs.writeFileSync(file, JSON.stringify(m, null, 2));
};
async function waitReview(conv, count = 1, ms = 15_000) {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    const found = reviewEvents(conv);
    if (found.length >= count) return found;
    await sleep(100);
  }
  return reviewEvents(conv);
}
const gatewayLog = () => fs.readFileSync(`${root}/gateway.log`, "utf8");
const getJson = (url, headers = admin) => fetch(`${process.env.BASE}${url}`, { headers }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
const post = (url, body = {}, headers = admin) => fetch(`${process.env.BASE}${url}`, { method: "POST", headers, body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));

// G1. One review after idle; a lesson, a skill idea card, helped and didn't-help.
const A = "sr-a";
for (const text of ["hello, let's plan the week", "SR-CORRECT no, I said metric units, not imperial", "SR-SKILL every Friday draft my weekly status report: gather items, draft, ask me before sending", "SR-THANKS great, thanks", "SR-REPLYLESSON fine"]) await chat(A, text);
const markerA = readSessionReviewMarker(sessionOf(A), paths);
if (markerA?.turns?.length !== 5 || (fs.statSync(sessionReviewFile(sessionOf(A), paths)).mode & 0o777) !== 0o600) bad.push("G1 the marker should hold the 5 trusted turns, 0600: " + JSON.stringify(markerA));
// G2 (not idle): 5 messages, but not idle yet.
await sleep(1500);
if (reviews().length || reviewEvents(A).length) bad.push("G2 a review ran before the conversation was idle");
backdate(A);
const evA = (await waitReview(A))[0]?.metadata;
const uA = userEntries(A);
const rA = replyEntries(A);
if (!evA || evA.outcome !== "reviewed") bad.push("G1 one review after idle: " + JSON.stringify(evA));
else {
  if (evA.lessons?.length !== 1 || evA.lessons[0].source_message_ids.join() !== uA[1]?.id || evA.lessonCounts?.refused !== 1) bad.push("G1 one lesson from the owner's correction; the reply-only lesson refused: " + JSON.stringify({ lessons: evA.lessons, counts: evA.lessonCounts }));
  if (evA.helped?.[0]?.note_code !== "owner_thanked" || evA.helped[0].message_id !== rA[2]?.id || evA.didnt_help?.[0]?.note_code !== "owner_corrected" || evA.didnt_help[0].message_id !== rA[0]?.id) bad.push("G1 helped and didn't-help as ids and codes: " + JSON.stringify({ helped: evA.helped, didnt: evA.didnt_help }));
  if (evA.skillIdeas?.length !== 1 || !evA.skillIdeas[0].approvalId) bad.push("G1 the skill idea's card id in the event: " + JSON.stringify(evA.skillIdeas));
  if (evA.model !== "stub/decider" || evA.purpose !== "session_review" || evA.structured !== true || typeof evA.durationMs !== "number" || !evA.usage || evA.models?.writer !== "stub/chat" || evA.writers?.length !== 2) bad.push("G1 the event's models, purpose, timing and usage: " + JSON.stringify(evA));
}
const flatA = JSON.stringify(reviewEvents(A));
if (/metric|imperial|LESSON|weekly|Friday|reply-planted|sk-proj|Weekly status/.test(flatA)) bad.push("G1 the event holds prose: " + flatA.slice(0, 600));
const decA = reviews()[0];
if (decA?.responseFormat?.type !== "json_schema" || decA.responseFormat.json_schema?.name !== "session_review") bad.push("G1 the decision call was not structured: " + JSON.stringify(decA?.responseFormat));
if (!decA?.user?.includes("reply-planted") || !decA.user.includes(`[assistant reply id=${rA[0]?.id}`)) bad.push("G1 the decision should see the replies with their ids");
const writersA = records().filter((r) => r.role === "lesson_writer" || r.role === "skill_writer");
if (writersA.length !== 2 || writersA.some((r) => /reply-planted|CHAT-OK/.test(r.user))) bad.push("G1 a writer saw a reply, or the writers didn't run: " + JSON.stringify(writersA.map((r) => r.user)));
if (!writersA.find((r) => r.role === "lesson_writer")?.user.includes("SR-CORRECT")) bad.push("G1 the lesson writer should get the cited owner message");
// What I learned, the file, the index, undo.
const lessonId = evA?.lessons?.[0]?.id;
const learned = await getJson("/admin/memory/learned");
const item = learned.body.items?.find((i) => i.id === lessonId);
if (!item || item.kind !== "lesson" || item.lesson !== true || !/I should LESSON SR-CORRECT/.test(item.excerpt) || item.excerpt.includes(FAKE_KEY) || item.excerpt.includes("example.invalid")) bad.push("G1 the lesson in What I learned: " + JSON.stringify(learned.body));
const lessonFile = lessonId ? fs.readFileSync(learnedMemoryFiles(readConfig(), lessonId, paths).file, "utf8") : "";
if (!/^source: session_review$/m.test(lessonFile) || !lessonFile.includes(`source_message_ids: ${uA[1]?.id}`) || lessonFile.includes(FAKE_KEY)) bad.push("G1 the lesson file's provenance: " + lessonFile);
const hits = await new SqliteMemoryRecallProvider({ databasePath: sqliteMemoryDatabasePath(paths) }).search({ text: "LESSON CORRECT follow correction", limit: 5 });
if (!hits.some((h) => String(h.id).startsWith("learned:") && /LESSON SR-CORRECT/.test(h.text))) bad.push("G1 the lesson should be indexed at once: " + JSON.stringify(hits.map((h) => h.id)));
const undo = await post(`/admin/memory/learned/${lessonId}/undo`);
const after = await getJson("/admin/memory/learned");
if (undo.status !== 200 || after.body.items?.some((i) => i.id === lessonId)) bad.push("G1 undo: " + JSON.stringify(undo));
// The skill idea on Approvals: a skill_install card from the session review, not installed.
const approvals = await getJson("/admin/approvals");
const card = (approvals.body.actions ?? approvals.body.pending ?? []).find((a) => a.id === evA?.skillIdeas?.[0]?.approvalId);
if (!card || card.kind !== "skill_install" || card.connectorId !== "session-review" || !/session review/.test(card.summary ?? "")) bad.push("G1 the card on Approvals: " + JSON.stringify(approvals.body).slice(0, 600));
const one = card ? await getJson(`/admin/approvals/${card.id}`) : { body: {} };
const skill = one.body.action?.skill ?? one.body.skill;
if (!skill || !/^sr-skill-/.test(skill.id ?? "") || JSON.stringify(skill).includes(FAKE_KEY)) bad.push("G1 the card's skill (validated, masked): " + JSON.stringify(one.body).slice(0, 600));
if (skill && fs.existsSync(path.join(paths.dataDir, "skills", skill.id))) bad.push("G1 the skill idea was installed");
if (card) {
  const approve = await post(`/admin/approvals/${card.id}/approve`, {});
  if (approve.status !== 403) bad.push("G1 approving a session-review skill should still need the advanced permission: " + JSON.stringify(approve));
}
if (readSessionReviewMarker(sessionOf(A), paths)?.turns?.length !== 0) bad.push("G1 the reviewed turns should leave the marker");
await sleep(1200);
if (reviewEvents(A).length !== 1) bad.push("G1 the conversation was reviewed again");

// G2. Fewer than 4 messages, idle: no review.
const B = "sr-b";
for (const text of ["SR-CORRECT one", "two", "three"]) await chat(B, text);
backdate(B);
await sleep(1500);
if (reviewEvents(B).length) bad.push("G2 a conversation with 3 messages was reviewed");

// G3. A Console user's conversation, connector turns, tenant and scoped runs: never recorded.
const C = "sr-c";
for (const text of ["SR-CORRECT console user one", "two", "three", "four"]) await chat(C, text, "user");
if (fs.existsSync(sessionReviewFile(sessionOf(C) ?? "none", paths))) bad.push("G3 a Console user's conversation has a marker");
const inbox = path.join(paths.dataDir, "connectors", "loopback", "inbox.jsonl");
fs.mkdirSync(path.dirname(inbox), { recursive: true });
for (const id of ["k1", "k2", "k3", "k4"]) { fs.appendFileSync(inbox, JSON.stringify({ messageId: id, text: `SR-CORRECT loopback ${id}`, senderId: "owner1", chatId: "dm", chatType: "direct" }) + "\n"); await sleep(900); }
{
  const until = Date.now() + 20_000;
  while (Date.now() < until && entriesOf((e) => e.role === "assistant" && /loopback/.test(e.sessionKey ?? "")).length < 4) await sleep(200);
}
for (const [body, text] of [[{ appId: "a1", tenantId: "t1" }, "tenant"], [{}, "scoped"]]) for (let i = 0; i < 4; i += 1) await appRun(body, `SR-CORRECT ${text} run ${i}`);
const loopKeys = [...new Set(entriesOf((e) => e.role === "user" && /loopback k/.test(e.text ?? "")).map((e) => e.sessionKey))];
if (!loopKeys.length) bad.push("G3 control: no connector session");
const markers = fs.readdirSync(sessionReviewDir(paths)).filter((n) => n.endsWith(".json")).map((n) => JSON.parse(fs.readFileSync(path.join(sessionReviewDir(paths), n), "utf8")).sessionKey);
const strays = markers.filter((key) => !/^agent:console:console:smoke-admin:sr-/.test(key));
if (strays.length) bad.push("G3 a marker for a non-owner, connector, tenant or scoped conversation: " + JSON.stringify(strays));

// G4. Dedupe and repairs.
const D = "sr-d";
for (const text of ["SR-DUP keep it short", "SR-DUP really keep it short", "SR-BADID whatever", "SR-SKILLBAD a draft that won't validate"]) await chat(D, text);
backdate(D);
const evD = (await waitReview(D))[0]?.metadata;
if (evD?.lessonCounts?.written !== 1 || evD.lessonCounts.deduped !== 1 || !(evD.repairs ?? []).length || JSON.stringify(evD).match(/invented|DUPTEXT/) || evD.helped?.[0]?.memory_id !== null) bad.push("G4 dedupe and repairs: " + JSON.stringify(evD));
// A drafted skill that fails the Approvals validator (parseSkillProposal) makes no card.
if (evD?.skillCounts?.invalid !== 1 || evD.skillIdeas?.length !== 0 || (await getJson("/admin/approvals")).body.actions?.filter((a) => a.connectorId === "session-review").length !== 1) bad.push("G4 an invalid skill draft must make no card: " + JSON.stringify(evD?.skillCounts));
if (!gatewayLog().split("\n").some((l) => /session review's decision was repaired/.test(l) && !/invented/.test(l))) bad.push("G4 the repair log line");

// G6. Settings through the admin API (before G5, which edits the file).
const patch = (body) => fetch(`${process.env.BASE}/admin/config/memory`, { method: "PATCH", headers: admin, body: JSON.stringify(body) }).then(async (r) => ({ status: r.status, body: await r.json().catch(() => ({})) }));
let p6 = await patch({ sessionReview: { enabled: false } });
if (p6.status !== 200 || readConfig().memory.sessionReview?.enabled !== false) bad.push("G6 turning the review off: " + JSON.stringify(p6));
p6 = await patch({ sessionReview: { enabled: true } });
if (p6.status !== 403 || readConfig().memory.sessionReview?.enabled !== false) bad.push("G6 turning the review back on without the permission: " + JSON.stringify(p6));
// G7. doctor: off, then on.
const doctor = () => { try { return execFileSync("./scripts/mindstone", ["doctor"], { encoding: "utf8", env: process.env }); } catch (error) { return String(error.stdout ?? ""); } };
if (!/Session-end review is off/.test(doctor())) bad.push("G7 doctor should say the review is off");
setConfig((c) => { delete c.memory.sessionReview; });
if (!/Session-end review is on/.test(doctor())) bad.push("G7 doctor should say the review is on");

// G5. Learning off, or the review off: no call. On again: the review runs.
const E = "sr-e";
for (const text of ["SR-CORRECT use the 24-hour clock", "b", "c", "d"]) await chat(E, text);
const reviewsBefore5 = reviews().length;
setConfig((c) => { c.memory.learning = { enabled: false }; });
backdate(E);
await sleep(1500);
setConfig((c) => { delete c.memory.learning; c.memory.sessionReview = { enabled: false }; });
await sleep(1500);
if (reviews().length !== reviewsBefore5 || reviewEvents(E).length) bad.push("G5 a review ran with learning or the review off: " + (reviews().length - reviewsBefore5));
setConfig((c) => { delete c.memory.sessionReview; });
const evE = (await waitReview(E))[0]?.metadata;
if (evE?.outcome !== "reviewed" || evE.lessons?.length !== 1) bad.push("G5 control: on again, the review should run: " + JSON.stringify(evE));

// G8. A failing decision model (last: it pauses reviews for 30 s).
const F = "sr-f";
for (const text of ["SR-ERROR one", "two", "three", "four"]) await chat(F, text);
backdate(F);
const evF = (await waitReview(F))[0]?.metadata;
if (evF?.outcome !== "failed" || !(evF.pausedForMs > 0) || evF.attempts !== 1 || readSessionReviewMarker(sessionOf(F), paths)?.turns?.length !== 4) bad.push("G8 a failing decision model: " + JSON.stringify(evF));
if (JSON.stringify(evF ?? {}).match(/one|two|SR-ERROR/)) bad.push("G8 the failed event holds prose: " + JSON.stringify(evF));
const reviewsInPause = reviews().length;
await sleep(1500);
if (reviews().length !== reviewsInPause || reviewEvents(F).length !== 1) bad.push("G8 a review ran during the pause");
if (!/session review's decision model stub\/decider failed/.test(gatewayLog())) bad.push("G8 the failure was not logged");

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS

# G9. The sweep timer stops when the gateway closes: an in-process gateway on its own runtime.
INPROC_RUNTIME="${TEMP_RUNTIME}/inproc"
mkdir -p "${INPROC_RUNTIME}"
MINDSTONE_AGENT_RUNTIME_DIR="${INPROC_RUNTIME}" ./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init-inproc.log"
MINDSTONE_AGENT_RUNTIME_DIR="${INPROC_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${INPROC_PORT}" PI_CODING_AGENT_DIR="${INPROC_RUNTIME}/pi-agent" node --input-type=module <<'JS' >"${TEMP_RUNTIME}/inproc.log" 2>&1 || { cat "${TEMP_RUNTIME}/inproc.log" >&2; fail "G9 the in-process gateway (see above)"; }
import { startGateway, sessionReviewSweepRunning } from "./packages/mindstone-gateway/dist/index.js";
// A watchdog that never keeps the process alive itself.
setTimeout(() => { console.error("FAIL G9 the in-process gateway did not finish in 60 s"); process.exit(2); }, 60_000).unref();
const bad = [];
if (sessionReviewSweepRunning()) bad.push("G9 the sweep ran before the gateway started");
const gateway = await startGateway();
if (!sessionReviewSweepRunning()) bad.push("G9 the sweep did not start with the gateway");
await gateway.close();
if (sessionReviewSweepRunning()) bad.push("G9 the sweep timer is still running after the gateway closed");
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("inproc ok");
process.exit(0);
JS
[[ -z "${units_failed}" ]] || fail "unit checks (see above)"

echo "PASS: the session-end review: a conversation idle 30 minutes with 4+ trusted owner messages is reviewed once (structured output only, the replies seen by the decision and never by a writer); a lesson from the owner's correction is written with source session_review, indexed at once, listed in What I learned and undoable; a reply-only lesson is refused; a skill idea is a skill_install card on Approvals from the session review, validated as an agent's proposal, never installed, its approval still gated; helped and didn't-help are ids and codes; dedupe; no review when not idle, under 4 messages, or for a Console user, a connector, a tenant or a scoped run; learning or the review off means no call (the live config is read); off is free, back on needs the permission; doctor reports it; a failure backs off with the turns kept and is given up after 3; no prose in the event; the sweep timer stops on close"

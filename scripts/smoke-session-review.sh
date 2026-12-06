#!/usr/bin/env bash
# The session-end review (#317 phase 2, PR 3): a conversation idle 30 minutes after its last trusted owner
# turn, with 4+ trusted owner messages since its last review, is reviewed once by the background decision
# model (structured output only): lessons become learned memories (What I learned, undo), what helped and
# what didn't is recorded as ids and codes, and skill ideas go to the Approvals page, never installed.
#   Units (no gateway):
#   U1. parseSessionReviewDecision: valid; refused answers (prose, an array, broken JSON, a list that isn't
#       one); a lesson or skill idea citing only a reply is refused and counted; reply ids are dropped from a
#       lesson's sources; helped and didn't-help must name a reply; an unknown memory id is null; caps; repairs
#       name no id. Both writer prompts carry the pasted-text rule; the card summary's ids and excerpt.
#   U2. buildSessionReviewSlice: the oldest 40 messages, the rest left for later; long text cut to fit 24,000
#       characters (owner messages first), never a turn dropped; missing messages counted.
#   U3. The marker (injected clock): due only with 4+ turns and 30 idle minutes; retract; finish keeps a turn
#       recorded meanwhile and deletes an empty marker; retries count per review; 0600; corrupt set aside; a
#       copied file ignored. U3b. The sweep's cap: a due marker past it is found next sweep; too-new files skipped.
#   U4. Settings: on only with a decision model, off with learning off or the review off; the admin category.
#   U5. The queue (injected clock, a fake model): a lesson citing an owner correction is written (source
#       session_review), listed and undoable; a reply-only lesson refused; the writers never see a reply; a
#       skill idea lands on Approvals as a card with its source ids and excerpt, not installed; 8 turns with
#       4,500-character replies reviewed whole; a lesson already learned (PR 1) from its source dropped; dedupe;
#       an id clash; a restart mid-review resumes without making its lesson or card again; the cap; the live
#       recheck (queued, then off: no call and forgotten; off mid-review or while a writer runs: nothing written;
#       no decision model mid-review: writers skipped); an explicit off forgets every marker (in progress too),
#       an unreadable config, no decision model or memory files off keep them; an undo sticks; carried-over turns
#       are reviewed next; a throw after begin counts toward the cap; a lost done entry makes no second card;
#       a failure backs off (no sweep in the pause, turns kept, given up after 3); no prose in the
#       event; the sweep timer starts and stops.
#   Gateway (token auth, pi-session, a stub with chat and decider models, a 300 ms sweep for the test):
#   G1. 4+ trusted owner messages, idle (the marker's last turn time moved back 31 minutes): one review; a
#       lesson from the owner's correction in What I learned, undoable; the skill idea a card on Approvals,
#       not installed, approving it still needs the advanced permission; helped and didn't-help as ids and
#       codes; the event holds no prose; the decision saw the replies, the writers never did.
#   G2. Not idle yet, or fewer than 4 messages: no review.
#   G3. A Console user's conversation, connector turns, a tenant run and an owner's scoped run: never recorded.
#   G4. Dedupe and repairs: the same lesson text twice is written once; an invented id is repaired; a
#       drafted skill that fails the Approvals validator makes no card.
#   G5. Turning learning off forgets every pending review; an unreadable config or a missing decision model
#       keeps them; turns recorded after it is back on are reviewed.
#   G6. Settings through the admin API: off is free, back on needs the permission. G7. doctor.
#   G8. A failing decision model: a failed event with the pause, the turns kept, no sweep in the pause.
#   G9. The sweep timer stops when the gateway closes (an in-process gateway).
#   G10. An edit and a regenerate take their turns out of the marker, with the review off too.
#   G11. A skill idea whose id is an installed skill's makes no card.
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
  finishSessionReview, failSessionReviewAttempt, beginSessionReview, sessionReviewDue, dueSessionReviews, sessionReviewFile, sessionReviewSettings,
  sessionReviewDecisionPrompt, sessionReviewSkillSummary, SESSION_REVIEW_SCHEMA, SESSION_REVIEW_IDLE_MS, SESSION_REVIEW_MAX_MESSAGES, SESSION_REVIEW_MAX_CHARS,
  SESSION_REVIEW_MAX_ATTEMPTS, SESSION_REVIEW_LESSON_WRITER_SYSTEM_PROMPT, sessionReviewSkillWriterSystemPrompt, MAX_PENDING_COMPONENTS, ApprovalStore,
  listLearnedMemories, undoLearnedMemory, learnedMemoryFiles, learnedMemoriesOfConversation, writeLearnedMemory, runtimePathsFromEnv,
  clearSessionReviewMarkers, sessionReviewExplicitlyOff, SESSION_REVIEW_STALE_MS, SESSION_REVIEW_RESUME_MS, sessionReviewCardExcerpt,
} from "./packages/mindstone-core/dist/index.js";
import { SessionReviewQueue, SESSION_REVIEW_ORIGIN } from "./packages/mindstone-gateway/dist/session-review.js";
import { isAdvancedChange } from "./packages/mindstone-gateway/dist/admin-api.js";
const bad = [];
const tmp = (label) => fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), `mssr-${label}-`));
const pathsAt = (root) => runtimePathsFromEnv({ ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: root });
const KEY = "sk-proj-UNITSRKEY00001111222233334444";
const MIN = 60_000;
// The fake clock runs a day ahead of the real one: the sweep skips marker files modified within the idle
// time by their real modification time, and these files were all just written.
const T0 = Date.now() + 24 * 3600_000;

// U1.
const allowed = { ownerMessageIds: ["u1", "u2", "u3"], replyIds: ["a1", "a2", "a3"], memoryIds: ["m1"] };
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
// Helped and didn't-help judge a reply: an owner message id, an unknown id or a bad code drops the entry; an unknown memory id is null.
const signals = parseSessionReviewDecision(JSON.stringify({ ...valid, helped: [{ message_id: "a1", memory_id: "m-invented", note_code: "answered" }, { message_id: "zz", memory_id: null, note_code: "answered" }, { message_id: "a1", memory_id: null, note_code: "magic" }, { message_id: "u1", memory_id: null, note_code: "answered" }], didnt_help: [{ message_id: "u2", memory_id: "m1", note_code: "owner_corrected" }] }), allowed);
if (!signals.ok || signals.decision.helped.length !== 1 || signals.decision.helped[0].memory_id !== null || signals.decision.didnt_help.length !== 0 || !signals.repairs.some((r) => /code outside/.test(r)) || !signals.repairs.some((r) => /naming no reply/.test(r))) bad.push("U1 helped and didn't-help must name a reply: " + JSON.stringify(signals));
const many = parseSessionReviewDecision(JSON.stringify({ lessons: Array.from({ length: 7 }, () => ({ source_message_ids: ["u1"], importance: 0.4 })), skill_ideas: Array.from({ length: 5 }, () => ({ source_message_ids: ["u1"], kind: "other" })) }), allowed);
if (!many.ok || many.decision.lessons.length !== 4 || many.decision.skill_ideas.length !== 2 || many.decision.helped.length !== 0) bad.push("U1 caps (4 lessons, 2 skill ideas) and missing lists: " + JSON.stringify(many.ok && { l: many.decision.lessons.length, s: many.decision.skill_ideas.length }));
const schemaFields = JSON.stringify(SESSION_REVIEW_SCHEMA);
if (/"text"|"note"\b|"reason"|"summary"|"description"/.test(schemaFields)) bad.push("U1 the schema has a prose field: " + schemaFields);
// Both writers are told that quoted, pasted or forwarded text is not the owner's.
for (const [label, prompt] of [["lesson writer", SESSION_REVIEW_LESSON_WRITER_SYSTEM_PROMPT], ["skill writer", sessionReviewSkillWriterSystemPrompt("procedure")]]) {
  if (!/quotes, pastes or forwards from someone else/.test(prompt) || !/is not the owner's; write nothing from it/.test(prompt)) bad.push(`U1 the ${label} prompt lacks the pasted-text rule`);
}
// The card's summary: where it came from (the owner message ids) and a short masked one-line excerpt.
const summary = sessionReviewSkillSummary({ id: "weekly", label: "Weekly" }, { ownerMessageIds: ["u7", "u8"], excerpt: `draft the report\nevery Friday, key ${KEY} ${"x".repeat(400)}` });
if (!summary.includes("owner message u7, u8") || summary.includes(KEY) || summary.includes("\n") || !summary.includes("Excerpt of the owner's message (may quote others): \"draft the report every Friday") || summary.length > 400) bad.push("U1 the card summary: " + summary);
// The excerpt is cut by code point: an emoji at the cut is never split into half a surrogate pair.
const emoji = sessionReviewCardExcerpt("a".repeat(196) + "\u{1F600}\u{1F600}\u{1F600}\u{1F600}\u{1F600}");
if (/[\uD800-\uDBFF](?![\uDC00-\uDFFF])/.test(emoji) || !emoji.endsWith("\u{1F600}...")) bad.push("U1 the excerpt split a surrogate pair: " + JSON.stringify(emoji.slice(-8)));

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
  if (s.messages.length !== SESSION_REVIEW_MAX_MESSAGES || s.messages[0].id !== "u0" || s.messages.at(-1).id !== "a19" || s.leftForLater !== 11 || s.later.at(-1)?.userId !== "gone" || s.missing.length !== 0) bad.push("U2 the oldest 40 messages, the rest (a missing one after them too) left for later: " + JSON.stringify({ n: s.messages.length, first: s.messages[0]?.id, last: s.messages.at(-1)?.id, later: s.leftForLater, missing: s.missing.length }));
  // 8 turns with 4,500-character replies: every turn is read, cut to fit, the owner's words whole.
  const longEntries = [];
  const longTurns = [];
  for (let i = 0; i < 8; i += 1) {
    longEntries.push({ id: `lu${i}`, role: "user", text: `SR owner message number ${i}, please keep this whole` }, { id: `la${i}`, role: "assistant", text: "r".repeat(4500) });
    longTurns.push({ userId: `lu${i}`, replyId: `la${i}`, at: "x" });
  }
  const sl = buildSessionReviewSlice(longTurns, longEntries);
  const chars = sl.messages.reduce((n, m) => n + m.text.length, 0);
  if (sl.turnsRead.length !== 8 || sl.leftForLater !== 0 || chars > SESSION_REVIEW_MAX_CHARS || sl.overBound < 8 || sl.messages.filter((m) => m.role === "owner").some((m) => !m.text.endsWith("keep this whole"))) bad.push("U2 long replies are cut to fit, no turn dropped, owner messages whole: " + JSON.stringify({ read: sl.turnsRead.length, chars, over: sl.overBound }));
  const big = Array.from({ length: 10 }, (_, i) => ({ id: `b${i}`, role: "user", text: "x".repeat(5000) }));
  const sb = buildSessionReviewSlice(big.map((e) => ({ userId: e.id, replyId: "none", at: "x" })), big);
  const bigChars = sb.messages.reduce((n, m) => n + m.text.length, 0);
  if (bigChars > SESSION_REVIEW_MAX_CHARS || sb.turnsRead.length !== 10) bad.push("U2 the character bound with long owner messages: " + JSON.stringify({ bigChars, n: sb.turnsRead.length }));
  const masked = buildSessionReviewSlice([{ userId: "k", replyId: "ka", at: "x" }], [{ id: "k", role: "user", text: `my key ${KEY}` }, { id: "ka", role: "assistant", text: `noted ${KEY}` }]);
  if (JSON.stringify(masked).includes(KEY)) bad.push("U2 a key reached the slice unmasked");
  // Contiguous: once full, every later turn waits, even one with no reply that would still fit.
  const mixedTurns = [...turns.slice(0, 19), { userId: "big", replyId: "big-a", at: "x" }, { userId: "small", replyId: "none", at: "x" }];
  const sc = buildSessionReviewSlice(mixedTurns, [...entries, { id: "big", role: "user", text: "b" }, { id: "big-a", role: "assistant", text: "c" }, { id: "small", role: "user", text: "s" }]);
  if (sc.turnsRead.length !== 20 || sc.later.map((t) => t.userId).join() !== "small") bad.push("U2 a full slice reads contiguously, the rest later: " + JSON.stringify({ read: sc.turnsRead.length, later: sc.later.map((t) => t.userId) }));
  const sc2 = buildSessionReviewSlice([...turns.slice(0, 19), { userId: "x1", replyId: "x1a", at: "x" }, { userId: "x2", replyId: "none", at: "x" }, { userId: "x3", replyId: "none", at: "x" }], [...entries, { id: "x1", role: "user", text: "1" }, { id: "x1a", role: "assistant", text: "1a" }, { id: "x2", role: "user", text: "2" }, { id: "x3", role: "user", text: "3" }]);
  if (sc2.later.map((t) => t.userId).join() !== "x2,x3") bad.push("U2 nothing after the first turn that doesn't fit is read: " + JSON.stringify(sc2.later.map((t) => t.userId)));
  const prompt = sessionReviewDecisionPrompt({ messages: s.messages.slice(0, 2), learnedIds: ["L1"] });
  if (!prompt.includes("[owner message id=u0]") || !prompt.includes("[assistant reply id=a0]") || !prompt.includes("- L1")) bad.push("U2 the decision prompt: " + prompt);
}

// U3.
{
  const root = tmp("u3");
  const paths = pathsAt(root);
  const t0 = new Date(T0);
  const key = "agent:console:console:admin:u3";
  for (let i = 0; i < 3; i += 1) recordSessionReviewTurn(key, { userId: `u${i}`, replyId: `a${i}`, agentId: "default", runId: `r${i}`, now: new Date(t0.getTime() + i * MIN) }, paths);
  let m = readSessionReviewMarker(key, paths);
  if (sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS)) bad.push("U3 three turns must not be due");
  recordSessionReviewTurn(key, { userId: "u3", replyId: "a3", agentId: "default", runId: "r3", now: new Date(t0.getTime() + 3 * MIN) }, paths);
  m = readSessionReviewMarker(key, paths);
  if (sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS - 1000)) bad.push("U3 four turns not yet idle 30 minutes must not be due");
  if (!sessionReviewDue(m, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS)) bad.push("U3 four turns idle 30 minutes must be due");
  if (dueSessionReviews(paths, t0.getTime() + 3 * MIN + SESSION_REVIEW_IDLE_MS).keys.join() !== key) bad.push("U3 the sweep should find the conversation due");
  if (dueSessionReviews(paths, Date.now() + 3 * MIN + SESSION_REVIEW_IDLE_MS + 40 * 24 * 3600_000).keys.length !== 1 || dueSessionReviews(paths, Date.now()).keys.length !== 0) bad.push("U3 a marker modified just now is skipped by its modification time");
  if ((fs.statSync(sessionReviewFile(key, paths)).mode & 0o777) !== 0o600) bad.push("U3 the marker is not 0600");
  retractSessionReviewTurns(key, ["u1"], paths);
  m = readSessionReviewMarker(key, paths);
  if (m.turns.some((t) => t.userId === "u1") || !m.retracted?.includes("u1")) bad.push("U3 a taken-back turn should leave and be remembered: " + JSON.stringify(m));
  const read = m.turns.map((t) => t.userId);
  recordSessionReviewTurn(key, { userId: "u9", replyId: "a9", agentId: "default", runId: "r9", now: new Date(t0.getTime() + 50 * MIN) }, paths);
  finishSessionReview(key, read, paths, new Date(t0.getTime() + 51 * MIN));
  m = readSessionReviewMarker(key, paths);
  if (m.turns.map((t) => t.userId).join() !== "u9" || !m.lastReviewAt) bad.push("U3 finish keeps only the turn recorded meanwhile: " + JSON.stringify(m));
  finishSessionReview(key, ["u9"], paths);
  if (fs.existsSync(sessionReviewFile(key, paths))) bad.push("U3 a marker left with no turns should be deleted");
  // Retries count per review: a turn recorded after the review began is not dropped when it gives up.
  for (let i = 0; i < 4; i += 1) recordSessionReviewTurn(key, { userId: `f${i}`, replyId: `fa${i}`, agentId: "default", runId: "rf", now: t0 }, paths);
  const progress = beginSessionReview(key, ["f0", "f1", "f2", "f3"], paths, t0);
  recordSessionReviewTurn(key, { userId: "late", replyId: "late-a", agentId: "default", runId: "rl", now: t0 }, paths);
  for (let i = 1; i <= SESSION_REVIEW_MAX_ATTEMPTS; i += 1) {
    const a = failSessionReviewAttempt(key, progress.reviewId, paths, t0);
    if (a.attempts !== i || a.gaveUp !== (i === SESSION_REVIEW_MAX_ATTEMPTS)) bad.push(`U3 attempt ${i}: ${JSON.stringify(a)}`);
    if (i < SESSION_REVIEW_MAX_ATTEMPTS && !sessionReviewDue(readSessionReviewMarker(key, paths), t0.getTime())) bad.push(`U3 after a failed attempt the review is due again at once (the queue's pause still applies)`);
  }
  m = readSessionReviewMarker(key, paths);
  if (m?.turns.map((t) => t.userId).join() !== "late" || m.inProgress) bad.push("U3 giving up drops only the review's own turns: " + JSON.stringify(m));
  finishSessionReview(key, ["late"], paths);
  // A retract that leaves no turns and nothing in progress deletes the marker.
  recordSessionReviewTurn(key, { userId: "solo", replyId: "solo-a", agentId: "default", runId: "rs", now: t0 }, paths);
  retractSessionReviewTurns(key, ["solo"], paths);
  if (fs.existsSync(sessionReviewFile(key, paths))) bad.push("U3 a retract that empties the marker should delete it");
  // Left over by a full slice (carryOver): due once idle without the minimum.
  for (let i = 0; i < 2; i += 1) recordSessionReviewTurn(key, { userId: `co${i}`, replyId: `coa${i}`, agentId: "default", runId: "rco", now: t0 }, paths);
  if (sessionReviewDue(readSessionReviewMarker(key, paths), t0.getTime() + SESSION_REVIEW_IDLE_MS)) bad.push("U3 control: 2 turns are not due");
  finishSessionReview(key, [], paths, t0, ["co0", "co1"]);
  if (!readSessionReviewMarker(key, paths).turns.every((t) => t.carryOver) || !sessionReviewDue(readSessionReviewMarker(key, paths), t0.getTime() + SESSION_REVIEW_IDLE_MS)) bad.push("U3 carried-over turns are due once idle without the minimum");
  if (sessionReviewDue(readSessionReviewMarker(key, paths), t0.getTime() + SESSION_REVIEW_IDLE_MS - 1000)) bad.push("U3 carried-over turns still wait for idle");
  finishSessionReview(key, ["co0", "co1"], paths);
  // In progress with an unreadable or future start time: due (resumed rather than stuck).
  for (const startedAt of ["not a date", new Date(t0.getTime() + 3600_000).toISOString()]) {
    if (!sessionReviewDue({ turns: [], lastEligibleAt: t0.toISOString(), inProgress: { reviewId: "r", turnIds: [], startedAt, attempts: 0, done: [] } }, t0.getTime())) bad.push(`U3 an in-progress start time ${startedAt} should count as due`);
  }
  if (sessionReviewDue({ turns: [], lastEligibleAt: t0.toISOString(), inProgress: { reviewId: "r", turnIds: [], startedAt: new Date(t0.getTime() - SESSION_REVIEW_RESUME_MS + 1000).toISOString(), attempts: 0, done: [] } }, t0.getTime())) bad.push("U3 control: a review started just now is not due");
  // A marker under the minimum with no new turn for 7 days is deleted by the sweep; a fresher one is kept.
  const quiet = "agent:console:console:admin:quiet";
  const recent = "agent:console:console:admin:recent";
  recordSessionReviewTurn(quiet, { userId: "q1", replyId: "qa1", agentId: "default", runId: "rq", now: new Date(t0.getTime() - SESSION_REVIEW_STALE_MS - MIN) }, paths);
  recordSessionReviewTurn(recent, { userId: "r1", replyId: "ra1", agentId: "default", runId: "rr", now: new Date(t0.getTime() - SESSION_REVIEW_STALE_MS + 3600_000) }, paths);
  dueSessionReviews(paths, t0.getTime());
  if (fs.existsSync(sessionReviewFile(quiet, paths)) || !fs.existsSync(sessionReviewFile(recent, paths))) bad.push("U3 a short marker quiet for 7 days is deleted, a fresher one kept: " + JSON.stringify({ quiet: fs.existsSync(sessionReviewFile(quiet, paths)), recent: fs.existsSync(sessionReviewFile(recent, paths)) }));
  // A modification time in the future is read anyway.
  for (let i = 0; i < 4; i += 1) recordSessionReviewTurn("agent:console:console:admin:future", { userId: `fu${i}`, replyId: `fua${i}`, agentId: "default", runId: "rfu", now: new Date(Date.now() - 2 * SESSION_REVIEW_IDLE_MS) }, paths);
  const future = new Date(Date.now() + 3600_000);
  fs.utimesSync(sessionReviewFile("agent:console:console:admin:future", paths), future, future);
  if (!dueSessionReviews(paths, Date.now()).keys.includes("agent:console:console:admin:future")) bad.push("U3 a marker with a future modification time should be read");
  fs.rmSync(sessionReviewFile("agent:console:console:admin:future", paths));
  fs.rmSync(sessionReviewFile(recent, paths));
  // An explicit off forgets every marker; only an explicit false counts.
  if (!sessionReviewExplicitlyOff({ memory: { sessionReview: { enabled: false } } }) || !sessionReviewExplicitlyOff({ memory: { learning: { enabled: false } } }) || sessionReviewExplicitlyOff({}) || sessionReviewExplicitlyOff(undefined) || sessionReviewExplicitlyOff({ memory: { files: { enabled: false } } })) bad.push("U3 sessionReviewExplicitlyOff");
  // A copied marker under another name is never reviewed; a corrupt one is set aside.
  for (let i = 0; i < 4; i += 1) recordSessionReviewTurn(key, { userId: `c${i}`, replyId: `ca${i}`, agentId: "default", runId: "rc", now: t0 }, paths);
  fs.copyFileSync(sessionReviewFile(key, paths), sessionReviewFile("another-conversation", paths));
  if (dueSessionReviews(paths, t0.getTime() + SESSION_REVIEW_IDLE_MS).keys.length !== 1) bad.push("U3 a copied marker was counted as due");
  fs.writeFileSync(sessionReviewFile("corrupt-one", paths), "{ broken");
  if (readSessionReviewMarker("corrupt-one", paths) !== undefined || fs.existsSync(sessionReviewFile("corrupt-one", paths))) bad.push("U3 a corrupt marker should be set aside");
  fs.rmSync(root, { recursive: true, force: true });
}

// U3b. The sweep's file cap: a due marker past the cap's position is still found (the cursor carries on),
// and markers written too recently to be due don't use up the cap.
{
  const root = tmp("u3b");
  const paths = pathsAt(root);
  const old = new Date(Date.now() - 2 * 3600_000);
  const nameOf = (key) => path.basename(sessionReviewFile(key, paths));
  // 40 fresh markers (just written, so they can't be due yet).
  const fresh = Array.from({ length: 40 }, (_, i) => `fresh-${i}`);
  for (const key of fresh) recordSessionReviewTurn(key, { userId: `${key}-u`, replyId: `${key}-a`, agentId: "default", runId: "r" }, paths);
  const lastFresh = fresh.map(nameOf).sort().at(-1);
  // 59 old markers that aren't due (one turn), and one old due marker whose file name sorts after every other.
  let dueKey;
  for (let i = 0; !dueKey; i += 1) if (nameOf(`agent:console:console:admin:due-${i}`) > lastFresh) dueKey = `agent:console:console:admin:due-${i}`;
  const olds = [];
  for (let i = 0; olds.length < 59; i += 1) { const key = `agent:console:console:admin:cap-${i}`; if (nameOf(key) < nameOf(dueKey)) olds.push(key); }
  for (const key of olds) recordSessionReviewTurn(key, { userId: `${key}-u`, replyId: `${key}-a`, agentId: "default", runId: "r", now: old }, paths);
  for (let i = 0; i < 4; i += 1) recordSessionReviewTurn(dueKey, { userId: `${dueKey}-u${i}`, replyId: `${dueKey}-a${i}`, agentId: "default", runId: "r", now: old }, paths);
  for (const key of [...olds, dueKey]) fs.utimesSync(sessionReviewFile(key, paths), old, old);
  // A cap of 60: the 60 old markers fit only if the fresh ones are skipped without counting.
  const all = dueSessionReviews(paths, Date.now(), SESSION_REVIEW_IDLE_MS, { maxFiles: 60 });
  if (all.keys.join() !== dueKey) bad.push("U3b markers too new to be due must not use up the cap: " + JSON.stringify(all));
  // A cap of 50: the first sweep stops before the due marker; the next carries on from its cursor and finds it.
  const first = dueSessionReviews(paths, Date.now(), SESSION_REVIEW_IDLE_MS, { maxFiles: 50 });
  const second = dueSessionReviews(paths, Date.now(), SESSION_REVIEW_IDLE_MS, { maxFiles: 50, cursor: first.next });
  if (first.keys.includes(dueKey) || !first.next || !second.keys.includes(dueKey)) bad.push("U3b a due marker past the cap is found by the next sweep: " + JSON.stringify({ first: first.keys.length, next: Boolean(first.next), second: second.keys }));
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
  let skillN = 0;
  return async (req) => {
    state.calls.push(req);
    if (state.fail) throw new Error(`stub down ${KEY}`);
    if (req.system.startsWith("You review one finished")) {
      state.onDecision?.();
      return { text: reviewAnswer(req.user), model: req.model, usage: { total_tokens: 9 }, structured: Boolean(req.jsonSchema) };
    }
    if (state.hangWriterAfter !== undefined && state.calls.filter((c) => !c.system.startsWith("You review")).length > state.hangWriterAfter) return new Promise(() => {});
    if (req.system.startsWith("You write one short lesson")) {
      if (/SR-DUP/.test(req.user)) return { text: "I should keep DUPTEXT short.", model: req.model, structured: false };
      return { text: `I should LESSON ${/SR-[A-Z]+/.exec(req.user)?.[0]} ${/id=([^\]]+)/.exec(req.user)?.[1]} use metric units; key ${KEY}`, model: req.model, structured: false };
    }
    if (req.system.startsWith("You draft one skill")) {
      skillN += 1;
      return { text: JSON.stringify({ id: state.skillId ?? `sr-unit-${Date.now().toString(36)}-${skillN}-${state.calls.length}`, label: "Weekly report", description: "Drafts the weekly report", whenToUse: ["Fridays"], outputs: ["A draft"], safetyNotes: ["Ask first"], instructions: "1. Gather.\n2. Draft." }), model: req.model, structured: false };
    }
    throw new Error("unexpected call: " + req.system.slice(0, 40));
  };
}
function conversation(root, key, texts, t0, replyText = (i) => `CHAT-OK reply-planted ${i}`) {
  const entries = [];
  texts.forEach((text, i) => {
    const u = { id: `${key}-u${i}`, role: "user", text, sessionKey: key };
    const a = { id: `${key}-a${i}`, role: "assistant", text: replyText(i), sessionKey: key };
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
  const t0 = T0;
  const clock = { t: t0 };
  const state = { calls: [], fail: false };
  const events = [];
  const indexed = [];
  const store = new ApprovalStore({ paths });
  const ON = { routing: { backgroundDecisionModel: "stub/d" } };
  const live = { config: ON };
  const transcripts = {};
  const installed = new Set();
  const makeQueue = (over = {}) => new SessionReviewQueue({
    call: fakeModel(state), appendEvent: (e) => events.push(e), readEntries: (k) => transcripts[k] ?? [], indexWritten: () => indexed.push(1),
    liveConfig: () => live.config, liveConfigState: () => ({ config: live.config, readable: live.readable !== false }),
    paths: () => paths, approvals: () => store, skillExists: (_c, id) => installed.has(id), now: () => clock.t, ...over,
  });
  let q = makeQueue();
  const reviewsOf = (key) => events.filter((e) => e.metadata.event === "session_review" && e.sessionKey === key).map((e) => e.metadata);
  const K = "agent:console:console:admin:u5";
  transcripts[K] = conversation(root, K, ["plan the week", "SR-CORRECT no, metric units, not imperial", "SR-SKILL every Friday draft my weekly report", "SR-REPLYLESSON ok"], t0);
  clock.t = t0 + 3 * MIN + SESSION_REVIEW_IDLE_MS - 1000;
  if (q.sweep() !== 0) bad.push("U5 a conversation not yet idle was queued");
  clock.t = t0 + 3 * MIN + SESSION_REVIEW_IDLE_MS;
  if (q.sweep() !== 1) bad.push("U5 the idle conversation was not queued");
  await q.idle();
  const m5 = reviewsOf(K)[0];
  if (reviewsOf(K).length !== 1 || m5.outcome !== "reviewed" || m5.lessons?.length !== 1 || m5.lessonCounts?.refused !== 1 || m5.lessons[0].source_message_ids.join() !== `${K}-u1`) bad.push("U5 one review, one lesson from the owner's correction, the reply-only lesson refused: " + JSON.stringify(m5));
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
  if (!cards[0]?.summary.includes(`owner message ${K}-u2`) || !cards[0]?.summary.includes("every Friday draft my weekly report") || cards[0]?.sessionReview?.sourceMessageIds?.join() !== `${K}-u2` || !cards[0]?.sessionReview?.reviewId) bad.push("U5 the card should carry its source owner message id and excerpt: " + JSON.stringify(cards[0]));
  if (fs.existsSync(path.join(root, "mindstone", "skills", cards[0]?.skill?.id ?? "x"))) bad.push("U5 the skill idea was installed");
  if (!events.some((e) => e.metadata.event === "approval_proposed" && e.metadata.approvalId === cards[0]?.id)) bad.push("U5 the card's approval_proposed event");
  const flat = JSON.stringify(reviewsOf(K));
  if (/metric|LESSON|weekly|Friday|reply-planted|sk-proj/.test(flat)) bad.push("U5 the event holds prose: " + flat.slice(0, 500));
  if (fs.existsSync(sessionReviewFile(K, paths))) bad.push("U5 a marker with every turn reviewed should be deleted");
  if (q.sweep() !== 0) bad.push("U5 a reviewed conversation was queued again");
  let tNext = clock.t + 10 * MIN;
  const idleAfter = (n) => { clock.t = tNext + (n - 1) * MIN + SESSION_REVIEW_IDLE_MS; };
  const newConv = (name, texts, replyText) => { const key = `agent:console:console:admin:u5-${name}`; transcripts[key] = conversation(root, key, texts, tNext, replyText); idleAfter(texts.length); return key; };
  const runSweep = async () => { q.sweep(); await q.idle(); };

  // Long replies: 8 turns with 4,500-character replies are reviewed, none discarded unread.
  const KL = newConv("long", ["SR-CORRECT one", "two", "three", "four", "five", "six", "seven", "eight"], () => "r".repeat(4500));
  await runSweep();
  const ml = reviewsOf(KL)[0];
  if (ml?.outcome !== "reviewed" || ml.slice?.read !== 8 || ml.slice?.leftForLater !== 0 || !(ml.slice?.over_bound >= 8) || fs.existsSync(sessionReviewFile(KL, paths))) bad.push("U5 8 turns with long replies should be reviewed whole: " + JSON.stringify(ml?.slice ?? ml));

  // Already learned: PR 1 learned from u3; a review lesson citing only u3 is dropped (counted), in code.
  tNext = clock.t + 10 * MIN;
  const KA = newConv("already", ["a", "b", "c", "SR-CORRECT no, the other way"], undefined);
  writeLearnedMemory({ config: live.config, paths, decision: { keep: "correction", importance: 0.7, source_message_ids: [`${KA}-u3`], used_memory_ids: [], helped: null }, text: "I should do it the other way (a different wording).", sessionKey: KA, turnIds: [`${KA}-u3`, `${KA}-a3`], decisionModel: "stub/d", writerModel: "stub/w" });
  if (learnedMemoriesOfConversation({ config: live.config, paths, sessionKey: KA })[0]?.sourceMessageIds?.join() !== `${KA}-u3`) bad.push("U5 learnedMemoriesOfConversation should return each memory's sources");
  const writersBeforeA = state.calls.filter((c) => c.system.startsWith("You write one short lesson")).length;
  await runSweep();
  const ma = reviewsOf(KA)[0];
  if (ma?.lessonCounts?.already_learned !== 1 || ma.lessonCounts.written !== 0 || state.calls.filter((c) => c.system.startsWith("You write one short lesson")).length !== writersBeforeA) bad.push("U5 a lesson whose sources are already learned should be dropped without a writer call: " + JSON.stringify(ma?.lessonCounts));

  // Dedupe by exact text still holds.
  tNext = clock.t + 10 * MIN;
  const KD = newConv("dup", ["SR-DUP keep it short", "SR-DUP really, keep it short", "fine", "ok"]);
  await runSweep();
  const md = reviewsOf(KD)[0];
  if (md?.lessonCounts?.written !== 1 || md.lessonCounts.deduped !== 1) bad.push("U5 dedupe: " + JSON.stringify(md?.lessonCounts));

  // An id clash with an installed skill: no card.
  tNext = clock.t + 10 * MIN;
  state.skillId = "already-installed-skill";
  installed.add("already-installed-skill");
  const KX = newConv("clash", ["SR-SKILL draft my invoices each month", "b", "c", "d"]);
  const cardsBeforeX = store.pending().length;
  await runSweep();
  const mx = reviewsOf(KX)[0];
  if (mx?.skillCounts?.clash !== 1 || store.pending().length !== cardsBeforeX) bad.push("U5 an id clash with an installed skill makes no card: " + JSON.stringify(mx?.skillCounts));
  delete state.skillId;

  // A restart mid-review: the first queue writes one lesson and one card, then hangs on its next writer call
  // (the gateway died). A new queue resumes after 20 minutes and makes neither again.
  tNext = clock.t + 10 * MIN;
  const KR = newConv("resume", ["SR-CORRECT use UTC", "SR-SKILL draft my standup notes", "SR-SKILL draft my weekly deck", "d"]);
  state.hangWriterAfter = state.calls.filter((c) => !c.system.startsWith("You review")).length + 2;
  q.sweep();
  for (let i = 0; i < 50 && !(readSessionReviewMarker(KR, paths)?.inProgress?.done?.length >= 2); i += 1) await new Promise((r) => setTimeout(r, 20));
  const crashed = readSessionReviewMarker(KR, paths)?.inProgress;
  if (crashed?.done?.length !== 2) bad.push("U5 control: the first review should have written a lesson and a card before it hung: " + JSON.stringify(crashed));
  delete state.hangWriterAfter;
  const lessonsOfKR = () => learnedMemoriesOfConversation({ config: live.config, paths, sessionKey: KR });
  const cardsOfKR = () => store.list().filter((a) => a.sessionKey === KR);
  const before = { lessons: lessonsOfKR().length, cards: cardsOfKR().length };
  q = makeQueue();
  clock.t += 5 * MIN;
  q.sweep(); await q.idle();
  if (reviewsOf(KR).length) bad.push("U5 a review in progress resumed before 20 minutes");
  clock.t += 20 * MIN;
  q.sweep(); await q.idle();
  const mr = reviewsOf(KR).at(-1);
  const u0Lessons = lessonsOfKR().filter((l) => l.sourceMessageIds.includes(`${KR}-u0`));
  const u1Cards = cardsOfKR().filter((a) => a.sessionReview?.sourceMessageIds?.includes(`${KR}-u1`));
  if (!mr || mr.outcome !== "reviewed" || mr.slice?.resumed !== true || u0Lessons.length !== 1 || u1Cards.length !== 1 || cardsOfKR().length !== before.cards + 1 || lessonsOfKR().length !== before.lessons || mr.lessonCounts?.resumedDone !== 1 || mr.skillCounts?.resumedDone !== 1) bad.push("U5 the resumed review must not make the first lesson or the card again: " + JSON.stringify({ mr: mr && { outcome: mr.outcome, lessonCounts: mr.lessonCounts, skillCounts: mr.skillCounts }, u0: u0Lessons.length, cards: cardsOfKR().length, before, after: lessonsOfKR().length }));

  // The pending-card cap.
  for (let i = 0; i < MAX_PENDING_COMPONENTS; i += 1) store.propose({ kind: "skill_install", connectorId: SESSION_REVIEW_ORIGIN, agentId: "default", summary: "x", skill: { id: `pre-${i}`, label: "x", description: "x", whenToUse: [], outputs: [], safetyNotes: [] } });
  tNext = clock.t + 10 * MIN;
  const KC = newConv("cap", ["SR-SKILL draft my standup notes each morning", "a", "b", "c"]);
  const callsBeforeCap = state.calls.length;
  await runSweep();
  const mc = reviewsOf(KC)[0];
  if (mc?.skillCounts?.capped !== 1 || mc.skillIdeas.length !== 0 || state.calls.slice(callsBeforeCap).some((c) => c.system.startsWith("You draft one skill"))) bad.push("U5 the pending-card cap: " + JSON.stringify(mc?.skillCounts));
  for (const action of store.pending()) if (/^pre-/.test(action.skill?.id ?? "")) store.decide(action.id, { status: "rejected" });

  // The live-config recheck: queued while on, turned off before it runs: no call. On again: it runs.
  for (const [label, config] of [["learning off", { ...ON, memory: { learning: { enabled: false } } }], ["review off", { ...ON, memory: { sessionReview: { enabled: false } } }]]) {
    tNext = clock.t + 10 * MIN;
    const KQ = newConv(`recheck-${label.replace(" ", "-")}`, ["a", "b", "c", "d"]);
    const callsBefore = state.calls.length;
    live.config = ON;
    q.enqueue(KQ);
    live.config = config;
    await q.idle();
    if (state.calls.length !== callsBefore) bad.push(`U5 ${label}: a call was made (the live config was not read)`);
    // An explicit off forgets the pending review.
    if (fs.existsSync(sessionReviewFile(KQ, paths))) bad.push(`U5 ${label}: the explicit off should forget the pending review`);
    live.config = ON;
  }
  // Turned off mid-review (after the decision): no writer call, counted as turned off.
  tNext = clock.t + 10 * MIN;
  const KM = newConv("midway", ["SR-CORRECT one", "SR-SKILL draft the deck each week", "c", "d"]);
  state.onDecision = () => { live.config = { ...ON, memory: { sessionReview: { enabled: false } } }; };
  const callsBeforeMid = state.calls.length;
  q.enqueue(KM); await q.idle();
  delete state.onDecision;
  live.config = ON;
  const mm = reviewsOf(KM)[0];
  if (mm?.outcome !== "forgotten" || state.calls.length !== callsBeforeMid + 1 || fs.existsSync(sessionReviewFile(KM, paths)) || learnedMemoriesOfConversation({ config: ON, paths, sessionKey: KM }).length || store.list().some((a) => a.sessionKey === KM)) bad.push("U5 turned off mid-review: forgotten, no writer call, nothing written: " + JSON.stringify({ outcome: mm?.outcome, calls: state.calls.length - callsBeforeMid }));
  // Off mid-way only by a missing decision model: not forgotten; the writers are skipped (turnedOff).
  tNext = clock.t + 10 * MIN;
  const KM2 = newConv("midway-nomodel", ["SR-CORRECT one", "SR-SKILL draft the deck each week", "c", "d"]);
  state.onDecision = () => { live.config = {}; };
  const callsBeforeMid2 = state.calls.length;
  q.enqueue(KM2); await q.idle();
  delete state.onDecision;
  live.config = ON;
  const mm2 = reviewsOf(KM2)[0];
  if (mm2?.lessonCounts?.turnedOff !== 1 || mm2.skillCounts?.turnedOff !== 1 || state.calls.length !== callsBeforeMid2 + 1) bad.push("U5 no decision model mid-review: no writer call, counted turnedOff: " + JSON.stringify({ l: mm2?.lessonCounts, s: mm2?.skillCounts }));
  // A writer already running when the explicit off lands: its lesson is not written.
  tNext = clock.t + 10 * MIN;
  const KM3 = newConv("midway-writer", ["SR-CORRECT one", "b", "c", "d"]);
  const qOff = makeQueue({ call: async (req) => { const answer = await fakeModel(state)(req); if (req.system.startsWith("You write one short lesson")) { live.config = { ...ON, memory: { learning: { enabled: false } } }; clearSessionReviewMarkers(paths); } return answer; } });
  qOff.enqueue(KM3); await qOff.idle();
  live.config = ON;
  if (reviewsOf(KM3)[0]?.outcome !== "forgotten" || learnedMemoriesOfConversation({ config: ON, paths, sessionKey: KM3 }).length) bad.push("U5 off while a writer ran: the lesson must not be written: " + JSON.stringify(reviewsOf(KM3)[0]?.outcome));

  // Turning it off forgets: an explicit off (seen by the sweep, config readable) deletes every marker, a review
  // in progress included. An unreadable config, or no decision model, keeps them.
  tNext = clock.t + 10 * MIN;
  const KO = newConv("forget", ["SR-CORRECT one", "b"]);
  const KP = newConv("forget-progress", ["a", "b", "c", "d"]);
  beginSessionReview(KP, [`${KP}-u0`], paths, new Date(clock.t));
  live.readable = false;
  live.config = { ...ON, memory: { learning: { enabled: false } } };
  q.sweep();
  if (!fs.existsSync(sessionReviewFile(KO, paths)) || !fs.existsSync(sessionReviewFile(KP, paths))) bad.push("U5 an unreadable config must keep the markers");
  live.readable = true;
  live.config = {};
  q.sweep();
  if (!fs.existsSync(sessionReviewFile(KO, paths)) || !fs.existsSync(sessionReviewFile(KP, paths))) bad.push("U5 no decision model must keep the markers");
  live.config = { ...ON, memory: { files: { enabled: false } } };
  q.sweep();
  if (!fs.existsSync(sessionReviewFile(KO, paths))) bad.push("U5 memory files off must keep the markers");
  live.config = { ...ON, memory: { sessionReview: { enabled: false } } };
  q.sweep();
  if (fs.existsSync(sessionReviewFile(KO, paths)) || fs.existsSync(sessionReviewFile(KP, paths))) bad.push("U5 an explicit off must forget every pending review, one in progress included");
  live.config = ON;

  // An undo sticks: a memory learned from u0 and undone counts as already learned.
  tNext = clock.t + 10 * MIN;
  const KU = newConv("undo", ["SR-CORRECT use ISO dates", "b", "c", "d"]);
  const mU = writeLearnedMemory({ config: ON, paths, decision: { keep: "correction", importance: 0.7, source_message_ids: [`${KU}-u0`], used_memory_ids: [], helped: null }, text: "The owner wants ISO dates.", sessionKey: KU, turnIds: [`${KU}-u0`], decisionModel: "stub/d", writerModel: "stub/w" });
  if (!undoLearnedMemory({ config: ON, paths, id: mU.id }).ok) bad.push("U5 control: the undo");
  await runSweep();
  const mu = reviewsOf(KU)[0];
  if (mu?.lessonCounts?.already_learned !== 1 || mu.lessonCounts.written !== 0 || learnedMemoriesOfConversation({ config: ON, paths, sessionKey: KU }).length) bad.push("U5 a lesson whose source the owner undid must be skipped: " + JSON.stringify(mu?.lessonCounts));

  // Carried over: 22 turns; the first review reads 20, the 2 left over are due once idle without the minimum.
  tNext = clock.t + 10 * MIN;
  const KCO = newConv("carry", Array.from({ length: 22 }, (_, i) => `turn ${i}`));
  await runSweep();
  const carried = readSessionReviewMarker(KCO, paths);
  if (reviewsOf(KCO)[0]?.slice?.read !== 20 || carried?.turns.length !== 2 || !carried.turns.every((t) => t.carryOver)) bad.push("U5 the first review reads 20 and carries 2 over: " + JSON.stringify({ read: reviewsOf(KCO)[0]?.slice, turns: carried?.turns }));
  await runSweep();
  if (reviewsOf(KCO)[1]?.slice?.read !== 2 || fs.existsSync(sessionReviewFile(KCO, paths))) bad.push("U5 the 2 carried-over turns are reviewed next: " + JSON.stringify(reviewsOf(KCO)[1]?.slice));

  // A throw after the review began counts toward the cap: store.propose always throws; given up after 3.
  tNext = clock.t + 10 * MIN;
  const KT = newConv("throw", ["SR-SKILL draft the monthly invoices", "b", "c", "d"]);
  const throwing = { pending: () => store.pending(), list: () => store.list(), propose: () => { throw new Error("approvals store is locked"); } };
  const qT = makeQueue({ approvals: () => throwing });
  for (let i = 0; i < 3; i += 1) { qT.sweep(); await qT.idle(); clock.t += MIN; }
  const mt = reviewsOf(KT);
  if (mt.length !== 3 || mt.some((e) => e.outcome !== "failed") || mt.at(-1).attempts !== 3 || mt.at(-1).gaveUp !== true || fs.existsSync(sessionReviewFile(KT, paths))) bad.push("U5 a persistent throw after begin gives up after 3 attempts: " + JSON.stringify(mt.map((e) => ({ outcome: e.outcome, attempts: e.attempts, gaveUp: e.gaveUp }))));

  // The card is made, then recording it in the marker throws: the resumed review makes no second card.
  tNext = clock.t + 10 * MIN;
  const KN = newConv("notedone", ["SR-SKILL draft the quarterly plan", "b", "c", "d"]);
  let noteFailed = false;
  const qN = makeQueue({ noteDone: () => { noteFailed = true; throw new Error("disk full"); } });
  qN.sweep(); await qN.idle();
  const cardsN = () => store.list().filter((a) => a.sessionKey === KN);
  if (!noteFailed || cardsN().length !== 1 || reviewsOf(KN)[0]?.outcome !== "failed" || !readSessionReviewMarker(KN, paths)?.inProgress) bad.push("U5 control: the card was made and the note failed: " + JSON.stringify({ noteFailed, cards: cardsN().length, outcome: reviewsOf(KN)[0]?.outcome }));
  clock.t += MIN;
  q.sweep(); await q.idle();
  if (cardsN().length !== 1 || reviewsOf(KN).at(-1)?.outcome !== "reviewed" || reviewsOf(KN).at(-1)?.skillCounts?.resumedDone !== 1) bad.push("U5 the resumed review must not make a second card: " + JSON.stringify({ cards: cardsN().length, last: reviewsOf(KN).at(-1)?.skillCounts }));

  // Failures back off: turns kept, no sweep in the pause, given up after 3 tries of the same review.
  tNext = clock.t + 10 * MIN;
  const KF = newConv("fail", ["a", "b", "c", "d"]);
  state.fail = true;
  await runSweep();
  const mf = reviewsOf(KF).at(-1);
  if (mf?.outcome !== "failed" || !(mf.pausedForMs > 0) || mf.attempts !== 1 || readSessionReviewMarker(KF, paths).turns.length !== 4) bad.push("U5 a failure: " + JSON.stringify(mf));
  if (JSON.stringify(mf ?? {}).includes(KEY)) bad.push("U5 the failure's error was not masked");
  const callsInPause = state.calls.length;
  clock.t += 1000;
  if (q.sweep() !== 0 || state.calls.length !== callsInPause) bad.push("U5 a review was queued during the pause");
  clock.t += 31_000;
  await runSweep();
  clock.t += 61_000;
  await runSweep();
  const mg = reviewsOf(KF).at(-1);
  if (mg?.attempts !== SESSION_REVIEW_MAX_ATTEMPTS || mg.gaveUp !== true || fs.existsSync(sessionReviewFile(KF, paths))) bad.push("U5 after 3 failures the review's turns are dropped: " + JSON.stringify(mg));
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
import { runtimePathsFromEnv, sessionReviewFile, sessionReviewDir, readSessionReviewMarker, readWorkingNote, learnedMemoryFiles, sqliteMemoryDatabasePath, SqliteMemoryRecallProvider } from "./packages/mindstone-core/dist/index.js";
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
  const then = new Date(Date.now() - 31 * 60_000);
  m.lastEligibleAt = then.toISOString();
  fs.writeFileSync(file, JSON.stringify(m, null, 2));
  // The sweep skips a marker modified within the idle time without reading it.
  fs.utimesSync(file, then, then);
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
if (!card?.summary?.includes(`owner message ${uA[2]?.id}`) || !card.summary.includes("every Friday draft my weekly status report") || one.body.action?.sessionReview?.sourceMessageIds?.join() !== uA[2]?.id) bad.push("G1 the card should show its source owner message id and an excerpt: " + JSON.stringify({ summary: card?.summary, sessionReview: one.body.action?.sessionReview }));
if (card) {
  const approve = await post(`/admin/approvals/${card.id}/approve`, {});
  if (approve.status !== 403) bad.push("G1 approving a session-review skill should still need the advanced permission: " + JSON.stringify(approve));
}
if (fs.existsSync(sessionReviewFile(sessionOf(A), paths))) bad.push("G1 a marker whose turns were all reviewed should be deleted");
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

// G5. Turning learning or the review off forgets every pending review (its marker is deleted). An unreadable
// config or a missing decision model changes nothing.
const E = "sr-e";
for (const text of ["SR-CORRECT use the 24-hour clock", "b"]) await chat(E, text);
const markerE = () => fs.existsSync(sessionReviewFile(sessionOf(E), paths));
if (!markerE()) bad.push("G5 control: the conversation has a marker");
const goodConfig = fs.readFileSync(configPath, "utf8");
fs.writeFileSync(configPath, goodConfig.slice(0, 40));
await sleep(1500);
fs.writeFileSync(configPath, goodConfig);
if (!markerE()) bad.push("G5 an unreadable config must keep pending reviews");
setConfig((c) => { delete c.routing.backgroundDecisionModel; });
await sleep(1500);
setConfig((c) => { c.routing.backgroundDecisionModel = "stub/decider"; });
if (!markerE()) bad.push("G5 a missing decision model must keep pending reviews");
const reviewsBefore5 = reviews().length;
setConfig((c) => { c.memory.learning = { enabled: false }; });
await sleep(1500);
setConfig((c) => { delete c.memory.learning; });
if (markerE()) bad.push("G5 turning learning off must forget pending reviews");
if (reviews().length !== reviewsBefore5) bad.push("G5 a review ran with learning off");
const E2 = "sr-e2";
for (const text of ["SR-CORRECT after it was turned back on", "b", "c", "d"]) await chat(E2, text);
backdate(E2);
const evE = (await waitReview(E2))[0]?.metadata;
if (evE?.outcome !== "reviewed" || evE.lessons?.length !== 1) bad.push("G5 control: turns recorded after it was turned back on are reviewed: " + JSON.stringify(evE));

// G10. Edits and regenerates take their turns out of the marker (the rewind wiring), with the review off too.
{
  const H = "sr-h";
  const U = (content) => ({ role: "user", content });
  const Asst = (content) => ({ role: "assistant", content });
  const say = async (held, text) => {
    const res = await fetch(`${process.env.BASE}/v1/chat/completions`, { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "x-mindstone-conversation-id": H }, body: JSON.stringify({ model: "mindstone/default", messages: [...held, U(text)] }) });
    const raw = await res.text();
    if (res.status !== 200) throw new Error(`chat ${H}: ${res.status} ${raw.slice(0, 200)}`);
    return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
  };
  const held = [];
  for (const text of ["first message", "second message", "third message", "fourth message"]) { const r = await say(held, text); held.push(U(text), Asst(r)); }
  const ids = () => (readSessionReviewMarker(sessionOf(H), paths)?.turns ?? []).map((t) => t.userId);
  const users = () => userEntries(H);
  if (ids().length !== 4) bad.push("G10 control: four turns recorded: " + JSON.stringify(ids()));
  // Regenerate the fourth: the old turn leaves; the rewound turn isn't recorded (as learning skips it).
  const fourth = users()[3]?.id;
  await say(held.slice(0, 6), "fourth message");
  if (!entriesOf(ofConv(H)).some((e) => e.metadata?.event === "conversation_rewound")) bad.push("G10 control: the regenerate did not rewind");
  if (ids().includes(fourth) || ids().length !== 3) bad.push("G10 a regenerate should take the old turn out: " + JSON.stringify({ ids: ids(), fourth }));
  // Edit the second with the review and the working note off: the second and third leave both anyway
  // (retraction sends nothing; the working note's is PR 2's, moved out of its setting's block).
  const second = users()[1]?.id;
  const third = users()[2]?.id;
  const notePending = () => readWorkingNote(sessionOf(H), paths).pending;
  if (!notePending().includes(second) || !notePending().includes(third)) bad.push("G10 control: the working note should hold the second and third as waiting: " + JSON.stringify(notePending()));
  // The review is off for want of a decision model (which keeps pending reviews), the note off by its switch.
  setConfig((c) => { delete c.routing.backgroundDecisionModel; c.memory.workingNote = { enabled: false }; });
  await say(held.slice(0, 2), "second message, edited");
  setConfig((c) => { c.routing.backgroundDecisionModel = "stub/decider"; delete c.memory.workingNote; });
  if (ids().includes(second) || ids().includes(third) || ids().length !== 1) bad.push("G10 an edit with the review off should still take its turns out: " + JSON.stringify({ ids: ids(), second, third }));
  if (notePending().includes(second) || notePending().includes(third)) bad.push("G10 an edit with the working note off should still retract its waiting messages: " + JSON.stringify(notePending()));
}

// G11. A skill idea whose id is an installed skill's makes no card.
{
  const I = "sr-i";
  for (const text of ["SR-SKILL every month draft my invoice reminders", "b", "c", "d"]) await chat(I, text);
  const ownerId = userEntries(I)[0]?.id;
  const { createHash } = await import("node:crypto");
  const id = `sr-skill-${createHash("sha256").update(ownerId).digest("hex").slice(0, 8)}`;
  fs.mkdirSync(path.join(paths.dataDir, "skills", id), { recursive: true });
  fs.writeFileSync(path.join(paths.dataDir, "skills", id, "skill.json"), JSON.stringify({ id, label: "Installed already" }));
  backdate(I);
  const evI = (await waitReview(I))[0]?.metadata;
  if (evI?.skillCounts?.clash !== 1 || evI.skillIdeas?.length !== 0 || (await getJson("/admin/approvals")).body.actions?.some((a) => a.summary?.includes(id))) bad.push("G11 an id clash with an installed skill makes no card: " + JSON.stringify(evI?.skillCounts));
}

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

echo "PASS: the session-end review: a conversation idle 30 minutes with 4+ trusted owner turns is reviewed once (structured output only, the replies seen by the decision and never by a writer, long text cut to fit and no turn dropped); a lesson from the owner's correction is written with source session_review, indexed at once, listed in What I learned and undoable; a lesson already learned from its sources, a reply-only lesson and an exact duplicate are not written; a skill idea is a skill_install card on Approvals with its source ids and excerpt, validated as an agent's proposal, never installed, its approval still gated, and an installed id makes no card; a restart mid-review resumes without remaking its lesson or card; helped and didn't-help name replies; no review when not idle, under 4 turns, for a Console user, a connector, a tenant or a scoped run, ; turning learning or the review off forgets pending reviews while an unreadable config or a missing model keeps them; an undone memory's sources stay learned; carried-over turns are reviewed next and short markers age out after 7 days; a throw after begin counts toward the cap and a lost record never makes a second card; edits and regenerates retract (the working note's too) whatever the settings; learning or the review off means no call, also mid-review; off is free, back on needs the permission; doctor reports it; a failure backs off and gives up after 3 tries of the same review; empty markers are deleted and the sweep skips too-new files and carries on past its cap; no prose in the event; the sweep timer stops on close"

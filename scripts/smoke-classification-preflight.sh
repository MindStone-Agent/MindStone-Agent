#!/usr/bin/env bash
# Data classification, PR 2 (#324): the turn ledger, preflight, notices, the conversation level and
# the stub event writer (docs/operations/DATA_CLASSIFICATION_DESIGN.md §3.2, §3.3, §4.3, §6.1).
#   1. units (no ports): labels, the ledger, preflight outcomes (allow, route with context-window
#      fit, refuse, approval refused until PR 10, invalid config), one policy per loaded config and
#      its tickets, notices per surface, the sidecar (raise, rewind, damaged file, rotation), the
#      event file, handoff level
#   2. core's chat turn (CLI chat): no other session's handoff replayed when on; a refusal asks no model
#   3. the gateway on pi-session with a stub provider: allowed, routed (model replaced, agent setting
#      unchanged, a target too small for the conversation skipped, the note streamed first), refused
#      (no provider call, event written, nothing in the Pi session), sticky conversation, an edit's
#      rewind lowers it and an undone rewind keeps it, a client-sent classification is ignored, the
#      notice per surface (Console, REST, connector), a level reset rotates a connector's session
#   4. the gateway in mock mode: route and refuse on the transcript-built window, and no
#      `classification` block (or one that is off) changes nothing, byte for byte
# Binds base+75 (gateway), base+76 (stub provider), base+77 (mock gateway). Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-classification-preflight.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 75))"
STUB_PORT="$((SMOKE_PORT_BASE + 76))"
MOCK_PORT="$((SMOKE_PORT_BASE + 77))"
cleanup() {
  for pid in "${gateway_pid:-}" "${stub_pid:-}" "${mock_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== Classification preflight smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }

# --- 1 and 2. Units and core's chat turn, in a runtime of their own. ---
UNIT_RUNTIME="${TEMP_RUNTIME}/units"
mkdir -p "${UNIT_RUNTIME}"
MINDSTONE_AGENT_RUNTIME_DIR="${UNIT_RUNTIME}" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'NODE' || fail "units"
import assert from "node:assert/strict";
import fs from "node:fs";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/index.js`);
const gw = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-gateway/dist/index.js`);
const gate = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-gateway/dist/classification-gate.js`);
const {
  classificationPolicyFor, labelEntry, storedEntryLabel, buildTurnLedger, preflightTurn, classificationNoticeText, noticeSurfaceOf,
  classificationResponseField, verifyPolicyTicket, raiseConversationLevel, readConversationSidecar, sidecarLevel,
  lowerConversationLevelForRewind, rotatedSessionKey, rotateConnectorSession, conversationHmac, appendClassificationEvent,
  classificationEventsPath, handoffClassificationLevel, writeAutoCompactHandoff, readCurrentHandoff, runMindStoneChatTurn, runtimePathsFromEnv,
  classifyTurn,
} = core;
let count = 0;
const ok = (value, message) => { assert.ok(value, message); count += 1; };
const eq = (a, b, message) => { assert.deepEqual(a, b, message); count += 1; };
const CARD = "4111 1111 1111 1111";
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const config = (block) => ({ classification: block });
const on = {
  enabled: true,
  models: { clearance: [{ match: "local/big", level: "restricted" }, { match: "local/small", level: "restricted" }, { match: "*", level: "internal" }] },
  outcomes: { confidential: { uncleared: "route", routeTo: ["local/small", "local/big"] }, restricted: { uncleared: "refuse" } },
};
const actor = { audience: "owner", agentId: "default", sessionKey: "agent:default:main", delegateChild: false };
const entry = (role, text, classification) => ({ id: Math.random().toString(36), timestamp: "t", sessionKey: "s", agentId: "default", role, text, ...(classification ? { classification } : {}) });

// --- One policy per loaded config (PR 1's ticket rule). ---
{
  const off = classificationPolicyFor(undefined);
  eq(off.enabled, false, "no config: off");
  ok(classificationPolicyFor({}) === off, "no block: the shared off policy");
  const cfg = config(on);
  const a = classificationPolicyFor(cfg), b = classificationPolicyFor(cfg);
  ok(a === b && a.policy === b.policy, "the same config object resolves to the same policy object");
  ok(classificationPolicyFor(config(on)).policy !== a.policy, "another loaded config is another policy");
  const invalid = classificationPolicyFor(config({ enabled: true, defaultLevel: "nope" }));
  ok(invalid.enabled && invalid.invalid?.errors.length > 0, "on with a block that doesn't validate: marked invalid");
  eq(classificationPolicyFor(config({ enabled: false, defaultLevel: "nope" })).enabled, false, "off and invalid: off");
  // While on but invalid, every turn is refused and what is stored meanwhile is labelled at the top level.
  eq(labelEntry(invalid.policy, { text: "plain words" }).level, "restricted", "on but invalid: entries are labelled at the top level, so fixing the config lets nothing out lower");
  // A ticket preflight minted is good under the same policy object, and only that one: off too.
  for (const loaded of [off, a]) {
    const ledger = buildTurnLedger({ policy: loaded.policy, history: "transcript", entries: [entry("user", "hello")] });
    const outcome = await preflightTurn({ loaded, ledger, model: "openai/gpt-5", actor, purpose: "chat_reply" });
    eq(outcome.outcome, "allow", `allowed (${loaded.enabled ? "on" : "off"})`);
    eq(verifyPolicyTicket(outcome.ticket, { destination: { kind: "model", id: "openai/gpt-5" }, level: ledger.level }, loaded.policy), { ok: true }, `its ticket passes under the policy that minted it (${loaded.enabled ? "on" : "off"})`);
    eq(verifyPolicyTicket(outcome.ticket, { destination: { kind: "model", id: "openai/gpt-5" }, level: ledger.level }, classificationPolicyFor(config(loaded.enabled ? on : { enabled: false })).policy).reason, "wrong_policy", "and not under a policy resolved again");
  }
}

// --- Labels. ---
{
  const off = classificationPolicyFor(undefined).policy;
  const policy = classificationPolicyFor(config(on)).policy;
  eq(labelEntry(off, { text: TOKEN }), undefined, "off: no label is written");
  eq(labelEntry(policy, { text: "hello" }), { level: "public", by: "default" }, "plain text: the default level");
  eq(labelEntry(policy, { text: `pay with ${CARD}` }), { level: "confidential", by: "detector", reasons: ["payment_card"] }, "a card raises to Confidential");
  eq(labelEntry(policy, { text: `token ${TOKEN}` }), { level: "restricted", by: "detector", reasons: ["credential"] }, "a credential raises to Restricted");
  eq(labelEntry(policy, { text: "hello", floor: "confidential", by: "user" }), { level: "confidential", by: "user" }, "a pick is a floor");
  eq(labelEntry(policy, { text: `pay with ${CARD}`, floor: "restricted", by: "user" }).level, "restricted", "detectors never lower a floor");
  eq(labelEntry(policy, { text: "x", floor: "no-such-level" }).level, "restricted", "an unknown floor counts as the top level");
  eq(storedEntryLabel(policy, {}), { level: "public", by: "default" }, "an entry with no label: legacyLevel");
  eq(storedEntryLabel(policy, { classification: "junk" }).level, "public", "a malformed label reads as legacyLevel");
  eq(storedEntryLabel(policy, { classification: { level: "zzz", by: "user" } }).level, "zzz", "an unknown stored level is kept (it ranks as the top level)");
}

// --- The ledger. ---
{
  const policy = classificationPolicyFor(config(on)).policy;
  const card = entry("user", `card ${CARD}`, { level: "confidential", by: "detector", reasons: ["payment_card"] });
  const plain = entry("user", "plain", { level: "public", by: "default" });
  const reply = entry("assistant", "ok", { level: "confidential", by: "inherited" });
  const refusalEvent = entry("event", "Not sent.", { level: "restricted", by: "inherited" });
  eq(buildTurnLedger({ policy, history: "transcript", entries: [card, reply, plain] }).level, "confidential", "transcript: every stored entry counts");
  eq(buildTurnLedger({ policy, history: "transcript", entries: [plain, refusalEvent] }).level, "public", "event entries never reach the window and don't count");
  eq(buildTurnLedger({ policy, history: "transcript", entries: [entry("user", `unlabelled ${TOKEN}`)] }).level, "restricted", "an unlabelled entry is scanned by the detectors");
  eq(buildTurnLedger({ policy, history: "session", entries: [card, reply, plain] }).level, "public", "session: the history is the sidecar's, not old transcript entries");
  eq(buildTurnLedger({ policy, history: "session", entries: [plain], sessionLevel: { level: "confidential", reasons: ["payment_card"] } }).level, "confidential", "session: the stored conversation level counts");
  eq(buildTurnLedger({ policy, history: "session", entries: [entry("system", "s", { level: "internal", by: "default" }), plain] }).level, "internal", "session: system entries count (sent every turn)");
  eq(buildTurnLedger({ policy, history: "session", entries: [plain], handoffText: "# H\n- Session: s\n- Classification: confidential\n" }).level, "confidential", "a handoff's recorded level counts");
  eq(buildTurnLedger({ policy, history: "session", entries: [plain], handoffText: `# H\n${TOKEN}` }).level, "restricted", "and detectors over the handoff text");
  eq(buildTurnLedger({ policy, history: "session", entries: [plain], connectorContext: `quoted: ${CARD}` }).reasons, ["payment_card"], "the connector's quoted history is scanned");
  // Pi's prompt is the newest user message with text: a blank one after it doesn't hide it.
  eq(buildTurnLedger({ policy, history: "session", entries: [card, entry("assistant", "ok", { level: "public", by: "default" }), entry("user", "  ", { level: "public", by: "default" })] }).level, "confidential", "session: the user message Pi will send counts, not a blank one after it");
  // This turn's messages since the last reply count; a refused message (before its refusal event) doesn't.
  const refusedMsg = entry("user", `x ${TOKEN}`, { level: "restricted", by: "detector", reasons: ["credential"] });
  const refusal = { ...entry("event", "Not sent.", { level: "restricted", by: "inherited" }), metadata: { event: "classification_decision" } };
  eq(buildTurnLedger({ policy, history: "session", entries: [plain, reply, refusedMsg, refusal, entry("user", "next", { level: "public", by: "default" })] }).level, "public", "session: a refused message doesn't hold the conversation");
  eq(buildTurnLedger({ policy, history: "session", entries: [refusedMsg, entry("user", "next", { level: "public", by: "default" })] }).level, "restricted", "session: two messages of this turn both count");
  // Content stored before classification was on has no label and no raise: it is scanned.
  eq(buildTurnLedger({ policy, history: "session", entries: [entry("user", `old ${TOKEN}`), entry("assistant", "old reply"), plain] }).level, "restricted", "session: unlabelled (pre-classification) history is scanned");
  eq(buildTurnLedger({ policy, history: "session", entries: [{ ...entry("user", ""), content: `string content ${TOKEN}` }, plain] }).level, "restricted", "an unlabelled entry's string content is scanned too");
  // A handoff's tail is copied from the transcript: refused and taken-back messages included.
  eq(core.handoffLevelFor(policy, "public", [plain, refusedMsg, refusal]), "restricted", "a handoff is recorded at the level of every entry its tail can copy, refused ones included");
  eq(core.handoffLevelFor(policy, "internal", [plain, entry("user", `old ${TOKEN}`)]), "restricted", "and unlabelled entries are scanned");
  eq(core.handoffLevelFor(policy, "internal", [plain]), "internal", "never below the turn's level");
  eq(handoffClassificationLevel("# H\n- Session: s\n\n## Prompt window\n\n## Recent transcript tail\n- Classification: public\n"), undefined, "a tail line can't set a handoff's level");
}

// --- Preflight. ---
{
  const loaded = classificationPolicyFor(config(on));
  const ledgerAt = (text) => buildTurnLedger({ policy: loaded.policy, history: "transcript", entries: [entry("user", text, labelEntry(loaded.policy, { text }))] });
  const fitsAll = async () => true;
  const allow = await preflightTurn({ loaded, ledger: ledgerAt("hi"), model: "openai/gpt-5", actor, purpose: "chat_reply", fits: fitsAll });
  eq([allow.outcome, allow.model, allow.level], ["allow", "openai/gpt-5", "public"], "public content: allowed on an Internal model");
  const route = await preflightTurn({ loaded, ledger: ledgerAt(`card ${CARD}`), model: "openai/gpt-5", actor, purpose: "chat_reply", fits: fitsAll });
  eq([route.outcome, route.model, route.requestedModel], ["route", "local/small", "openai/gpt-5"], "Confidential: routed to the first cleared target");
  eq(verifyPolicyTicket(route.ticket, { destination: { kind: "model", id: "local/small" }, level: "confidential" }, loaded.policy), { ok: true }, "the route's ticket is for the target");
  const tried = [];
  const fit = await preflightTurn({ loaded, ledger: ledgerAt(`card ${CARD}`), model: "openai/gpt-5", actor, purpose: "chat_reply", fits: (model) => { tried.push(model); return model !== "local/small"; } });
  eq([fit.outcome, fit.model, tried], ["route", "local/big", ["local/small", "local/big"]], "a target whose window doesn't fit is skipped for the next");
  const noFit = await preflightTurn({ loaded, ledger: ledgerAt(`card ${CARD}`), model: "openai/gpt-5", actor, purpose: "chat_reply", fits: () => false });
  eq([noFit.outcome, noFit.why], ["refuse", "no_fit"], "no target fits: refused");
  const refuse = await preflightTurn({ loaded, ledger: ledgerAt(`token ${TOKEN}`), model: "openai/gpt-5", actor, purpose: "chat_reply" });
  eq([refuse.outcome, refuse.why, refuse.level, refuse.reasons], ["refuse", "uncleared", "restricted", ["credential"]], "Restricted on an uncleared model: refused");
  eq((await preflightTurn({ loaded, ledger: ledgerAt(`token ${TOKEN}`), model: "local/big", actor, purpose: "chat_reply" })).outcome, "allow", "a cleared model is allowed");
  const approvalLoaded = classificationPolicyFor(config({ ...on, outcomes: { restricted: { uncleared: "approval" } } }));
  const approval = await preflightTurn({ loaded: approvalLoaded, ledger: buildTurnLedger({ policy: approvalLoaded.policy, history: "transcript", entries: [entry("user", TOKEN)] }), model: "openai/gpt-5", actor, purpose: "chat_reply" });
  eq([approval.outcome, approval.why], ["refuse", "approval_pending"], "approval behaves as refuse until PR 10");
  const redactLoaded = classificationPolicyFor(config({ ...on, outcomes: { restricted: { uncleared: "redact" } } }));
  eq((await preflightTurn({ loaded: redactLoaded, ledger: buildTurnLedger({ policy: redactLoaded.policy, history: "transcript", entries: [entry("user", TOKEN)] }), model: "openai/gpt-5", actor, purpose: "chat_reply" })).why, "uncleared", "redact can't drop required content: refused");
  const invalid = classificationPolicyFor(config({ enabled: true, defaultLevel: "nope" }));
  eq((await preflightTurn({ loaded: invalid, ledger: buildTurnLedger({ policy: invalid.policy, history: "transcript", entries: [] }), model: "x/y", actor, purpose: "chat_reply" })).why, "invalid_config", "on but invalid: every turn refused");
  // Fail-open (D5): on with no rules refuses nothing.
  const open = classificationPolicyFor(config({ enabled: true }));
  eq((await preflightTurn({ loaded: open, ledger: buildTurnLedger({ policy: open.policy, history: "transcript", entries: [entry("user", TOKEN)] }), model: "openai/gpt-5", actor, purpose: "chat_reply" })).outcome, "allow", "fail-open: a credential is labelled but no model call is stopped");

  // Notices: levels, categories and model ids, never content; the way out per surface.
  const policy = loaded.policy;
  const routeText = classificationNoticeText(policy, route, "console");
  eq(routeText, "(This conversation holds Confidential data, which openai/gpt-5 isn't cleared for, so local/small answered.)", "the route note");
  const consoleText = classificationNoticeText(policy, refuse, "console");
  ok(consoleText.startsWith("Not sent. This contains a credential (Restricted), and openai/gpt-5 isn't cleared for Restricted data.") && consoleText.includes("Edit the message"), "Console refusal: edit or start a new conversation");
  ok(classificationNoticeText(policy, refuse, "connector").includes("an admin can reset the conversation's level") && !classificationNoticeText(policy, refuse, "connector").includes("new conversation"), "connector refusal: no new conversation there; an admin reset");
  ok(classificationNoticeText(policy, refuse, "rest").includes("use a new session"), "REST refusal: a new session");
  ok(/Approvals for classified data aren't available yet, so for now it is refused/.test(classificationNoticeText(approvalLoaded.policy, approval, "console")), "the approval notice says it is refused until approvals land");
  ok(classificationNoticeText(policy, noFit, "console").includes("can take a conversation this long"), "the no-fit notice");
  const invalidText = classificationNoticeText(invalid.policy, { outcome: "refuse", why: "invalid_config", level: "restricted", reasons: [], requestedModel: "x", ruleId: "" }, "console");
  ok(invalidText.startsWith("Not sent.") && invalidText.includes("an admin fixes the classification settings") && invalidText.includes("mindstone doctor"), "the invalid-config notice says an admin must fix the classification settings");
  // The doctor fails it, naming the exact problem and the fix.
  const invalidDoctor = core.classificationDoctorChecks({ raw: { enabled: true, defaultLevel: "nope" } }).find((check) => check.id === "classification.config");
  ok(invalidDoctor.severity === "fail" && invalidDoctor.detail.includes("classification.defaultLevel must name a level") && invalidDoctor.detail.includes("Fix:") && invalidDoctor.detail.includes("classification.enabled to false"), "doctor: an invalid enabled block is an error with the exact problem and the fix");
  for (const text of [routeText, consoleText]) ok(!text.includes(TOKEN) && !text.includes("4111"), "a notice never quotes the content");
  eq(classifyTurn !== undefined, true, "classifyTurn exported");
  eq(classificationResponseField(route), { outcome: "route", level: "confidential", model: "local/small", requestedModel: "openai/gpt-5", reasons: ["payment_card"] }, "the API field");
  eq([noticeSurfaceOf("openai"), noticeSurfaceOf("connector:slack"), noticeSurfaceOf("gateway-rest"), noticeSurfaceOf("gateway-rpc"), noticeSurfaceOf("mindstone-cli")], ["console", "connector", "rest", "rest", "cli"], "surfaces");
  eq(classificationNoticeText(policy, allow, "console"), undefined, "allow: no notice");
}

// --- The conversation sidecar. ---
{
  const policy = classificationPolicyFor(config(on)).policy;
  const key = "agent:console:console:u:sidecar";
  eq(readConversationSidecar(key), { damaged: false }, "no sidecar yet");
  raiseConversationLevel(policy, { sessionKey: key, level: "public", reasons: [] });
  eq(readConversationSidecar(key), { damaged: false }, "a raise at the default level writes nothing");
  raiseConversationLevel(policy, { sessionKey: key, level: "confidential", reasons: ["payment_card"], userTextHash: "a".repeat(64), runId: "r1", surface: "openai" });
  raiseConversationLevel(policy, { sessionKey: key, level: "internal", reasons: [], userTextHash: "b".repeat(64), runId: "r2" });
  const read = readConversationSidecar(key);
  eq(sidecarLevel(policy, read), { level: "confidential", reasons: ["payment_card"] }, "the level is the highest raise");
  const file = `${runtimePathsFromEnv().dataDir}/classification/sessions/${conversationHmac(key)}.json`;
  eq((fs.statSync(file).mode & 0o777).toString(8), "600", "the sidecar is 0600");
  eq((fs.statSync(`${runtimePathsFromEnv().dataDir}/classification/conversation.key`).mode & 0o777).toString(8), "600", "the install key is 0600");
  ok(!fs.readFileSync(file, "utf8").includes("4111"), "the sidecar holds no text");
  eq(sidecarLevel(policy, read, { takenBack: ["a".repeat(64)], kept: [] }).level, "internal", "a rewind taking the raising message back would lower it");
  eq(sidecarLevel(policy, read, { takenBack: ["a".repeat(64)], kept: ["a".repeat(64)] }).level, "confidential", "the same text still kept: not lowered");
  eq(lowerConversationLevelForRewind({ sessionKey: key, takenBack: ["a".repeat(64)], kept: [], runId: "r1" }), 0, "the run's own raise is kept when its rewind settles");
  eq(lowerConversationLevelForRewind({ sessionKey: key, takenBack: ["a".repeat(64)], kept: [] }), 1, "a settled rewind drops the raise");
  eq(sidecarLevel(policy, readConversationSidecar(key)).level, "internal", "and the level falls");
  const good = JSON.parse(fs.readFileSync(file, "utf8"));
  fs.writeFileSync(file, JSON.stringify({ ...good, raises: [...good.raises, { level: 7 }] }));
  eq(sidecarLevel(policy, readConversationSidecar(key)).level, "restricted", "a sidecar with an unreadable raise counts as the top level");
  fs.writeFileSync(file, "{ damaged");
  eq(sidecarLevel(policy, readConversationSidecar(key)).level, "restricted", "a damaged sidecar counts as the top level");
  raiseConversationLevel(policy, { sessionKey: key, level: "internal", reasons: [] });
  eq(sidecarLevel(policy, readConversationSidecar(key)).level, "restricted", "and a raise over it keeps the top level");
  for (let i = 0; i < 230; i += 1) raiseConversationLevel(policy, { sessionKey: "agent:cap", level: i === 0 ? "restricted" : "internal", reasons: [], userTextHash: (i % 16).toString(16).repeat(64) });
  const capped = readConversationSidecar("agent:cap").sidecar;
  ok(capped.raises.length <= 200, "raises are capped");
  eq(sidecarLevel(policy, readConversationSidecar("agent:cap"), { takenBack: ["0".repeat(64)], kept: [] }).level, "restricted", "folded raises keep their level and no rewind lowers them");
  eq(rotatedSessionKey("agent:default:x"), "agent:default:x", "no reset: the connector's own key");
  eq(rotateConnectorSession("agent:default:x"), { sessionKey: "agent:default:x:reset-1", generation: 1 }, "a reset rotates");
  eq(rotatedSessionKey("agent:default:x"), "agent:default:x:reset-1", "and the next turn uses the fresh key");
  eq(rotateConnectorSession("agent:default:x").generation, 2, "again: generation 2");
  fs.writeFileSync(`${runtimePathsFromEnv().dataDir}/classification/rotations.json`, "nope");
  assert.throws(() => rotatedSessionKey("agent:default:x"), /damaged/, "a damaged rotations file never falls back to the old session"); count += 1;
  fs.rmSync(`${runtimePathsFromEnv().dataDir}/classification/rotations.json`);
  ok(conversationHmac(key) === conversationHmac(key) && /^[0-9a-f]{32}$/.test(conversationHmac(key)) && conversationHmac(key) !== conversationHmac(key + "x"), "the conversation id is a stable HMAC");
}

// --- The last check: the model actually reached, against the conversation's level now. ---
{
  const loaded = classificationPolicyFor(config(on));
  const key = "agent:console:console:u:check";
  const classified = await classifyTurn({ loaded, sessionKey: key, history: "session", entries: [entry("user", "plain", { level: "public", by: "default" })], model: "openai/gpt-5", actor: { ...actor, sessionKey: key }, purpose: "chat_reply" });
  const check = core.classificationModelCheck({ classified, sessionKey: key, rewind: { takenBack: ["d".repeat(64)], kept: [] } });
  check({ model: "openai/gpt-5", rewound: false }); count += 1;
  // A concurrent turn raised the conversation after this turn's preflight.
  raiseConversationLevel(loaded.policy, { sessionKey: key, level: "confidential", reasons: ["payment_card"], userTextHash: "d".repeat(64) });
  assert.throws(() => check({ model: "openai/gpt-5", rewound: false }), (error) => error instanceof core.ClassificationModelCheckError && error.level === "confidential", "a level risen since preflight stops the send"); count += 1;
  check({ model: "local/big", rewound: false }); count += 1;
  check({ model: "openai/gpt-5", rewound: true }); count += 1; // the raise is a taken-back message's
  const restricted = await classifyTurn({ loaded, sessionKey: "agent:check2", history: "transcript", entries: [entry("user", TOKEN, labelEntry(loaded.policy, { text: TOKEN }))], model: "local/big", actor, purpose: "chat_reply" });
  assert.throws(() => core.classificationModelCheck({ classified: restricted, sessionKey: "agent:check2" })({ model: "openai/gpt-5", rewound: false }), /isn't cleared/, "a fallback to another model than the one decided is checked"); count += 1;
}

// --- One turn's classification at a time per conversation. ---
{
  const order = [];
  const slow = core.withConversationClassificationLock("agent:lock", async () => { order.push("a start"); await new Promise((resolve) => setTimeout(resolve, 100)); order.push("a end"); });
  const quick = core.withConversationClassificationLock("agent:lock", async () => { order.push("b"); });
  const other = core.withConversationClassificationLock("agent:other-lock", async () => { order.push("c"); });
  await Promise.all([slow, quick, other]);
  eq(order, ["a start", "c", "a end", "b"], "a second turn on the same conversation decides only after the first; another conversation doesn't wait");
}

// --- The stub event writer (the PR 8 schema, file only). ---
{
  const event = appendClassificationEvent({ flow: "model_call", outcome: "refuse", level: "restricted", reasons: ["credential"], labelSources: ["detector"], destination: { kind: "model", id: "x/y" }, purpose: "chat_reply", actor: { audience: "owner", agentId: "default", surface: "openai" }, conversation: "c".repeat(32), ruleId: "outcomes.restricted" });
  ok(/^[0-9a-f]{32}$/.test(event.id) && event.schema === 1 && typeof event.at === "string", "id, schema and time");
  const path = classificationEventsPath();
  eq((fs.statSync(path).mode & 0o777).toString(8), "600", "the event file is 0600");
  eq(JSON.parse(fs.readFileSync(path, "utf8").trim().split("\n").at(-1)).id, event.id, "appended as one JSON line");
}

// --- Request metadata and the handoff. ---
{
  eq(gw.requestBodyMetadata({ classification: { level: "public" }, a: 1 }), { classification: { level: "public" }, a: 1 }, "requestBodyMetadata alone is unchanged (off changes nothing)");
  eq(gate.withoutClientClassification({ classification: { level: "public" }, a: 1 }, true), { a: 1 }, "on: a client-sent classification is dropped");
  eq(gate.withoutClientClassification({ classification: 1, a: 1 }, false), { classification: 1, a: 1 }, "off: kept, as before");
  eq(gate.pickedLevel(classificationPolicyFor(config(on)).policy, "confidential"), "confidential", "a pick names a level");
  eq(gate.pickedLevel(classificationPolicyFor(config(on)).policy, "secret"), false, "a pick that isn't a level is refused");
  const event = { event: "auto_compact_required", action: "checkpoint", tokens: 10, contextWindowTokens: 100, utilizationPercent: 90, checkpointWarningPercent: 70, compactTargetPercent: 50, keepRecentTokens: 1000, reserveTokens: 0, emergencyAutoHandoff: true };
  writeAutoCompactHandoff({ sessionKey: "agent:default:other", agentId: "default", event, entries: [] });
  eq(handoffClassificationLevel(readCurrentHandoff().text), undefined, "a handoff written with classification off records no level");
  writeAutoCompactHandoff({ sessionKey: "agent:default:other", agentId: "default", event, entries: [entry("user", "a tail line from the other session")], classificationLevel: "confidential" });
  eq(handoffClassificationLevel(readCurrentHandoff().text), "confidential", "on: the handoff records its session's level");
  eq(gw.handoffSessionKey(readCurrentHandoff().text), "agent:default:other", "and its session");
}

// --- Core's chat turn (CLI chat). ---
{
  const calls = [];
  const provider = { id: "fake", async completeChat(request) { calls.push(request); return { role: "assistant", text: "fine", model: request.model }; } };
  const turn = (sessionKey, message, cfg) => runMindStoneChatTurn({ agentId: "default", sessionKey, message, config: cfg, provider, model: { id: "openai/gpt-5", provider: "fake", contextWindowTokens: 128000 } });
  const off = await turn("agent:default:cli-off", "hello", { routing: { mode: "mock" } });
  eq(off.handoffReplay, undefined, "off too: core replays a handoff only into the session that wrote it (as the gateway does)");
  ok(!JSON.stringify(calls.at(-1).messages).includes("a tail line from the other session"), "off: the model wasn't sent another session's tail");
  eq(off.classification, undefined, "off: no classification on the result");
  eq("classification" in off.userEntry || "classification" in off.assistantEntry, false, "off: entries carry no label");
  const onCfg = { routing: { mode: "mock" }, classification: on };
  const other = await turn("agent:default:cli-on", "hello", onCfg);
  eq(other.handoffReplay, undefined, "on: CLI chat no longer replays another session's handoff");
  ok(!JSON.stringify(calls.at(-1).messages).includes("a tail line from the other session"), "and the model wasn't sent it");
  eq(other.userEntry.classification, { level: "public", by: "default" }, "the CLI's user entry is labelled at hostLevel");
  eq(other.assistantEntry.classification.model, "openai/gpt-5", "the reply records the model it ran on");
  const own = await turn("agent:default:other", "hello", onCfg);
  ok(own.handoffReplay !== undefined, "the session that wrote the handoff still gets it");
  const before = calls.length;
  const refused = await turn("agent:default:cli-refused", `here is ${TOKEN}`, onCfg);
  eq(calls.length, before, "a refused CLI turn asks no model");
  eq([refused.classification.outcome, refused.assistantEntry.role, refused.assistantEntry.metadata.event], ["refuse", "event", "classification_decision"], "refused: the notice is a classification_decision event");
  ok(refused.assistantEntry.text.includes("use a new session") && !refused.assistantEntry.text.includes("ghp_"), "the CLI notice, with no content");
  const routed = await turn("agent:default:cli-route", `card ${CARD}`, onCfg);
  eq([routed.classification.outcome, calls.at(-1).model.id, routed.model], ["route", "local/small", "local/small"], "a routed CLI turn runs on the target");
  ok(routed.assistantEntry.text.endsWith("so local/small answered.)"), "with the route note after the reply");
  // The provider's last check (Pi falling back to another model): refused, recorded as an event, raise dropped.
  const eventsBefore = fs.existsSync(classificationEventsPath()) ? fs.readFileSync(classificationEventsPath(), "utf8").trim().split("\n").length : 0;
  const fallback = { id: "fake", async completeChat(request) { request.metadata[core.CLASSIFICATION_MODEL_CHECK_METADATA_KEY]({ model: "openai/gpt-5", rewound: false }); return { role: "assistant", text: "never", model: request.model }; } };
  const checked = await runMindStoneChatTurn({ agentId: "default", sessionKey: "agent:default:cli-check", message: `card ${CARD}`, config: onCfg, provider: fallback, model: { id: "openai/gpt-5", provider: "fake", contextWindowTokens: 128000 } });
  eq([checked.classification.outcome, checked.assistantEntry.metadata.event], ["refuse", "classification_decision"], "CLI: a fallback to an uncleared model is refused");
  const lastEvent = JSON.parse(fs.readFileSync(classificationEventsPath(), "utf8").trim().split("\n").at(-1));
  eq([fs.readFileSync(classificationEventsPath(), "utf8").trim().split("\n").length, lastEvent.outcome, lastEvent.ruleId], [eventsBefore + 2, "refuse", "model_check"], "CLI: the model-check refusal writes its event (after the route event preflight wrote)");
}
console.log(`classification preflight unit assertions passed (${count})`);
NODE

# --- 3. The gateway on pi-session, with a stub provider that records which model it was asked for. ---
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/gw"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/stub-pi-agent"
export CLS_SERVICE_TOKEN="classification-smoke-service-token"
export CLS_ADMIN_TOKEN="classification-smoke-admin-token"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}/stub-pi-agent" "${MINDSTONE_AGENT_RUNTIME_DIR}/work"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
STUB_CTL="${TEMP_RUNTIME}/stub.ctl"
echo '{}' >"${STUB_CTL}"
WORK="${MINDSTONE_AGENT_RUNTIME_DIR}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "CLS_SERVICE_TOKEN"}
gw["admin"] = {"tokenEnv": "CLS_ADMIN_TOKEN"}
gw.setdefault("http", {})["chatCompletions"] = {"enabled": True}
gw["http"]["responses"] = {"enabled": True}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "stub-pi-agent"), "builtinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c.setdefault("agents", {}).setdefault("default", {})["defaultModel"] = "stub/m1"
c["workspace"] = {"root": os.environ["WORK"]}
c["session"] = {"mode": "per_surface"}
c["memory"] = {**c.get("memory", {}), "autoRecall": False}
c["channels"] = {"loopback": {"enabled": True, "allowedSenders": ["clint", "dana", "erin"], "ownerSenders": ["clint"], "pollMs": 100}}
c["classification"] = {
  "enabled": True,
  "models": {"clearance": [{"match": "stub/m2", "level": "restricted"}, {"match": "stub/m3", "level": "restricted"}, {"match": "stub/m9", "level": "restricted"}, {"match": "*", "level": "internal"}]},
  # stub/m9 is not in Pi's registry, so a route never chooses it.
  "outcomes": {"confidential": {"uncleared": "route", "routeTo": ["stub/m9", "stub/m3", "stub/m2"]}, "restricted": {"uncleared": "refuse"}},
}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node -e '
const fs = require("fs");
let n = 0;
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    const text = (m) => typeof m.content === "string" ? m.content : (Array.isArray(m.content) ? m.content.map((p) => p.text || "").join("") : "");
    const seen = (Array.isArray(body.messages) ? body.messages : []).filter((m) => m.role === "user" || m.role === "assistant").map((m) => m.role + ":" + text(m));
    n += 1;
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ model: body.model, seen, all: JSON.stringify(body.messages || []) }) + "\n");
    let ctl = {}; try { ctl = JSON.parse(fs.readFileSync(process.env.STUB_CTL, "utf8")); } catch {}
    if (ctl.status) { res.writeHead(ctl.status, { "content-type": "application/json" }); res.end(JSON.stringify({ error: { message: "the stub was told to fail", type: "server_error" } })); return; }
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: body.model, choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    if (ctl.dribble) {
      res.write(chunk({ role: "assistant", content: "part one of a reply from " + body.model }, null));
      setTimeout(() => { if (res.destroyed) return; res.write(chunk({ content: " and the rest" }, null)); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n"); }, 4000);
      return;
    }
    res.write(chunk({ role: "assistant", content: "reply " + n + " from " + body.model }, null));
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
// m3 has a window far smaller than any conversation: a route target that does not fit.
const result = upsertIsolatedProvider(process.env.PI_CODING_AGENT_DIR, "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }, { id: "m2" }, { id: "m3", contextWindow: 8 }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done

URL="http://127.0.0.1:${GATEWAY_PORT}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'JS' || fail "the gateway conversations (see above)"
import fs from "node:fs";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/index.js`);
const gw = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { piSessionFileForKey } = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-gateway/dist/pi-session-executor.js`);
const paths = core.runtimePathsFromEnv();
let count = 0;
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const check = (value, message) => { if (!value) fail(message); count += 1; };
const same = (a, b, message) => { if (JSON.stringify(a) !== JSON.stringify(b)) fail(`${message}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`); count += 1; };
const CARD = "4111 1111 1111 1111";
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const U = (content) => ({ role: "user", content });
const A = (content) => ({ role: "assistant", content });
const auth = { authorization: `Bearer ${process.env.CLS_SERVICE_TOKEN}` };
const admin = { ...auth, "x-mindstone-admin-token": process.env.CLS_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const stubCalls = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const sessionOf = (conversation) => gw.consoleConversationSessionKey("smoke-user", conversation);
const transcript = (key) => { const file = core.transcriptPathForSession(key); return fs.existsSync(file) ? fs.readFileSync(file, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : []; };
const events = () => { const file = core.classificationEventsPath(); return fs.existsSync(file) ? fs.readFileSync(file, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : []; };
const ctl = (orders) => fs.writeFileSync(process.env.STUB_CTL, JSON.stringify(orders));
async function turn(conversation, messages, options = {}) {
  const headers = { ...auth, "content-type": "application/json", "x-mindstone-user-id": "smoke-user", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": conversation, ...(options.headers ?? {}) };
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers, body: JSON.stringify({ model: "mindstone/default", messages, ...(options.body ?? {}) }), signal: AbortSignal.timeout(120000) });
  if (options.stream) return { status: response.status, raw: await response.text() };
  const body = await response.json().catch(() => ({}));
  if (response.status !== 200 && !options.mayFail) fail(`${conversation}: status ${response.status} ${JSON.stringify(body).slice(0, 300)}`);
  return { status: response.status, body, reply: body.choices?.[0]?.message?.content ?? "" };
}

// Allowed: public content on the agent's own model.
let t = await turn("c-allow", [U("hello there")]);
same(stubCalls().at(-1).model, "m1", "allowed: the agent's model answered");
same(t.body.mindstone.classification, { outcome: "allow", level: "public", model: "stub/m1", reasons: [] }, "allowed: the API field");
{
  const entries = transcript(sessionOf("c-allow"));
  same(entries.find((entry) => entry.role === "user").classification, { level: "public", by: "default" }, "the user entry carries the gateway's label");
  same(entries.find((entry) => entry.role === "assistant").classification, { level: "public", by: "inherited", model: "stub/m1" }, "the reply carries the turn's level and model");
}

// Routed: a card number makes the turn Confidential; the agent's model is cleared for Internal.
const callsBeforeRoute = stubCalls().length;
const r1 = U(`my card is ${CARD}, is that safe to share?`);
t = await turn("c-route", [r1]);
const routedCalls = stubCalls().slice(callsBeforeRoute);
same(routedCalls.map((call) => call.model), ["m2"], "routed: the turn ran on the cleared model only");
check(!routedCalls.some((call) => call.model === "m3"), "a target whose window is too small for the conversation was skipped");
check(!routedCalls.some((call) => call.model === "m1" || call.model === "m9"), "a target Pi's registry doesn't list was skipped, not answered on the default model");
check(t.reply.endsWith("(This conversation holds Confidential data, which stub/m1 isn't cleared for, so stub/m2 answered.)"), `the route note follows the reply: ${t.reply}`);
same(t.body.mindstone.classification, { outcome: "route", level: "confidential", model: "stub/m2", requestedModel: "stub/m1", reasons: ["payment_card"] }, "routed: the API field");
{
  const config = JSON.parse(fs.readFileSync(`${paths.dataDir}/config.json`, "utf8"));
  same([config.agents.default.defaultModel, config.routing.defaultModel], ["stub/m1", "stub/m1"], "the agent's model setting is unchanged");
  const reply = transcript(sessionOf("c-route")).find((entry) => entry.role === "assistant");
  same([reply.metadata.model, reply.classification.model, reply.classification.requestedModel], ["stub/m2", "stub/m2", "stub/m1"], "the stored reply records the model it ran on and the one asked for");
  const routeEvent = events().find((event) => event.outcome === "route");
  check(routeEvent && routeEvent.destination.id === "stub/m2" && routeEvent.requestedModel === "stub/m1" && routeEvent.ruleId === "outcomes.confidential" && routeEvent.flow === "model_call" && /^[0-9a-f]{32}$/.test(routeEvent.conversation), "a route event is written");
  check(!fs.readFileSync(core.classificationEventsPath(), "utf8").includes("4111"), "no event holds the content");
}
// Sticky (D1): the conversation stays Confidential, so a plain next turn is routed too.
t = await turn("c-route", [r1, A(t.reply), U("thanks, and what next?")]);
same(stubCalls().at(-1).model, "m2", "sticky: a plain next turn still runs on the cleared model");
check(t.reply.includes("so stub/m2 answered."), "and says so");
// Streaming: the route note is sent before the first token, beside the reply.
{
  const streamed = await turn("c-stream", [U(`card ${CARD} again`)], { stream: true, body: { stream: true } });
  const deltas = streamed.raw.split("\n\n").filter((frame) => frame.startsWith("data: {")).map((frame) => JSON.parse(frame.slice(6)).choices[0].delta);
  const firstNote = deltas.findIndex((delta) => typeof delta.reasoning_content === "string" && delta.reasoning_content.includes("so stub/m2 answered"));
  const firstText = deltas.findIndex((delta) => typeof delta.content === "string" && delta.content.length > 0);
  check(firstNote !== -1 && firstText !== -1 && firstNote < firstText, "streamed: the route note comes before the first token");
}

// A streamed reply the user stops is kept, labelled at its turn's level with the model it ran on.
{
  ctl({ dribble: true });
  const gone = new AbortController();
  const headers = { ...auth, "content-type": "application/json", "x-mindstone-user-id": "smoke-user", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "c-stopped" };
  const response = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers, body: JSON.stringify({ model: "mindstone/default", messages: [U(`stop me ${CARD}`)], stream: true }), signal: gone.signal });
  const reader = response.body.getReader();
  let seen = "";
  while (!seen.includes("part one")) { const { value, done } = await reader.read(); if (done) break; seen += new TextDecoder().decode(value); }
  gone.abort();
  ctl({});
  let stopped;
  for (let i = 0; i < 80 && !stopped; i += 1) { await new Promise((resolve) => setTimeout(resolve, 100)); stopped = transcript(sessionOf("c-stopped")).find((entry) => entry.role === "assistant" && entry.metadata?.stopped); }
  check(Boolean(stopped), "stopped: the shown part of the reply is kept");
  same([stopped.classification.level, stopped.classification.by, stopped.classification.model, stopped.classification.requestedModel], ["confidential", "inherited", "stub/m2", "stub/m1"], "stopped: labelled at its turn's level, with the model it ran on");
  await new Promise((resolve) => setTimeout(resolve, 500));
}

// Refused: a credential is Restricted, and no model here is cleared for it but m2/m3 (not the agent's), with refuse.
const callsBeforeRefuse = stubCalls().length;
t = await turn("c-refuse", [U(`deploy with ${TOKEN} please`)]);
same(stubCalls().length, callsBeforeRefuse, "refused: no provider call");
check(t.reply.startsWith("Not sent. This contains a credential (Restricted), and stub/m1 isn't cleared for Restricted data.") && t.reply.includes("Edit the message"), `the Console notice: ${t.reply}`);
check(!t.reply.includes("ghp_"), "the notice quotes nothing");
same(t.body.mindstone.classification, { outcome: "refuse", level: "restricted", model: "stub/m1", reasons: ["credential"] }, "refused: the API field");
{
  const key = sessionOf("c-refuse");
  check(!fs.existsSync(piSessionFileForKey(paths.piSessionDir, key)) || !fs.readFileSync(piSessionFileForKey(paths.piSessionDir, key), "utf8").includes("ghp_"), "nothing reached the Pi session");
  const entries = transcript(key);
  check(entries.some((entry) => entry.role === "event" && entry.metadata?.event === "classification_decision" && entry.metadata.outcome === "refuse"), "the refusal is a classification_decision event");
  check(!entries.some((entry) => entry.role === "assistant"), "never an assistant entry");
  check(events().some((event) => event.outcome === "refuse" && event.level === "restricted" && event.reasons.includes("credential")), "a refusal event is written");
  // Preflight refused it (the level's outcome), not the model check behind it.
  same(events().filter((event) => event.outcome === "refuse").at(-1).ruleId, "outcomes.restricted", "refused at preflight, by the level's outcome");
}

// A client-sent classification is ignored: in metadata it is dropped, and the label is the gateway's.
t = await turn("c-client", [U(`again ${TOKEN}`)], { body: { metadata: { classification: { level: "public", by: "user" } } } });
check(t.reply.startsWith("Not sent."), "a client can't label its own message down");
{
  const user = transcript(sessionOf("c-client")).find((entry) => entry.role === "user");
  same([user.classification.level, user.metadata.classification], ["restricted", undefined], "the stored label is the gateway's and the client's is gone");
}
t = await turn("c-badpick", [U("hello")], { body: { mindstone: { classification: "top-secret" } }, mayFail: true });
same([t.status, t.body.error?.code], [400, "invalid_classification"], "a pick that isn't a level is refused");
t = await turn("c-pick", [U("plain words")], { body: { mindstone: { classification: "confidential" } } });
// Two words fit even m3's tiny window, so the first target is taken: the fit check skips only what doesn't fit.
same([stubCalls().at(-1).model, transcript(sessionOf("c-pick")).find((entry) => entry.role === "user").classification], ["m3", { level: "confidential", by: "user" }], "the user's pick is a floor: the turn is routed, to the first target that fits");
{
  const response = await fetch(process.env.URL + "/chat/inject", { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify({ sessionKey: "agent:default:inject", role: "user", text: "injected words", metadata: { classification: { level: "public" }, note: "kept" } }) });
  const body = await response.json();
  same([response.status, body.entry.classification, body.entry.metadata.classification, body.entry.metadata.note], [201, { level: "public", by: "default" }, undefined, "kept"], "/chat/inject: at injectLevel, the client's classification dropped");
}

// The rewind (an edit) lowers the conversation level once it settles.
{
  const e1 = U("first question"), e2 = U(`second, with ${CARD}`);
  let a = await turn("c-edit", [e1]);
  same(stubCalls().at(-1).model, "m1", "edit: the first turn is allowed");
  const ea1 = A(a.reply);
  a = await turn("c-edit", [e1, ea1, e2]);
  same(stubCalls().at(-1).model, "m2", "edit: the card turn is routed");
  const sidecarOf = (conversation) => core.readConversationSidecar(sessionOf(conversation)).sidecar;
  same(sidecarOf("c-edit").raises.map((raise) => raise.level), ["confidential"], "the card turn raised the conversation");
  // The user edits the second message: the card is taken back, and the turn is cleared for the agent's own model.
  const e2edit = U("second, without it");
  a = await turn("c-edit", [e1, ea1, e2edit]);
  const last = stubCalls().at(-1);
  same(last.model, "m1", "the edit runs on the agent's model");
  check(!last.all.includes("4111"), "the model was sent nothing of the taken-back message");
  check(!a.reply.includes("answered.)"), "no route note");
  same(sidecarOf("c-edit").raises, [], "the settled rewind lowered the conversation");
  a = await turn("c-edit", [e1, ea1, e2edit, A(a.reply), U("and after the edit?")]);
  same(stubCalls().at(-1).model, "m1", "after the edit the conversation is no longer Confidential");
}
// An edit allowed on a model cleared for the old level still lowers the conversation once it settles.
{
  const m2 = { body: { model: "stub/m2" } };
  const p1 = U("cleared first"), p2 = U(`cleared second ${CARD}`);
  let a = await turn("c-cleared-edit", [p1], m2);
  const pa1 = A(a.reply);
  a = await turn("c-cleared-edit", [p1, pa1, p2], m2);
  same(stubCalls().at(-1).model, "m2", "cleared edit: the card turn runs on the cleared model it asked for");
  a = await turn("c-cleared-edit", [p1, pa1, U("cleared second, edited")], m2);
  same(core.readConversationSidecar(sessionOf("c-cleared-edit")).sidecar.raises, [], "cleared edit: the settled rewind lowered the conversation (the edit didn't re-record the old level)");
  a = await turn("c-cleared-edit", [p1, pa1, U("cleared second, edited"), A(a.reply), U("now on the default model")]);
  same(stubCalls().at(-1).model, "m1", "cleared edit: the next turn runs on the agent's model");
}
// A refused turn doesn't move the conversation's path, so editing an earlier message still works.
{
  const q0 = U("refedit zero"), q1 = U(`refedit one ${CARD}`);
  let a = await turn("c-refedit", [q0]);
  const qa0 = A(a.reply);
  a = await turn("c-refedit", [q0, qa0, q1]);
  const qa1 = A(a.reply);
  a = await turn("c-refedit", [q0, qa0, q1, qa1, U(`refedit two ${TOKEN}`)]);
  check(a.reply.startsWith("Not sent."), "refedit: the credential turn is refused");
  a = await turn("c-refedit", [q0, qa0, U("refedit one, edited")]);
  same(stubCalls().at(-1).model, "m1", "refedit: the edit of the card message is sent, on the agent's model");
  check(!a.reply.startsWith("Not sent."), `refedit: not refused: ${a.reply}`);
}
// An edit whose model call fails is undone: the conversation keeps its level.
{
  const d1 = U("undo first"), d2 = U(`undo second ${CARD}`);
  let a = await turn("c-undo", [d1]);
  const da1 = A(a.reply);
  a = await turn("c-undo", [d1, da1, d2]);
  const da2 = A(a.reply);
  same(stubCalls().at(-1).model, "m2", "undo: the card turn is routed");
  ctl({ status: 500 });
  const failed = await turn("c-undo", [d1, da1, U("undo second, edited")], { mayFail: true });
  ctl({});
  check(failed.status !== 200, "the edit's model call failed");
  same(core.readConversationSidecar(sessionOf("c-undo")).sidecar.raises.filter((raise) => raise.level === "confidential").length >= 1, true, "the undone rewind left the level in place");
  a = await turn("c-undo", [d1, da1, d2, da2, U("carry on")]);
  same(stubCalls().at(-1).model, "m2", "the next turn is still routed: undo() restored the conversation");
}

// An edit cleared only because its rewind takes the card back is not sent when the session can't move.
{
  const g1 = U("gone first"), g2 = U(`gone second ${CARD}`);
  let a = await turn("c-nomove", [g1]);
  const ga1 = A(a.reply);
  a = await turn("c-nomove", [g1, ga1, g2]);
  same(stubCalls().at(-1).model, "m2", "no-move: the card turn is routed");
  // The Pi session is lost (removed by hand): it no longer holds the messages the edit would take back.
  fs.rmSync(piSessionFileForKey(paths.piSessionDir, sessionOf("c-nomove")), { force: true });
  const before = stubCalls().length;
  a = await turn("c-nomove", [g1, ga1, U("gone second, edited")]);
  same(stubCalls().length, before, "no-move: nothing was sent");
  check(a.reply.startsWith("Not sent.") && a.body.mindstone.classification.outcome === "refuse" && a.body.mindstone.classification.level === "confidential", `no-move: refused at the conversation's level: ${a.reply}`);
  // The rewind guard stops it first; the model check behind it would too (it is a second line, not the first).
  check(events().filter((event) => event.outcome === "refuse").at(-1).ruleId !== "model_check", "no-move: stopped by the required rewind, before the model check");
}

// An agent model Pi doesn't know: preflight clears it by its rule, Pi falls back to the default model,
// which isn't cleared: the last check stops it. (A model the owner names that Pi doesn't know is refused
// before anything runs, #638, so the fallback is reached through the agent's own model setting.)
const setAgentModel = (model) => {
  const file = `${paths.dataDir}/config.json`;
  const config = JSON.parse(fs.readFileSync(file, "utf8"));
  config.agents.default.defaultModel = model;
  fs.writeFileSync(file, JSON.stringify(config, null, 2));
};
{
  const before = stubCalls().length;
  const named = await turn("c-unknown-named", [U(`with ${TOKEN}`)], { body: { model: "stub/m9" } });
  same(stubCalls().length, before, "unknown model the owner names: nothing was sent");
  check(named.reply.startsWith("The model stub/m9 isn't available"), `unknown model the owner names: refused as unknown (#638): ${named.reply}`);
  setAgentModel("stub/m9");
  try {
    const a = await turn("c-unknown", [U(`with ${TOKEN}`)]);
    same(stubCalls().length, before, "unknown agent model: nothing was sent to the default model");
    same((core.readConversationSidecar(sessionOf("c-unknown")).sidecar?.raises ?? []).length, 0, "unknown agent model: the raise made before the run is dropped (nothing was sent)");
    check(a.reply.startsWith("Not sent.") && a.reply.includes("stub/m1 isn't cleared for Restricted"), `unknown agent model: refused naming the model it would have reached: ${a.reply}`);
    // Streamed too: nothing was shown before the refusal, so its notice is the reply, not a stopped line.
    const s = await turn("c-unknown-stream", [U(`with ${TOKEN}`)], { stream: true, body: { stream: true } });
    const text = s.raw.split("\n\n").filter((f) => f.startsWith("data: {")).map((f) => JSON.parse(f.slice(6)).choices[0].delta?.content ?? "").join("");
    check(text.startsWith("Not sent.") && !text.includes("The reply stopped here"), `unknown agent model, streamed: the notice is the reply: ${JSON.stringify(text)}`);
  } finally {
    setAgentModel("stub/m1");
  }
}

// The REST surface: the refusal's way out is a new session; the response carries the field.
{
  const response = await fetch(process.env.URL + "/chat/send", { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify({ sessionKey: "agent:default:rest", text: `rest ${TOKEN}` }) });
  const body = await response.json();
  same([response.status, body.classification.outcome], [200, "refuse"], "REST: refused, with the field");
  check(body.entry.text.includes("use a new session") && !body.entry.text.includes("Edit the message"), `the REST notice: ${body.entry.text}`);
  const bad = await fetch(process.env.URL + "/chat/send", { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify({ sessionKey: "agent:default:rest2", text: "x", classification: "nope" }) });
  same(bad.status, 400, "REST: a pick that isn't a level is refused");
}
// OpenResponses carries the field too.
{
  const response = await fetch(process.env.URL + "/v1/responses", { method: "POST", headers: { ...auth, "content-type": "application/json", "x-mindstone-user-id": "smoke-user", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "c-responses" }, body: JSON.stringify({ model: "mindstone/default", input: `card ${CARD}` }) });
  const body = await response.json();
  same([response.status, body.mindstone.classification.outcome, body.mindstone.classification.model], [200, "route", "stub/m2"], "/v1/responses: routed, with the field");
}

// Connectors: the notice, and a level reset that rotates the conversation's session.
{
  const spool = `${paths.dataDir}/connectors/loopback`;
  fs.mkdirSync(spool, { recursive: true });
  const outbox = () => (fs.existsSync(`${spool}/outbox.jsonl`) ? fs.readFileSync(`${spool}/outbox.jsonl`, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
  const send = async (message) => {
    const before = outbox().length;
    fs.appendFileSync(`${spool}/inbox.jsonl`, `${JSON.stringify(message)}\n`);
    for (let i = 0; i < 240 && outbox().length === before; i += 1) await new Promise((resolve) => setTimeout(resolve, 250));
    if (outbox().length === before) fail(`no connector reply to ${message.messageId}`);
    return outbox().at(-1);
  };
  // Give the connector a moment to start reading its inbox.
  for (let i = 0; i < 40 && !fs.existsSync(`${spool}/status.json`); i += 1) await new Promise((resolve) => setTimeout(resolve, 250));
  await new Promise((resolve) => setTimeout(resolve, 500));
  let reply = await send({ messageId: "k1", text: `dana's card ${CARD}`, senderId: "dana", chatId: "dm-dana", chatType: "direct" });
  check(reply.text.includes("so stub/m2 answered."), `connector: the route note reaches the chat: ${reply.text}`);
  reply = await send({ messageId: "k2", text: `dana's token ${TOKEN}`, senderId: "dana", chatId: "dm-dana", chatType: "direct" });
  check(reply.text.startsWith("Not sent.") && reply.text.includes("an admin can reset the conversation's level") && !reply.text.includes("new conversation") && !reply.text.includes("ghp_"), `the connector notice: ${reply.text}`);
  const connectorEvent = events().find((event) => event.actor.surface === "connector:loopback" && event.outcome === "route");
  check(Boolean(connectorEvent), "the connector's route event names the conversation");
  // Reset: advanced settings, audited, and only for a connector conversation.
  const reset = (conversation) => fetch(`${process.env.URL}/admin/classification/sessions/${conversation}/reset`, { method: "POST", headers: admin, body: "{}" });
  same((await reset(connectorEvent.conversation)).status, 403, "reset needs the advanced-settings permission");
  const grant = await fetch(`${process.env.URL}/admin/permissions/advanced`, { method: "POST", headers: admin, body: JSON.stringify({ enabled: true, confirm: "enable advanced settings" }) });
  same(grant.status, 200, "advanced settings granted");
  const consoleEvent = events().find((event) => event.actor.surface === "openai" && event.outcome === "route");
  const notConnector = await reset(consoleEvent.conversation);
  same([notConnector.status, (await notConnector.json()).code], [409, "not_a_connector_session"], "a Console conversation can't be reset: start a new one");
  same((await reset("f".repeat(32))).status, 404, "an unknown conversation: 404");
  const done = await reset(connectorEvent.conversation);
  const doneBody = await done.json();
  same([done.status, doneBody.generation, doneBody.previousLevel], [200, 1, "confidential"], "reset: the conversation moves to a fresh session");
  check(!JSON.stringify(doneBody).includes("dm-dana"), "the reset's answer doesn't open the conversation");
  const audit = fs.readFileSync(`${paths.dataDir}/admin/audit.jsonl`, "utf8").trim().split("\n").map((line) => JSON.parse(line));
  check(audit.some((line) => line.action === "classification_session_reset" && line.conversation === connectorEvent.conversation && line.previousLevel === "confidential"), "the reset is audited");
  const before = stubCalls().length;
  reply = await send({ messageId: "k3", text: "a fresh start", senderId: "dana", chatId: "dm-dana", chatType: "direct" });
  const fresh = stubCalls().slice(before);
  same(fresh.map((call) => call.model), ["m1"], "after the reset, a plain message runs on the agent's model");
  same(fresh[0].seen, ["user:a fresh start"], "and the old history is not sent again");
  check(!reply.text.includes("answered.)"), "with no route note");
  // A conversation whose every turn was refused can still be reset (on the pi route its refused message would hold it).
  reply = await send({ messageId: "k4", text: `erin's token ${TOKEN}`, senderId: "erin", chatId: "dm-erin", chatType: "direct" });
  check(reply.text.startsWith("Not sent."), "erin: refused");
  const erinEvent = events().filter((event) => event.actor.surface === "connector:loopback" && event.outcome === "refuse").at(-1);
  const erinReset = await reset(erinEvent.conversation);
  same([erinReset.status, (await erinReset.json()).generation], [200, 1], "a refused-only connector conversation can be reset");
}
// The stateless `pi` route makes the same last check: switch the config (read per request) and back.
{
  const file = `${paths.dataDir}/config.json`;
  const original = fs.readFileSync(file, "utf8");
  const config = JSON.parse(original);
  config.routing.mode = "pi";
  fs.writeFileSync(file, JSON.stringify(config, null, 2));
  try {
    const before = stubCalls().length;
    let a = await turn("c-pi-route", [U("plain on the pi route")]);
    same(stubCalls().at(-1)?.model, "m1", "pi route: a plain turn is allowed");
    config.agents.default.defaultModel = "stub/m9";
    fs.writeFileSync(file, JSON.stringify(config, null, 2));
    a = await turn("c-pi-unknown", [U(`pi route ${TOKEN}`)]);
    same(stubCalls().length, before + 1, "pi route: an unknown agent model's fallback to the default gets nothing");
    check(a.reply.startsWith("Not sent.") && a.reply.includes("stub/m1"), `pi route: refused naming the model it would have reached: ${a.reply}`);
    same(events().filter((event) => event.outcome === "refuse").at(-1).ruleId, "model_check", "pi route: stopped by the provider's last check (the runtime's guard is the next line)");
  } finally {
    fs.writeFileSync(file, original);
  }
}
console.log(`classification preflight gateway assertions passed (${count})`);
JS
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid
kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; unset stub_pid

# --- 4. Mock mode: the transcript-built window, and off changes nothing. ---
run_mock_gateway() {
  local name="$1" block="$2"
  export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/mock-${name}"
  export MINDSTONE_AGENT_GATEWAY_PORT="${MOCK_PORT}"
  unset PI_CODING_AGENT_DIR
  mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
  ./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init-${name}.log"
  BLOCK="${block}" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "none"}
c["gateway"].setdefault("http", {})["chatCompletions"] = {"enabled": True}
c["gateway"]["http"]["responses"] = {"enabled": True}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "Mock"}}
c["memory"] = {**c.get("memory", {}), "autoRecall": False}
block = os.environ["BLOCK"]
if block != "none":
    c["classification"] = json.loads(block)
p.write_text(json.dumps(c, indent=2) + "\n")
PY
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  mock_pid=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${MOCK_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
}
stop_mock_gateway() { kill "${mock_pid}" >/dev/null 2>&1 || true; wait "${mock_pid}" >/dev/null 2>&1 || true; unset mock_pid; }

# The same scripted turns, normalised (ids, times, run ids), for each config.
# (read, not $(cat <<JS): bash 3.2 misparses a quote inside a heredoc in a command substitution.)
SCRIPTED_TURNS=""
IFS= read -r -d '' SCRIPTED_TURNS <<'JS' || true
import fs from "node:fs";
import path from "node:path";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/index.js`);
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const post = async (path, body) => { const r = await fetch(process.env.URL + path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }); return { status: r.status, body: await r.json() }; };
const out = [];
out.push(await post("/chat/send", { sessionKey: "agent:default:a", text: "hello", metadata: { classification: { level: "public" }, keep: 1 } }));
out.push(await post("/chat/send", { sessionKey: "agent:default:a", text: `pay with 4111 1111 1111 1111` }));
out.push(await post("/chat/send", { sessionKey: "agent:default:b", text: `token ${TOKEN}` }));
out.push(await post("/chat/inject", { sessionKey: "agent:default:a", role: "user", text: "injected", metadata: { classification: 1 } }));
out.push(await post("/chat/send", { sessionKey: "agent:default:a", text: "after", classification: "nope" }));
const consoleHeaders = { "x-mindstone-user-id": "u1", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "conv1" };
const postAs = async (path, body, headers) => { const r = await fetch(process.env.URL + path, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) }); return { status: r.status, body: await r.json() }; };
out.push(await postAs("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "card 4111 1111 1111 1111" }], metadata: { classification: { level: "public" } }, mindstone: { classification: "restricted" } }, consoleHeaders));
out.push(await postAs("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "card 4111 1111 1111 1111" }, { role: "assistant", content: out.at(-1).body.choices?.[0]?.message?.content ?? "" }, { role: "user", content: `and ${TOKEN}` }] }, consoleHeaders));
out.push(await postAs("/v1/responses", { model: "mindstone/default", input: `resp ${TOKEN}`, mindstone: { classification: "bogus" } }, { ...consoleHeaders, "x-mindstone-conversation-id": "conv2" }));
const transcriptDir = core.runtimePathsFromEnv().transcriptDir;
const transcripts = Object.fromEntries(fs.readdirSync(transcriptDir).filter((name) => name.endsWith(".jsonl")).sort().map((name) => [name, fs.readFileSync(`${transcriptDir}/${name}`, "utf8")]));
const normal = (value) => JSON.parse(JSON.stringify(value)
  .split(process.env.MINDSTONE_AGENT_RUNTIME_DIR).join("RUNTIME")
  .split(path.resolve(process.env.MINDSTONE_AGENT_RUNTIME_DIR)).join("RUNTIME")
  .replace(/"(id|timestamp|runId|parentId)":"[^"]*"/g, '"$1":"X"')
  .replace(/run_[0-9a-z]+_[0-9a-f]{8}/g, "run_X")
  .replace(/"(startedAt|completedAt|created_at)":"[^"]*"/g, '"$1":"X"')
  .replace(/"(durationMs|created|created_at)":\d+/g, '"$1":0')
  .replace(/(chatcmpl|resp|msg)[-_][0-9a-zA-Z_-]+/g, "$1-X"));
const files = [];
// SQLite's -wal/-shm files come and go while the recall index writes: skipped, and one gone mid-walk is fine.
const walk = (dir) => { for (const name of fs.readdirSync(dir)) { if (/-(wal|shm|journal)$/.test(name)) continue; const path = `${dir}/${name}`; const stat = fs.statSync(path, { throwIfNoEntry: false }); if (!stat) continue; if (stat.isDirectory()) walk(path); else files.push(path.slice(core.runtimePathsFromEnv().dataDir.length)); } };
walk(core.runtimePathsFromEnv().dataDir);
fs.writeFileSync(process.env.OUT, JSON.stringify({ responses: normal(out), transcripts: normal(Object.fromEntries(Object.entries(transcripts).map(([k, v]) => [k, v.trim().split("\n").filter(Boolean).map((line) => JSON.parse(line))]))), files: files.filter((f) => !f.startsWith("/gateway/") && !f.endsWith("config.json") && !f.includes("/tokens/") && !/-(wal|shm|journal)$/.test(f)).sort() }, null, 1));
JS
for variant in none off offrules; do
  case "${variant}" in
    none) block="none" ;;
    off) block='{"enabled": false}' ;;
    offrules) block='{"enabled": false, "models": {"clearance": [{"match": "local/big", "level": "restricted"}, {"match": "*", "level": "public"}]}, "outcomes": {"confidential": {"uncleared": "route", "routeTo": "local/big"}, "restricted": {"uncleared": "refuse"}}}' ;;
  esac
  run_mock_gateway "${variant}" "${block}"
  URL="http://127.0.0.1:${MOCK_PORT}" OUT="${TEMP_RUNTIME}/scripted-${variant}.json" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module -e "${SCRIPTED_TURNS}" || fail "scripted turns (${variant})"
  stop_mock_gateway
done
node --input-type=module - "${TEMP_RUNTIME}" <<'JS' || fail "off changes nothing"
import fs from "node:fs";
const dir = process.argv[2];
const read = (name) => fs.readFileSync(`${dir}/scripted-${name}.json`, "utf8");
const none = read("none");
const differs = (name) => {
  const a = none.split("\n"), b = read(name).split("\n");
  const at = a.findIndex((line, index) => line !== b[index]);
  return at === -1 && a.length === b.length ? undefined : `line ${at}: ${a[at]} | ${b[at]}`;
};
if (differs("off")) { console.error(`a classification block with enabled: false changed the gateway's output (${differs("off")})`); process.exit(1); }
if (differs("offrules")) { console.error(`a full classification block that is off changed the gateway's output (${differs("offrules")})`); process.exit(1); }
const parsed = JSON.parse(none);
const allEntries = Object.values(parsed.transcripts).flat();
if (allEntries.some((entry) => "classification" in entry) || parsed.responses.some((response) => "classification" in response.body || (response.body.entry && "classification" in response.body.entry))) { console.error("off: a label or a decision was written"); process.exit(1); }
if (parsed.files.some((file) => file.includes("classification"))) { console.error(`off: classification files were written: ${parsed.files.join(", ")}`); process.exit(1); }
const first = parsed.transcripts[`${Buffer.from("agent:default:a").toString("base64url")}.jsonl`].find((entry) => entry.role === "user");
if (JSON.stringify(first.metadata.classification) !== JSON.stringify({ level: "public" })) { console.error("off: a client's metadata.classification is no longer stored as it was"); process.exit(1); }
if (!parsed.responses[2].body.entry.text.startsWith("Mock: token ghp_")) { console.error("off: a credential message is no longer answered as before"); process.exit(1); }
console.log(`no classification block, enabled: false and a full block that is off: byte-for-byte the same output (${parsed.responses.length} turns over /chat/send, /chat/inject, /v1/chat/completions and /v1/responses; ${Object.keys(parsed.transcripts).length} transcripts; the data folder)`);
JS

# Mock mode, on but invalid: every turn is refused, and the notice says an admin must fix the settings.
run_mock_gateway "invalid" '{"enabled": true, "defaultLevel": "nope"}'
URL="http://127.0.0.1:${MOCK_PORT}" node --input-type=module <<'JS' || fail "invalid config refuses"
const r = await fetch(process.env.URL + "/chat/send", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ sessionKey: "agent:default:inv", text: "hello" }) });
const body = await r.json();
if (body.classification?.outcome !== "refuse" || body.entry?.role !== "event" || !body.entry.text.includes("an admin fixes the classification settings")) { console.error(`FAIL invalid config: ${JSON.stringify(body).slice(0, 400)}`); process.exit(1); }
console.log("invalid enabled config: refused with the admin-fix notice (1)");
JS
stop_mock_gateway

# Mock mode, on: the window is built from the transcript, so entry labels hold the conversation.
run_mock_gateway "on" '{"enabled": true, "models": {"clearance": [{"match": "local/big", "level": "restricted"}, {"match": "*", "level": "internal"}]}, "outcomes": {"confidential": {"uncleared": "route", "routeTo": "local/big"}, "restricted": {"uncleared": "refuse"}}}'
URL="http://127.0.0.1:${MOCK_PORT}" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'JS' || fail "mock-mode route and refuse"
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const post = async (path, body) => { const r = await fetch(process.env.URL + path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }); return { status: r.status, body: await r.json() }; };
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
let r = await post("/chat/send", { sessionKey: "agent:default:m", text: "plain" });
if (r.body.model !== "mindstone/mock" || r.body.classification.outcome !== "allow") fail(`mock: allowed on the agent's model: ${JSON.stringify(r.body.classification)}`);
r = await post("/chat/send", { sessionKey: "agent:default:m", text: "card 4111 1111 1111 1111" });
if (r.body.model !== "local/big" || r.body.entry.metadata.model !== "local/big" || !r.body.entry.text.endsWith("so local/big answered.)")) fail(`mock: routed: ${JSON.stringify(r.body).slice(0, 400)}`);
r = await post("/chat/send", { sessionKey: "agent:default:m", text: "plain again" });
if (r.body.model !== "local/big") fail("mock: the transcript's labelled card keeps the conversation routed");
r = await post("/chat/send", { sessionKey: "agent:default:n", text: `token ${TOKEN}` });
if (r.body.classification.outcome !== "refuse" || r.body.entry.role !== "event" || r.body.entry.text.includes("ghp_")) fail(`mock: refused: ${JSON.stringify(r.body).slice(0, 400)}`);
console.log("mock-mode route and refuse passed (4)");
JS
stop_mock_gateway
echo "Classification preflight smoke test passed."

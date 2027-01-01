#!/usr/bin/env bash
# Data classification, PR 3 (#324): ticketed entry points and the backstop
# (docs/operations/DATA_CLASSIFICATION_DESIGN.md §3.1, §3.4).
#   1. units (no ports): the call scope (a forged ticket refused at runtime; a call outside any turn
#      refused; a closed turn's late call, as cache warming makes, refused; an uncleared model refused);
#      the guarded runtime (streamSimple returns an error stream, completeSimple rejects, nothing sent;
#      off changes nothing); the payload backstop; the vision describer's reason; Pi resource options;
#      memory learning and the working note skipped above clearance; CLI chat's route fits the window
#   2. the gateway on pi-session with a stub provider: a credential that entered unlabelled (an identity
#      file) is stopped by the backstop and raises the conversation; titles are routed, fall back to
#      text without a model, and a fresh conversation id for old messages still gets their level;
#      summaries are routed or refused
# Binds base+79 (gateway) and base+80 (stub). Synthetic data only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-classification-ticketed.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 79))"
STUB_PORT="$((SMOKE_PORT_BASE + 80))"
cleanup() {
  for pid in "${gateway_pid:-}" "${stub_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== Classification ticketed entry points smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
fail() { echo "FAIL: $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true; exit 1; }

mkdir -p "${TEMP_RUNTIME}/units"
MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/units" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'NODE' || fail "units"
import assert from "node:assert/strict";
import fs from "node:fs";
const root = process.env.MINDSTONE_ROOT;
const core = await import(`${root}/packages/mindstone-core/dist/index.js`);
const { guardModelRuntime } = await import(`${root}/packages/mindstone-gateway/dist/classification-runtime.js`);
const { visionModelDescriber, VisionDescribeError } = await import(`${root}/packages/mindstone-gateway/dist/turn-images.js`);
const { MemoryLearningQueue } = await import(`${root}/packages/mindstone-gateway/dist/memory-learning.js`);
const gw = await import(`${root}/packages/mindstone-gateway/dist/index.js`);
const { classificationPolicyFor, buildTurnLedger, preflightTurn, withClassificationScope, checkClassifiedModelCall, checkClassifiedPayload, setClassificationConfigSource, ClassificationCallRefusedError, backgroundClassification, classifyTurn, runMindStoneChatTurn } = core;
let count = 0;
const ok = (value, message) => { assert.ok(value, message); count += 1; };
const eq = (a, b, message) => { assert.deepEqual(a, b, message); count += 1; };
const throwsRefusal = (fn, why, message) => { assert.throws(fn, (error) => error instanceof ClassificationCallRefusedError && error.refusal.why === why, message); count += 1; };
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const on = {
  enabled: true,
  models: { clearance: [{ match: "local/big", level: "restricted" }, { match: "local/small", level: "restricted" }, { match: "local/vision", level: "internal" }, { match: "*", level: "internal" }] },
  outcomes: { confidential: { uncleared: "route", routeTo: ["local/small", "local/big"] }, restricted: { uncleared: "refuse" } },
};
const loaded = classificationPolicyFor({ classification: on });
assert.ok(!loaded.invalid, `control: the test config validates: ${JSON.stringify(loaded.invalid)}`);
const off = classificationPolicyFor(undefined);
const actor = { audience: "owner", agentId: "default", sessionKey: "agent:default:t", delegateChild: false };
const ticketFor = async (model, level = "public") => (await preflightTurn({ loaded, ledger: { level, labels: [], reasons: [], added: { level, reasons: [] } }, model, actor, purpose: "chat_reply" })).ticket;

// --- The call scope. ---
{
  const ticket = await ticketFor("openai/gpt-5");
  withClassificationScope({ loaded, ticket, level: () => "public", purpose: "chat_reply" }, () => checkClassifiedModelCall("openai/gpt-5")); count += 1;
  const forged = { destination: { kind: "model", id: "openai/gpt-5" }, level: "restricted", flow: "model_call" };
  throwsRefusal(() => withClassificationScope({ loaded, ticket: forged, level: () => "public", purpose: "chat_reply" }, () => checkClassifiedModelCall("openai/gpt-5")), "forged_ticket", "a forged `as PolicyTicket` is refused at runtime");
  const otherPolicyTicket = (await preflightTurn({ loaded: classificationPolicyFor({ classification: on }), ledger: { level: "public", labels: [], reasons: [], added: { level: "public", reasons: [] } }, model: "openai/gpt-5", actor, purpose: "chat_reply" })).ticket;
  throwsRefusal(() => withClassificationScope({ loaded, ticket: otherPolicyTicket, level: () => "public", purpose: "chat_reply" }, () => checkClassifiedModelCall("openai/gpt-5")), "forged_ticket", "a ticket minted under another policy is refused");
  const scope = { loaded, ticket, level: () => "confidential", reasons: ["payment_card"], purpose: "chat_reply" };
  throwsRefusal(() => withClassificationScope(scope, () => checkClassifiedModelCall("openai/gpt-5")), "uncleared", "a model not cleared for the scope's live level is refused (a fallback model)");
  eq(scope.refused?.model, "openai/gpt-5", "the refusal is recorded on the scope");
  withClassificationScope({ ...scope, refused: undefined }, () => checkClassifiedModelCall("local/big")); count += 1;
  const closed = { loaded, ticket, level: () => "public", purpose: "chat_reply", closed: true };
  throwsRefusal(() => withClassificationScope(closed, () => checkClassifiedModelCall("openai/gpt-5")), "closed", "a call after the turn ended (cache warming) is refused");
  setClassificationConfigSource(() => loaded);
  throwsRefusal(() => checkClassifiedModelCall("openai/gpt-5"), "no_scope", "on: a call outside any turn has no ticket and is refused");
  core.withClassificationExempt("provider_test", loaded, () => checkClassifiedModelCall("openai/gpt-5")); count += 1;
  setClassificationConfigSource(() => off);
  checkClassifiedModelCall("openai/gpt-5"); count += 1; // off: nothing is checked
  setClassificationConfigSource(undefined);
  checkClassifiedModelCall("openai/gpt-5"); count += 1;
  const invalid = classificationPolicyFor({ classification: { enabled: true, defaultLevel: "nope" } });
  throwsRefusal(() => withClassificationScope({ loaded: invalid, level: () => "public", purpose: "chat_reply" }, () => checkClassifiedModelCall("x/y")), "uncleared", "an invalid enabled block sends nothing");
}

// --- The guarded runtime. ---
{
  const sent = [];
  const fake = {
    secret: 42,
    completeSimple(model, context) { sent.push(["complete", `${model.provider}/${model.id}`]); return Promise.resolve({ stopReason: "stop", content: [{ type: "text", text: "hi" }] }); },
    streamSimple(model) { sent.push(["stream", `${model.provider}/${model.id}`]); return { async *[Symbol.asyncIterator]() {}, result: async () => ({ stopReason: "stop" }) }; },
    complete(model) { sent.push(["complete2", `${model.provider}/${model.id}`]); return Promise.resolve({ stopReason: "stop" }); },
    stream(model) { sent.push(["stream2", `${model.provider}/${model.id}`]); return { async *[Symbol.asyncIterator]() {}, result: async () => ({ stopReason: "stop" }) }; },
    streamDeferred(model) { sent.push(["deferred", `${model.provider}/${model.id}`]); return { async *[Symbol.asyncIterator]() {}, result: async () => ({ stopReason: "stop" }) }; },
  };
  const runtime = guardModelRuntime(fake);
  ok(guardModelRuntime(runtime) === runtime && runtime.secret === 42, "wrapping twice is a no-op; other members pass through");
  const model = { provider: "openai", id: "gpt-5", api: "openai-completions" };
  setClassificationConfigSource(() => loaded);
  const stream = runtime.streamSimple(model, {});
  const events = []; for await (const event of stream) events.push(event);
  eq([events.length, events[0].type, (await stream.result()).stopReason, sent.length], [1, "error", "error", 0], "a streamSimple without a ticket (cache warming on) ends in an error and sends nothing");
  const refusedMessage = (await stream.result()).errorMessage;
  ok(!/\d/.test(refusedMessage) && core.isClassificationRefusal(new Error(`x: ${refusedMessage}`)), "the refusal's message has no digits (Pi never retries it) and is recognised as a refusal");
  ok(!core.isClassificationRefusal(new Error("500 server error")), "an ordinary failure isn't a refusal");
  await assert.rejects(runtime.complete(model, {}), ClassificationCallRefusedError); count += 1;
  eq([(await runtime.stream(model, {}).result()).stopReason, (await runtime.streamDeferred(model, {}).result()).stopReason, sent.length], ["error", "error", 0], "complete, stream and streamDeferred are guarded too");
  await assert.rejects(runtime.completeSimple(model, {}), ClassificationCallRefusedError); count += 1;
  eq(sent.length, 0, "a completeSimple without a ticket sends nothing");
  const ticket = await ticketFor("openai/gpt-5");
  await withClassificationScope({ loaded, ticket, level: () => "public", purpose: "chat_reply" }, () => runtime.completeSimple(model, {}));
  eq(sent, [["complete", "openai/gpt-5"]], "inside a turn's scope the call goes through");
  setClassificationConfigSource(() => off);
  runtime.streamSimple(model, {}); await runtime.completeSimple(model, {});
  await runtime.complete(model, {}); runtime.stream(model, {});
  eq(sent.length, 5, "off: the runtime behaves exactly as before");
  setClassificationConfigSource(undefined);
}

// --- The payload backstop. ---
{
  const ticket = await ticketFor("openai/gpt-5");
  const scope = { loaded, ticket, level: () => "public", purpose: "chat_reply" };
  eq(withClassificationScope(scope, () => checkClassifiedPayload("openai/gpt-5", { messages: [{ role: "user", content: "hello" }] })), undefined, "a clean payload passes");
  const refusal = withClassificationScope(scope, () => checkClassifiedPayload("openai/gpt-5", { messages: [{ role: "tool", content: `out:\n${TOKEN}\n` }] }));
  eq([refusal?.why, refusal?.level, refusal?.reasons], ["payload", "restricted", ["credential"]], "a credential anywhere in the request is caught against the model actually called");
  eq(withClassificationScope(scope, () => checkClassifiedPayload("local/big", { messages: [{ role: "tool", content: TOKEN }] })), undefined, "a model cleared for it passes");
  eq(withClassificationScope(scope, () => checkClassifiedPayload("openai/gpt-5", { messages: [{ role: "tool", content: `progress 100%\r${TOKEN}` }] }))?.why, "payload", "a token right after a carriage return is still found (each string scanned as itself)");
  eq(checkClassifiedPayload("openai/gpt-5", { messages: [{ content: TOKEN }] }), undefined, "outside a scope (off) the backstop reads nothing");
}

// --- The vision describer (M9): the image's note says why. ---
{
  const vision = { provider: "local", id: "vision", input: ["text", "image"] };
  const registry = { find: () => vision, getAvailable: () => [vision], hasConfiguredAuth: () => true };
  const calls = [];
  const runtime = guardModelRuntime({ completeSimple: async () => { calls.push(1); return { stopReason: "stop", content: [{ type: "text", text: "a cat" }] }; } });
  const describe = visionModelDescriber({ runtime, registry, visionModel: "local/vision" });
  const image = { type: "image", data: "aGk=", mimeType: "image/png" };
  const scope = { loaded, ticket: await ticketFor("local/big", "confidential"), level: () => "confidential", purpose: "chat_reply" };
  await assert.rejects(withClassificationScope(scope, () => describe(image)), (error) => error instanceof VisionDescribeError && /isn't cleared/.test(error.message)); count += 1;
  eq([calls.length, scope.refused], [0, undefined], "the vision model isn't sent the image, and the turn isn't blamed for it");
  const internal = { loaded, ticket: await ticketFor("local/big", "internal"), level: () => "internal", purpose: "chat_reply" };
  eq(await withClassificationScope(internal, () => describe(image)), "a cat", "a vision model cleared for the level describes it");
}

// --- A request that can't be read isn't sent. ---
{
  const cyclic = {}; cyclic.self = cyclic;
  const scope = { loaded, ticket: await ticketFor("openai/gpt-5"), level: () => "public", purpose: "chat_reply" };
  eq(withClassificationScope(scope, () => checkClassifiedPayload("openai/gpt-5", cyclic))?.why, "payload", "an unreadable payload is stopped (fail closed)");
}

// --- Pi resources when on. ---
{
  const offOptions = gw.piSessionRunnerOptions({ routing: { mode: "pi-session", pi: { additionalExtensionPaths: ["/x.ts"] } } }, "owner");
  eq([offOptions.noDiscoveredExtensions, offOptions.additionalExtensionPaths, offOptions.noContextFiles], [undefined, ["/x.ts"], undefined], "off: Pi's resources as configured");
  const onOptions = gw.piSessionRunnerOptions({ routing: { mode: "pi-session", pi: { additionalExtensionPaths: ["/x.ts"], noContextFiles: false } }, classification: on }, "owner");
  eq([onOptions.noDiscoveredExtensions, onOptions.additionalExtensionPaths, onOptions.noContextFiles], [true, [], true], "on: no discovered extensions and no context files, even for the owner");
}

// --- Background jobs (M8, M11). ---
{
  const ledger = (level) => ({ loaded, ledger: { level, labels: [], reasons: [], added: { level, reasons: [] } }, fullLedger: { level, labels: [], reasons: [], added: { level, reasons: [] } }, outcome: { outcome: "allow" }, history: "transcript", actor, rewindRequired: false });
  eq(backgroundClassification({ classified: undefined, models: ["x/y"], purpose: "memory_decision", sessionKey: "s", memoryCap: true }), {}, "off: nothing");
  ok(backgroundClassification({ classified: ledger("restricted"), models: ["local/big"], purpose: "memory_decision", sessionKey: "s", memoryCap: true }).skip?.includes("above what memory keeps"), "above memory.maxLevel: skipped");
  ok(backgroundClassification({ classified: ledger("confidential"), models: ["stub/d", "openai/gpt-5"], purpose: "memory_decision", sessionKey: "s", memoryCap: true }).skip?.includes("isn't cleared for Confidential"), "a decision model or writer not cleared: skipped");
  const cleared = backgroundClassification({ classified: ledger("internal"), models: ["stub/d", "openai/gpt-5"], purpose: "memory_decision", sessionKey: "s", memoryCap: true });
  ok(!cleared.skip && cleared.scope?.level() === "internal", "cleared: the job's calls run in a scope at the turn's level");
  // The queue records the skip and asks no model.
  const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
  core.upsertIsolatedProvider(agentDir, "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "x" });
  const config = { routing: { backgroundDecisionModel: "stub/d", pi: { agentDir } }, memory: { implicitLearning: { enabled: true } } };
  ok(core.memoryLearningSettings(config).on, "control: learning is on in this config");
  const events = []; let decided = 0, called = 0;
  const queue = new MemoryLearningQueue({ digestStatus: async () => ({ state: "measured" }), decide: async () => { decided += 1; throw new Error("no"); }, call: async () => { called += 1; throw new Error("no"); }, appendEvent: (event) => events.push(event), indexWritten: () => {}, liveConfig: () => config });
  const entry = (role, text) => ({ id: role, timestamp: "t", sessionKey: "s", agentId: "default", role, text });
  queue.enqueue({ config, sessionKey: "s", agentId: "default", runId: "r", userEntry: entry("user", "x"), assistantEntry: entry("assistant", "y"), recalledMemoryIds: [], classification: { skip: "stub/d isn't cleared for Confidential data" } });
  await queue.idle();
  eq([decided, called, events.at(-1)?.metadata.outcome], [0, 0, "skipped_classification"], "a learning job above clearance is recorded as skipped_classification and nothing is sent");
  // A refusal at call time (classification turned on after the job was queued) is a skip, not a failure that pauses learning.
  const refusingQueue = new MemoryLearningQueue({ digestStatus: async () => ({ state: "measured" }), decide: async () => { throw new ClassificationCallRefusedError({ model: "stub/d", level: "restricted", reasons: [], why: "no_scope" }); }, call: async () => { throw new Error("no"); }, appendEvent: (event) => events.push(event), indexWritten: () => {}, liveConfig: () => config });
  refusingQueue.enqueue({ config, sessionKey: "s", agentId: "default", runId: "r2", userEntry: entry("user", "x"), assistantEntry: entry("assistant", "y"), recalledMemoryIds: [] });
  await refusingQueue.idle();
  eq(events.at(-1)?.metadata.outcome, "skipped_classification", "a refused decision call is recorded as skipped_classification (no pause)");
}

// --- The route note is the runtime's: a model reading earlier replies never sees it. ---
{
  const note = core.classificationNoticeText(loaded.policy, { outcome: "route", model: "local/big", requestedModel: "openai/gpt-5", level: "confidential", reasons: [], ruleId: "x", ticket: undefined }, "console");
  eq(core.stripGatewayNotes(`The answer.\n\n${note}`), "The answer.", "the route note is taken out of a stored reply before a model reads it");
  eq(core.stripGatewayNotes("(This conversation holds a lot of history.) More text."), "(This conversation holds a lot of history.) More text.", "a paragraph that only starts the same way is left whole");
  eq(core.stripGatewayNotes("Done.\n\n(This conversation holds 12 messages so far.)"), "Done.\n\n(This conversation holds 12 messages so far.)", "a model's own closing paragraph in that shape is left too (only the whole template is the note)");
}

// --- CLI chat: a route target must be listed and fit the window. ---
{
  const calls = [];
  const provider = { id: "pi", listModels: async () => [{ id: "local/small", provider: "local", contextWindowTokens: 8 }, { id: "local/big", provider: "local", contextWindowTokens: 1000000 }], async completeChat(request) { calls.push(request.model.id); return { role: "assistant", text: "ok", model: request.model }; } };
  const result = await runMindStoneChatTurn({ agentId: "default", sessionKey: "agent:default:cli-fit", message: "card 4111 1111 1111 1111 and a long enough message to overflow a tiny window", config: { routing: { mode: "mock" }, classification: on }, provider, model: { id: "openai/gpt-5", provider: "pi", contextWindowTokens: 128000 } });
  eq([result.classification.outcome, calls.at(-1)], ["route", "local/big"], "CLI chat skips a route target whose window doesn't fit");
  const unlisted = { ...provider, listModels: async () => [{ id: "local/big", provider: "local" }] };
  const onUnlisted = { ...on, outcomes: { confidential: { uncleared: "route", routeTo: ["local/small", "local/big"] }, restricted: { uncleared: "refuse" } } };
  const second = await runMindStoneChatTurn({ agentId: "default", sessionKey: "agent:default:cli-unlisted", message: "card 4111 1111 1111 1111", config: { routing: { mode: "mock" }, classification: onUnlisted }, provider: unlisted, model: { id: "openai/gpt-5", provider: "pi", contextWindowTokens: 128000 } });
  eq(second.model, "local/big", "and one the provider doesn't list");
}
// --- A refusal Pi swallowed never mislabels a later, unrelated failure. ---
{
  const swallowing = { id: "fake", listModels: async () => [], async completeChat(request) {
    let refusedHere = false;
    try { checkClassifiedModelCall("unlisted/uncleared-compaction-model"); } catch { refusedHere = true; /* swallowed, as Pi does a threshold compaction */ }
    if (!refusedHere) throw new Error("control: the swallowed call should have been refused");
    throw new Error("the provider returned 500");
  } };
  const openOn = { ...on, models: { clearance: [{ match: "local/big", level: "restricted" }, { match: "local/small", level: "restricted" }, { match: "unlisted/*", level: "public" }, { match: "*", level: "internal" }] } };
  await assert.rejects(runMindStoneChatTurn({ agentId: "default", sessionKey: "agent:default:swallowed", message: "card 4111 1111 1111 1111", config: { routing: { mode: "mock" }, classification: openOn }, provider: swallowing, model: { id: "openai/gpt-5", provider: "fake", contextWindowTokens: 128000 } }), /returned 500/); count += 1;
}
console.log(`classification ticketed unit assertions passed (${count})`);
NODE

# --- 2. The gateway on pi-session with a stub provider. ---
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}/gw"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/stub-pi-agent"
mkdir -p "${MINDSTONE_AGENT_RUNTIME_DIR}"
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
mkdir -p "${PI_CODING_AGENT_DIR}" "${MINDSTONE_AGENT_RUNTIME_DIR}/work"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
: > "${STUB_LOG}"
WORK="${MINDSTONE_AGENT_RUNTIME_DIR}/work" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "none"}
gw.setdefault("http", {})["chatCompletions"] = {"enabled": True}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": os.environ["PI_CODING_AGENT_DIR"], "builtinTools": [], "noExtensions": True, "noSkills": True}}
c.setdefault("agents", {}).setdefault("default", {})["defaultModel"] = "stub/m1"
c["workspace"] = {"root": os.environ["WORK"]}
c["memory"] = {**c.get("memory", {}), "autoRecall": False}
c["classification"] = {
  "enabled": True,
  "models": {"clearance": [{"match": "stub/m2", "level": "restricted"}, {"match": "*", "level": "internal"}]},
  "outcomes": {"confidential": {"uncleared": "route", "routeTo": "stub/m2"}, "restricted": {"uncleared": "refuse"}},
}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
STUB_CTL="${TEMP_RUNTIME}/stub.ctl"
echo '{}' >"${STUB_CTL}"
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" STUB_CTL="${STUB_CTL}" node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = ""; req.on("data", (c) => { raw += c; }); req.on("end", () => {
    let body = {}; try { body = JSON.parse(raw); } catch {}
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ model: body.model, all: JSON.stringify(body.messages || []) }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c", object: "chat.completion.chunk", created: 1, model: body.model, choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    let ctl = {}; try { ctl = JSON.parse(fs.readFileSync(process.env.STUB_CTL, "utf8")); } catch {}
    res.writeHead(200, { "content-type": "text/event-stream" });
    // A first round that writes text holding a credential and calls a tool: the next round carries it.
    const toolRounds = (body.messages || []).filter((m) => m.role === "tool").length;
    if (ctl.textThenTool && toolRounds === 0) {
      res.write(chunk({ role: "assistant", content: "Looking it up. The key is " + ctl.textThenTool }, null));
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "no_such_tool", arguments: "{}" } }] }, null));
      res.write(chunk({}, "tool_calls")); res.end("data: [DONE]\n\n"); return;
    }
    res.write(chunk({ role: "assistant", content: "Title from " + body.model }, null)); res.write(chunk({}, "stop")); res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!
STUB_PORT="${STUB_PORT}" node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.PI_CODING_AGENT_DIR, "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }, { id: "m2" }] }, { replace: true });
if (!r.wrote) process.exit(1);'
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done

URL="http://127.0.0.1:${GATEWAY_PORT}" STUB_LOG="${STUB_LOG}" MINDSTONE_ROOT="${PROJECT_ROOT}" node --input-type=module <<'JS' || fail "the gateway (see above)"
import fs from "node:fs";
const core = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-core/dist/index.js`);
const gw = await import(`${process.env.MINDSTONE_ROOT}/packages/mindstone-gateway/dist/index.js`);
const paths = core.runtimePathsFromEnv();
let count = 0;
const fail = (message) => { console.error("FAIL " + message); process.exit(1); };
const check = (value, message) => { if (!value) fail(message); count += 1; };
const same = (a, b, message) => { if (JSON.stringify(a) !== JSON.stringify(b)) fail(`${message}: ${JSON.stringify(a)} != ${JSON.stringify(b)}`); count += 1; };
const TOKEN = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
const CARD = "4111 1111 1111 1111";
const calls = () => fs.readFileSync(process.env.STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const events = () => { const f = core.classificationEventsPath(); return fs.existsSync(f) ? fs.readFileSync(f, "utf8").trim().split("\n").map((l) => JSON.parse(l)) : []; };
const post = async (conversation, body, headers = {}) => {
  const r = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-user", "x-mindstone-user-role": "admin", ...(conversation ? { "x-mindstone-conversation-id": conversation } : {}), ...headers }, body: JSON.stringify(body), signal: AbortSignal.timeout(120000) });
  return { status: r.status, body: await r.json().catch(() => ({})) };
};
const turn = async (conversation, messages) => { const r = await post(conversation, { model: "mindstone/default", messages }); return { ...r, reply: r.body.choices?.[0]?.message?.content ?? "" }; };
const title = (conversation, messages) => post(conversation, { model: "mindstone/title", messages });
const summary = (conversation, messages) => post(conversation, { model: "mindstone/summary", messages });
const U = (content) => ({ role: "user", content });

// The backstop (M3): a credential that entered the prompt unlabelled (an identity file) stops the request.
{
  const identity = `${paths.dataDir}/agents/default/IDENTITY.md`;
  const original = fs.readFileSync(identity, "utf8");
  fs.writeFileSync(identity, `${original}\nDeploy key for reference: ${TOKEN}\n`);
  try {
    const before = calls().length;
    const t = await turn("c-backstop", [U("hello")]);
    same(calls().length, before, "backstop: nothing reached the provider");
    check(t.reply.startsWith("Not sent.") && t.reply.includes("credential") && !t.reply.includes("ghp_"), `backstop: a notice, not the model's reply: ${t.reply}`);
    check(events().some((event) => event.ruleId === "backstop.payload" && event.outcome === "refuse" && event.reasons.includes("credential")), "backstop: its event is written");
    const sidecar = core.readConversationSidecar(gw.consoleConversationSessionKey("smoke-user", "c-backstop")).sidecar;
    check(sidecar?.raises.some((raise) => raise.level === "restricted"), "backstop: the conversation is raised");
  } finally {
    fs.writeFileSync(identity, original);
  }
  const next = await turn("c-backstop", [U("hello"), { role: "assistant", content: "x" }, U("again")]);
  check(next.reply.startsWith("Not sent.") && next.body.mindstone.classification.outcome === "refuse", "the next turn is refused at preflight, with a notice (no second abort)");
}

// A refusal after the model already wrote text (round 2 carries round 1's credential): the turn ends as
// refused, not with round 1's text as the answer.
{
  fs.writeFileSync(`${process.env.STUB_LOG}`.replace("stub.log", "stub.ctl"), JSON.stringify({ textThenTool: TOKEN }));
  try {
    const before = calls().length;
    const t = await turn("c-midturn", [U("please look it up")]);
    same(calls().length, before + 1, "mid-turn: only the first round reached the provider");
    check(t.reply.startsWith("Not sent.") && !t.reply.includes("Looking it up") && !t.reply.includes("ghp_"), `mid-turn: a refusal notice, not round 1's text: ${t.reply}`);
    check(events().some((event) => event.ruleId === "backstop.payload" && event.outcome === "refuse"), "mid-turn: the refusal is recorded");
    check(core.readConversationSidecar(gw.consoleConversationSessionKey("smoke-user", "c-midturn")).sidecar?.raises.some((raise) => raise.level === "restricted"), "mid-turn: the conversation is raised");
  } finally {
    fs.writeFileSync(`${process.env.STUB_LOG}`.replace("stub.log", "stub.ctl"), "{}");
  }
}

// The same refusal streamed: the text round 1 wrote is already on the client's screen, so the stream ends
// there, saying the reply stopped, instead of going on as if the turn had finished (#551).
{
  fs.writeFileSync(`${process.env.STUB_LOG}`.replace("stub.log", "stub.ctl"), JSON.stringify({ textThenTool: TOKEN }));
  try {
    const before = calls().length;
    const r = await fetch(process.env.URL + "/v1/chat/completions", { method: "POST", headers: { "content-type": "application/json", "x-mindstone-user-id": "smoke-user", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "c-midturn-stream" }, body: JSON.stringify({ model: "mindstone/default", stream: true, messages: [U("please look it up again")] }), signal: AbortSignal.timeout(120000) });
    const raw = await r.text();
    const frames = raw.split("\n\n").filter((frame) => frame.startsWith("data: {")).map((frame) => JSON.parse(frame.slice("data: ".length)).choices[0]);
    const text = frames.map((choice) => choice.delta?.content ?? "").join("");
    same(calls().length, before + 1, "mid-turn streamed: only the first round reached the provider");
    check(r.status === 200 && /text\/event-stream/.test(r.headers.get("content-type") ?? ""), `mid-turn streamed: not a 200 event stream (${r.status})`);
    check(text.startsWith("Looking it up."), `mid-turn streamed: round 1 text is shown: ${JSON.stringify(text)}`);
    check(/\[The reply stopped here: [^\]]+\]$/.test(text.trimEnd()), `mid-turn streamed: the stream says the reply stopped: ${JSON.stringify(text.slice(-200))}`);
    check(!text.includes("Not sent."), "mid-turn streamed: a whole refusal notice is not shown as the reply");
    check(frames.at(-1)?.finish_reason === "stop" && raw.trimEnd().endsWith("data: [DONE]"), "mid-turn streamed: it ends on the stop chunk and [DONE]");
    check(events().some((event) => event.ruleId === "backstop.payload" && event.outcome === "refuse"), "mid-turn streamed: the refusal is recorded too");
  } finally {
    fs.writeFileSync(`${process.env.STUB_LOG}`.replace("stub.log", "stub.ctl"), "{}");
  }
}

// Titles (M6): routed for a Confidential conversation; refused ones get a title without a model.
{
  const conf = [U(`my card is ${CARD}`)];
  const t = await turn("c-title", conf);
  same(calls().at(-1).model, "m2", "control: the Confidential turn ran on the cleared model");
  let r = await title("c-title", [...conf, { role: "assistant", content: t.reply }]);
  same([r.status, calls().at(-1).model], [200, "m2"], "a title for a Confidential conversation is written by the cleared model");
  // A fresh conversation id for old messages: their level comes from the content index. The message
  // holds nothing a detector finds; it is Confidential by the user's pick.
  const picked = [U("the quarterly plan for the merger")];
  const pickedTurn = await post("c-picked", { model: "mindstone/default", messages: picked, mindstone: { classification: "confidential" } });
  same(calls().at(-1).model, "m2", "control: the picked-Confidential turn ran on the cleared model");
  r = await title("c-fresh", [...picked, { role: "assistant", content: pickedTurn.body.choices?.[0]?.message?.content ?? "" }]);
  same([r.status, calls().at(-1).model], [200, "m2"], "a fresh conversation id for old messages still gets their level");
  const before = calls().length;
  r = await title("c-secret", [U(`deploy with ${TOKEN} today please`)]);
  const text = r.body.choices?.[0]?.message?.content ?? "";
  same([r.status, calls().length], [200, before], "a Restricted title asks no model");
  check(text.length > 0 && !text.includes("ghp_") && text.includes("[credential]"), `the title is made without a model, the credential masked: ${text}`);
  check(events().some((event) => event.purpose === "title" && event.outcome === "refuse"), "the title refusal is recorded");
  // No conversation named (a bare call): the top level, so no model.
  const bare = calls().length;
  r = await post(undefined, { model: "mindstone/title", messages: [U("plain words")] }, { "x-mindstone-user-role": "" });
  same(calls().length, bare, "a title with no conversation named is judged at the top level: no model");
}

// Summaries (M7): routed, or refused with a notice.
{
  const conf = [U(`card ${CARD} again`)];
  await turn("c-sum", conf);
  let r = await summary("c-sum", conf);
  same([r.status, calls().at(-1).model], [200, "m2"], "a Confidential summary is written by the cleared model");
  const before = calls().length;
  r = await summary("c-sum-secret", [U(`token ${TOKEN}`)]);
  same([r.status, r.body.error?.code, calls().length], [409, "classification_refused", before], "a Restricted summary is refused, with no model asked");
  check(r.body.error.message.startsWith("Not sent.") && !r.body.error.message.includes("ghp_"), "with the notice");
}
console.log(`classification ticketed gateway assertions passed (${count})`);
JS
echo "Classification ticketed entry points smoke test passed."

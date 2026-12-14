#!/usr/bin/env node
// Checks for the provider-quota smoke (#582). Phases:
//   PHASE=unit       the recognition and the texts, read from the built core
//   PHASE=surfaces   every chat entry point, against a stub provider that refuses the turn with a 429
//   PHASE=connector  a Telegram message to the stub Bot API, answered with the refusal in the conversation
// Each check prints FAIL[name]: why on failure, and the last line is CHECKS_DONE phase=<phase> count=N.
// MINDSTONE_SMOKE_SHOW_ONLY=1 prints what was observed and checks nothing.

import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const BASE = process.env.URL ?? "";
const STUB = process.env.STUB_URL ?? "";
const RUNTIME = process.env.MINDSTONE_AGENT_RUNTIME_DIR ?? "";
const SHOW_ONLY = process.env.MINDSTONE_SMOKE_SHOW_ONLY === "1";
const PHASE = process.env.PHASE ?? "unit";
const STUB_LOG = join(RUNTIME, "stub-provider.log");

let checks = 0;
let failed = 0;

function check(name, ok, detail) {
  checks += 1;
  if (ok) return;
  failed += 1;
  console.error(`FAIL[${name}]: ${detail}`);
}

function eq(name, got, want) {
  check(name, got === want, `expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
}

function observe(name, value) {
  if (SHOW_ONLY) console.log(`OBSERVED ${name}: ${typeof value === "string" ? value : JSON.stringify(value)}`);
}

/** The two texts, spelled out here as the issue spells them: a change to either fails the smoke. */
const USER_TEXT = "The AI service for this agent is over its usage limit right now. Try again later, or ask your Admin.";
const adminText = (kind) =>
  `The model provider stub refused m1: the account is out of quota${kind === "unknown" ? "" : ` (${kind} limit)`}. Add credits, wait for the limit to reset, or switch to another model or account.`;

const ADMIN = { "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" };
const USER = { "x-mindstone-user-role": "user", "x-mindstone-user-id": "smoke-user" };

function stubCalls() {
  try {
    return readFileSync(STUB_LOG, "utf8").split("\n").filter((line) => line.trim() !== "").length;
  } catch {
    return 0;
  }
}

function logText() {
  try {
    return readFileSync(join(RUNTIME, "gateway.log"), "utf8");
  } catch {
    return "";
  }
}

/** Every file under the runtime the smoke's own stub log aside. */
function allRuntimeFiles(dir = RUNTIME, found = []) {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const info = statSync(path);
    if (info.isDirectory()) allRuntimeFiles(path, found);
    else if (path !== STUB_LOG) found.push(path);
  }
  return found;
}

/**
 * The files a turn or a connector wrote: everything under the runtime except Pi's own session store. Pi keeps
 * the failed call's message there, as it does for every failed call before #582, so it holds what the provider
 * said by design; what #582 answers, stores and logs is below.
 */
function runtimeFiles() {
  return allRuntimeFiles().filter((path) => !path.includes("/pi-sessions/"));
}

/** The transcript entries a turn appended to: the install's own transcript, never Pi's session store. */
function transcriptEntries() {
  const entries = [];
  for (const path of runtimeFiles()) {
    if (!path.endsWith(".jsonl") || !path.startsWith(join(RUNTIME, "mindstone"))) continue;
    for (const line of readFileSync(path, "utf8").split("\n")) {
      if (!line.trim()) continue;
      try {
        const parsed = JSON.parse(line);
        if (parsed && typeof parsed === "object" && typeof parsed.role === "string") entries.push(parsed);
      } catch {
        // A row that isn't an entry (the admin audit, say).
      }
    }
  }
  return entries;
}

const quotaEvents = () => transcriptEntries().filter((entry) => entry.metadata?.event === "provider_quota");

async function request(path, body, headers = {}) {
  const response = await fetch(`${BASE}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(120000),
  });
  const text = await response.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    json = undefined;
  }
  return { status: response.status, headers: response.headers, text, json };
}

if (PHASE === "unit") {
  const core = await import("../packages/mindstone-core/dist/index.js");
  const { providerQuotaKind, providerQuotaText, PROVIDER_QUOTA_USER_TEXT, PROVIDER_QUOTA_CODE, PROVIDER_QUOTA_STATUS } = core;

  // The captured Ollama Cloud answer, and the OpenAI error code: recognized, in each shape Pi composes its
  // failure text in. Pi hands a JSON body on as it is, or as the `error` object the OpenAI SDK keeps out of it,
  // and folds a message it cannot parse into the text itself.
  const weeklyBody = '{"error":{"message":"you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys"}}';
  const weeklyInner = '{"message":"you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys"}';
  const sessionBody = '{"error":{"message":"you (a@b.invalid) have reached your session usage limit, add usage credits: https://example.invalid/keys"}}';
  const openAiBody = '{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","param":null,"code":"insufficient_quota"}}';
  const openAiInner = '{"message":"You exceeded your current quota","type":"insufficient_quota","param":null,"code":"insufficient_quota"}';
  const recognized = [
    ["weekly, as the turn's error text", `429: ${weeklyBody}`, "weekly"],
    ["weekly, behind a provider name", `ollama (429): ${weeklyBody}`, "weekly"],
    ["weekly, as the gateway's own failure text", `the model call failed: 429: ${weeklyBody}`, "weekly"],
    ["weekly, as the SDK keeps the body's error", `the model call failed: 429: ${weeklyInner}`, "weekly"],
    ["weekly, with the provider's suffix after the body", `the model call failed: 429: ${weeklyBody}\n{"status":429}`, "weekly"],
    ["weekly, folded into the text with no body", "the model call failed: 429 you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys", "weekly"],
    ["session", `the model call failed: 429: ${sessionBody}`, "session"],
    ["openai insufficient_quota", `the model call failed: 429: ${openAiBody}`, "unknown"],
    ["openai insufficient_quota, as the SDK keeps it", `the model call failed: 429: ${openAiInner}`, "unknown"],
  ];
  for (const [label, text, kind] of recognized) eq(`unit recognized ${label}`, providerQuotaKind(text), kind);

  // Anything else is the failed model call it was: another 429 body, a body Pi could not read, the same body on
  // another status, or a message that names no captured shape.
  const notRecognized = [
    ["a 429 with another body", 'the model call failed: 429: {"error":{"message":"too many requests"}}'],
    ["a 429 with no body", "the model call failed: 429 status code (no body)"],
    ["a 429 with no detail", "the model call failed: no detail was given"],
    ["a 500 with the quota body", `the model call failed: 500: ${weeklyBody}`],
    ["a 400 with insufficient_quota", `the model call failed: 400: ${openAiInner}`],
    ["a message naming the limit on a 500", "the model call failed: 500: you have reached your weekly usage limit"],
    ["another limit's words", "the model call failed: 429: you have reached your monthly usage limit"],
  ];
  for (const [label, text] of notRecognized) eq(`unit not recognized ${label}`, providerQuotaKind(text), undefined);

  eq("unit status", PROVIDER_QUOTA_STATUS, 429);
  eq("unit code", PROVIDER_QUOTA_CODE, "provider_quota");
  eq("unit user text", PROVIDER_QUOTA_USER_TEXT, USER_TEXT);
  const refusal = { provider: "ollama", model: "glm-5.3:cloud", kind: "weekly" };
  eq(
    "unit admin text",
    providerQuotaText("owner", refusal),
    "The model provider ollama refused glm-5.3:cloud: the account is out of quota (weekly limit). Add credits, wait for the limit to reset, or switch to another model or account.",
  );
  eq(
    "unit admin text, kind unknown",
    providerQuotaText("owner", { ...refusal, kind: "unknown" }),
    "The model provider ollama refused glm-5.3:cloud: the account is out of quota. Add credits, wait for the limit to reset, or switch to another model or account.",
  );
  for (const audience of ["non_owner", "tenant", "agent_owner"]) eq(`unit ${audience} text`, providerQuotaText(audience, refusal), USER_TEXT);
  eq("unit admin text says Admin nowhere", providerQuotaText("owner", refusal).includes("Admin"), false);
  eq("unit user text says owner", /owner/i.test(USER_TEXT), false);
}

if (PHASE === "surfaces") {
  let refusedTurns = 0;
  const bodies = [];
  const surfaces = {};
  const refuse = (surface) => {
    refusedTurns += 1;
    surfaces[surface] = (surfaces[surface] ?? 0) + 1;
  };

  /**
   * One refused turn on one entry point: one model request and no more, a 429, the code and the asker's text.
   * The OpenAI-shaped entry points answer `{error: {code, type, message}}`; the gateway's own answer flat fields.
   */
  async function refused(name, surface, path, body, headers, text, { flat = false } = {}) {
    const before = stubCalls();
    const response = await request(path, body, headers);
    bodies.push(response.text);
    refuse(surface);
    const calls = stubCalls() - before;
    observe(`turn ${name}`, { status: response.status, calls, text: response.text.slice(0, 400) });
    const answer = flat ? { code: response.json?.code, type: response.json?.type, message: response.json?.error } : { code: response.json?.error?.code, type: response.json?.error?.type, message: response.json?.error?.message };
    check(`calls ${name}`, calls === 1, `the provider was called ${calls} time(s) for one refused turn; a refusal is never retried`);
    eq(`status ${name}`, response.status, 429);
    eq(`code ${name}`, answer.code, "provider_quota");
    eq(`type ${name}`, answer.type, "provider_quota");
    eq(`text ${name}`, answer.message, text);
    check(`no retry-after ${name}`, !response.headers.get("retry-after"), "a provider_quota answer sent a Retry-After header the provider didn't send");
    return response;
  }

  // Every entry point that answers a chat turn, for an Admin (the owner) and for a User. The Console asks chat
  // completions with the user's role forwarded, and shows any non-2xx answer as a model provider failure, so its
  // turn is covered below; a client that sends no role header is the operator's own, and is refused with the 429.
  await refused("chat completions", "openai-chat-completions", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "hello" }] }, { "x-mindstone-conversation-id": "smoke-cc" }, adminText("weekly"));
  await refused("responses, admin", "openai-responses", "/v1/responses", { model: "mindstone/default", input: "hello" }, { ...ADMIN, "x-mindstone-conversation-id": "smoke-responses" }, adminText("weekly"));
  await refused("responses, user", "openai-responses", "/v1/responses", { model: "mindstone/default", input: "hello" }, { ...USER, "x-mindstone-conversation-id": "smoke-responses-user" }, USER_TEXT);
  await refused("rest chat/send", "gateway-rest", "/chat/send", { text: "hello", sessionKey: "smoke-rest" }, {}, adminText("weekly"), { flat: true });
  const scopedRun = await refused("agent runs, app scope", "gateway-app-engine", "/agents/default/runs", { input: "hello", appId: "app-smoke" }, {}, USER_TEXT, { flat: true });
  {
    // A scoped run is told nothing about the provider, the model or the limit, and gets no transcript entry. The
    // refusal's own field would name all three, and the owner's answer is the only one that may.
    observe("agent runs, app scope: the answer's fields", { status: scopedRun.status, fields: Object.keys(scopedRun.json ?? {}), text: scopedRun.text.slice(0, 400) });
    check("agent runs, app scope: no providerQuota", !("providerQuota" in (scopedRun.json ?? {})), "a scoped run's answer carried the refusal's own fields (which provider, model and limit)");
    check("agent runs, app scope: no entry or reason", !("entry" in (scopedRun.json ?? {})) && !("reason" in (scopedRun.json ?? {})), "a scoped run's answer carried the turn's entry or the failure's reason");
    check("agent runs, app scope: no provider, model or limit", !/stub|m1|weekly|session limit|"kind"/i.test(scopedRun.text), `a scoped run's answer named the provider, the model or the limit: ${scopedRun.text.slice(0, 300)}`);
  }

  // The RPC answers the rpc shape: the code, the text, and the message and the turn's own event.
  for (const [name, sessionKey] of [["rpc chat.send", "smoke-rpc"], ["rpc chat.send again", "smoke-rpc-2"]]) {
    const before = stubCalls();
    const rpc = await request("/rpc", { id: name, method: "chat.send", params: { agentId: "default", text: "hello", sessionKey } });
    bodies.push(rpc.text);
    refuse("gateway-rpc");
    observe(`turn ${name}`, { status: rpc.status, calls: stubCalls() - before, text: rpc.text.slice(0, 400) });
    eq(`calls ${name}`, stubCalls() - before, 1);
    eq(`status ${name}`, rpc.status, 429);
    eq(`ok ${name}`, rpc.json?.ok, false);
    eq(`code ${name}`, rpc.json?.error?.code, "provider_quota");
    eq(`text ${name}`, rpc.json?.error?.message, adminText("weekly"));
    check(`entries ${name}`, Array.isArray(rpc.json?.entries) && rpc.json.entries.length === 2, `an RPC refusal should answer with the message and the turn's own event, got ${JSON.stringify(rpc.json?.entries?.length)} entry(ies)`);
  }

  // The Console asks chat completions with the user's role forwarded, and shows any non-2xx answer as a model
  // provider failure: the refusal is the assistant's reply in the chat, and the turn stored an event, not a reply
  // (asserted below, on every event). An Admin sees the Admin's line, a User the User's.
  for (const [name, headers, sessionKey, text] of [
    ["console, admin", ADMIN, "smoke-console", adminText("weekly")],
    ["console, user", USER, "smoke-console-user", USER_TEXT],
  ]) {
    const consoleBefore = stubCalls();
    const consoleAnswer = await request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "hello" }] }, { ...headers, "x-mindstone-conversation-id": sessionKey });
    bodies.push(consoleAnswer.text);
    refuse("openai-chat-completions");
    observe(`turn ${name}`, { status: consoleAnswer.status, calls: stubCalls() - consoleBefore, text: consoleAnswer.text.slice(0, 400) });
    eq(`console status ${name}`, consoleAnswer.status, 200);
    eq(`console calls ${name}`, stubCalls() - consoleBefore, 1);
    eq(`console reply ${name}`, consoleAnswer.json?.choices?.[0]?.message?.content, text);
  }

  // A streamed request from a client that isn't the Console, with nothing written before the refused call: the
  // stream's headers go out with its first byte, so this one is answered with the plain 429.
  const streamBefore = stubCalls();
  const streamed = await request("/v1/chat/completions", { model: "mindstone/default", stream: true, messages: [{ role: "user", content: "hello" }] }, { "x-mindstone-conversation-id": "smoke-stream-quota" });
  bodies.push(streamed.text);
  refuse("openai-chat-completions");
  observe("turn streamed, nothing shown", { status: streamed.status, calls: stubCalls() - streamBefore, type: streamed.headers.get("content-type"), text: streamed.text.slice(0, 300) });
  eq("stream status", streamed.status, 429);
  eq("stream calls", stubCalls() - streamBefore, 1);
  eq("stream code", streamed.json?.error?.code, "provider_quota");
  eq("stream text", streamed.json?.error?.message, adminText("weekly"));

  // A streamed turn whose first model call answered and whose second was refused: what was shown stays, and the
  // refusal ends the stream as an SSE error event with the same code and the same text.
  const shownBefore = stubCalls();
  const shown = await request("/v1/chat/completions", { model: "mindstone/default", stream: true, messages: [{ role: "user", content: "TWOPHASE please read the note" }] }, { "x-mindstone-conversation-id": "smoke-stream-shown" });
  bodies.push(shown.text);
  refuse("openai-chat-completions");
  observe("turn streamed, text shown", { status: shown.status, calls: stubCalls() - shownBefore, type: shown.headers.get("content-type"), text: shown.text.slice(0, 600) });
  eq("shown status", shown.status, 200);
  eq("shown calls", stubCalls() - shownBefore, 2);
  check("shown text kept", shown.text.includes("Let me read the note first."), "the text streamed before the refused call should stay in the stream");
  const events = shown.text
    .split("\n")
    .filter((line) => line.startsWith("data: "))
    .map((line) => line.slice(6).trim())
    .filter((data) => data.startsWith("{"))
    .map((data) => {
      try {
        return JSON.parse(data);
      } catch {
        return undefined;
      }
    });
  const errorEvent = events.find((event) => event?.error);
  eq("shown error code", errorEvent?.error?.code, "provider_quota");
  eq("shown error text", errorEvent?.error?.message, adminText("weekly"));
  check("shown never finished", !shown.text.includes('"finish_reason":"stop"'), "a refused turn must not end the stream as a finished reply");
  check("shown no provider words", !/SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER|example\.invalid/.test(shown.text), "the provider's own answer reached the stream");

  // The OpenAI shape (the account's own error code) is recognized too: the kind is unknown, so the Admin's text
  // names no limit.
  await refused("openai insufficient_quota", "openai-chat-completions", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "OPENAIQUOTA hello" }] }, { "x-mindstone-conversation-id": "smoke-openai" }, adminText("unknown"));

  // The rest answer keeps the refusal's fields: a client reads the code, its text and the entries (the message and
  // the turn's own event), and nothing of the provider's answer is among them.
  const restBefore = stubCalls();
  const rest = await request("/chat/send", { text: "hello", sessionKey: "smoke-rest-fields" });
  bodies.push(rest.text);
  refuse("gateway-rest");
  {
    observe("turn rest fields", { status: rest.status, calls: stubCalls() - restBefore, text: rest.text.slice(0, 400) });
    eq("rest calls", stubCalls() - restBefore, 1);
    eq("rest status", rest.status, 429);
    eq("rest code", rest.json?.code, "provider_quota");
    eq("rest text", rest.json?.error, adminText("weekly"));
    eq("rest persisted", rest.json?.persisted, true);
    check(
      "rest entry",
      rest.json?.entry?.metadata?.event === "provider_quota" && rest.json?.entry?.text === adminText("weekly") && rest.json?.userEntry?.text === "hello",
      `a rest refusal should answer with the message and the turn's own event, got ${JSON.stringify(rest.json?.entry ?? null)}`,
    );
  }

  // The control: a 429 of no captured shape is the failed model call it always was, retried as it always was, and
  // its answer is the routing failure. Pi retries it, so the provider hears from it more than once.
  const controlBefore = stubCalls();
  const control = await request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "OVERLOAD hello" }] }, { ...ADMIN, "x-mindstone-conversation-id": "smoke-overload" });
  bodies.push(control.text);
  const controlCalls = stubCalls() - controlBefore;
  observe("control, an unrecognized 429", { status: control.status, calls: controlCalls, text: control.text.slice(0, 400) });
  eq("control status", control.status, 500);
  eq("control code", control.json?.error?.code, "routing_error");
  check("control text", typeof control.json?.error?.message === "string" && control.json.error.message.startsWith("the model call failed: 429:") && control.json.error.message.includes("too many requests"), `an ordinary failed model call answers with its own text, got ${JSON.stringify(control.json?.error?.message)}`);
  check("control retried", controlCalls > 1, `an ordinary failed model call is retried, but the provider was called ${controlCalls} time(s)`);
  eq("control no quota event", quotaEvents().length, refusedTurns);

  // The same control without Retry-After: a 429 of no captured shape is still an ordinary failed call, retried.
  const plainBefore = stubCalls();
  const plain = await request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "PLAINLIMIT hello" }] }, { ...ADMIN, "x-mindstone-conversation-id": "smoke-plain-limit" });
  bodies.push(plain.text);
  const plainCalls = stubCalls() - plainBefore;
  observe("control, an unrecognized 429 without Retry-After", { status: plain.status, calls: plainCalls, text: plain.text.slice(0, 400) });
  eq("plain control status", plain.status, 500);
  eq("plain control code", plain.json?.error?.code, "routing_error");
  check("plain control retried", plainCalls > 1, `an ordinary failed model call without Retry-After is retried, but the provider was called ${plainCalls} time(s)`);
  eq("plain control no quota event", quotaEvents().length, refusedTurns);

  // Nothing of the provider's answer anywhere: not in an answer, not in the transcript, not in a file the turn
  // wrote, and never as a reply.
  const markerOf = (text) => /SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER/.test(text);
  check("no marker in an answer", !bodies.some(markerOf), "an answer carried the account the provider named, or its key");
  for (const path of runtimeFiles()) {
    let text = "";
    try {
      text = readFileSync(path, "utf8");
    } catch {
      continue;
    }
    const found = text.match(/.{0,80}(SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER|example\.invalid\/keys).{0,80}/s);
    check("no provider answer in the runtime", !found, `${path} holds the provider's own answer, its account or its key: ${found?.[0]?.slice(0, 200) ?? ""}`);
  }

  // One transcript event per refused turn, its text written for the asker, and no refusal stored as a reply.
  const eventsInTranscript = quotaEvents();
  observe("transcript events", eventsInTranscript.map((entry) => `${entry.sessionKey ?? "?"} ${entry.metadata?.quotaKind ?? "?"} ${entry.runId ?? "?"}`));
  eq("one event per refused turn", eventsInTranscript.length, refusedTurns);
  const allowed = new Set([USER_TEXT, adminText("weekly"), adminText("unknown")]);
  for (const entry of eventsInTranscript) {
    eq("event role", entry.role, "event");
    check("event text", allowed.has(entry.text), `a provider_quota event's text is not one of the two written texts: ${JSON.stringify(entry.text)}`);
    check("event names provider and model", entry.metadata?.provider === "stub" && entry.metadata?.model === "m1", `a provider_quota event should name the provider and model it was refused by: ${JSON.stringify(entry.metadata)}`);
  }
  eq("never stored as a reply", transcriptEntries().filter((entry) => entry.role === "assistant" && allowed.has(entry.text)).length, 0);

  // One log line per refused turn, and exactly the template: the surface, the provider, the model, the limit.
  const lines = logText().split("\n").filter((line) => line.includes("[mindstone] provider_quota:"));
  observe("log lines", lines);
  eq("one log line per refused turn", lines.length, refusedTurns);
  const template = /^\[mindstone\] provider_quota: a (openai-chat-completions|openai-responses|gateway-rpc|gateway-rest|gateway-app-engine|connector telegram) turn was refused by provider stub for model m1 \((weekly limit|quota)\)$/;
  for (const line of lines) check("log line template", template.test(line), `a provider_quota log line is not exactly the template: ${line.slice(0, 240)}`);
  for (const [surface, expected] of Object.entries(surfaces)) {
    eq(`log lines for ${surface}`, lines.filter((line) => line.includes(`a ${surface} turn was refused`)).length, expected);
  }
  eq("log line for an unknown limit", lines.filter((line) => line.endsWith("(quota)")).length, 1);
}

if (PHASE === "connector") {
  const pushed = (id, sender, text) =>
    fetch(`${STUB}/_test/push`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ message: { message_id: id, from: { id: sender, username: sender }, chat: { id: sender, type: "private" }, text } }) });
  const sent = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
  const waitFor = async (count) => {
    for (let attempt = 0; attempt < 120; attempt += 1) {
      const messages = await sent();
      if (messages.length >= count) return messages;
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    return sent();
  };

  const eventsBefore = quotaEvents().length;
  const linesBefore = logText().split("\n").filter((line) => line.includes("[mindstone] provider_quota:")).length;
  const callsBefore = stubCalls();

  // The owner's direct message: the Admin's line, which says what can be done about it.
  await pushed(100, "777", "hello agent");
  const first = await waitFor(1);
  // Another admitted sender's direct message: the User's line, which never names the provider, the model or the account.
  await pushed(101, "888", "hello agent");
  const all = await waitFor(2);

  observe("connector replies", all.map((message) => message.text));
  eq("connector answered both turns", all.length, 2);
  eq("connector owner reply", first[0]?.text, adminText("weekly"));
  eq("connector user reply", all[1]?.text, USER_TEXT);
  eq("connector one model request per turn", stubCalls() - callsBefore, 2);
  check("connector never the provider's words", !all.some((message) => /SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER|example\.invalid/.test(message.text ?? "")), "a connector's reply carried the provider's own answer, its account or its key");
  eq("connector one event per turn", quotaEvents().length - eventsBefore, 2);
  const lines = logText().split("\n").filter((line) => line.includes("[mindstone] provider_quota:"));
  eq("connector one log line per turn", lines.length - linesBefore, 2);
  eq("connector log lines name the connector", lines.filter((line) => line.includes("a connector telegram turn was refused by provider stub for model m1 (weekly limit)")).length, 2);
}

console.log(`CHECKS_DONE phase=${PHASE} count=${checks}`);
if (failed !== 0 && !SHOW_ONLY) {
  console.error(`${failed} check(s) failed`);
  process.exit(1);
}

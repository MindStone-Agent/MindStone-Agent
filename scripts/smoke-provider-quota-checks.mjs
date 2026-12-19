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

// What a scoped (app) run's answer must never name: the provider, the model or the limit. Each term is a whole word,
// because the answer also carries a run id of random base36 text, and "m1", "weekly" or "stub" turn up inside it by
// chance. The unit phase's matcher self-test holds the pattern to a boundary on each side of every term, and to the
// case-insensitive flag.
const SCOPED_ANSWER_LEAK = /\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/i;

// The matched text with about 40 characters on each side, or "" when nothing matched.
function leakContext(text, pattern = SCOPED_ANSWER_LEAK) {
  const m = pattern.exec(text);
  if (!m) return "";
  return text.slice(Math.max(0, m.index - 40), m.index + m[0].length + 40);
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
  const { providerQuotaKind, providerQuotaText, PROVIDER_QUOTA_USER_TEXT, PROVIDER_QUOTA_CODE, PROVIDER_QUOTA_STATUS, PROVIDER_QUOTA_HEADERS } = core;

  // The scoped-answer matcher, on made-up bodies, before any live check. A run id is random base36 text, so the terms
  // turn up inside it by chance; those must not match, and the same words standing alone must.
  {
    const realAnswer = JSON.stringify({ runId: "run_mjm1k2weeklyz_xstubq9", status: "failed", text: "The provider could not answer. Ask the Admin." });
    for (const body of ["run_abcm1xyz", "run_qweeklyz9", "run_xstubq", JSON.stringify({ runId: "run_mjk2ab_x9qam1" }), JSON.stringify({ runId: "run_mjk2ab_xqstub" }), JSON.stringify({ runId: "run_mjk2_aweekly" }), "m1x stubby weeklyz", realAnswer]) {
      check(`matcher self-test: no match inside ${body.slice(0, 30)}`, !SCOPED_ANSWER_LEAK.test(body), `the leak matcher fired inside a run id: ...${leakContext(body)}...`);
    }
    for (const body of ["refused m1.", "provider stub said no", "your weekly limit", "hit the session limit", '{"kind":"quota"}', "Refused M1, Weekly"]) {
      check(`matcher self-test: matches ${body.slice(0, 30)}`, SCOPED_ANSWER_LEAK.test(body), `the leak matcher missed: ${body}`);
    }
    const long = `${"a".repeat(100)} stub ${"b".repeat(100)}`;
    check("matcher self-test: context window", leakContext(long) === `${"a".repeat(39)} stub ${"b".repeat(39)}`, `the failure context was ${leakContext(long).length} characters`);
  }

  // The captured Ollama Cloud answer, and the OpenAI error code: recognized, in each shape Pi composes its
  // failure text in. Pi hands a JSON body on as it is, or as the `error` object the OpenAI SDK keeps out of it,
  // and folds a message it cannot parse into the text itself.
  const weeklyBody = '{"error":{"message":"you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys"}}';
  const weeklyInner = '{"message":"you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys"}';
  // Ollama Cloud's answer as Pi printed it on 2026-12-13 (the SDK's own error object: type api_error, null code, a ref),
  // with the account replaced.
  const weeklyCaptured = '{"message":"you (acct) have reached your weekly usage limit, add usage credits: https://example.invalid/settings (ref: ffbd67d9-0000-4000-8000-000000000000)","type":"api_error","param":null,"code":null}';
  const sessionBody = '{"error":{"message":"you (a@b.invalid) have reached your session usage limit, add usage credits: https://example.invalid/keys"}}';
  const openAiBody = '{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","param":null,"code":"insufficient_quota"}}';
  const openAiInner = '{"message":"You exceeded your current quota","type":"insufficient_quota","param":null,"code":"insufficient_quota"}';
  const recognized = [
    ["weekly, as the turn's error text", `429: ${weeklyBody}`, "weekly"],
    ["weekly, behind a provider name", `ollama (429): ${weeklyBody}`, "weekly"],
    ["weekly, as the gateway's own failure text", `the model call failed: 429: ${weeklyBody}`, "weekly"],
    ["weekly, as the SDK keeps the body's error", `the model call failed: 429: ${weeklyInner}`, "weekly"],
    ["weekly, with the provider's suffix after the body", `the model call failed: 429: ${weeklyBody}\n{"status":429}`, "weekly"],
    ["weekly, as captured", `the model call failed: 429: ${weeklyCaptured}`, "weekly"],
    ["weekly, folded by the SDK with no body", "the model call failed: 429 you (a@b.invalid) have reached your weekly usage limit, add usage credits: https://example.invalid/keys", "weekly"],
    ["weekly, as an error string", 'the model call failed: 429: {"error":"you have reached your weekly usage limit"}', "weekly"],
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
    // The phrase counts only in a message field (#609 review): in prose, or in another field, it is not the refusal.
    // The #609 reviewer's probe G: a rate limit (it has a code) whose message quotes the phrase.
    ["a coded rate limit quoting the phrase", 'the model call failed: 429: {"message":"rate limited; your request said: reached your weekly usage limit","code":"rate_limit_exceeded"}'],
    ["a coded rate limit quoting the phrase, nested", 'the model call failed: 429: {"error":{"message":"rate limited; your request said: reached your weekly usage limit","code":"rate_limit_exceeded"}}'],
    // The #609 reviewer's probe T: a top-level body the SDK drops, so nothing is left to read.
    ["a body the SDK dropped", "the model call failed: 429 status code (no body)"],
    ["the phrase in another field", 'the model call failed: 429: {"message":"too many requests","hint":"you have not reached your weekly usage limit"}'],
    ["the phrase after the body", 'the model call failed: 429: {"error":{"message":"too many requests"}} (reached your weekly usage limit)'],
  ];
  for (const [label, text] of notRecognized) eq(`unit not recognized ${label}`, providerQuotaKind(text), undefined);

  eq("unit status", PROVIDER_QUOTA_STATUS, 429);
  eq("unit code", PROVIDER_QUOTA_CODE, "provider_quota");
  eq("unit headers", JSON.stringify(PROVIDER_QUOTA_HEADERS), JSON.stringify({ "x-should-retry": "false" }));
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
    eq(`x-should-retry ${name}`, response.headers.get("x-should-retry"), "false");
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
    check("agent runs, app scope: no provider, model or limit", !SCOPED_ANSWER_LEAK.test(scopedRun.text), `a scoped run's answer named the provider, the model or the limit: ...${leakContext(scopedRun.text)}...`);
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
    eq(`x-should-retry ${name}`, rpc.headers.get("x-should-retry"), "false");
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
  eq("stream x-should-retry", streamed.headers.get("x-should-retry"), "false");

  // A turn whose first model call wrote text and whose second was refused (#609 review): a cut-off reply, as for any
  // model call that fails after text (#551), never provider_quota. The refused call is still never retried: the
  // provider hears twice, once per call. No provider_quota event and no log line: it is not that answer.
  const sseEvents = (text) =>
    text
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
  const quotaEventsBeforeCutOff = quotaEvents().length;
  for (const [name, headers, stream] of [
    ["cut-off, streamed", {}, true],
    ["cut-off, not streamed", {}, false],
    ["cut-off, console streamed", ADMIN, true],
  ]) {
    const before = stubCalls();
    const answer = await request("/v1/chat/completions", { model: "mindstone/default", stream, messages: [{ role: "user", content: "TWOPHASE please read the note" }] }, { ...headers, "x-mindstone-conversation-id": `smoke-${name.replace(/[^a-z]+/g, "-")}` });
    bodies.push(answer.text);
    observe(`turn ${name}`, { status: answer.status, calls: stubCalls() - before, text: answer.text.slice(0, 600) });
    eq(`${name} status`, answer.status, 200);
    eq(`${name} calls`, stubCalls() - before, 2);
    const answeredQuota = answer.json?.error?.code === "provider_quota" || answer.json?.code === "provider_quota" || sseEvents(answer.text).some((event) => event?.error?.code === "provider_quota");
    check(`${name} not answered provider_quota`, !answeredQuota, "a refusal after the turn wrote text was answered provider_quota, not as a cut-off");
    check(`${name} no provider words`, !/SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER|example\.invalid/.test(answer.text), "the provider's own answer reached the client");
    if (stream) {
      check(`${name} text kept`, answer.text.includes("Let me read the note first."), "the text streamed before the refused call should stay in the stream");
      check(`${name} cut-off line`, answer.text.includes("[The reply stopped here: the turn failed before it was finished.]"), "a refusal after text should end the stream with #551's cut-off line");
      check(`${name} no error event`, !sseEvents(answer.text).some((event) => event?.error), "a refusal after text should not end the stream with an error event");
    } else {
      check(`${name} text kept`, String(answer.json?.choices?.[0]?.message?.content ?? "").includes("Let me read the note first."), "the text written before the refused call should be the answer");
      eq(`${name} finish_reason`, answer.json?.choices?.[0]?.finish_reason, "error");
      eq(`${name} cutOff`, answer.json?.mindstone?.cutOff?.reason, "model_call_failed");
    }
  }
  eq("cut-off no quota event", quotaEvents().length, quotaEventsBeforeCutOff);

  // The Console, streamed, on a turn the provider refused before any text: the refusal is the reply, written as content
  // and finished, so the Console shows it (it reads no error event).
  {
    const before = stubCalls();
    const answer = await request("/v1/chat/completions", { model: "mindstone/default", stream: true, messages: [{ role: "user", content: "hello" }] }, { ...USER, "x-mindstone-conversation-id": "smoke-console-stream" });
    bodies.push(answer.text);
    refuse("openai-chat-completions");
    observe("turn console streamed", { status: answer.status, calls: stubCalls() - before, text: answer.text.slice(0, 600) });
    eq("console stream status", answer.status, 200);
    eq("console stream calls", stubCalls() - before, 1);
    const content = sseEvents(answer.text).map((event) => event?.choices?.[0]?.delta?.content ?? "").join("");
    eq("console stream reply", content, USER_TEXT);
    check("console stream finished", sseEvents(answer.text).some((event) => event?.choices?.[0]?.finish_reason === "stop"), "the Console's streamed refusal should finish as a reply");
    check("console stream no error event", !sseEvents(answer.text).some((event) => event?.error), "the Console's streamed refusal should be its reply, not an error event");
  }

  // A turn whose first call wrote no text, only a tool call, and whose second was refused: no text, so provider_quota,
  // though the tool note has already started the stream (the headers are gone). The Console gets the refusal as its
  // reply; another client gets the code and text in an SSE error event, the one place left for them.
  {
    const before = stubCalls();
    const answer = await request("/v1/chat/completions", { model: "mindstone/default", stream: true, messages: [{ role: "user", content: "TOOLFIRST please read the note" }] }, { ...USER, "x-mindstone-conversation-id": "smoke-console-toolfirst" });
    bodies.push(answer.text);
    refuse("openai-chat-completions");
    observe("turn console streamed, tool note first", { status: answer.status, calls: stubCalls() - before, text: answer.text.slice(0, 600) });
    eq("console toolfirst status", answer.status, 200);
    eq("console toolfirst calls", stubCalls() - before, 2);
    const content = sseEvents(answer.text).map((event) => event?.choices?.[0]?.delta?.content ?? "").join("");
    eq("console toolfirst reply", content, USER_TEXT);
    check("console toolfirst no error event", !sseEvents(answer.text).some((event) => event?.error), "the Console's refusal after a tool note should be its reply, not an error event");
  }
  {
    const before = stubCalls();
    const answer = await request("/v1/chat/completions", { model: "mindstone/default", stream: true, messages: [{ role: "user", content: "TOOLFIRST please read the note" }] }, { "x-mindstone-conversation-id": "smoke-stream-toolfirst" });
    bodies.push(answer.text);
    refuse("openai-chat-completions");
    observe("turn streamed, tool note first", { status: answer.status, calls: stubCalls() - before, text: answer.text.slice(0, 600) });
    eq("toolfirst status", answer.status, 200);
    eq("toolfirst calls", stubCalls() - before, 2);
    const errorEvent = sseEvents(answer.text).find((event) => event?.error);
    eq("toolfirst error code", errorEvent?.error?.code, "provider_quota");
    eq("toolfirst error text", errorEvent?.error?.message, adminText("weekly"));
    check("toolfirst never finished", !answer.text.includes('"finish_reason":"stop"'), "a refused turn must not end the stream as a finished reply");
  }

  // A refused turn AFTER an answered one in the same session (#609 closing pass): Pi omits the refused attempt from the
  // session's messages before its retry is cancelled, so a reply read from the session would be the previous turn's.
  // Each surface answers the refusal, never that old reply again, and asks the provider once for it.
  const ANSWERED = "Answered once.";
  async function afterAnswer(name, surface, first, second, judge) {
    const one = await first();
    bodies.push(one.text);
    check(`${name} first turn answered`, one.text.includes(ANSWERED), `the first turn should be answered: ${one.text.slice(0, 200)}`);
    const before = stubCalls();
    const two = await second();
    bodies.push(two.text);
    refuse(surface);
    observe(`turn ${name}, after an answered turn`, { status: two.status, calls: stubCalls() - before, text: two.text.slice(0, 500) });
    eq(`${name} calls`, stubCalls() - before, 1);
    check(`${name} not the old reply`, !two.text.includes(ANSWERED), "a refused turn after an answered one replayed the previous reply");
    judge(two);
  }
  const cc = (headers, id, stream = false) => [
    () => request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "ANSWERME hello" }] }, { ...headers, "x-mindstone-conversation-id": id }),
    () => request("/v1/chat/completions", { model: "mindstone/default", stream, messages: [{ role: "user", content: "ANSWERME hello" }, { role: "assistant", content: ANSWERED }, { role: "user", content: "hello again" }] }, { ...headers, "x-mindstone-conversation-id": id }),
  ];
  const quota429 = (name, text) => (answer) => {
    eq(`${name} status`, answer.status, 429);
    eq(`${name} code`, answer.json?.error?.code ?? answer.json?.code, "provider_quota");
    eq(`${name} text`, answer.json?.error?.message ?? answer.json?.error, text);
    eq(`${name} x-should-retry`, answer.headers.get("x-should-retry"), "false");
  };
  await afterAnswer("second turn, chat completions", "openai-chat-completions", ...cc({}, "smoke-two-cc"), quota429("second turn, chat completions", adminText("weekly")));
  await afterAnswer("second turn, chat completions streamed", "openai-chat-completions", ...cc({}, "smoke-two-cc-stream", true), quota429("second turn, chat completions streamed", adminText("weekly")));
  await afterAnswer("second turn, console", "openai-chat-completions", ...cc(ADMIN, "smoke-two-console"), (answer) => {
    eq("second turn, console status", answer.status, 200);
    eq("second turn, console reply", answer.json?.choices?.[0]?.message?.content, adminText("weekly"));
  });
  await afterAnswer(
    "second turn, responses",
    "openai-responses",
    () => request("/v1/responses", { model: "mindstone/default", input: "ANSWERME hello" }, { ...USER, "x-mindstone-conversation-id": "smoke-two-responses" }),
    () => request("/v1/responses", { model: "mindstone/default", input: "hello again" }, { ...USER, "x-mindstone-conversation-id": "smoke-two-responses" }),
    quota429("second turn, responses", USER_TEXT),
  );
  await afterAnswer(
    "second turn, rest",
    "gateway-rest",
    () => request("/chat/send", { text: "ANSWERME hello", sessionKey: "smoke-two-rest" }),
    () => request("/chat/send", { text: "hello again", sessionKey: "smoke-two-rest" }),
    quota429("second turn, rest", adminText("weekly")),
  );
  await afterAnswer(
    "second turn, rpc",
    "gateway-rpc",
    () => request("/rpc", { id: "two-1", method: "chat.send", params: { agentId: "default", text: "ANSWERME hello", sessionKey: "smoke-two-rpc" } }),
    () => request("/rpc", { id: "two-2", method: "chat.send", params: { agentId: "default", text: "hello again", sessionKey: "smoke-two-rpc" } }),
    quota429("second turn, rpc", adminText("weekly")),
  );
  await afterAnswer(
    "second turn, agent runs",
    "gateway-app-engine",
    () => request("/agents/default/runs", { input: "ANSWERME hello" }),
    () => request("/agents/default/runs", { input: "hello again" }),
    quota429("second turn, agent runs", adminText("weekly")),
  );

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
    eq("rest x-should-retry", rest.headers.get("x-should-retry"), "false");
    // The refused turn's run is over, marked failed: a stop asked for it finds nothing running.
    const runId = rest.json?.runId;
    check("rest runId", typeof runId === "string" && runId.length > 0, "a rest refusal should name its run");
    const stopped = await request("/chat/abort", { sessionKey: "smoke-rest-fields", runId });
    observe("stop asked for the refused run", { status: stopped.status, text: stopped.text.slice(0, 300) });
    eq("refused run not running", stopped.json?.aborted, false);
    eq("refused run failed", stopped.json?.runs?.[0]?.status, "failed");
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

  // The third control (#609 review): a rate limit that quotes the quota phrase outside its message field. The phrase
  // counts only inside a message, so this is the failed call it always was, retried.
  const quotedBefore = stubCalls();
  const quoted = await request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "RATEQUOTE hello" }] }, { ...ADMIN, "x-mindstone-conversation-id": "smoke-rate-quote" });
  bodies.push(quoted.text);
  const quotedCalls = stubCalls() - quotedBefore;
  observe("control, a rate limit quoting the phrase", { status: quoted.status, calls: quotedCalls, text: quoted.text.slice(0, 400) });
  eq("quoted control status", quoted.status, 500);
  eq("quoted control code", quoted.json?.error?.code, "routing_error");
  check("quoted control retried", quotedCalls > 1, `a rate limit quoting the phrase is retried, but the provider was called ${quotedCalls} time(s)`);
  check("quoted control no x-should-retry", quoted.headers.get("x-should-retry") === null, "an ordinary failed model call carried x-should-retry");
  eq("quoted control no quota event", quotaEvents().length, refusedTurns);

  // The fourth control (#609 review, probe G): a rate limit with a code whose message quotes the phrase.
  const codedBefore = stubCalls();
  const coded = await request("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "RATECODE hello" }] }, { ...ADMIN, "x-mindstone-conversation-id": "smoke-rate-code" });
  bodies.push(coded.text);
  const codedCalls = stubCalls() - codedBefore;
  observe("control, a coded rate limit quoting the phrase", { status: coded.status, calls: codedCalls, text: coded.text.slice(0, 400) });
  eq("coded control status", coded.status, 500);
  eq("coded control code", coded.json?.error?.code, "routing_error");
  check("coded control retried", codedCalls > 1, `a coded rate limit quoting the phrase is retried, but the provider was called ${codedCalls} time(s)`);
  eq("coded control no quota event", quotaEvents().length, refusedTurns);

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
  // The owner in a group chat, mentioning the bot (a group message is read only then): not the owner's direct
  // message, so the User's line, which the whole group can read.
  const mention = "@mindstone_stub_bot";
  await fetch(`${STUB}/_test/push`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ message: { message_id: 102, from: { id: 777, username: "777" }, chat: { id: -4242, type: "group" }, text: `${mention} hello agent`, entities: [{ type: "mention", offset: 0, length: mention.length }] } }) });
  const withGroup = await waitFor(3);
  // The owner in one of the connector's ownerChannels: an owner turn, but not the owner's direct message, so still the
  // User's line (others in the channel read it). Only the owner's direct message gets the Admin's line.
  await fetch(`${STUB}/_test/push`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ message: { message_id: 103, from: { id: 777, username: "777" }, chat: { id: -4343, type: "channel" }, text: `${mention} hello agent`, entities: [{ type: "mention", offset: 0, length: mention.length }] } }) });
  const withChannel = await waitFor(4);

  observe("connector replies", withChannel.map((message) => `${message.chat_id ?? message.chatId ?? "?"}: ${message.text}`));
  eq("connector answered all four turns", withChannel.length, 4);
  eq("connector owner reply", first[0]?.text, adminText("weekly"));
  eq("connector user reply", all[1]?.text, USER_TEXT);
  eq("connector owner in a group reply", withGroup[2]?.text, USER_TEXT);
  eq("connector owner in an owner channel reply", withChannel[3]?.text, USER_TEXT);
  eq("connector one model request per turn", stubCalls() - callsBefore, 4);
  check("connector never the provider's words", !all.some((message) => /SMOKE-ACCOUNT-MARKER|SK-SMOKEKEYMARKER|example\.invalid/.test(message.text ?? "")), "a connector's reply carried the provider's own answer, its account or its key");
  eq("connector one event per turn", quotaEvents().length - eventsBefore, 4);
  const lines = logText().split("\n").filter((line) => line.includes("[mindstone] provider_quota:"));
  eq("connector one log line per turn", lines.length - linesBefore, 4);
  eq("connector log lines name the connector", lines.filter((line) => line.includes("a connector telegram turn was refused by provider stub for model m1 (weekly limit)")).length, 4);

  // A direct message refused after an answered one (#609 closing pass): the sender gets the refusal, never the
  // previous reply again.
  const callsBeforeTwo = stubCalls();
  await pushed(104, "888", "ANSWERME hi");
  const answered = await waitFor(5);
  await pushed(105, "888", "hello again");
  const afterAnswered = await waitFor(6);
  observe("connector replies after an answered turn", afterAnswered.slice(4).map((message) => message.text));
  eq("connector answered turn", answered[4]?.text, "Answered once.");
  eq("connector refused turn after an answered one", afterAnswered[5]?.text, USER_TEXT);
  eq("connector two turns, two model requests", stubCalls() - callsBeforeTwo, 2);
}

if (PHASE === "connector-approval") {
  // The connector on the approval send policy: the refusal is a draft in Approvals, never a send, by the same rule as
  // any reply. The owner's direct message drafts the Admin's line, another sender's the User's.
  const { existsSync } = await import("node:fs");
  const sentNow = async () => (await (await fetch(`${STUB}/_test/sent`)).json()).sent;
  const sentBefore = (await sentNow()).length;
  const file = `${process.env.DATA_DIR}/approvals/actions.json`;
  const drafts = () => (existsSync(file) ? JSON.parse(readFileSync(file, "utf8")).actions ?? [] : []).filter((action) => action.kind === "connector_send");
  const draftsBefore = drafts().length;
  for (const [id, sender] of [[200, "777"], [201, "888"]]) {
    await fetch(`${STUB}/_test/push`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ message: { message_id: id, from: { id: Number(sender), username: sender }, chat: { id: Number(sender), type: "private" }, text: "hello again" } }) });
  }
  for (let attempt = 0; attempt < 120 && drafts().length - draftsBefore < 2; attempt += 1) await new Promise((resolve) => setTimeout(resolve, 250));
  const made = drafts().slice(draftsBefore);
  observe("approval drafts", made.map((action) => action.send?.text));
  eq("approval two drafts", made.length, 2);
  eq("approval owner draft", made.filter((action) => action.send?.text === adminText("weekly")).length, 1);
  eq("approval user draft", made.filter((action) => action.send?.text === USER_TEXT).length, 1);
  eq("approval nothing sent", (await sentNow()).length, sentBefore);
}

console.log(`CHECKS_DONE phase=${PHASE} count=${checks}`);
if (failed !== 0 && !SHOW_ONLY) {
  console.error(`${failed} check(s) failed`);
  process.exit(1);
}

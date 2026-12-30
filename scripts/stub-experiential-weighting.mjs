// Stub for the experiential-weighting smoke (#188, #199 part 1): an Ollama-like server with chat (OpenAI-compatible
// GET /v1/models and POST /v1/chat/completions, SSE and JSON) and the decision routes (/v1/systemone, /api/show,
// /api/tags; scripts/stub-systemone.mjs). No model is ever run.
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   use check (questions used, depended, contradicted; state owner_message, memory, reply): by the marker in the memory:
//     EW-BOTH     used yes 0.95, depended yes 0.95 (a use)
//     EW-USEDONLY used yes 0.95, depended no 0.95 (not a use: one yes is not enough)
//     EW-DEPONLY  used no 0.95, depended yes 0.95 (not a use)
//     EW-UNSURE   used yes 0.7, depended yes 0.7 (used under its 0.8 band: uncertain, not a use)
//     EW-ERR      HTTP 500 (an error, not a use)
//     EW-CONTRA   used no, depended no, contradicted yes 0.95 (recorded only)
//     anything else: both no at 0.95
//   chat: the last user line is the trigger:
//     "M-CALL <tool> <json arguments>" calls that tool once, then answers "M-CALL-DONE";
//     "M-CALLS <json array of [tool, args]>" calls each in one assistant message, then answers "M-CALLS-DONE";
//     anything else: "EW-CHAT-OK".
// Each request is recorded to STUB_EW_RECORD as one JSON line: decision requests { role: "probe" | "check" | "show" |
// "tags", model, state, questionIds, rejected? }; chat requests { role: "chat", system, user, toolMessages, tools }.
//   GET /api/tags: when the file STUB_EW_TAGS names exists, it is read on every request: { "status": 500 } answers
//   that status, { "models": [...] } lists those models (with their digests); otherwise the default listing (tev1 and
//   nimble, no digests), so the use check's decision model has no readable digest.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { handleOllamaDecisionRoutes } from "./stub-systemone.mjs";

const RECORD = process.env.STUB_EW_RECORD;
const record = (entry) => { if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ ...entry, at: Date.now() })}\n`); };
const marker = (state) => /EW-[A-Z]+/.exec(String(state?.memory ?? ""))?.[0];
const NEEDS = { used: ["owner_message", "memory", "reply"], depended: ["owner_message", "memory", "reply"], contradicted: ["owner_message", "memory"] };

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

const decisionOptions = {
  needs: (id) => NEEDS[id],
  answer: ({ state, id }) => {
    const m = marker(state);
    const yes = (p) => ({ noul: p });
    const no = (p) => ({ noul: 1 - p });
    if (id === "contradicted") return m === "EW-CONTRA" ? yes(0.95) : no(0.95);
    if (m === "EW-BOTH") return yes(0.95);
    if (m === "EW-USEDONLY") return id === "used" ? yes(0.95) : no(0.95);
    if (m === "EW-DEPONLY") return id === "depended" ? yes(0.95) : no(0.95);
    if (m === "EW-UNSURE") return yes(0.7);
    return no(0.95);
  },
  respond: ({ state }) => (marker(state) === "EW-ERR" ? { status: 500, text: JSON.stringify({ error: "stub decision model is down" }) } : undefined),
  record: (entry) => {
    const role = entry.route === "systemone" ? (entry.state?.probe === true ? "probe" : "check") : entry.route;
    record({ role, model: entry.model, ...(entry.state ? { state: entry.state } : {}), ...(entry.questionIds ? { questionIds: entry.questionIds } : {}), ...(entry.rejected ? { rejected: entry.rejected } : {}) });
  },
};

function respond(res, parsed, step) {
  const created = Math.floor(Date.now() / 1000);
  const model = typeof parsed.model === "string" ? parsed.model : "stub";
  const usage = { prompt_tokens: 11, completion_tokens: 4, total_tokens: 15 };
  const finish = step.toolCalls ? "tool_calls" : "stop";
  if (parsed.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-ew", object: "chat.completion.chunk", created, model };
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content: step.content }, finish_reason: null }] })}\n\n`);
    if (step.toolCalls) res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { tool_calls: step.toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-ew", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content: step.content, ...(step.toolCalls ? { tool_calls: step.toolCalls } : {}) }, finish_reason: finish }], usage }));
}

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => { chunks.push(chunk); });
  req.on("end", () => {
    const raw = Buffer.concat(chunks);
    const tagsFile = process.env.STUB_EW_TAGS;
    if (req.method === "GET" && req.url?.startsWith("/api/tags") && tagsFile && existsSync(tagsFile)) {
      record({ role: "tags" });
      const spec = JSON.parse(readFileSync(tagsFile, "utf8"));
      res.writeHead(spec.status ?? 200, { "content-type": "application/json" });
      res.end(JSON.stringify(spec.status && spec.status !== 200 ? { error: "stub tags are down" } : { models: spec.models ?? [] }));
      return;
    }
    if (handleOllamaDecisionRoutes(req, raw, res, decisionOptions)) return;
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "chat", object: "model", owned_by: "stub" }] }));
      return;
    }
    if (!(req.method === "POST" && req.url?.startsWith("/v1/chat/completions"))) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: `stub: no route for ${req.method} ${req.url}` } }));
      return;
    }
    let parsed = {};
    try { parsed = JSON.parse(raw.toString("utf-8") || "{}"); } catch { /* empty body */ }
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
    let lastUser = -1;
    for (let i = messages.length - 1; i >= 0; i -= 1) if (messages[i]?.role === "user") { lastUser = i; break; }
    const user = lastUser >= 0 ? textOf(messages[lastUser].content) : "";
    const toolMessages = messages.slice(lastUser + 1).filter((m) => m?.role === "tool").map((m) => textOf(m.content));
    record({ role: "chat", system, user, toolMessages, tools: (parsed.tools ?? []).map((t) => t?.function?.name) });
    const trigger = user.split("\n").at(-1)?.trim() ?? "";
    const one = /^M-CALL (\S+) (\{[\s\S]*\})$/.exec(trigger);
    if (one) return respond(res, parsed, toolMessages.length === 0 ? { content: "", toolCalls: [{ id: "call_ew1", type: "function", function: { name: one[1], arguments: one[2] } }] } : { content: "M-CALL-DONE" });
    const many = /^M-CALLS (\[[\s\S]*\])$/.exec(trigger);
    if (many) {
      if (toolMessages.length > 0) return respond(res, parsed, { content: "M-CALLS-DONE" });
      const calls = JSON.parse(many[1]).map(([name, args], i) => ({ id: `call_ew${i + 1}`, type: "function", function: { name, arguments: JSON.stringify(args) } }));
      return respond(res, parsed, { content: "", toolCalls: calls });
    }
    return respond(res, parsed, { content: "EW-CHAT-OK" });
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

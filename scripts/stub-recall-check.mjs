// Stub for the recall-check smoke (#317 PR C): an Ollama-like server with chat (OpenAI-compatible GET /v1/models
// and POST /v1/chat/completions, SSE and JSON) and the decision routes (/v1/systemone, /api/show, /api/tags;
// scripts/stub-systemone.mjs). No model is ever run.
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   recall check (question `relevant`, state owner_message and memory): the answer follows the marker in the memory:
//     RC-YES     yes at 0.95 (kept)
//     RC-NO      no at 0.97 (a certain no: dropped)
//     RC-UNSURE  no at 0.65 (under the 0.8 band: uncertain, kept)
//     RC-ERR     HTTP 500 for the request (an error: kept)
//     RC-SLOW    no at 0.97, but only after STUB_RC_SLOW_MS (default 8000): past the budget (kept, timed out)
//     RC-DELAY   yes at 0.95 after STUB_RC_DELAY_MS (default 400); each such request is recorded with `inflight`, how
//                many RC-DELAY requests were open when it arrived (the smoke's concurrency check)
//     anything else: yes at 0.95
//   Framings: the questions `relevant` (direct), `useful`, or `direct` and `useful` together (two_question). A memory
//   holding D-YES or D-NO answers `direct` by it, and U-YES or U-NO answers `useful` by it (yes 0.95, no 0.97);
//   otherwise every question follows the RC- marker above.
//   Every request is checked with the recall Definitions' needs (owner_message and memory): a state key it doesn't
//   need is a 400, which the smoke asserts never happened.
//   chat: "M-CALL <tool> <json arguments>" calls that tool, then answers "M-CALL-DONE"; anything else "RC-CHAT-OK".
// Each request is recorded to STUB_RC_RECORD as one JSON line: decision requests { role: "probe" | "check" | "show" |
// "tags", model, state, questionIds, rejected? }; chat requests { role: "chat", system, user, toolMessages }.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
import { handleOllamaDecisionRoutes } from "./stub-systemone.mjs";

const RECORD = process.env.STUB_RC_RECORD;
const SLOW_MS = Number(process.env.STUB_RC_SLOW_MS ?? 8000);
const DELAY_MS = Number(process.env.STUB_RC_DELAY_MS ?? 400);
let inflight = 0;
const record = (entry) => { if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ ...entry, at: Date.now() })}\n`); };
const marker = (state) => /RC-[A-Z]+/.exec(String(state?.memory ?? ""))?.[0];

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

const decisionOptions = {
  needs: (id) => (["relevant", "direct", "useful"].includes(id) ? ["owner_message", "memory"] : undefined),
  answer: ({ state, id }) => {
    if (!["relevant", "direct", "useful"].includes(id)) return { noul: 0.5 };
    const text = String(state?.memory ?? "");
    const own = id === "direct" ? /\bD-(YES|NO)\b/.exec(text) : id === "useful" ? /\bU-(YES|NO)\b/.exec(text) : null;
    if (own) return { noul: own[1] === "YES" ? 0.95 : 0.03 };
    const m = marker(state);
    if (m === "RC-NO" || m === "RC-SLOW") return { noul: 0.03 };
    if (m === "RC-UNSURE") return { noul: 0.35 };
    return { noul: 0.95 };
  },
  respond: ({ state }) => (marker(state) === "RC-ERR" ? { status: 500, text: JSON.stringify({ error: "stub decision model is down" }) } : undefined),
  delayMs: ({ state }) => (marker(state) === "RC-SLOW" ? SLOW_MS : marker(state) === "RC-DELAY" ? DELAY_MS : 0),
  record: (entry) => {
    const role = entry.route === "systemone" ? (entry.state?.probe === true ? "probe" : "check") : entry.route;
    let open;
    if (role === "check" && marker(entry.state) === "RC-DELAY" && !entry.rejected) {
      inflight += 1;
      open = inflight;
      setTimeout(() => { inflight -= 1; }, DELAY_MS);
    }
    record({ role, ...(open !== undefined ? { inflight: open } : {}), model: entry.model, ...(entry.state ? { state: entry.state } : {}), ...(entry.questionIds ? { questionIds: entry.questionIds } : {}), ...(entry.rejected ? { rejected: entry.rejected } : {}) });
  },
};

function respond(res, parsed, step) {
  const created = Math.floor(Date.now() / 1000);
  const model = typeof parsed.model === "string" ? parsed.model : "stub";
  const usage = { prompt_tokens: 11, completion_tokens: 4, total_tokens: 15 };
  const finish = step.toolCalls ? "tool_calls" : "stop";
  if (parsed.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-rc", object: "chat.completion.chunk", created, model };
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content: step.content }, finish_reason: null }] })}\n\n`);
    if (step.toolCalls) res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { tool_calls: step.toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-rc", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content: step.content, ...(step.toolCalls ? { tool_calls: step.toolCalls } : {}) }, finish_reason: finish }], usage }));
}

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => { chunks.push(chunk); });
  req.on("end", () => {
    const raw = Buffer.concat(chunks);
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
    const trigger = user.split("\n\n").at(-1)?.trim() ?? "";
    const call = /^M-CALL (\S+) (\{[\s\S]*\})$/.exec(trigger);
    if (call) return respond(res, parsed, toolMessages.length === 0 ? { content: "", toolCalls: [{ id: "call_rc1", type: "function", function: { name: call[1], arguments: call[2] } }] } : { content: "M-CALL-DONE" });
    return respond(res, parsed, { content: "RC-CHAT-OK" });
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

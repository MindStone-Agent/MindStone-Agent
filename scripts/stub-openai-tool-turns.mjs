// OpenAI-compatible stub that scripts multi-step tool turns, for smokes that
// check what a connector posts when a turn has text between tool calls.
// Serves GET /v1/models and POST /v1/chat/completions (SSE and JSON).
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
// The reply depends on the latest user message and on how many tool results
// follow it:
//   Q-TOOL-TURN : "INTERMEDIATE-ONE" + read call, "INTERMEDIATE-TWO" + read call, then "FINAL-ANSWER-OK"
//   Q-NO-FINAL  : "INTERMEDIATE-NF" + read call, then an empty final message
//   Q-RUN-FAIL  : "INTERMEDIATE-RF" + read call, then HTTP 400 (the run fails after a tool call)
//   Q-HANG      : waits STUB_OPENAI_HANG_MS (default 8000) before answering "LATE-ANSWER"
//   Q-SLOW      : waits STUB_OPENAI_SLOW_MS (default 5000) before answering "SLOW-ANSWER"
//   Q-EMPTY     : an empty answer, no tool calls (a turn with no text at all)
//   Q-ECHO      : "ECHO-SENTINEL as you asked" (a plain turn that echoes what it was asked to)
//   Q-TOOLREPLY : "TOOLREPLY-SENTINEL done" (a reply written by a turn with tools)
//   anything else: "STUB-TOOL-TURNS-OK"
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_OPENAI_RECORD;
// Comma-separated strings; the record says which ones each request carried anywhere.
const SENTINELS = (process.env.STUB_OPENAI_SENTINELS ?? "").split(",").filter(Boolean);

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function plan(messages) {
  let lastUser = -1;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    if (messages[i]?.role === "user") {
      lastUser = i;
      break;
    }
  }
  // Markers are read from the trigger only (the last paragraph): a framed
  // history block before it can quote earlier markers.
  const fullText = lastUser >= 0 ? textOf(messages[lastUser].content) : "";
  const userText = fullText.split("\n\n").at(-1) ?? "";
  plan.lastTrigger = userText;
  const toolResults = messages.slice(lastUser + 1).filter((message) => message?.role === "tool").length;
  const call = (n) => ({ id: `call_${n}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: "README.md" }) } });
  if (userText.includes("Q-TOOL-TURN")) {
    if (toolResults === 0) return { content: "INTERMEDIATE-ONE", toolCalls: [call(1)] };
    if (toolResults === 1) return { content: "INTERMEDIATE-TWO", toolCalls: [call(2)] };
    return { content: "FINAL-ANSWER-OK" };
  }
  if (userText.includes("Q-EMPTY")) return { content: "" };
  if (userText.includes("Q-ECHO")) return { content: "ECHO-SENTINEL as you asked" };
  if (userText.includes("Q-TOOLREPLY")) return { content: "TOOLREPLY-SENTINEL done" };
  if (userText.includes("Q-SLOW")) return { content: "SLOW-ANSWER", delayMs: Number(process.env.STUB_OPENAI_SLOW_MS ?? 5000) };
  if (userText.includes("Q-HANG")) return { content: "LATE-ANSWER", delayMs: Number(process.env.STUB_OPENAI_HANG_MS ?? 8000) };
  if (userText.includes("Q-RUN-FAIL")) {
    if (toolResults === 0) return { content: "INTERMEDIATE-RF", toolCalls: [call(1)] };
    return { error: 400 };
  }
  if (userText.includes("Q-NO-FINAL")) {
    if (toolResults === 0) return { content: "INTERMEDIATE-NF", toolCalls: [call(1)] };
    return { content: "" };
  }
  return { content: "STUB-TOOL-TURNS-OK" };
}

const server = createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => {
    body += chunk;
  });
  req.on("end", () => {
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "stub-model", object: "model", owned_by: "stub" }] }));
      return;
    }
    if (req.method === "POST" && req.url?.startsWith("/v1/chat/completions")) {
      let parsed = {};
      try {
        parsed = JSON.parse(body || "{}");
      } catch {
        // empty body
      }
      const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
      const step = plan(messages);
      if (RECORD) {
        const sentinels = SENTINELS.filter((sentinel) => body.includes(sentinel));
        appendFileSync(RECORD, `${JSON.stringify({ trigger: plan.lastTrigger, step, tools: (parsed.tools ?? []).map((t) => t?.function?.name), sentinels })}\n`);
      }
      if (step.delayMs) {
        const finish = () => {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify({ id: "chatcmpl-tools", object: "chat.completion", created: Math.floor(Date.now() / 1000), model: "stub-model",
            choices: [{ index: 0, message: { role: "assistant", content: step.content }, finish_reason: "stop" }], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } }));
        };
        if (parsed.stream) {
          setTimeout(() => {
            res.writeHead(200, { "content-type": "text/event-stream" });
            const base = { id: "chatcmpl-tools", object: "chat.completion.chunk", created: Math.floor(Date.now() / 1000), model: "stub-model" };
            res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content: step.content }, finish_reason: null }] })}\n\n`);
            res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
            res.write("data: [DONE]\n\n");
            res.end();
          }, step.delayMs);
        } else {
          setTimeout(finish, step.delayMs);
        }
        return;
      }
      if (step.error) {
        res.writeHead(step.error, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { message: "stub: scripted failure", type: "invalid_request_error" } }));
        return;
      }
      const created = Math.floor(Date.now() / 1000);
      const model = typeof parsed.model === "string" ? parsed.model : "stub-model";
      const finish = step.toolCalls ? "tool_calls" : "stop";
      const usage = { prompt_tokens: 8, completion_tokens: 6, total_tokens: 14 };
      if (parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
        const base = { id: "chatcmpl-tools", object: "chat.completion.chunk", created, model };
        const chunks = [{ ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] }];
        if (step.content) chunks.push({ ...base, choices: [{ index: 0, delta: { content: step.content }, finish_reason: null }] });
        if (step.toolCalls) {
          chunks.push({
            ...base,
            choices: [{ index: 0, delta: { tool_calls: step.toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }],
          });
        }
        chunks.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] });
        chunks.push({ ...base, choices: [], usage });
        for (const chunk of chunks) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
        res.write("data: [DONE]\n\n");
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        id: "chatcmpl-tools",
        object: "chat.completion",
        created,
        model,
        choices: [{ index: 0, message: { role: "assistant", content: step.content, ...(step.toolCalls ? { tool_calls: step.toolCalls } : {}) }, finish_reason: finish }],
        usage,
      }));
      return;
    }
    res.writeHead(404, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: { message: `stub: no route for ${req.method} ${req.url}` } }));
  });
});

server.listen(0, "127.0.0.1", () => {
  console.log(JSON.stringify({ port: server.address().port }));
});

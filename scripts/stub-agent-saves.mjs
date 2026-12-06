// OpenAI-compatible stub for the agent-saves smoke (#342 PR B): a scripted chat model that calls tools.
// Serves GET /v1/models and POST /v1/chat/completions (SSE and JSON). Prints {"port": N} once listening.
//
// The script is a JSON file (STUB_AGENT_SAVES_SCRIPT), read on every request so a smoke can change it:
//   [{ "match": "<text in the latest user message>", "steps": [[{ "name": "<tool>", "arguments": {...} }, ...], ...],
//      "final": "<reply text>" }]
// The first entry whose `match` is in the latest user message is used. Step n (n = how many assistant tool rounds
// follow that user message) makes those tool calls in one assistant message; after the last step the reply is
// `final`, then " | " and every tool result of this turn (so the reply says what the tools said). No entry:
// "STUB-AGENT-SAVES-OK".
// STUB_AGENT_SAVES_RECORD: one JSON line per chat request: { trigger, round, tools, system, notes, plans, toolMessages, calls, reply }
// (notes: every <working-note> block in the request; plans: every <plan> block).
import { appendFileSync, readFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_AGENT_SAVES_RECORD;
const SCRIPT = process.env.STUB_AGENT_SAVES_SCRIPT;

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function script() {
  if (!SCRIPT) return [];
  try {
    return JSON.parse(readFileSync(SCRIPT, "utf8"));
  } catch {
    return [];
  }
}

function plan(messages) {
  let lastUser = -1;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    if (messages[i]?.role === "user") {
      lastUser = i;
      break;
    }
  }
  const trigger = lastUser >= 0 ? textOf(messages[lastUser].content) : "";
  const after = messages.slice(lastUser + 1);
  const round = after.filter((message) => message?.role === "assistant").length;
  const toolMessages = after.filter((message) => message?.role === "tool").map((message) => textOf(message.content));
  const entry = script().find((candidate) => typeof candidate.match === "string" && trigger.includes(candidate.match));
  if (!entry) return { trigger, round, toolMessages, content: "STUB-AGENT-SAVES-OK" };
  const steps = Array.isArray(entry.steps) ? entry.steps : [];
  if (round < steps.length) {
    const calls = steps[round].map((call, n) => ({ id: `call_${round}_${n}`, type: "function", function: { name: call.name, arguments: typeof call.arguments === "string" ? call.arguments : JSON.stringify(call.arguments ?? {}) } }));
    return { trigger, round, toolMessages, content: "", toolCalls: calls };
  }
  return { trigger, round, toolMessages, content: [entry.final ?? "STUB-AGENT-SAVES-DONE", ...toolMessages].join(" | ") };
}

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf-8");
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "m1", object: "model", owned_by: "stub" }] }));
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
      const system = messages.filter((message) => message?.role === "system" || message?.role === "developer").map((message) => textOf(message.content)).join("\n");
      // Every working-note block anywhere in the request (system prompt or messages).
      const allText = messages.map((message) => textOf(message?.content)).join("\n");
      const notes = [...allText.matchAll(/<working-note>[\s\S]*?<\/working-note>/g)].map((m) => m[0]);
      // Every <plan> block (#342 item 3: the todo tool's plan).
      const plans = [...allText.matchAll(/<plan>[\s\S]*?<\/plan>/g)].map((m) => m[0]);
      if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ trigger: step.trigger, round: step.round, tools: (parsed.tools ?? []).map((t) => t?.function?.name), system, notes, plans, toolMessages: step.toolMessages, calls: (step.toolCalls ?? []).map((c) => c.function.name), reply: step.toolCalls ? undefined : step.content })}\n`);
      const created = Math.floor(Date.now() / 1000);
      const model = typeof parsed.model === "string" ? parsed.model : "m1";
      const finish = step.toolCalls ? "tool_calls" : "stop";
      const usage = { prompt_tokens: 8, completion_tokens: 6, total_tokens: 14 };
      if (parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
        const base = { id: "chatcmpl-saves", object: "chat.completion.chunk", created, model };
        const out = [{ ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] }];
        if (step.content) out.push({ ...base, choices: [{ index: 0, delta: { content: step.content }, finish_reason: null }] });
        if (step.toolCalls) out.push({ ...base, choices: [{ index: 0, delta: { tool_calls: step.toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }] });
        out.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finish }] });
        out.push({ ...base, choices: [], usage });
        for (const chunk of out) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
        res.write("data: [DONE]\n\n");
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        id: "chatcmpl-saves", object: "chat.completion", created, model,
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

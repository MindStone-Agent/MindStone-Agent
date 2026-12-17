// OpenAI-compatible stub for the overflow recovery smoke (issue #642).
// - A chat turn is answered "ACK <marker>", the newest TURN-NN marker it was sent.
// - When the newest user message carries "LOOP", the stub asks for read tool calls on files in
//   STUB_TOOL_DIR until STUB_TOOL_CALLS results are in the turn, then answers "ACK <marker>".
// - A summary request (its system prompt names a "context summarization assistant") is answered
//   with a short "STUB-SUMMARY-<n>" reply unless STUB_SUMMARY_FAIL=1 or its prompt is over
//   STUB_SUMMARY_PROMPT_MAX tokens, in which case it stops with "length" and an incomplete reply.
// - A non-summary request whose prompt is within 1% of STUB_WINDOW returns finish_reason "length"
//   with completion_tokens 1, the way a provider with no room left reports a full window. Once a
//   turn got that reply, later requests for the same marker are answered normally.
// - With STUB_OVERFLOW_ERROR=1, a non-summary request over STUB_WINDOW instead gets HTTP 400 "prompt too long;
//   exceeded max context length by N tokens" with no usage, the way an explicit provider refusal reports it.
// - Usage reports prompt tokens as (characters of messages and tool schemas / 4) * STUB_TOKEN_RATIO.
// Each request is recorded to STUB_RECORD as one JSON line.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_RECORD;
const WINDOW = Number(process.env.STUB_WINDOW ?? 0);
const RATIO = Number(process.env.STUB_TOKEN_RATIO ?? 1);
const TOOL_CALLS = Number(process.env.STUB_TOOL_CALLS ?? 0);
const TOOL_DIR = process.env.STUB_TOOL_DIR ?? "";
const SUMMARY_FAIL = process.env.STUB_SUMMARY_FAIL === "1";
const SUMMARY_PROMPT_MAX = Number(process.env.STUB_SUMMARY_PROMPT_MAX ?? Number.POSITIVE_INFINITY);
const OVERFLOW_ERROR = process.env.STUB_OVERFLOW_ERROR === "1";
let summaries = 0;
const overflowSeen = new Set();

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return content === undefined || content === null ? "" : JSON.stringify(content);
  return content.map((part) => (typeof part === "string" ? part : typeof part?.text === "string" ? part.text : "")).join("\n");
}
function uniqueInOrder(values) {
  return [...new Set(values)];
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
    if (!(req.method === "POST" && req.url?.startsWith("/v1/chat/completions"))) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: `stub: no route for ${req.method} ${req.url}` } }));
      return;
    }
    let parsed = {};
    try {
      parsed = JSON.parse(body || "{}");
    } catch {
      // an empty body is answered like any other
    }
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
    const conversation = messages.filter((m) => m?.role !== "system" && m?.role !== "developer");
    const allText = messages.map((m) => [textOf(m?.content), typeof m?.reasoning_content === "string" ? m.reasoning_content : "", Array.isArray(m?.tool_calls) ? JSON.stringify(m.tool_calls) : ""].join("")).join("\n");
    const toolsChars = Array.isArray(parsed.tools) && parsed.tools.length > 0 ? JSON.stringify(parsed.tools).length : 0;
    const promptTokens = Math.ceil(((allText.length + toolsChars) / 4) * RATIO);
    const completionBudget = Number(parsed.max_completion_tokens ?? parsed.max_tokens ?? 0);
    const isSummary = /context summarization assistant/i.test(system);
    const lastUserIndex = messages.map((m) => m?.role).lastIndexOf("user");
    const conversationText = conversation.map((m) => textOf(m?.content)).join("\n");
    const markerMatches = conversationText.match(/TURN-\d{2,3}/g) ?? [];
    const newestMarker = markerMatches.at(-1) ?? "no-marker";
    const markers = uniqueInOrder(markerMatches);
    const summarySentinels = uniqueInOrder(conversationText.match(/STUB-SUMMARY-\d+/g) ?? []);
    const toolResultsInTurn = lastUserIndex < 0 ? 0 : messages.slice(lastUserIndex + 1).filter((m) => m?.role === "tool").length;
    const loopTurn = /LOOP/.test(conversationText);
    const nearWindow = WINDOW > 0 && promptTokens >= WINDOW * 0.99;
    const lengthOverflow = !isSummary && nearWindow;
    const summaryFailure = isSummary && (SUMMARY_FAIL || promptTokens > SUMMARY_PROMPT_MAX);

    if (OVERFLOW_ERROR && !isSummary && WINDOW > 0 && promptTokens > WINDOW) {
      overflowSeen.add(newestMarker);
      if (RECORD) {
        appendFileSync(RECORD, `${JSON.stringify({ kind: "overflow-error", marker: newestMarker, markers, summarySentinels, promptTokens, completionBudget, toolResultsInTurn, toolPath: null, finishReason: "error", reply: "", lengthOverflow: false, summaryFailure: false })}\n`);
      }
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: `prompt too long; exceeded max context length by ${promptTokens - WINDOW} tokens`, type: "invalid_request_error" } }));
      return;
    }

    let kind = "turn";
    let reply;
    let finishReason = "stop";
    let completionTokens;
    let toolPath;
    if (isSummary) {
      kind = "summary";
      if (summaryFailure) {
        finishReason = "length";
        reply = `STUB-PARTIAL-SUMMARY-${summaries + 1}: incomplete`;
        completionTokens = Math.max(1, completionBudget);
      } else {
        summaries += 1;
        reply = `STUB-SUMMARY-${summaries}: earlier context covered ${markers.join(", ") || "nothing marked"}.`;
        completionTokens = Math.ceil(reply.length / 4);
      }
    } else if (lengthOverflow) {
      kind = "overflow-length";
      finishReason = "length";
      reply = "";
      completionTokens = 1;
      overflowSeen.add(newestMarker);
    } else if (loopTurn && TOOL_CALLS > 0 && toolResultsInTurn < TOOL_CALLS && !overflowSeen.has(newestMarker)) {
      kind = "tool";
      toolPath = `${TOOL_DIR}/chunk-${toolResultsInTurn}.txt`;
      finishReason = "tool_calls";
      reply = "";
      completionTokens = 2;
    } else {
      reply = `ACK ${newestMarker}`;
      completionTokens = Math.ceil(reply.length / 4);
    }

    if (RECORD) {
      appendFileSync(
        RECORD,
        `${JSON.stringify({
          kind,
          marker: newestMarker,
          markers,
          summarySentinels,
          promptTokens,
          completionBudget,
          toolResultsInTurn,
          toolPath: toolPath ?? null,
          finishReason,
          reply,
          lengthOverflow,
          summaryFailure,
        })}\n`,
      );
    }

    const usage = { prompt_tokens: promptTokens, completion_tokens: completionTokens, total_tokens: promptTokens + completionTokens };
    const created = Math.floor(Date.now() / 1000);
    const model = typeof parsed.model === "string" ? parsed.model : "stub-model";
    if (parsed.stream) {
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
      const base = { id: "chatcmpl-stub", object: "chat.completion.chunk", created, model };
      const chunks = [{ ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] }];
      if (kind === "tool") {
        const call = { index: 0, id: `call_${Date.now()}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: toolPath }) } };
        chunks.push({ ...base, choices: [{ index: 0, delta: { tool_calls: [call] }, finish_reason: null }] });
      } else if (reply) {
        chunks.push({ ...base, choices: [{ index: 0, delta: { content: reply }, finish_reason: null }] });
      }
      chunks.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: finishReason }] });
      chunks.push({ ...base, choices: [], usage });
      for (const chunk of chunks) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
      res.write("data: [DONE]\n\n");
      res.end();
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({
      id: "chatcmpl-stub",
      object: "chat.completion",
      created,
      model,
      choices: [{
        index: 0,
        message: kind === "tool"
          ? { role: "assistant", content: null, tool_calls: [{ id: `call_${Date.now()}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: toolPath }) } }] }
          : { role: "assistant", content: reply },
        finish_reason: finishReason,
      }],
      usage,
    }));
  });
});

server.listen(0, "127.0.0.1", () => {
  console.log(JSON.stringify({ port: server.address().port }));
});

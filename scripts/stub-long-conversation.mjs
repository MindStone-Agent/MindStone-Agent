// OpenAI-compatible stub for the long-conversation smoke (#178, #502).
// - A chat turn is answered "ACK <marker>", the newest TURN-NN marker it was sent.
// - A summary request (Pi's compaction: its system prompt names a "context summarization
//   assistant") is answered "STUB-SUMMARY-<n>" plus the markers it was asked to summarize.
// - Usage reports prompt tokens as the request's characters / 4 (messages and the tool schemas, as a provider
//   counts them), times STUB_TOKEN_RATIO (default 1; above 1 is a provider whose tokenizer counts more than
//   characters / 4), so Pi's own threshold check sees the conversation grow.
// - With STUB_LONG_WINDOW set, a request over that many tokens is refused as a real provider refuses it:
//   HTTP 400, "This model's maximum context length is N tokens...". With STUB_COUNT_COMPLETION=1 the
//   request's max_completion_tokens (or max_tokens) counts against the window too, as some providers do.
// - Each request is recorded to STUB_LONG_RECORD as one JSON line: its kind, the TURN markers and
//   STUB-SUMMARY sentinels it carried, its message count and size. What the model was sent, not
//   what the caller logged.
// Prints {"port": N} once listening; runs until killed.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_LONG_RECORD;
const WINDOW = Number(process.env.STUB_LONG_WINDOW ?? 0);
const RATIO = Number(process.env.STUB_TOKEN_RATIO ?? 1);
const COUNT_COMPLETION = process.env.STUB_COUNT_COMPLETION === "1";
let summaries = 0;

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
    const allText = messages.map((m) => textOf(m?.content)).join("\n");
    const isSummary = /context summarization assistant/i.test(system);
    // Markers in the conversation messages only (a summary request carries them inside its one user message).
    const conversationText = conversation.map((m) => textOf(m?.content)).join("\n");
    const markers = uniqueInOrder(conversationText.match(/TURN-\d{2,3}/g) ?? []);
    const summarySentinels = uniqueInOrder(conversationText.match(/STUB-SUMMARY-\d+/g) ?? []);
    const userMarkers = uniqueInOrder(
      conversation.filter((m) => m?.role === "user").flatMap((m) => textOf(m.content).match(/^TURN-\d{2,3}/gm) ?? []),
    );
    const toolsChars = Array.isArray(parsed.tools) && parsed.tools.length > 0 ? JSON.stringify(parsed.tools).length : 0;
    const promptTokens = Math.ceil(((allText.length + toolsChars) / 4) * RATIO);
    const completionBudget = Number(parsed.max_completion_tokens ?? parsed.max_tokens ?? 0);
    const counted = promptTokens + (COUNT_COMPLETION ? completionBudget : 0);
    if (WINDOW > 0 && counted > WINDOW) {
      if (RECORD) {
        appendFileSync(RECORD, `${JSON.stringify({ kind: "overflow", promptTokens, completionBudget, counted, toolsChars, messageCount: conversation.length, markers, userMarkers, summarySentinels })}\n`);
      }
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({
        error: {
          message: `This model's maximum context length is ${WINDOW} tokens. However, you requested ${counted} tokens (${promptTokens} in the messages, ${COUNT_COMPLETION ? completionBudget : 0} in the completion). Please reduce the length of the messages.`,
          type: "invalid_request_error",
          param: "messages",
          code: "context_length_exceeded",
        },
      }));
      return;
    }
    let reply;
    if (isSummary) {
      summaries += 1;
      reply = `STUB-SUMMARY-${summaries}: an earlier part of this conversation covered ${markers.join(", ") || "nothing marked"}.`;
    } else {
      const newest = userMarkers.at(-1) ?? "no-marker";
      reply = `ACK ${newest}`;
    }
    if (RECORD) {
      appendFileSync(
        RECORD,
        `${JSON.stringify({
          kind: isSummary ? "summary" : "turn",
          stream: parsed.stream === true,
          messageCount: conversation.length,
          chars: allText.length,
          systemChars: system.length,
          toolsChars,
          promptTokens,
          completionBudget,
          markers,
          userMarkers,
          summarySentinels,
          reply,
        })}\n`,
      );
    }
    const created = Math.floor(Date.now() / 1000);
    const model = typeof parsed.model === "string" ? parsed.model : "stub-model";
    const completionTokens = Math.ceil(reply.length / 4);
    const usage = { prompt_tokens: promptTokens, completion_tokens: completionTokens, total_tokens: promptTokens + completionTokens };
    if (parsed.stream) {
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
      const base = { id: "chatcmpl-stub", object: "chat.completion.chunk", created, model };
      for (const chunk of [
        { ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] },
        { ...base, choices: [{ index: 0, delta: { content: reply }, finish_reason: null }] },
        { ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
        { ...base, choices: [], usage },
      ]) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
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
      choices: [{ index: 0, message: { role: "assistant", content: reply }, finish_reason: "stop" }],
      usage,
    }));
  });
});

server.listen(0, "127.0.0.1", () => {
  console.log(JSON.stringify({ port: server.address().port }));
});

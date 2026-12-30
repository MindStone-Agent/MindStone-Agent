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
// - Each request is recorded to STUB_LONG_RECORD as one JSON line: its kind, when it arrived (at, ms), the TURN
//   markers and STUB-SUMMARY sentinels it carried, its message count and size. What the model was sent, not
//   what the caller logged.
// - With STUB_DELAY_FILE set, while that file exists a turn's reply waits the milliseconds written in it.
// - With STUB_SUMMARY_FAIL_FILE set, while that file exists a summary request is refused (HTTP 400).
// Prints {"port": N} once listening; runs until killed.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_LONG_RECORD;
const WINDOW = Number(process.env.STUB_LONG_WINDOW ?? 0);
const RATIO = Number(process.env.STUB_TOKEN_RATIO ?? 1);
const COUNT_COMPLETION = process.env.STUB_COUNT_COMPLETION === "1";
// STUB_RICH=1: a turn that offers tools is answered first with thinking and a tool call, then (once the tool result is
// back) with the usual ACK, so the conversation carries tool calls, tool results and thinking.
const RICH = process.env.STUB_RICH === "1";
// STUB_LENGTH_BELOW=N: a reply whose budget (max_completion_tokens) is under N tokens fills it and stops with "length",
// as a model writing a long answer does; with STUB_LENGTH_EVERY=K, only every K-th turn reply does.
const LENGTH_BELOW = Number(process.env.STUB_LENGTH_BELOW ?? 0);
const LENGTH_EVERY = Number(process.env.STUB_LENGTH_EVERY ?? 1);
// STUB_DELAY_FILE: while that file exists, a turn's reply (not a summary's) waits the milliseconds written in it, so
// two conversations' turns are in flight at the same time (#510).
const DELAY_FILE = process.env.STUB_DELAY_FILE;
// STUB_SUMMARY_FAIL_FILE: while that file exists, a summary request is refused (HTTP 400, not retried) and recorded as
// "summary_refused", so the compaction can't write its summary (#510).
const SUMMARY_FAIL_FILE = process.env.STUB_SUMMARY_FAIL_FILE;
let turnReplies = 0;
/** What a provider counts for an image part (the same 4,800 characters Pi estimates). */
const IMAGE_CHARS = 4800;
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
    // Everything a provider counts in a message: its text, thinking it is sent back (reasoning_content), its tool calls,
    // and its images.
    const imagesOf = (m) => (Array.isArray(m?.content) ? m.content.filter((part) => part?.type === "image_url").length : 0);
    const messageText = (m) => [textOf(m?.content), typeof m?.reasoning_content === "string" ? m.reasoning_content : "", Array.isArray(m?.tool_calls) ? JSON.stringify(m.tool_calls) : ""].join("");
    const allText = messages.map(messageText).join("\n") + "x".repeat(messages.reduce((n, m) => n + imagesOf(m), 0) * IMAGE_CHARS);
    const toolCallsSent = messages.filter((m) => Array.isArray(m?.tool_calls) && m.tool_calls.length > 0).length;
    const thinkingSent = messages.reduce((n, m) => n + (typeof m?.reasoning_content === "string" ? m.reasoning_content.length : 0), 0);
    const imagesSent = messages.reduce((n, m) => n + imagesOf(m), 0);
    const lastRole = messages.at(-1)?.role;
    const longRepliesSent = messages.filter((m) => m?.role === "assistant" && messageText(m).includes("and so the long answer goes on")).length;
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
    if (isSummary && SUMMARY_FAIL_FILE && existsSync(SUMMARY_FAIL_FILE)) {
      if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ kind: "summary_refused", at: Date.now(), messageCount: conversation.length, markers, summarySentinels })}\n`);
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "stub: summary refused for this test", type: "invalid_request_error", code: "stub_summary_refused" } }));
      return;
    }
    let reply;
    const richCall = RICH && !isSummary && lastRole === "user" && Array.isArray(parsed.tools) && parsed.tools.length > 0;
    const richTool = richCall ? (parsed.tools.find((tool) => /todo/.test(tool?.function?.name ?? "")) ?? parsed.tools[0]).function.name : undefined;
    if (!isSummary) turnReplies += 1;
    const lengthStop = !isSummary && LENGTH_BELOW > 0 && completionBudget > 0 && completionBudget < LENGTH_BELOW && turnReplies % LENGTH_EVERY === 0;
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
          at: Date.now(),
          stream: parsed.stream === true,
          messageCount: conversation.length,
          chars: allText.length,
          systemChars: system.length,
          toolsChars,
          promptTokens,
          completionBudget,
          toolCallsSent,
          thinkingSent,
          imagesSent,
          richTool: richTool ?? null,
          lengthStop,
          longRepliesSent,
          markers,
          userMarkers,
          summarySentinels,
          reply,
        })}\n`,
      );
    }
    const created = Math.floor(Date.now() / 1000);
    const model = typeof parsed.model === "string" ? parsed.model : "stub-model";
    // A reply that fills its budget carries that much text, so the next request carries it too.
    if (lengthStop) reply = `${reply} ${"and so the long answer goes on ".repeat(Math.ceil((completionBudget * 4) / 31))}`.slice(0, completionBudget * 4);
    const completionTokens = lengthStop ? completionBudget : Math.ceil(reply.length / 4);
    const usage = { prompt_tokens: promptTokens, completion_tokens: completionTokens, total_tokens: promptTokens + completionTokens };
    const answer = () => {
      if (richCall && parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
        const base = { id: "chatcmpl-stub", object: "chat.completion.chunk", created, model };
        const thinking = `Thinking about ${userMarkers.at(-1) ?? "this"}: ` + "weighing the options carefully ".repeat(40);
        const call = { index: 0, id: `call_${Date.now()}`, type: "function", function: { name: richTool, arguments: JSON.stringify({ note: `checking ${userMarkers.at(-1) ?? ""}`.trim() }) } };
        for (const chunk of [
          { ...base, choices: [{ index: 0, delta: { role: "assistant", reasoning_content: thinking }, finish_reason: null }] },
          { ...base, choices: [{ index: 0, delta: { tool_calls: [call] }, finish_reason: null }] },
          { ...base, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
          { ...base, choices: [], usage },
        ]) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
        res.write("data: [DONE]\n\n");
        res.end();
        return;
      }
      if (parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
        const base = { id: "chatcmpl-stub", object: "chat.completion.chunk", created, model };
        for (const chunk of [
          { ...base, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] },
          { ...base, choices: [{ index: 0, delta: { content: reply }, finish_reason: null }] },
          { ...base, choices: [{ index: 0, delta: {}, finish_reason: lengthStop ? "length" : "stop" }] },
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
    };
    const delayMs = !isSummary && DELAY_FILE && existsSync(DELAY_FILE) ? Number(readFileSync(DELAY_FILE, "utf8")) || 0 : 0;
    if (delayMs > 0) setTimeout(answer, delayMs);
    else answer();
  });
});

server.listen(0, "127.0.0.1", () => {
  console.log(JSON.stringify({ port: server.address().port }));
});

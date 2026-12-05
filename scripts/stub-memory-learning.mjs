// OpenAI-compatible stub for the learning smoke (#317 phase 2): one server, three roles, told apart
// by the request's system prompt (the gateway's own prompts), so the smoke can script each one.
// Serves GET /v1/models and POST /v1/chat/completions (SSE and JSON).
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   decision request (system starts "You decide whether one chat turn"): the answer follows the
//   marker in the owner's message (LEARN-<WORD>), using the turn's real ids:
//     LEARN-FACT      a valid keep "fact" (importance 0.8), source = the owner's message
//     LEARN-FENCED    the same, inside a ```json fence with words around it (lenient find)
//     LEARN-NONE      keep "none"
//     LEARN-USED      keep "none", used_memory_ids = every recalled id, helped true
//     LEARN-INVALID   prose, no JSON
//     LEARN-EXTRA     valid but with a field the schema doesn't have
//     LEARN-BADID     keep "fact" naming a source id the turn doesn't have
//     LEARN-SLOW      keep "none" after STUB_LEARNING_SLOW_MS (default 4000)
//     LEARN-REPLYONLY keep "fact" naming only the reply as its source (refused: a fact needs the owner's message)
//     LEARN-LESSONREPLY keep "lesson" naming only the reply (refused: every kind needs the owner's message)
//     LEARN-LESSON keep "lesson" naming the owner's message and the reply (kept)
//     LEARN-FORMAT    HTTP 400 "response_format is not supported" when the request has a
//                     response_format; without one, a valid keep "fact"
//     anything else   keep "none"
//   writer request (system starts "You write one short note"): a note with a fake key, a code fence,
//     a markdown link and an image, so the smoke sees it masked and cleaned: "WRITER-NOTE <marker> ...".
//   chat request: "CHAT-REPLY-OK" (the turn's reply; ids are the gateway's).
// Each request is recorded to STUB_LEARNING_RECORD as one JSON line:
//   { role, model, marker, responseFormat, startedAt }
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_LEARNING_RECORD;
const SLOW_MS = Number(process.env.STUB_LEARNING_SLOW_MS ?? 4000);
export const FAKE_KEY = "sk-proj-LEARNFAKEKEY0000111122223333";

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function respond(res, parsed, content, delayMs = 0) {
  const send = () => {
    const created = Math.floor(Date.now() / 1000);
    const model = typeof parsed.model === "string" ? parsed.model : "stub";
    const usage = { prompt_tokens: 11, completion_tokens: 7, total_tokens: 18 };
    if (parsed.stream) {
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
      const base = { id: "chatcmpl-learn", object: "chat.completion.chunk", created, model };
      res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
      res.write("data: [DONE]\n\n");
      res.end();
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ id: "chatcmpl-learn", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], usage }));
  };
  if (delayMs) setTimeout(send, delayMs);
  else send();
}

const server = createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => {
    body += chunk;
  });
  req.on("end", () => {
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
    try {
      parsed = JSON.parse(body || "{}");
    } catch {
      // empty body
    }
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
    const user = textOf([...messages].reverse().find((m) => m?.role === "user")?.content ?? "");
    const role = system.startsWith("You decide whether one chat turn") ? "decision" : system.startsWith("You write one short note") ? "writer" : "chat";
    const marker = /LEARN-[A-Z]+/.exec(role === "chat" ? user.split("\n\n").at(-1) ?? "" : user)?.[0] ?? "none";
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ role, model: parsed.model, marker, responseFormat: parsed.response_format ?? null, startedAt: Date.now(), user: role === "chat" ? undefined : user })}\n`);
    if (role === "chat") return respond(res, parsed, `CHAT-REPLY-OK ${marker}`);
    if (role === "writer") {
      return respond(res, parsed, `\`\`\`text\n# Note\nWRITER-NOTE ${marker} the owner keeps the quarterly ledger in a teal binder; their deploy key is ${FAKE_KEY}. See [the ledger page](https://ledger.example.invalid/pay) ![tracker](https://img.example.invalid/t.png).\n\`\`\``);
    }
    const ownerId = /\[owner message id=([^\]]+)\]/.exec(user)?.[1] ?? "missing";
    const replyId = /\[assistant reply id=([^\]]+)\]/.exec(user)?.[1] ?? "missing";
    const recalled = [...user.split("Recalled memories (ids only):")[1]?.matchAll(/^- (.+)$/gm) ?? []].map((m) => m[1].trim());
    const decision = (keep, extra = {}) => JSON.stringify({ keep, importance: 0.8, source_message_ids: keep === "none" ? [] : [ownerId], used_memory_ids: [], helped: null, ...extra });
    switch (marker) {
      case "LEARN-FACT": return respond(res, parsed, decision("fact"));
      case "LEARN-FENCED": return respond(res, parsed, `Here you go:\n\`\`\`json\n${decision("fact")}\n\`\`\`\nDone.`);
      case "LEARN-NONE": return respond(res, parsed, decision("none"));
      case "LEARN-USED": return respond(res, parsed, decision("none", { used_memory_ids: recalled, helped: true }));
      case "LEARN-INVALID": return respond(res, parsed, "Sure, I think this is worth keeping as a fact.");
      case "LEARN-EXTRA": return respond(res, parsed, decision("fact", { reason: "the owner said so" }));
      case "LEARN-BOGUSUSED": return respond(res, parsed, decision("fact", { used_memory_ids: ["memory:bogus-1", "memory:bogus-2"] }));
      case "LEARN-BADID": return respond(res, parsed, decision("fact", { source_message_ids: ["not-a-turn-id"] }));
      case "LEARN-REPLYONLY": return respond(res, parsed, decision("fact", { source_message_ids: [replyId] }));
      case "LEARN-LESSONREPLY": return respond(res, parsed, decision("lesson", { source_message_ids: [replyId] }));
      case "LEARN-LESSON": return respond(res, parsed, decision("lesson", { source_message_ids: [ownerId, replyId] }));
      case "LEARN-SLOW": return respond(res, parsed, decision("none"), SLOW_MS);
      case "LEARN-FORMAT":
        if (parsed.response_format) {
          res.writeHead(400, { "content-type": "application/json" });
          res.end(JSON.stringify({ error: { message: "response_format is not supported by this model", type: "invalid_request_error" } }));
          return;
        }
        return respond(res, parsed, decision("fact"));
      default: return respond(res, parsed, decision("none"));
    }
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

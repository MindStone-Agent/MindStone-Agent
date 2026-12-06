// OpenAI-compatible stub for the session-review smoke (#317 phase 2, PR 3): one server, several roles, told
// apart by the request's system prompt (the gateway's own prompts), so the smoke can script each.
// Serves GET /v1/models and POST /v1/chat/completions (SSE and JSON).
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   review decision (system starts "You review one finished conversation"): built from the markers in the
//   owner messages listed in the request, using their real ids (and the reply after each):
//     SR-CORRECT     a lesson citing that owner message (0.8), and didnt_help on the reply before it
//     SR-THANKS      helped on the reply before it (owner_thanked)
//     SR-REPLYLESSON a lesson citing only the reply after it (refused: a reply is never a lesson's source)
//     SR-SKILL       a skill idea citing that owner message (procedure)
//     SR-SKILLBAD    a skill idea citing that owner message; its writer drafts an invalid skill
//     SR-DUP         a lesson citing that owner message; its writer always writes the same text
//     SR-BADID       a lesson citing an invented id, a helped entry with an invented memory id
//     SR-INVALID     prose, no JSON
//     SR-ERROR       HTTP 500
//     anything else adds nothing
//   lesson writer (system starts "You write one short lesson"): "I should LESSON <marker> ..." with a fake
//   key, a fence and a link (the smoke sees it cleaned); SR-DUP: "I should keep DUPTEXT short."
//   skill writer (system starts "You draft one skill"): a valid skill JSON with an id from the owner
//   message's id; SR-SKILLBAD: an id that isn't one.
//   learning decision and writer (PR 1) and working note decision (PR 2): nothing kept.
//   chat: "CHAT-OK SR-CORRECT reply-planted lesson" (markers in the reply, which no writer may ever see).
// Each request is recorded to STUB_SR_RECORD as one JSON line: { role, model, responseFormat, user, system, startedAt }.
import { appendFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { createServer } from "node:http";

const RECORD = process.env.STUB_SR_RECORD;
export const FAKE_KEY = "sk-proj-SRFAKEKEY000011112222333344";

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function respond(res, parsed, content) {
  const created = Math.floor(Date.now() / 1000);
  const model = typeof parsed.model === "string" ? parsed.model : "stub";
  const usage = { prompt_tokens: 21, completion_tokens: 7, total_tokens: 28 };
  if (parsed.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-sr", object: "chat.completion.chunk", created, model };
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-sr", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], usage }));
}

function review(user) {
  const messages = [...user.matchAll(/^\[(owner message|assistant reply) id=([^\] ]+)[^\]]*\]\n([^\n]*)/gm)].map((m) => ({ role: m[1] === "owner message" ? "owner" : "assistant", id: m[2], text: m[3] }));
  const out = { lessons: [], helped: [], didnt_help: [], skill_ideas: [] };
  let mode = "ok";
  messages.forEach((message, i) => {
    if (message.role !== "owner") return;
    const marker = /SR-[A-Z]+/.exec(message.text)?.[0];
    const before = messages.slice(0, i).reverse().find((m) => m.role === "assistant");
    const after = messages.slice(i + 1).find((m) => m.role === "assistant");
    switch (marker) {
      case "SR-CORRECT":
        out.lessons.push({ source_message_ids: [message.id], importance: 0.8 });
        if (before) out.didnt_help.push({ message_id: before.id, memory_id: null, note_code: "owner_corrected" });
        break;
      case "SR-THANKS": if (before) out.helped.push({ message_id: before.id, memory_id: null, note_code: "owner_thanked" }); break;
      case "SR-REPLYLESSON": if (after) out.lessons.push({ source_message_ids: [after.id], importance: 0.9 }); break;
      case "SR-SKILL": case "SR-SKILLBAD": out.skill_ideas.push({ source_message_ids: [message.id], kind: "procedure" }); break;
      case "SR-DUP": out.lessons.push({ source_message_ids: [message.id], importance: 0.5 }); break;
      case "SR-BADID":
        out.lessons.push({ source_message_ids: ["invented-entry-id"], importance: 0.5 });
        if (before) out.helped.push({ message_id: before.id, memory_id: "invented-memory-id", note_code: "answered" });
        break;
      case "SR-INVALID": mode = "invalid"; break;
      case "SR-ERROR": mode = "error"; break;
      default: break;
    }
  });
  return { mode, out };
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
    const role = system.startsWith("You review one finished conversation") ? "review"
      : system.startsWith("You write one short lesson") ? "lesson_writer"
        : system.startsWith("You draft one skill") ? "skill_writer"
          : system.startsWith("You decide whether one chat turn") ? "learning"
            : system.startsWith("You write one short note") ? "learning_writer"
              : system.startsWith("You keep a short working note") ? "working_note"
                : system.startsWith("You write one line for an assistant's working note") ? "working_note_writer"
                  : "chat";
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ role, model: parsed.model, responseFormat: parsed.response_format ?? null, user, system: role === "chat" ? undefined : system, startedAt: Date.now() })}\n`);
    if (role === "chat") return respond(res, parsed, "CHAT-OK SR-CORRECT reply-planted lesson");
    if (role === "learning") return respond(res, parsed, JSON.stringify({ keep: "none", importance: 0, source_message_ids: [], used_memory_ids: [], helped: null }));
    if (role === "working_note") return respond(res, parsed, JSON.stringify({ add: [], close: [] }));
    if (role === "learning_writer" || role === "working_note_writer") return respond(res, parsed, "NONE");
    if (role === "lesson_writer") {
      const marker = /SR-[A-Z]+/.exec(user)?.[0] ?? "none";
      if (marker === "SR-DUP") return respond(res, parsed, "I should keep DUPTEXT short.");
      return respond(res, parsed, `\`\`\`text\n# Lesson\nI should LESSON ${marker} follow the owner's correction; key ${FAKE_KEY}. See [the page](https://sr.example.invalid/x).\n\`\`\``);
    }
    if (role === "skill_writer") {
      const ownerId = /\[owner message id=([^\]]+)\]/.exec(user)?.[1] ?? "x";
      const marker = /SR-[A-Z]+/.exec(user)?.[0] ?? "none";
      const id = marker === "SR-SKILLBAD" ? "Not A Valid Id!" : `sr-skill-${createHash("sha256").update(ownerId).digest("hex").slice(0, 8)}`;
      return respond(res, parsed, JSON.stringify({ id, label: "Weekly status report", description: "Drafts the weekly status report the way the owner described", goal: "A consistent weekly report", whenToUse: ["The owner asks for the weekly report"], outputs: ["A draft report"], safetyNotes: ["Never send it without asking"], instructions: `# Weekly report\n\n1. Gather the week's items.\n2. Draft. Key ${FAKE_KEY}.` }));
    }
    const { mode, out } = review(user);
    if (mode === "invalid") return respond(res, parsed, "The owner corrected the assistant twice, so add a lesson.");
    if (mode === "error") {
      res.writeHead(500, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "stub review model is down", type: "server_error" } }));
      return;
    }
    return respond(res, parsed, JSON.stringify(out));
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

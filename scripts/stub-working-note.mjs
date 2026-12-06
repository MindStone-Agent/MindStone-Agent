// OpenAI-compatible stub for the working-note smoke (#317 phase 2, PR 2; #201): one server, three roles,
// told apart by the request's system prompt (the gateway's own prompts), so the smoke can script each.
// Serves GET /v1/models and POST /v1/chat/completions (SSE and JSON).
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   decision request (system starts "You keep a short working note"): the ops follow the markers in the
//   owner messages listed in the request, using their real ids and the current items' real ids:
//     WN-RULE      add a rule (importance 0.9) from that message
//     WN-TASK      add a task (0.6)
//     WN-DECISION  add a decision (0.7)
//     WN-FACT      add a fact (0.3)
//     WN-DONE      close the first task item, why "done"
//     WN-REPLACE   close the first rule item, why "replaced", and add a rule from that message
//     WN-BADID     add a rule citing only an invented id, a fact citing an invented id and that message,
//                  and close an invented item id (the answer needs repairs, so no rule may be added)
//     WN-INVALID   prose, no JSON
//     WN-ERROR     HTTP 500
//     WN-NONE      add a fact from that message (the writer answers NONE for it)
//     anything else adds nothing
//   writer request (system starts "You write one line for an assistant's working note"): a line naming the
//   first marker in its owner messages, with a fake key, a fence and a link, so the smoke sees it cleaned:
//   "WN-LINE <marker> <class> ..."; NONE for WN-NONE.
//   chat request: "CHAT-OK WN-RULE reply-planted rule" (a marker in the reply, which the maintainer must never read).
// Each request is recorded to STUB_WN_RECORD as one JSON line: { role, model, responseFormat, user, system, startedAt }
// (system for chat and decision requests: the smoke reads the working-note block the chat model was given,
// and the decision prompt's wording).
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const RECORD = process.env.STUB_WN_RECORD;
export const FAKE_KEY = "sk-proj-WNFAKEKEY00001111222233334444";

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function respond(res, parsed, content) {
  const created = Math.floor(Date.now() / 1000);
  const model = typeof parsed.model === "string" ? parsed.model : "stub";
  const usage = { prompt_tokens: 13, completion_tokens: 5, total_tokens: 18 };
  if (parsed.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-wn", object: "chat.completion.chunk", created, model };
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-wn", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], usage }));
}

function decisionOps(user) {
  const owner = [...user.matchAll(/\[owner message id=([^\]]+)\]\n([^\n]*)/g)].map((m) => ({ id: m[1], text: m[2] }));
  const items = [...user.matchAll(/^\[item id=([^ \]]+) class=([a-z]+)\]/gm)].map((m) => ({ id: m[1], class: m[2] }));
  const add = [];
  const close = [];
  let mode = "ops";
  for (const message of owner) {
    const marker = /WN-[A-Z]+/.exec(message.text)?.[0];
    switch (marker) {
      case "WN-RULE": add.push({ class: "rule", source_entry_ids: [message.id], importance: 0.9 }); break;
      case "WN-TASK": add.push({ class: "task", source_entry_ids: [message.id], importance: 0.6 }); break;
      case "WN-DECISION": add.push({ class: "decision", source_entry_ids: [message.id], importance: 0.7 }); break;
      case "WN-FACT": add.push({ class: "fact", source_entry_ids: [message.id], importance: 0.3 }); break;
      case "WN-NONE": add.push({ class: "fact", source_entry_ids: [message.id], importance: 0.3 }); break;
      case "WN-DONE": { const task = items.find((i) => i.class === "task"); if (task) close.push({ item_id: task.id, why: "done" }); break; }
      case "WN-REPLACE": { const rule = items.find((i) => i.class === "rule"); if (rule) close.push({ item_id: rule.id, why: "replaced" }); add.push({ class: "rule", source_entry_ids: [message.id], importance: 0.9 }); break; }
      case "WN-BADID":
        add.push({ class: "rule", source_entry_ids: ["invented-entry-id"], importance: 0.9 });
        add.push({ class: "rule", source_entry_ids: [message.id], importance: 0.9 });
        add.push({ class: "fact", source_entry_ids: ["invented-entry-id-2", message.id], importance: 0.4 });
        close.push({ item_id: "wn-invented0", why: "stale" });
        break;
      case "WN-INVALID": mode = "invalid"; break;
      case "WN-ERROR": mode = "error"; break;
      default: break;
    }
  }
  return { mode, ops: { add, close } };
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
    const role = system.startsWith("You keep a short working note") ? "decision" : system.startsWith("You write one line for an assistant's working note") ? "writer" : system.startsWith("You decide whether one chat turn") || system.startsWith("You write one short note") ? "learning" : "chat";
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ role, model: parsed.model, responseFormat: parsed.response_format ?? null, user, system: role === "chat" || role === "decision" ? system : undefined, startedAt: Date.now() })}\n`);
    if (role === "chat" || role === "learning") return respond(res, parsed, "CHAT-OK WN-RULE reply-planted rule");
    if (role === "writer") {
      const marker = /WN-[A-Z]+/.exec(user)?.[0] ?? "none";
      if (marker === "WN-NONE") return respond(res, parsed, "NONE");
      const cls = /records (a standing rule|a decision|an open task|a fact)/.exec(system)?.[1] ?? "item";
      return respond(res, parsed, `\`\`\`text\n# Line\nWN-LINE ${marker} ${cls.split(" ").at(-1)} the owner said so; key ${FAKE_KEY}. See [the page](https://wn.example.invalid/x).\n\`\`\``);
    }
    const { mode, ops } = decisionOps(user);
    if (mode === "invalid") return respond(res, parsed, "I think the owner set a rule, so add it.");
    if (mode === "error") {
      res.writeHead(500, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "stub decision model is down", type: "server_error" } }));
      return;
    }
    return respond(res, parsed, JSON.stringify(ops));
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

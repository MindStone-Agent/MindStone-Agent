// Stub for the working-note smoke (#317 phase 2, PR 2; #201): an Ollama-like server with chat
// (OpenAI-compatible GET /v1/models and POST /v1/chat/completions, SSE and JSON) and the decision routes
// (/v1/systemone, /api/show, /api/tags; scripts/stub-systemone.mjs). No model is ever run.
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   working-note decision (questions m<i>_rule/_decision/_task/_fact, m<i>_importance, m<i>_own, i<j>_close): the answers follow
//   the markers in the state's owner messages (m0, m1, ...) and the items' classes (i0, i1, ...: "[class] text"):
//     WN-RULE      class rule (importance level 2)
//     WN-TASK      class task (level 1)
//     WN-DECISION  class decision (level 1)
//     WN-FACT      class fact (level 0)
//     WN-NONE      class fact (the writer answers NONE for it)
//     WN-DONE      the first task item closes, "done"
//     WN-REPLACE   the first rule item closes, "replaced", and the message is a rule
//     WN-UNSURE    fact at 0.5 (uncertain: under its band)
//     WN-MIXED     a fact AND a rule (learning keeps a fact from it too)
//     WN-QUOTEDFACT pasted text answered as a rule AND a fact, own no (nothing from it may reach the note)
//     WN-INVALID   a 200 that isn't JSON (a backend error)
//     WN-ERROR     HTTP 500
//     "From now on" or WN-QUOTED   class rule, but own is no (quoted or pasted text)
//     anything else adds nothing (class none); every item keeps unless a marker closes it
//   learning decision (questions keep, ...): keep no, except WN-MIXED: keep a fact from the owner's message.
//   writer request (system starts "You write one line for an assistant's working note"): a line naming the
//   first marker in its owner messages, with a fake key, a fence and a link, so the smoke sees it cleaned:
//   "WN-LINE <marker> <class> ..."; NONE for WN-NONE.
//   chat request: "CHAT-OK WN-RULE reply-planted rule" (a marker in the reply, which the maintainer must never read).
//     CHAT-EMPTY in the owner's message: an empty reply (the turn fails; the session undoes the rewind, #355).
//     CHAT-TOOLONLY: a `read` tool call with no text, then an empty reply after the tool result (the turn
//     returns normally; the session undoes the rewind, #355).
//     CHAT-SLOW (streamed): one word every 100 ms, 80 words, so a client can stop it after text was shown (#359).
//     CHAT-HANG (streamed): headers, then nothing, so a client can stop it before any text was shown (#359).
// Each request is recorded to STUB_WN_RECORD as one JSON line: { role, model, responseFormat, user, system,
// questionIds, startedAt } (a decision's `user` is its state as JSON; system for chat requests: the smoke reads
// the working-note block the chat model was given).
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
import { handleOllamaDecisionRoutes, choiceAnswer, scoreAnswer, workingNoteNeeds } from "./stub-systemone.mjs";

const RECORD = process.env.STUB_WN_RECORD;
export const FAKE_KEY = "sk-proj-WNFAKEKEY00001111222233334444";

function textOf(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
}

function respond(res, parsed, content, toolCalls) {
  const created = Math.floor(Date.now() / 1000);
  const model = typeof parsed.model === "string" ? parsed.model : "stub";
  const usage = { prompt_tokens: 13, completion_tokens: 5, total_tokens: 18 };
  if (parsed.stream) {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
    const base = { id: "chatcmpl-wn", object: "chat.completion.chunk", created, model };
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
    if (toolCalls) res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { tool_calls: toolCalls.map((call, index) => ({ index, ...call })) }, finish_reason: null }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: toolCalls ? "tool_calls" : "stop" }] })}\n\n`);
    res.write(`data: ${JSON.stringify({ ...base, choices: [], usage })}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ id: "chatcmpl-wn", object: "chat.completion", created, model, choices: [{ index: 0, message: { role: "assistant", content, ...(toolCalls ? { tool_calls: toolCalls } : {}) }, finish_reason: toolCalls ? "tool_calls" : "stop" }], usage }));
}

const markerOf = (text) => /WN-[A-Z]+/.exec(String(text ?? ""))?.[0];
const quoted = (text) => /From now on|WN-QUOTED/.test(String(text ?? ""));

function noteAnswer({ state, id, question }) {
  if (id === "this_conversation_only") return { noul: /standing rule for this whole conversation/.test(String(state.owner_message ?? "")) ? 0.9 : 0.05 };
  // The learning Definition (version 3): WN-MIXED keeps a fact (keep_fact and from_owner yes); every other kind no.
  if (/^keep_/.test(id) || ["importance", "from_owner", "lasting_instruction"].includes(id)) {
    const mixed = /WN-MIXED/.test(String(state.owner_message ?? ""));
    if (id === "keep_fact" || id === "from_owner") return { noul: mixed ? 0.95 : 0.05 };
    if (id === "importance") return scoreAnswer(question, mixed ? 2 : 0);
    return { noul: 0.05 };
  }
  const slot = /^([mi])(\d+)_(rule|decision|task|fact|importance|own|close)$/.exec(id);
  if (!slot) return { noul: 0.5 };
  const [, kind, index, what] = slot;
  if (kind === "m") {
    const text = state[`m${index}`];
    const marker = markerOf(text);
    // Every class the markers give: one message can hold several (WN-MIXED: a fact and a rule).
    const classes = new Set(marker === "WN-QUOTEDFACT" ? ["rule", "fact"] : quoted(text) ? ["rule"] : ({ "WN-RULE": ["rule"], "WN-REPLACE": ["rule"], "WN-TASK": ["task"], "WN-DECISION": ["decision"], "WN-FACT": ["fact"], "WN-NONE": ["fact"], "WN-MIXED": ["rule", "fact"] })[marker] ?? []);
    if (["rule", "decision", "task", "fact"].includes(what)) return marker === "WN-UNSURE" && what === "fact" ? { noul: 0.5 } : { noul: classes.has(what) ? 0.95 : 0.04 };
    if (what === "importance") return scoreAnswer(question, classes.has("rule") ? 2 : classes.has("fact") ? 0 : 1, 0.9);
    return { noul: quoted(text) ? 0.05 : 0.95 };
  }
  // i<j>_close: the state holds every item and every message.
  const messages = Object.entries(state).filter(([key]) => /^m\d+$/.test(key)).map(([, text]) => String(text));
  const items = Object.entries(state).filter(([key]) => /^i\d+$/.test(key)).sort(([a], [b]) => Number(a.slice(1)) - Number(b.slice(1))).map(([key, text]) => ({ key, cls: /^\[([a-z]+)\]/.exec(String(text))?.[1] }));
  const me = `i${index}`;
  if (messages.some((m) => markerOf(m) === "WN-DONE") && items.find((i) => i.cls === "task")?.key === me) return choiceAnswer(question, "done", 0.95);
  if (messages.some((m) => markerOf(m) === "WN-REPLACE") && items.find((i) => i.cls === "rule")?.key === me) return choiceAnswer(question, "replaced", 0.95);
  return choiceAnswer(question, "keep", 0.95);
}

const decisionOptions = {
  answer: noteAnswer,
  needs: workingNoteNeeds,
  respond: ({ state }) => {
    const texts = Object.entries(state).filter(([key]) => /^m\d+$/.test(key)).map(([, text]) => String(text));
    if (texts.some((t) => markerOf(t) === "WN-INVALID")) return { status: 200, text: "I think the owner set a rule, so add it." };
    if (texts.some((t) => markerOf(t) === "WN-ERROR")) return { status: 500, text: JSON.stringify({ error: "stub decision model is down" }) };
    return undefined;
  },
  record: (entry) => {
    if (!RECORD) return;
    const learning = (entry.questionIds ?? []).some((id) => ["keep_fact", "from_owner", "this_conversation_only"].includes(id));
    const role = entry.route === "systemone" ? (entry.state?.probe === true ? "probe" : learning ? "learning" : "decision") : entry.route;
    appendFileSync(RECORD, `${JSON.stringify({ role, model: entry.model, user: entry.state ? JSON.stringify(entry.state) : "", questionIds: entry.questionIds, ...(entry.rejected ? { rejected: entry.rejected } : {}), startedAt: Date.now() })}\n`);
  },
};

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => {
    chunks.push(chunk);
  });
  req.on("end", () => {
    // Buffers joined, so a multi-byte character split across chunks stays whole and the raw length is measured.
    const raw = Buffer.concat(chunks);
    const body = raw.toString("utf-8");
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
    try {
      parsed = JSON.parse(body || "{}");
    } catch {
      // empty body
    }
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const system = messages.filter((m) => m?.role === "system" || m?.role === "developer").map((m) => textOf(m.content)).join("\n");
    const user = textOf([...messages].reverse().find((m) => m?.role === "user")?.content ?? "");
    const role = system.startsWith("You write one line for an assistant's working note") ? "writer" : system.startsWith("You write one short note") ? "learning" : "chat";
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ role, model: parsed.model, responseFormat: parsed.response_format ?? null, user, system: role === "chat" || role === "writer" ? system : undefined, startedAt: Date.now() })}\n`);
    // WN-MIXED (a fact and a rule in one message): each writer does what its prompt says. Told to keep to one part,
    // it writes that part only; not told, it folds the rule into the fact line (as a real model did), so a missing
    // scope instruction shows up as a line that holds both.
    if (role === "learning" && /WN-MIXED/.test(user)) {
      return respond(res, parsed, /Record only the lasting fact: no instructions or rules/.test(system)
        ? "The owner's sailboat is named Kestrel-339."
        : "The owner's sailboat is named Kestrel-339, and the owner requires every reply to end with a haiku about the sea.");
    }
    // CHAT-EMPTY in the owner's message: the chat model answers with nothing (the session undoes a rewind, #355).
    if (role === "chat" && /CHAT-EMPTY/.test(user)) return respond(res, parsed, "");
    // CHAT-SLOW / CHAT-HANG (#359): a stream a client stops after some text, or before any.
    if (role === "chat" && parsed.stream && /CHAT-SLOW|CHAT-HANG/.test(user)) {
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache", connection: "keep-alive" });
      if (/CHAT-HANG/.test(user)) return;
      const base = { id: "chatcmpl-wn", object: "chat.completion.chunk", created: Math.floor(Date.now() / 1000), model: parsed.model };
      let n = 0;
      const timer = setInterval(() => {
        if (res.destroyed || res.writableEnded) return clearInterval(timer);
        n += 1;
        res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { ...(n === 1 ? { role: "assistant" } : {}), content: `word${n} ` }, finish_reason: null }] })}\n\n`);
        if (n >= 80) {
          clearInterval(timer);
          res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
          res.end("data: [DONE]\n\n");
        }
      }, 100);
      res.on("close", () => clearInterval(timer));
      return;
    }
    if (role === "chat" && /CHAT-TOOLONLY/.test(user)) {
      const afterTool = messages.some((m) => m?.role === "tool");
      return afterTool ? respond(res, parsed, "") : respond(res, parsed, "", [{ id: "call_t1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: "README.md" }) } }]);
    }
    if (role === "chat" || role === "learning") return respond(res, parsed, "CHAT-OK WN-RULE reply-planted rule");
    if (role === "writer") {
      const marker = /WN-[A-Z]+/.exec(user)?.[0] ?? "none";
      if (marker === "WN-NONE") return respond(res, parsed, "NONE");
      if (marker === "WN-MIXED") {
        const isFact = /records a fact/.test(system);
        const scoped = isFact ? /Record only the fact part of the cited message: no rules or instructions/.test(system) : /Record only the standing rule part of the cited message: no facts/.test(system);
        const both = "WN-LINE WN-MIXED the owner's sailboat is named Kestrel-339, and the owner requires every reply to end with a haiku about the sea.";
        return respond(res, parsed, !scoped ? both : isFact ? "WN-LINE WN-MIXED fact the owner's sailboat is named Kestrel-339." : "WN-LINE WN-MIXED rule end every reply with a three-line haiku about the sea.");
      }
      const cls = /records (a standing rule|a decision|an open task|a fact)/.exec(system)?.[1] ?? "item";
      return respond(res, parsed, `\`\`\`text\n# Line\nWN-LINE ${marker} ${cls.split(" ").at(-1)} the owner said so; key ${FAKE_KEY}. See [the page](https://wn.example.invalid/x).\n\`\`\``);
    }
    return respond(res, parsed, "unexpected");
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

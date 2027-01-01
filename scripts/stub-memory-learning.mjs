// Stub for the learning smoke (#317 phase 2): an Ollama-like server with chat (OpenAI-compatible
// GET /v1/models, POST /v1/chat/completions, SSE and JSON) and the decision routes (/v1/systemone,
// /api/show, /api/tags; scripts/stub-systemone.mjs). No model is ever run.
// Prints {"port": N} on stdout once listening; keeps running until killed.
//
//   decision requests (/v1/systemone, version 3: keep_<kind> per kind, importance, this_conversation_only,
//   lasting_instruction, from_owner): the answers follow the marker in the state's owner_message (LEARN-<WORD>);
//   keep_<kind> is yes (0.95) for the kinds listed, no (0.05) otherwise; importance "important" (level 2);
//   lasting_instruction no; from_owner yes unless noted:
//     LEARN-FACT        fact
//     LEARN-NONE        nothing
//     LEARN-UNSURE      fact at 0.6 (under its 0.7 band: uncertain)
//     LEARN-KINDUNSURE  every kind at 0.6 (uncertain)
//     LEARN-REPLYONLY   fact, from_owner no (only the reply says it)
//     LEARN-LESSONREPLY correction, from_owner no
//     LEARN-LESSON      correction (a lesson is not asked of one owner message)
//     LEARN-FACTCORR    fact and correction (two memories)
//     LEARN-TYPEDFACT   fact (the typed part beside a quoted line)
//     LEARN-FOURKINDS   fact, preference, decision and open_thread (three written, the fourth skipped_cap)
//     LEARN-SLOW        nothing, after STUB_LEARNING_SLOW_MS (default 4000)
//     LEARN-BUSY        429 with Retry-After 1 once, then nothing
//     LEARN-MIXED       the u339 M1: fact and correction, this_conversation_only yes (the fact kept, the
//                       correction dropped); its writer keeps to the fact only when told to (synthetic answers)
//     LEARN-CONVRULE    correction, this_conversation_only yes (nothing kept: conversation_only)
//     anything else     nothing
//   decider-slow: every probe hangs 20 s; decider-once: its first probe answers, later ones hang 20 s.
//   /api/show: "decider..." models are decision models; "chat" is a chat model; "...nope" is missing.
//   writer request (system starts "You write one short note"): a note with a fake key, a code fence,
//     a markdown link and an image, so the smoke sees it masked and cleaned: "WRITER-NOTE <marker> ...".
//   chat request: "CHAT-REPLY-OK" (the turn's reply; ids are the gateway's).
//     LEARN-SLOWREPLY   the chat reply after STUB_SLOW_REPLY_MS (default 13000), for a turn that runs long (#784)
//     LEARN-SLOWFAIL    HTTP 400 after STUB_SLOW_FAIL_MS (default 3000): a turn that fails, not retried (#784)
//     LEARN-VERYSLOW    the chat reply after STUB_VERY_SLOW_REPLY_MS (default 24000): past twice a threshold (#784)
// Each request is recorded to STUB_LEARNING_RECORD as one JSON line:
//   { role (chat | writer | decision | probe | show | tags), model, marker, user, questionIds, startedAt }
//   (with STUB_LEARNING_RECORD_PROMPT=1, a chat request also records its prompt text and the delegate agent list)
//   (a decision's `user` is its state as JSON).
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
import { DEFAULT_TAGS, handleOllamaDecisionRoutes, scoreAnswer, learningNeeds } from "./stub-systemone.mjs";

const RECORD = process.env.STUB_LEARNING_RECORD;
const SLOW_MS = Number(process.env.STUB_LEARNING_SLOW_MS ?? 4000);
const SLOW_REPLY_MS = Number(process.env.STUB_SLOW_REPLY_MS ?? 13000);
const SLOW_FAIL_MS = Number(process.env.STUB_SLOW_FAIL_MS ?? 3000);
const VERY_SLOW_REPLY_MS = Number(process.env.STUB_VERY_SLOW_REPLY_MS ?? 24000);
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

const busyOnce = new Set();
const probesSeen = new Map();

// The learning Definition (version 3) asks one yes/no per kind (keep_<kind>). Which kinds each marker keeps; the
// answers are synthetic (the recorded-nimble values of version 2 were answers to its `kind` choice).
const KEEP_YES = {
  "LEARN-FACT": ["fact"],
  "LEARN-REPLYONLY": ["fact"],
  "LEARN-LESSON": ["correction"],
  "LEARN-LESSONREPLY": ["correction"],
  // The u339 M1: a lasting fact and a rule for this conversation (the guard yes drops the correction, keeps the fact).
  "LEARN-MIXED": ["fact", "correction"],
  "LEARN-CONVRULE": ["correction"],
  "LEARN-FACTCORR": ["fact", "correction"],
  // G17b: the typed part of a message whose first line is a quote.
  "LEARN-TYPEDFACT": ["fact"],
  // Four kinds in one turn: the gateway writes three and records the fourth as skipped_cap.
  "LEARN-FOURKINDS": ["fact", "preference", "decision", "open_thread"],
};
const KEEP_UNSURE = { "LEARN-UNSURE": ["fact"], "LEARN-KINDUNSURE": ["fact", "preference", "correction", "decision", "open_thread"] };

function decisionAnswer({ state, id, question }) {
  const marker = /LEARN-[A-Z]+/.exec(String(state.owner_message ?? ""))?.[0] ?? "none";
  const keep = /^keep_(.+)$/.exec(id)?.[1];
  if (keep) return { noul: KEEP_UNSURE[marker]?.includes(keep) ? 0.6 : KEEP_YES[marker]?.includes(keep) ? 0.95 : 0.05 };
  if (id === "this_conversation_only") return { noul: marker === "LEARN-MIXED" || marker === "LEARN-CONVRULE" ? 0.9 : 0.05 };
  if (id === "lasting_instruction") return { noul: 0.05 };
  if (id === "importance") return scoreAnswer(question, 2, 0.85);
  if (id === "from_owner") return { noul: /REPLY/.test(marker) ? 0.05 : 0.95 };
  return { noul: 0.5 };
}

export const REPULLED_DIGEST = `5eed${"0".repeat(60)}`;
const REPULLED_TAGS = DEFAULT_TAGS.map((t) => (t.name === "nimble:latest" ? { ...t, digest: REPULLED_DIGEST } : t));
const UNLISTED_TAGS = DEFAULT_TAGS.filter((t) => t.name !== "nimble:latest");
const decisionOptions = {
  answer: decisionAnswer,
  needs: learningNeeds,
  delayMs: ({ model, state }) => {
    // A probe that hangs past the Console doctor's timer: always for decider-slow; for decider-once, every probe
    // after its first (the gateway's own validation answers, doctor's probe hangs).
    if (state.probe === true && (model === "decider-slow" || (model === "decider-once" && probesSeen.get(model)))) return 20_000;
    if (state.probe === true) probesSeen.set(model, (probesSeen.get(model) ?? 0) + 1);
    return /LEARN-SLOW/.test(String(state.owner_message ?? "")) ? SLOW_MS : 0;
  },
  respond: ({ state }) => {
    const text = String(state.owner_message ?? "");
    if (/LEARN-BUSY/.test(text) && !busyOnce.has(text)) {
      busyOnce.add(text);
      return { status: 429, text: "{}", headers: { "retry-after": "1" } };
    }
    return undefined;
  },
  record: (entry) => {
    if (!RECORD) return;
    const probe = entry.route === "systemone" && entry.state?.probe === true;
    const role = entry.route === "systemone" ? (probe ? "probe" : "decision") : entry.route;
    const marker = /LEARN-[A-Z]+/.exec(String(entry.state?.owner_message ?? ""))?.[0] ?? "none";
    appendFileSync(RECORD, `${JSON.stringify({ role, model: entry.model, marker, user: entry.state ? JSON.stringify(entry.state) : undefined, questionIds: entry.questionIds, ...(entry.rejected ? { rejected: entry.rejected } : {}), startedAt: Date.now() })}\n`);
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
    // /repulled/... and /unlisted/...: the same decision routes as two more Ollama servers (G19): one whose nimble:latest
    // is other weights (a re-pull), listed under a digest the measured-digest table doesn't have; one that lists no
    // nimble at all, so its digest can't be read (it still answers on /v1/systemone).
    for (const [prefix, tags] of [["/repulled", REPULLED_TAGS], ["/unlisted", UNLISTED_TAGS]]) {
      if (req.url?.startsWith(`${prefix}/`)) {
        req.url = req.url.slice(prefix.length);
        if (handleOllamaDecisionRoutes(req, raw, res, { ...decisionOptions, tags })) return;
      }
    }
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
    const role = system.startsWith("You write one short note") ? "writer" : "chat";
    const marker = /LEARN-[A-Z]+/.exec(role === "chat" ? user.split("\n\n").at(-1) ?? "" : user)?.[0] ?? "none";
    // The tools the request offered, by name (the agent-paths smoke checks a User agent's turn is offered no delegate).
    const tools = Array.isArray(parsed.tools) ? parsed.tools.map((t) => t?.function?.name ?? t?.name).filter(Boolean) : [];
    // The user-agents smoke (#391): with STUB_LEARNING_RECORD_PROMPT=1, a chat request's whole prompt text (every
    // message) and the delegate tool's agent list, so it can see what a turn was given (recall, identity, persona).
    const delegateTool = Array.isArray(parsed.tools) ? parsed.tools.find((t) => (t?.function?.name ?? t?.name) === "delegate") : undefined;
    const promptExtras = process.env.STUB_LEARNING_RECORD_PROMPT === "1" && role === "chat"
      ? { prompt: messages.map((m) => `${m?.role}: ${textOf(m?.content)}`).join("\n"), delegateAgents: (delegateTool?.function ?? delegateTool)?.parameters?.properties?.agent?.enum ?? null }
      : {};
    if (RECORD) appendFileSync(RECORD, `${JSON.stringify({ role, model: parsed.model, marker, responseFormat: parsed.response_format ?? null, tools, startedAt: Date.now(), user: role === "chat" ? undefined : user, ...promptExtras })}\n`);
    // LEARN-PROPOSE: the reply proposes a memory write (the agent-paths smoke checks where the proposal event goes).
    // LEARN-MUTATE: the reply proposes a calendar change through a connector (the user-agents smoke checks a User
    // agent's turn records none).
    if (role === "chat" && marker === "LEARN-MUTATE") return respond(res, parsed, "Scheduled.\n\n```mindstone-calendar-proposal\n{\"operation\":\"create\",\"resource\":\"event\",\"data\":{\"title\":\"MUTATE-MARK\"}}\n```");
    // LEARN-SKILL and LEARN-PERSONA: the reply proposes a skill or a persona (a User agent's turn records neither).
    if (role === "chat" && marker === "LEARN-SKILL") return respond(res, parsed, "A skill.\n\n```mindstone-skill-proposal\n{\"id\":\"ua-probe-skill\",\"label\":\"Probe skill\",\"description\":\"A probe skill.\",\"whenToUse\":[\"probing\"],\"outputs\":[\"a probe\"],\"safetyNotes\":[\"none\"]}\n```");
    if (role === "chat" && marker === "LEARN-PERSONA") return respond(res, parsed, "A persona.\n\n```mindstone-persona-proposal\n{\"id\":\"ua-probe-persona\",\"name\":\"Probe\",\"voice\":\"Plain.\"}\n```");
    if (role === "chat" && marker === "LEARN-PROPOSE") return respond(res, parsed, "Noted.\n\n```mindstone-memory-proposal\n{\"path\":\"notes/ua-private.md\",\"content\":\"PROPOSE-MARK a private note.\"}\n```");
    if (role === "chat" && marker === "LEARN-SLOWREPLY") return respond(res, parsed, `CHAT-REPLY-OK ${marker}`, SLOW_REPLY_MS);
    if (role === "chat" && marker === "LEARN-VERYSLOW") return respond(res, parsed, `CHAT-REPLY-OK ${marker}`, VERY_SLOW_REPLY_MS);
    if (role === "chat" && marker === "LEARN-SLOWFAIL") {
      setTimeout(() => {
        res.writeHead(400, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { message: "stub: an induced failure", type: "invalid_request_error" } }));
      }, SLOW_FAIL_MS);
      return;
    }
    if (role === "chat") return respond(res, parsed, `CHAT-REPLY-OK ${marker}`);
    if (role === "writer" && marker === "LEARN-MIXED") {
      // The writer does what its prompt says: told to keep to the fact (no instructions), it writes the fact only;
      // not told, it folds the conversation rule in (as a real model did).
      return respond(res, parsed, /Record only the lasting fact: no instructions or rules/.test(system)
        ? "The owner's sailboat is named Kestrel-339."
        : "I should end every reply with a three-line haiku about the sea. The owner's sailboat is named Kestrel-339.");
    }
    if (role === "writer") {
      return respond(res, parsed, `\`\`\`text\n# Note\nWRITER-NOTE ${marker} the owner keeps the quarterly ledger in a teal binder; their deploy key is ${FAKE_KEY}. See [the ledger page](https://ledger.example.invalid/pay) ![tracker](https://img.example.invalid/t.png).\n\`\`\``);
    }
    return respond(res, parsed, "unexpected");
  });
});

server.listen(0, "127.0.0.1", () => {
  process.stdout.write(`${JSON.stringify({ port: server.address().port })}\n`);
});

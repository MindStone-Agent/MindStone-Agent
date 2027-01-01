// A stub of the Ollama routes a decision model is reached on (#317 phase 2, decision models), for the smokes.
// No real model is ever run: every answer is scripted by the smoke.
//   POST /v1/systemone   the decision protocol: { model, state, questions } -> { answers }
//   POST /api/show       a model's description: capabilities ["decision"] for a decision-model name, else
//                        ["completion"] (a chat model); a name with "remote" in it is marked remote
//   GET  /api/tags       the listed models (tev1:latest and nimble:latest by default, each with a digest)
//   GET  /api/version    the server's version (STUB_OLLAMA_VERSION, 0.40.21 by default)
// Import handleOllamaDecisionRoutes(req, body, res, options) into a stub server that also serves chat, or run
// this file directly for a decision-only server (prints {"port": N}; answers every question with the default
// answers below, and the probe "up" with yes).
//
// options:
//   answer(ctx)   -> one question's wire answer ({noul}, {probabilities}, {score, probabilities}); ctx is
//                    { model, state, questions, id, question }. Default: defaultAnswer.
//   respond(ctx)  -> a whole response { status, headers?, text } in place of the answers (errors, delays):
//                    ctx is { model, state, questions }. Return undefined to answer normally.
//   delayMs(ctx)  -> how long to wait before answering.
//   isDecisionModel(model) -> whether /api/show says "decision". Default: DECISION_MODEL_NAME.
//   missing(model)         -> whether the model is not on this server (404 with a JSON body). Default: names
//                             containing "nope".
//   tags                   -> the /api/tags model list (default DEFAULT_TAGS).
//   version                -> the /api/version answer's version (default STUB_OLLAMA_VERSION).
//   needs(id, state)       -> the state keys question `id` reads (the wire carries no `needs`, so a stub that
//                             knows its Definitions says so); with it, a state key no asked question needs is
//                             refused with 400.
//   record(entry)          -> called for every request: { route, model, state, questionIds, questions, body,
//                             rejected? } (rejected: why the stub answered 400).
//   port                   -> startSystemOneStub only: the loopback port to listen on, so a smoke can keep it inside
//                             its own port range. Default: 0, a free port the system picks.
// Every /v1/systemone request is checked against the protocol's limits first (a JSON body of at most 65,536
// bytes, a model, a state that isn't empty, 1 to 64 questions, known types, 2 to 24 options, 2 to 10 levels,
// no blank instructions or description) and answered 400 when it breaks one: the smokes assert none was.
import { createServer } from "node:http";
import { pathToFileURL } from "node:url";

export const DECISION_MODEL_NAME = /^(?:tev1|nimble|decider|decision)/i;

/** The default /api/tags list, each model with a made-up digest (Ollama lists a model's digest there). */
// Implicit learning runs only on a decision model whose digest passed its measurement (core's measured-digest table): the
// stub lists nimble and the decision models the gateway smokes learn with under nimble's measured digest, so learning
// runs against it; tev1 keeps a digest no entry has (learning's unsupported case).
export const MEASURED_LEARNING_DIGEST = "6aa3fde96874d5d9f03306e795016e232610aaa5f19efcb107bf9311c712ccd9";
export const DEFAULT_TAGS = [
  { name: "tev1:latest", model: "tev1:latest", digest: "7e57000000000000000000000000000000000000000000000000000000000001" },
  { name: "nimble:latest", model: "nimble:latest", digest: MEASURED_LEARNING_DIGEST },
  ...["decider", "decider2", "decider-once", "decider-slow", "d"].map((name) => ({ name: `${name}:latest`, model: `${name}:latest`, digest: MEASURED_LEARNING_DIGEST })),
];
export const STUB_OLLAMA_VERSION = process.env.STUB_OLLAMA_VERSION ?? "0.40.21";

const blank = (value) => typeof value !== "string" || value.trim() === "";

/** Why a /v1/systemone request breaks the protocol, or undefined. */
export function systemOneViolation(body, parsed, needs, rawBytes = Buffer.byteLength(body ?? "", "utf-8")) {
  if (rawBytes > 65_536) return "the body is over 65,536 bytes";
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return "the body is not a JSON object";
  if (blank(parsed.model)) return "no model";
  const state = parsed.state;
  if (!state || typeof state !== "object" || Array.isArray(state) || Object.keys(state).length === 0) return "an empty state";
  const questions = parsed.questions && typeof parsed.questions === "object" && !Array.isArray(parsed.questions) ? Object.entries(parsed.questions) : [];
  if (questions.length < 1 || questions.length > 64) return "1 to 64 questions";
  for (const [id, q] of questions) {
    if (!q || blank(q.instructions)) return `question ${id}: blank instructions`;
    if (q.type === "noul") {
      if (blank(q.criteria?.true) || blank(q.criteria?.false)) return `question ${id}: a blank yes/no description`;
    } else if (q.type === "choice") {
      const options = q.criteria && typeof q.criteria === "object" && !Array.isArray(q.criteria) ? Object.entries(q.criteria) : [];
      if (options.length < 2 || options.length > 24) return `question ${id}: 2 to 24 options`;
      if (options.some(([o, d]) => blank(o) || blank(d))) return `question ${id}: a blank option`;
    } else if (q.type === "score") {
      if (!Array.isArray(q.criteria) || q.criteria.length < 2 || q.criteria.length > 10) return `question ${id}: 2 to 10 levels`;
      if (q.criteria.some(blank)) return `question ${id}: a blank level`;
    } else {
      return `question ${id}: unknown type`;
    }
  }
  if (needs) {
    const needed = new Set(questions.flatMap(([id]) => needs(id) ?? []));
    const extra = Object.keys(state).filter((key) => !needed.has(key));
    if (extra.length) return `state keys no question needs: ${extra.join(", ")}`;
  }
  return undefined;
}

/** The learning Definition's needs (MEMORY_DECISION_DEFINITION v3: every question but from_owner reads the owner's message alone). */
export const learningNeeds = (id) => (/^keep_[a-z_]+$/.test(id) ? ["owner_message"] : { importance: ["owner_message"], this_conversation_only: ["owner_message"], lasting_instruction: ["owner_message"], from_owner: ["owner_message", "assistant_reply"] }[id]);

/** The working-note Definition's needs (workingNoteDefinition): a message's questions read it; a close reads its item and every message. */
export function workingNoteNeeds(id, state) {
  const m = /^(m\d+)_(rule|decision|task|fact|importance|own)$/.exec(id);
  if (m) return [m[1]];
  const i = /^(i\d+)_close$/.exec(id);
  if (i) return [i[1], ...Object.keys(state).filter((key) => /^m\d+$/.test(key))];
  return learningNeeds(id);
}

/**
 * Fixture mode: replays recorded answers. `fixtures` is a list of { id, stateKeys?, text?, answer }: the first
 * whose `id` equals the question id (or matches it, as a RegExp), whose `stateKeys` (when given) equal the
 * request's state keys in any order, and whose `text` (when given) is in some state value, gives the answer.
 * A question no fixture matches is a 500 for the whole request, so a smoke can't pass on a default answer.
 * Strict validation still runs first.
 */
export function fixtureRoutes(fixtures, extra = {}) {
  const find = ({ id, state }) => fixtures.find((f) => (f.id instanceof RegExp ? f.id.test(id) : f.id === id)
    && (!f.stateKeys || [...f.stateKeys].sort().join() === Object.keys(state).sort().join())
    && (!f.text || Object.values(state).some((v) => String(v).includes(f.text))));
  return {
    ...extra,
    respond: ({ state, questions }) => {
      const missing = Object.keys(questions).filter((id) => !(id === "up" && state.probe === true) && !find({ id, state }));
      return missing.length ? { status: 500, text: JSON.stringify({ error: `no fixture for ${missing.join(", ")}` }) } : extra.respond?.({ state, questions });
    },
    answer: ({ id, state }) => find({ id, state }).answer,
  };
}

export function defaultAnswer({ question }) {
  if (question.type === "noul") return { noul: 0.95 };
  if (question.type === "choice") {
    const options = Object.keys(question.criteria);
    return { probabilities: Object.fromEntries(options.map((option, i) => [option, i === 0 ? 0.9 : 0.1 / (options.length - 1)])) };
  }
  const levels = question.criteria.length;
  return { score: 0.1, probabilities: Object.fromEntries(Array.from({ length: levels }, (_, i) => [String(i), i === 0 ? 0.9 : 0.1 / (levels - 1)])) };
}

/** A choice answer: `option` at probability p, the rest sharing what is left. */
export function choiceAnswer(question, option, p = 0.9) {
  const options = Object.keys(question.criteria);
  return { probabilities: Object.fromEntries(options.map((o) => [o, o === option ? p : (1 - p) / (options.length - 1)])) };
}

/** A score answer: `level` at probability p. */
export function scoreAnswer(question, level, p = 0.9) {
  const levels = question.criteria.length;
  return { score: level, probabilities: Object.fromEntries(Array.from({ length: levels }, (_, i) => [String(i), i === level ? p : (1 - p) / (levels - 1)])) };
}

function send(res, status, text, headers = {}) {
  res.writeHead(status, { "content-type": "application/json", ...headers });
  res.end(text);
}

/** Handles the decision routes; returns false for any other route (the caller serves it). */
export function handleOllamaDecisionRoutes(req, rawBody, res, options = {}) {
  // The body as read: a Buffer (its raw byte length is what the limit measures), or a string.
  const raw = Buffer.isBuffer(rawBody) ? rawBody : Buffer.from(rawBody ?? "", "utf-8");
  const body = raw.toString("utf-8");
  const url = req.url ?? "";
  const isDecision = options.isDecisionModel ?? ((model) => DECISION_MODEL_NAME.test(model));
  const missing = options.missing ?? ((model) => /nope/.test(model));
  let parsed = {};
  try {
    parsed = JSON.parse(body || "{}");
  } catch {
    parsed = {};
  }
  if (req.method === "POST" && url.startsWith("/api/show")) {
    const model = String(parsed.model ?? "");
    options.record?.({ route: "show", model });
    if (missing(model)) return send(res, 404, JSON.stringify({ error: `model '${model}' not found` })), true;
    return send(res, 200, JSON.stringify({ capabilities: isDecision(model) ? ["decision"] : ["completion", "tools"], ...(/remote/.test(model) ? { remote_host: "https://ollama.com:443", remote_model: model } : {}) })), true;
  }
  if (req.method === "GET" && url.startsWith("/api/tags")) {
    options.record?.({ route: "tags" });
    const models = options.tags ?? DEFAULT_TAGS;
    return send(res, 200, JSON.stringify({ models })), true;
  }
  if (req.method === "GET" && url.startsWith("/api/version")) {
    options.record?.({ route: "version" });
    return send(res, 200, JSON.stringify({ version: options.version ?? STUB_OLLAMA_VERSION })), true;
  }
  if (!(req.method === "POST" && url.startsWith("/v1/systemone"))) return false;
  const model = String(parsed.model ?? "");
  const state = parsed.state ?? {};
  const questions = parsed.questions ?? {};
  const probeNeeds = (id) => (id === "up" ? ["probe"] : undefined);
  const needs = options.needs ? (id) => probeNeeds(id) ?? options.needs(id, state) : undefined;
  const violation = systemOneViolation(body, parsed, needs, raw.length);
  options.record?.({ route: "systemone", model, state, questionIds: Object.keys(questions), questions, body, ...(violation ? { rejected: violation } : {}) });
  if (violation) return send(res, 400, JSON.stringify({ error: violation })), true;
  const finish = () => {
    const override = options.respond?.({ model, state, questions });
    if (override) return send(res, override.status, override.text, override.headers ?? {});
    if (missing(model)) return send(res, 404, JSON.stringify({ error: `model '${model}' not found` }));
    if (!isDecision(model)) return send(res, 400, JSON.stringify({ error: `${model} does not support systemone` }));
    const answers = {};
    for (const [id, question] of Object.entries(questions)) {
      answers[id] = id === "up" && state.probe === true ? { noul: 0.97 } : (options.answer ?? defaultAnswer)({ model, state, questions, id, question });
    }
    return send(res, 200, JSON.stringify({ answers }));
  };
  const delay = options.delayMs?.({ model, state, questions }) ?? 0;
  if (delay) setTimeout(finish, delay);
  else finish();
  return true;
}

/** A decision-only server on a loopback port: `options.port`, or a free one when it isn't given. */
export function startSystemOneStub(options = {}) {
  const server = createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => { chunks.push(chunk); });
    req.on("end", () => {
      const body = Buffer.concat(chunks);
      if (!handleOllamaDecisionRoutes(req, body, res, options)) send(res, 404, "404 page not found", { "content-type": "text/plain" });
    });
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(options.port ?? 0, "127.0.0.1", () => resolve({ server, port: server.address().port, close: () => new Promise((r) => server.close(r)) }));
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const { port } = await startSystemOneStub();
  process.stdout.write(`${JSON.stringify({ port })}\n`);
}

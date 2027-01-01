/**
 * The /v1/systemone wire client (#317 phase 2, decision models).
 *
 * Wire-compatible with the Arbiter engine's /v1/systemone protocol as of arbiter commit 2df5e65; independent implementation.
 * MindStone-Agent ships its own Definition runner.
 *
 * - Every limit is checked here before anything is sent: 1 to 64 questions, 2 to 24 options a choice, 2 to 10
 *   levels a score, no blank description, a body of at most 65,536 bytes, a state that isn't empty. A request
 *   that breaks one is refused locally and never sent.
 * - 429 and 529 are retried, waiting the longer of Retry-After and a doubling backoff (so a Retry-After of 0
 *   can't make a tight loop), at most SYSTEMONE_MAX_BUSY_RETRIES times and within the call's deadline; then
 *   "backend busy", including when the deadline runs out during the busy chain.
 * - Every other failure maps to one DecisionError kind. Its message never holds the request's text: only a
 *   server's own 400/422 message is kept, truncated and masked.
 */
import { redactSecrets } from "../memory/redact.js";
import { DECISION_MAX_LEVELS, DECISION_MAX_OPTIONS, DECISION_MAX_QUESTIONS, DECISION_MIN_LEVELS, DECISION_MIN_OPTIONS } from "./definition.js";

export const SYSTEMONE_MAX_BODY_BYTES = 65_536;
/** The most of a response that is read. */
const RESPONSE_MAX_BYTES = 1024 * 1024;
const SERVER_MESSAGE_MAX_CHARS = 200;
const RETRY_BASE_MS = 250;
const RETRY_MAX_MS = 5_000;
/** The most 429/529 retries one request gets, whatever Retry-After says. */
export const SYSTEMONE_MAX_BUSY_RETRIES = 6;

export type SystemOneWireQuestion =
  | { type: "noul"; instructions: string; criteria: { true: string; false: string } }
  | { type: "choice"; instructions: string; criteria: Record<string, string> }
  | { type: "score"; instructions: string; criteria: string[] };

export type SystemOneRequestBody = {
  model: string;
  state: Record<string, unknown>;
  questions: Record<string, SystemOneWireQuestion>;
  keep_alive?: string;
};

export type DecisionErrorKind =
  | "invalid_input"
  /** Refused locally: over 65,536 bytes. Never sent. */
  | "too_large"
  /** The server answered 413: a failure like any other (recorded, paused). */
  | "server_too_large"
  | "backend_busy"
  | "auth"
  | "model_not_found"
  | "no_systemone"
  | "rejected"
  | "backend_error";

export class DecisionError extends Error {
  readonly kind: DecisionErrorKind;
  readonly status?: number;
  constructor(kind: DecisionErrorKind, message: string, status?: number) {
    super(message);
    this.name = "DecisionError";
    this.kind = kind;
    if (status !== undefined) this.status = status;
  }
}

const blank = (value: unknown): boolean => typeof value !== "string" || value.trim() === "";

/** Why a request can't be sent, or undefined. Each limit is checked locally; nothing over one is sent. */
export function systemOneRequestProblem(body: SystemOneRequestBody): { kind: "invalid_input" | "too_large"; message: string } | undefined {
  const invalid = (message: string) => ({ kind: "invalid_input" as const, message });
  if (blank(body.model)) return invalid("no model is named");
  if (!body.state || typeof body.state !== "object" || Array.isArray(body.state) || Object.keys(body.state).length === 0) return invalid("the state is empty");
  const entries = body.questions && typeof body.questions === "object" ? Object.entries(body.questions) : [];
  if (entries.length < 1 || entries.length > DECISION_MAX_QUESTIONS) return invalid(`a request asks 1 to ${DECISION_MAX_QUESTIONS} questions`);
  for (const [id, question] of entries) {
    if (!question || blank(question.instructions)) return invalid(`question ${id} has no instructions`);
    if (question.type === "noul") {
      if (blank(question.criteria?.true) || blank(question.criteria?.false)) return invalid(`question ${id}: a yes/no question needs both descriptions`);
    } else if (question.type === "choice") {
      const options = Object.entries(question.criteria ?? {});
      if (options.length < DECISION_MIN_OPTIONS || options.length > DECISION_MAX_OPTIONS) return invalid(`question ${id}: a choice has ${DECISION_MIN_OPTIONS} to ${DECISION_MAX_OPTIONS} options`);
      if (options.some(([option, description]) => blank(option) || blank(description))) return invalid(`question ${id}: an option or its description is blank`);
    } else if (question.type === "score") {
      const levels = question.criteria;
      if (!Array.isArray(levels) || levels.length < DECISION_MIN_LEVELS || levels.length > DECISION_MAX_LEVELS) return invalid(`question ${id}: a score has ${DECISION_MIN_LEVELS} to ${DECISION_MAX_LEVELS} levels`);
      if (levels.some(blank)) return invalid(`question ${id}: a level's description is blank`);
    } else {
      return invalid(`question ${id}: the type is not noul, choice or score`);
    }
  }
  const bytes = Buffer.byteLength(JSON.stringify(body), "utf-8");
  if (bytes > SYSTEMONE_MAX_BODY_BYTES) return { kind: "too_large", message: `the request is ${bytes} bytes; at most ${SYSTEMONE_MAX_BODY_BYTES} are sent` };
  return undefined;
}

/** Ollama's server root from a provider's base URL (its OpenAI-compatible `/v1`, or the root itself). */
export function ollamaServerRoot(baseUrl: string): string {
  return baseUrl.trim().replace(/\/+$/g, "").replace(/\/v1$/i, "");
}

async function readCapped(response: Response): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > RESPONSE_MAX_BYTES) {
      await reader.cancel().catch(() => undefined);
      throw new DecisionError("backend_error", "the response is too large");
    }
    chunks.push(value);
  }
  return Buffer.concat(chunks).toString("utf-8");
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

/** A server's own error message, from a JSON `error` (a string or `{message}`) or the plain text, truncated and masked. */
function serverMessage(text: string): string {
  const parsed = parseJson(text) as { error?: unknown; message?: unknown } | undefined;
  const raw = typeof parsed?.error === "string"
    ? parsed.error
    : parsed?.error && typeof parsed.error === "object" && typeof (parsed.error as { message?: unknown }).message === "string"
      ? (parsed.error as { message: string }).message
      : typeof parsed?.message === "string" ? parsed.message : text;
  const flat = redactSecrets(raw.replace(/\s+/g, " ").trim());
  return flat.length > SERVER_MESSAGE_MAX_CHARS ? `${flat.slice(0, SERVER_MESSAGE_MAX_CHARS)}...` : flat;
}

/** Retry-After as milliseconds: seconds, or an HTTP date. Undefined when absent or unreadable. */
export function retryAfterMs(value: string | null, nowMs: number): number | undefined {
  if (!value) return undefined;
  const trimmed = value.trim();
  if (/^\d+(?:\.\d+)?$/.test(trimmed)) return Math.round(Number(trimmed) * 1000);
  const at = Date.parse(trimmed);
  return Number.isFinite(at) ? Math.max(0, at - nowMs) : undefined;
}

export type SystemOneAttempt = { status?: number; ok: boolean; durationMs: number };

export type SystemOneCallOptions = {
  /** Ollama's server root, or a provider base URL ending in /v1. */
  baseUrl: string;
  body: SystemOneRequestBody;
  /** Epoch ms by which the call ends, retries included. */
  deadline: number;
  fetchImpl?: typeof fetch;
  now?: () => number;
  sleep?: (ms: number) => Promise<void>;
  /** Called once per HTTP attempt (the usage ledger counts each). */
  onAttempt?: (attempt: SystemOneAttempt) => void;
  /** Called just before each HTTP attempt is sent (a caller counting what was really sent, retries included). */
  onSend?: () => void;
  /** Epoch ms after which no attempt starts, a retry included (a caller on the reply path); `deadline` still cuts a running one off. */
  startBy?: number;
};

const defaultSleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/** One /v1/systemone exchange as a decision made it: the HTTP status, the question ids and state keys sent, the raw answer. */
export type DecisionExchange = { status: number; questions: string[]; state: string[]; response: string };

/**
 * A fetch for runDecision (its `fetchImpl`) that keeps each exchange for a debugging print, so a caller such as the
 * probe runner holds no network primitive of its own. The request rules are runDecision's, unchanged, and the
 * recorded answer is read with the same size cap.
 */
export function decisionExchangeRecorder(): { fetchImpl: typeof fetch; exchanges: DecisionExchange[] } {
  const exchanges: DecisionExchange[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const body = JSON.parse(String(init?.body)) as { questions?: Record<string, unknown>; state?: Record<string, unknown> };
    const response = await fetch(input, init);
    // Read with runDecision's own cap, so a large answer is never buffered whole for the print.
    const text = await readCapped(response.clone());
    exchanges.push({ status: response.status, questions: Object.keys(body.questions ?? {}), state: Object.keys(body.state ?? {}), response: text });
    return response;
  };
  return { fetchImpl, exchanges };
}

/**
 * One /v1/systemone request: checked locally, sent, retried on 429/529 until the deadline. Resolves with the
 * response's `answers` object; throws DecisionError.
 */
export async function postSystemOne(options: SystemOneCallOptions): Promise<Record<string, unknown>> {
  const problem = systemOneRequestProblem(options.body);
  if (problem) throw new DecisionError(problem.kind, problem.message);
  const fetchImpl = options.fetchImpl ?? fetch;
  const now = options.now ?? Date.now;
  const sleep = options.sleep ?? defaultSleep;
  const url = `${ollamaServerRoot(options.baseUrl)}/v1/systemone`;
  const payload = JSON.stringify(options.body);
  let busy = 0;
  for (let attempt = 0; ; attempt += 1) {
    const remaining = options.deadline - now();
    if (options.startBy !== undefined && now() >= options.startBy) throw new DecisionError("backend_error", "the caller's start-by time passed: nothing more is sent");
    if (remaining <= 0) throw busy ? new DecisionError("backend_busy", "backend busy: the deadline ran out while the server was busy") : new DecisionError("backend_error", "no answer before the deadline");
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), remaining);
    const started = now();
    options.onSend?.();
    let response: Response;
    let text: string;
    try {
      response = await fetchImpl(url, { method: "POST", headers: { "content-type": "application/json" }, body: payload, redirect: "error", signal: controller.signal });
      text = await readCapped(response);
    } catch (error) {
      options.onAttempt?.({ ok: false, durationMs: now() - started });
      if (error instanceof DecisionError) throw error;
      if (busy && controller.signal.aborted) throw new DecisionError("backend_busy", "backend busy: the deadline ran out while the server was busy");
      throw new DecisionError("backend_error", controller.signal.aborted ? "no answer before the deadline" : "the decision model's server could not be reached");
    } finally {
      clearTimeout(timer);
    }
    const status = response.status;
    options.onAttempt?.({ status, ok: status === 200, durationMs: now() - started });
    if (status === 200) {
      const parsed = parseJson(text) as { answers?: unknown } | undefined;
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || !parsed.answers || typeof parsed.answers !== "object" || Array.isArray(parsed.answers)) {
        throw new DecisionError("backend_error", "the answer is not JSON with an answers object", status);
      }
      return parsed.answers as Record<string, unknown>;
    }
    if (status === 429 || status === 529) {
      busy += 1;
      if (busy > SYSTEMONE_MAX_BUSY_RETRIES) throw new DecisionError("backend_busy", `backend busy: still busy after ${SYSTEMONE_MAX_BUSY_RETRIES} retries`, status);
      const backoff = Math.min(RETRY_MAX_MS, RETRY_BASE_MS * 2 ** (busy - 1));
      const wait = Math.max(retryAfterMs(response.headers.get("retry-after"), now()) ?? 0, backoff);
      if (now() + wait >= options.deadline) throw new DecisionError("backend_busy", "backend busy: the decision model's server asked to wait past the deadline", status);
      await sleep(wait);
      continue;
    }
    if (status === 401 || status === 403) throw new DecisionError("auth", `the decision model's server refused the request (${status})`, status);
    if (status === 404) {
      if (parseJson(text) !== undefined) throw new DecisionError("model_not_found", "the decision model is not on that Ollama server", status);
      throw new DecisionError("no_systemone", "the server has no /v1/systemone: it needs Ollama 0.35.0 or later", status);
    }
    if (status === 413) throw new DecisionError("server_too_large", "the server refused the request as too large (413)", status);
    if (status === 400 || status === 422) throw new DecisionError("rejected", `the server rejected the request (${status}): ${serverMessage(text)}`, status);
    throw new DecisionError("backend_error", `the decision model's server answered ${status}`, status);
  }
}

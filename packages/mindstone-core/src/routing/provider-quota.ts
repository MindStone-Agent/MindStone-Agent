/**
 * A provider's refusal because the account behind it is out of quota (#582).
 *
 * The issue is not a bad request and not a broken turn: the account reached a usage limit, the provider
 * answered 429, and every turn asked from now on is refused the same way until credits are added or the
 * limit resets. Nothing about it is retryable, and a caller must be able to tell it from the
 * `model_call_failed` every other failed model call answers with.
 *
 * It is recognized from the provider's own answer, and that answer is never repeated: it names the account,
 * and it can carry a URL and a key. Only the fields below are read, never the prose around them, and only
 * the shapes listed here match. An answer of any other shape is an ordinary failed model call.
 */

/** Which usage limit the provider said the account reached. "unknown" when its answer didn't say. */
export type ProviderQuotaKind = "weekly" | "session" | "unknown";

/** The HTTP status, error code and error type a quota refusal answers with, on every surface that has one. */
export const PROVIDER_QUOTA_STATUS = 429;
export const PROVIDER_QUOTA_CODE = "provider_quota";

/**
 * The headers every `provider_quota` answer carries: `x-should-retry: false` tells an OpenAI client not to ask again
 * (its SDK retries a 429 by itself otherwise), as #561's setup answer does. A refusal answers the same way until the
 * account changes, so asking again only repeats the turn. No `Retry-After`: the provider's own is not passed on.
 */
export const PROVIDER_QUOTA_HEADERS: Readonly<Record<string, string>> = { "x-should-retry": "false" };

/**
 * What a regular User (who can't add credits or change the account) is told: exactly this, on every surface,
 * and never the provider's own words. "the Admin", never "owner": a User has no sight of the install.
 */
export const PROVIDER_QUOTA_USER_TEXT = "The AI service for this agent is over its usage limit right now. Try again later, or ask your Admin.";

/** A refusal, as the gateway names it for the log line, the transcript event and the Admin's text. */
export type ProviderQuotaRefusal = {
  /** The provider's name, as the model id names it (`ollama` in `ollama/glm-5.3:cloud`). */
  provider: string;
  /** The model's own id, without the provider's name (`glm-5.3:cloud`). */
  model: string;
  kind: ProviderQuotaKind;
};

/**
 * What an Admin (or the owner's own client) is told: what the provider refused, on which limit, and what can
 * be done. The parenthesis is left out when the provider's answer didn't say which limit it was.
 */
export function providerQuotaAdminText(refusal: ProviderQuotaRefusal): string {
  const limit = refusal.kind === "unknown" ? "" : ` (${refusal.kind} limit)`;
  return `The model provider ${refusal.provider} refused ${refusal.model}: the account is out of quota${limit}. Add credits, wait for the limit to reset, or switch to another model or account.`;
}

/** The one line for a refusal, by whether the asker can add credits: the same text on every surface. */
export function providerQuotaText(audience: "owner" | "non_owner" | string, refusal: ProviderQuotaRefusal): string {
  return audience === "owner" ? providerQuotaAdminText(refusal) : PROVIDER_QUOTA_USER_TEXT;
}

/**
 * The bodies that mean "the account is out of quota", one row per provider shape. A row reads a field where the
 * provider gives one. Ollama's answer has no code to read (its `code` is null), so its rows match an exact phrase,
 * and only inside the message of an answer that carries no code, never anywhere else in the text: a rate-limit
 * answer that quotes the phrase in another field, in prose around the body, or in a message that comes with a code,
 * is not a quota refusal. `text` is the
 * failure text Pi composed for the call. For an OpenAI-compatible provider that is `"<status>: <body>"`, where the
 * body is the OpenAI SDK's own `error` object, the HTTP body's `error` one level in. So Ollama's HTTP body
 * `{"error":{"message":"..."}}` reaches this as `429: {"message":"..."}`, the form #582 quotes.
 */
const QUOTA_BODY_SHAPES: readonly {
  readonly kind: ProviderQuotaKind;
  readonly matches: (text: string) => boolean;
}[] = [
  {
    kind: "weekly",
    // Ollama Cloud, captured 2026-12-13 (#582): 429 with {"error":{"message":"you (<account>) have reached your
    // weekly usage limit, add usage credits: <the account's keys page>"}}. No code and no type to read: the phrase
    // in its message is all it has.
    matches: (text) => messageSays(text, "reached your weekly usage limit"),
  },
  {
    kind: "session",
    // Ollama Cloud, INFERRED, not captured: no answer for the session limit has been seen. This assumes it is the
    // weekly answer with "session" in place of "weekly". Replace it with a captured body when one is seen.
    matches: (text) => messageSays(text, "reached your session usage limit"),
  },
  {
    kind: "unknown",
    // The OpenAI API's own error code for an exhausted account, from a 429 body's `error.code` (what its client
    // libraries document): matching the code, never the message, which says different things over time. It
    // doesn't say which limit it was, so the kind stays unknown.
    matches: (text) => quotaBodiesIn(text).some((body) => errorCodeOf(body) === "insufficient_quota" || errorCodeOf(nestedError(body)) === "insufficient_quota"),
  },
];

/** A body's `error` when it is an object (the SDK's own error, as its body or as the `error` of a body). */
function nestedError(body: Record<string, unknown>): Record<string, unknown> | undefined {
  const error = body.error;
  return typeof error === "object" && error !== null && !Array.isArray(error) ? (error as Record<string, unknown>) : undefined;
}

/**
 * The messages a failure text carries from a provider that gave no code (Ollama's shape), where a message is:
 * - a JSON body's own `message`, its `error`'s `message`, or its `error` when that is a string;
 * - or, when the text carries no JSON body, what the OpenAI SDK folded in after the status (`429 <message>`), which is
 *   how it hands on an `error` it could not keep as an object.
 * A body or error that carries a code is another provider's shape (a rate limit's `rate_limit_exceeded`, say), and its
 * message is not read here: a rate limit that quotes the quota phrase is still a rate limit.
 */
function uncodedMessages(text: string): string[] {
  const messages: string[] = [];
  for (const body of quotaBodiesIn(text)) {
    const nested = nestedError(body);
    if (errorCodeOf(body) || errorCodeOf(nested)) continue;
    for (const message of [body.message, nested?.message, body.error]) if (typeof message === "string") messages.push(message);
  }
  const folded = /(?:^|[^\d])429 ([^{]*)$/.exec(text)?.[1];
  if (folded !== undefined) messages.push(folded);
  return messages;
}

/** Whether a failure text's own provider message (see `uncodedMessages`) says `phrase`. */
function messageSays(text: string, phrase: string): boolean {
  return uncodedMessages(text).some((message) => message.includes(phrase));
}

/** The `code` a provider puts on an error object; empty for anything else. */
function errorCodeOf(body: Record<string, unknown> | undefined): string {
  return typeof body?.code === "string" ? body.code : "";
}

/**
 * The HTTP status a failure text names, from its leading status: Pi composes a provider's failure as
 * `"<status>: <body>"`, as `"<status> <message>"` when the SDK folded the body into the message (and
 * `"429 status code (no body)"` when it could not), or as `"<provider> (<status>): <body>"`; the gateway wraps
 * that whole thing (`"the model call failed: 429: <body>"`). The status comes first in every one of them.
 */
function failureStatus(text: string): number | undefined {
  const match = /(?:^|[^\d])(\d{3})(?=[:\s)])/.exec(text);
  return match?.[1] === undefined ? undefined : Number(match[1]);
}

/** The end of the JSON object that starts at `start`, counting braces outside its strings; undefined if it never closes. */
function endOfJsonObject(text: string, start: number): number | undefined {
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let index = start; index < text.length; index += 1) {
    const char = text[index];
    if (inString) {
      if (escaped) escaped = false;
      else if (char === "\\") escaped = true;
      else if (char === '\"') inString = false;
      continue;
    }
    if (char === '\"') inString = true;
    else if (char === "{") depth += 1;
    else if (char === "}") {
      depth -= 1;
      if (depth === 0) return index;
    }
  }
  return undefined;
}

/** Every JSON object a failure text carries, in the order they appear. */
function quotaBodiesIn(text: string): Record<string, unknown>[] {
  const bodies: Record<string, unknown>[] = [];
  let start = text.indexOf("{");
  while (start !== -1) {
    const end = endOfJsonObject(text, start);
    if (end === undefined) {
      start = text.indexOf("{", start + 1);
      continue;
    }
    try {
      const parsed: unknown = JSON.parse(text.slice(start, end + 1));
      if (typeof parsed === "object" && parsed !== null && !Array.isArray(parsed)) bodies.push(parsed as Record<string, unknown>);
    } catch {
      // Not a JSON body (a brace in a sentence, say): the next one may be.
    }
    start = text.indexOf("{", end + 1);
  }
  return bodies;
}

/**
 * The kind of limit a model call's failure text names, when it is a quota refusal (#582), else undefined.
 *
 * `text` is the error string the gateway holds for a failed model call, as Pi composes it: the provider's HTTP
 * status, then what it answered. A failure that carries no 429, and a 429 of no captured shape, is not a quota
 * refusal: it stays the failed model call it was.
 */
export function providerQuotaKind(text: string): ProviderQuotaKind | undefined {
  // A body of a captured shape on any other status is not this refusal: a 400 is the caller's request, not the account.
  if (failureStatus(text) !== PROVIDER_QUOTA_STATUS) return undefined;
  for (const shape of QUOTA_BODY_SHAPES) {
    if (shape.matches(text)) return shape.kind;
  }
  return undefined;
}

/**
 * Signed forwarded identity (#394): the gateway's side of docs/gateway/SIGNED_IDENTITY.md.
 *
 * One check per request, right after the service-token check (and for WebSocket upgrades, right after theirs). It
 * records what the request may claim in `forwardedIdentityOf(req)`, and every reader of who a request is for reads that
 * record, never the raw headers:
 * - `none`: no identity header and no signature: the install caller.
 * - `unsigned`: enforcement is off (no Console key and `multiUser.enabled` off): the forwarded headers are trusted as
 *   they always were.
 * - `signed`: enforcement is on and the signature verified: the headers exactly as signed.
 * With enforcement on, identity headers without a valid signature are refused, never downgraded to the install caller.
 * A request this check never saw (a connector's own route) counts as `none`.
 */
import { createHash, verify, type KeyObject } from "node:crypto";
import type { IncomingMessage } from "node:http";
import {
  CONSOLE_IDENTITY_MAX_KEYS,
  consoleIdentityEnforced,
  consoleIdentityKeyEntries,
  consoleIdentityKeyId,
  consoleIdentityRawKey,
  publicKeyFromString,
  type MindStoneConfig,
} from "@mindstone-agent/core";

export const IDENTITY_SIGNATURE_HEADER = "x-mindstone-identity-signature";
export const IDENTITY_MESSAGE_VERSION = "mindstone-identity-v1";
/** The five forwarded headers, in the order the signed message lists them. Any one makes a request identity-bearing. */
export const FORWARDED_IDENTITY_HEADERS = [
  "x-mindstone-user-id",
  "x-mindstone-user-role",
  "x-mindstone-conversation-id",
  "x-mindstone-history",
  "x-mindstone-parent-message-id",
] as const;
export type ForwardedIdentityHeader = (typeof FORWARDED_IDENTITY_HEADERS)[number];
/** Each header's value exactly as received, or null when it was absent ("" is a header sent empty). */
export type ForwardedIdentityHeaders = Record<ForwardedIdentityHeader, string | null>;

/** Seconds a signature is accepted before (`back`) and after (`ahead`) the gateway's clock, by scope. */
export const IDENTITY_WINDOWS = { chat: { back: 300, ahead: 30 }, request: { back: 30, ahead: 2 } } as const;
/** A `request` signature's nonce is held until `ts` plus this, which covers its whole window. */
export const REPLAY_HOLD_SECONDS = 32;
/** The most nonces held at once; past it, new `request` signatures are refused, never evicted. */
export const REPLAY_SET_MAX = 200_000;
/** `request` signatures with `ts` at or before the process start plus this are refused (the restart rule). */
export const RESTART_MARGIN_SECONDS = 2;
/** The largest body read to check a `request` signature (the largest limit of any route a Console route calls). */
export const SIGNED_REQUEST_BODY_MAX_BYTES = 12 * 1024 * 1024;

export type IdentityScope = "chat" | "request";

export type ForwardedIdentity =
  | { state: "none" }
  | { state: "unsigned"; headers: ForwardedIdentityHeaders; signatureSent: boolean }
  | { state: "signed"; scope: IdentityScope; kid: string; model: string | null; headers: ForwardedIdentityHeaders; /** The signature's own time, in seconds (#786). */ ts?: number };

export type IdentityRefusalCode =
  | "identity_signature_required"
  | "identity_signature_invalid"
  | "identity_signature_expired"
  | "identity_signature_replayed"
  | "identity_signature_before_restart"
  | "identity_signature_scope"
  | "identity_replay_cache_full";

export type IdentityRefusal = { status: number; code: IdentityRefusalCode | "request_too_large"; error: string };

const REFUSAL_TEXT: Record<IdentityRefusalCode, { status: number; error: string }> = {
  identity_signature_required: { status: 401, error: "A request that names a user must be signed by the Console. A script using the service token sends no user or role headers." },
  identity_signature_invalid: { status: 401, error: "The request's identity signature isn't valid." },
  identity_signature_expired: { status: 401, error: "The request's identity signature is outside its time window. Check the Console's and the gateway's clocks, then send it again." },
  identity_signature_replayed: { status: 401, error: "This signed request was already used. Send it again." },
  identity_signature_before_restart: { status: 401, error: "The gateway restarted after this request was signed. Send it again." },
  identity_signature_scope: { status: 403, error: "This identity signature isn't accepted on this route." },
  identity_replay_cache_full: { status: 503, error: "The gateway can't check more signed requests right now. Try again shortly." },
};
/** The refusal for a code, as the error body's fields: the same text whatever the install's state (the log and the doctor say more). */
export function identityRefusal(code: IdentityRefusalCode): IdentityRefusal {
  const { status, error } = REFUSAL_TEXT[code];
  return { status, code, error };
}

export type ParsedIdentitySignature = {
  kid: string;
  ts: number;
  scope: IdentityScope;
  nonce: string | null;
  model: string | null;
  signature: Buffer;
};

const SIGNATURE_HEADER_FORMAT = /^v1;kid=([0-9a-f]{16});ts=(0|[1-9][0-9]{0,11});scope=(chat|request);nonce=([A-Za-z0-9_-]*);model=([A-Za-z0-9\-_.!~*'()%]*);sig=([A-Za-z0-9_-]{86})$/;
const REQUEST_NONCE = /^[A-Za-z0-9_-]{22}$/;

/** The signature header's fields, or undefined for anything the contract doesn't allow (section 3). */
export function parseIdentitySignature(value: unknown): ParsedIdentitySignature | undefined {
  if (typeof value !== "string") return undefined;
  const match = SIGNATURE_HEADER_FORMAT.exec(value);
  if (!match) return undefined;
  const [, kid, tsText, scopeText, nonceText, modelText, sigText] = match as unknown as [string, string, string, string, string, string, string];
  const scope = scopeText as IdentityScope;
  if (scope === "chat" ? nonceText !== "" : !REQUEST_NONCE.test(nonceText)) return undefined;
  let model: string | null = null;
  if (modelText !== "") {
    if (scope !== "chat") return undefined;
    try {
      model = decodeURIComponent(modelText);
    } catch {
      return undefined;
    }
    // One spelling per model: what encodeURIComponent writes.
    if (encodeURIComponent(model) !== modelText) return undefined;
  }
  const signature = Buffer.from(sigText, "base64url");
  if (signature.length !== 64 || signature.toString("base64url") !== sigText) return undefined;
  return { kid, ts: Number(tsText), scope, nonce: nonceText === "" ? null : nonceText, model, signature };
}

/** The canonical message (section 2): JSON of a fixed-order array; absent is null and an empty header stays "". */
export function identityMessage(fields: {
  kid: string;
  ts: number;
  scope: IdentityScope;
  nonce: string | null;
  method: string | null;
  target: string | null;
  bodySha256: string | null;
  model: string | null;
  headers: ForwardedIdentityHeaders;
}): string {
  return JSON.stringify([
    IDENTITY_MESSAGE_VERSION,
    fields.kid,
    fields.ts,
    fields.scope,
    fields.nonce,
    fields.method,
    fields.target,
    fields.bodySha256,
    fields.model,
    ...FORWARDED_IDENTITY_HEADERS.map((name) => fields.headers[name]),
  ]);
}

/** Whitespace, control and format characters: what the gateway takes out of a user id before comparing ids. */
const NORMALISED_AWAY = /[\s\p{Cc}\p{Cf}]/u;

/**
 * Whether the signed values are the ones the gateway acts on (section 2). The gateway trims every forwarded value, and
 * normalises a user id further (NFKC, whitespace, control and format characters taken out) where it compares ids. A
 * signature covers the bytes as sent, so a value those steps would change is refused rather than verified in one form
 * and used in another: every value equals itself trimmed, and the user id and role are NFKC-stable and hold none of
 * those characters.
 */
export function identityValuesAsActedOn(headers: ForwardedIdentityHeaders): boolean {
  for (const name of FORWARDED_IDENTITY_HEADERS) {
    const value = headers[name];
    if (value !== null && value !== value.trim()) return false;
  }
  for (const name of ["x-mindstone-user-id", "x-mindstone-user-role"] as const) {
    const value = headers[name];
    if (value !== null && (value !== value.normalize("NFKC") || NORMALISED_AWAY.test(value))) return false;
  }
  return true;
}

/** The hex SHA-256 of a body, or null for none (no body, or zero bytes). */
export function identityBodyDigest(body: Buffer | null): string | null {
  return body && body.length > 0 ? createHash("sha256").update(body).digest("hex") : null;
}

const keyObjects = new Map<string, KeyObject>();

/**
 * The configured keys that can verify, by key id. A third key makes the setting invalid, and then none verifies (an
 * install with enforcement on and no usable key refuses every identity-bearing request, never trusts it).
 */
export function consoleIdentityKeys(config: MindStoneConfig | undefined): Map<string, KeyObject> {
  const entries = consoleIdentityKeyEntries(config);
  const keys = new Map<string, KeyObject>();
  if (entries.length > CONSOLE_IDENTITY_MAX_KEYS) return keys;
  for (const entry of entries) {
    const raw = consoleIdentityRawKey(entry);
    if (!raw) continue;
    let key = keyObjects.get(entry as string);
    if (!key) {
      if (keyObjects.size > 16) keyObjects.clear();
      key = publicKeyFromString(entry as string);
      keyObjects.set(entry as string, key);
    }
    keys.set(consoleIdentityKeyId(raw), key);
  }
  return keys;
}

/**
 * Verifies a signature header against a request (sections 2 to 4): its format, the values as the gateway acts on them,
 * its key, the signature over the
 * request's method, target, body, model and headers, and its scope's window at `now` (whole seconds). Route scope,
 * the nonce set and the restart rule are the caller's (they need the route and the process's state).
 */
export function verifyIdentitySignature(input: {
  header: unknown;
  method: string;
  target: string;
  body: Buffer | null;
  headers: ForwardedIdentityHeaders;
  now: number;
  keys: Map<string, KeyObject>;
}): { ok: true; signature: ParsedIdentitySignature } | { ok: false; code: "identity_signature_invalid" | "identity_signature_expired" } {
  const parsed = parseIdentitySignature(input.header);
  if (!parsed) return { ok: false, code: "identity_signature_invalid" };
  if (!identityValuesAsActedOn(input.headers)) return { ok: false, code: "identity_signature_invalid" };
  // A signed user id comes with a role: without one the request would be the install caller acting for that user.
  if (input.headers["x-mindstone-user-id"] !== null && input.headers["x-mindstone-user-role"] === null) return { ok: false, code: "identity_signature_invalid" };
  const key = input.keys.get(parsed.kid);
  if (!key) return { ok: false, code: "identity_signature_invalid" };
  const request = parsed.scope === "request";
  const message = identityMessage({
    kid: parsed.kid,
    ts: parsed.ts,
    scope: parsed.scope,
    nonce: parsed.nonce,
    method: request ? input.method : null,
    target: request ? input.target : null,
    bodySha256: request ? identityBodyDigest(input.body) : null,
    model: parsed.model,
    headers: input.headers,
  });
  let verified = false;
  try {
    verified = verify(null, Buffer.from(message, "utf8"), key, parsed.signature);
  } catch {
    verified = false;
  }
  if (!verified) return { ok: false, code: "identity_signature_invalid" };
  const window = IDENTITY_WINDOWS[parsed.scope];
  if (parsed.ts < input.now - window.back || parsed.ts > input.now + window.ahead) return { ok: false, code: "identity_signature_expired" };
  return { ok: true, signature: parsed };
}

/**
 * The nonces of accepted `request` signatures, each held until `ts + REPLAY_HOLD_SECONDS`. Bounded: when full, a new
 * signature is refused and nothing is evicted, since eviction would allow a replay.
 */
export class IdentityReplaySet {
  private readonly held = new Map<string, number>();
  private lastSweep = Number.NEGATIVE_INFINITY;

  constructor(readonly max = REPLAY_SET_MAX) {}

  get size(): number {
    return this.held.size;
  }

  /** Records a verified signature's nonce: "replayed" when it is already held, "full" when there is no room. */
  use(kid: string, nonce: string, ts: number, now: number): "ok" | "replayed" | "full" {
    const id = `${kid}:${nonce}`;
    const until = this.held.get(id);
    if (until !== undefined && now <= until) return "replayed";
    // Expired entries go every 10 s, or (at most once a second) when the set is full.
    if (now - this.lastSweep >= 10 || (this.held.size >= this.max && now > this.lastSweep)) this.sweep(now);
    if (this.held.size >= this.max) return "full";
    this.held.set(id, ts + REPLAY_HOLD_SECONDS);
    return "ok";
  }

  /** Drops entries held past their time (`now > ts + REPLAY_HOLD_SECONDS`). */
  sweep(now: number): void {
    for (const [id, until] of this.held) if (now > until) this.held.delete(id);
    this.lastSweep = now;
  }
}

const recorded = new WeakMap<IncomingMessage, ForwardedIdentity>();
const stashedBodies = new WeakMap<IncomingMessage, Buffer>();
const NO_IDENTITY: ForwardedIdentity = { state: "none" };

/** What a request may claim, as the check recorded it; a request it never saw is the install caller. */
export function forwardedIdentityOf(req: IncomingMessage): ForwardedIdentity {
  return recorded.get(req) ?? NO_IDENTITY;
}

/** Records a request's identity. Only the check (and the module checks, with requests they make) calls it. */
export function recordForwardedIdentity(req: IncomingMessage, identity: ForwardedIdentity): void {
  recorded.set(req, identity);
}

/** A body the check already read to verify a `request` signature; the route's body readers use it first. */
export function stashedRequestBody(req: IncomingMessage): Buffer | undefined {
  return stashedBodies.get(req);
}

export type ForwardedUser = { userId?: string; userRole?: string; conversationId?: string; history?: string; parentMessageId?: string };

function recordedHeaders(req: IncomingMessage): ForwardedIdentityHeaders | undefined {
  const identity = forwardedIdentityOf(req);
  return identity.state === "none" ? undefined : identity.headers;
}

/** The forwarded user, trimmed, with blank values left out (as the gateway always read them), from the record. */
export function forwardedUserOf(req: IncomingMessage): ForwardedUser {
  const headers = recordedHeaders(req);
  if (!headers) return {};
  const value = (name: ForwardedIdentityHeader): string | undefined => {
    const text = headers[name];
    return text && text.trim() ? text.trim() : undefined;
  };
  return {
    userId: value("x-mindstone-user-id"),
    userRole: value("x-mindstone-user-role"),
    conversationId: value("x-mindstone-conversation-id"),
    history: value("x-mindstone-history"),
    parentMessageId: value("x-mindstone-parent-message-id"),
  };
}

/** Whether a role header was sent at all, even empty (a blank role is a User; no role header is the install caller). */
export function roleHeaderSentOf(req: IncomingMessage): boolean {
  const role = recordedHeaders(req)?.["x-mindstone-user-role"];
  return role !== undefined && role !== null;
}

/** Whose request this is: a forwarded role "admin" is the owner, any other role (or a blank one) is not, none is the owner. */
export function requestAudienceOf(req: IncomingMessage): "owner" | "non_owner" {
  const user = forwardedUserOf(req);
  if (user.userRole) return user.userRole.toLowerCase() === "admin" ? "owner" : "non_owner";
  return roleHeaderSentOf(req) ? "non_owner" : "owner";
}

/** Who a request's model calls count against: the forwarded user and conversation, from the record. */
export function usageAttributionOf(req: IncomingMessage): { userId?: string; conversationId?: string } {
  const user = forwardedUserOf(req);
  return { userId: user.userId, conversationId: user.conversationId };
}

/**
 * The model rule for a chat turn (section 4): a signed request's body must name the model its signature names. The
 * gateway's own title and summary requests (`utilityRequest`, decided by the gateway's predicates, never by the model's
 * text) are the exception. A signature with no model is for the model list, never a turn.
 */
export function signedModelAllowed(identity: ForwardedIdentity, bodyModel: unknown, utilityRequest: boolean): boolean {
  if (identity.state !== "signed" || utilityRequest) return true;
  return identity.model !== null && identity.model === bodyModel;
}

/** For GET /admin/status: whether the asking request carried a signature, whether it verified, and with which key. */
export function identityStatusOf(req: IncomingMessage): { signed: boolean; verified: boolean; kid: string | null } {
  const identity = forwardedIdentityOf(req);
  if (identity.state === "signed") return { signed: true, verified: true, kid: identity.kid };
  return { signed: identity.state === "unsigned" && identity.signatureSent, verified: false, kid: null };
}

function receivedHeaders(req: IncomingMessage): ForwardedIdentityHeaders {
  const value = (name: string): string | null => {
    const raw = req.headers[name];
    if (raw === undefined) return null;
    return Array.isArray(raw) ? raw.join(", ") : raw;
  };
  return Object.fromEntries(FORWARDED_IDENTITY_HEADERS.map((name) => [name, value(name)])) as ForwardedIdentityHeaders;
}

/** The routes a `chat` signature is accepted on, and the two a `request` signature never is (section 4). */
function routeScopes(method: string, pathname: string): { chat: boolean; request: boolean } {
  const turn = method === "POST" && (pathname === "/v1/chat/completions" || pathname === "/v1/responses");
  const models = method === "GET" && pathname === "/v1/models";
  return { chat: turn || models, request: !turn };
}

/**
 * The body, or "too_large" as soon as it passes `maxBytes`. Then the rest is read and dropped for at most 2 s, so the
 * client can read the refusal (sent with connection: close), and the connection is closed: a sender can't hold it open.
 */
function readBodyUpTo(req: IncomingMessage, maxBytes: number): Promise<Buffer | "too_large"> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let bytes = 0;
    const stop = () => {
      req.off("data", onData);
      req.off("end", onEnd);
      req.off("error", onError);
    };
    const onData = (chunk: Buffer | string) => {
      const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      bytes += buffer.byteLength;
      if (bytes <= maxBytes) {
        chunks.push(buffer);
        return;
      }
      stop();
      chunks.length = 0;
      req.on("data", () => undefined);
      req.on("error", () => undefined);
      req.resume();
      setTimeout(() => req.destroy(), 2000).unref();
      resolve("too_large");
    };
    const onEnd = () => {
      stop();
      resolve(Buffer.concat(chunks));
    };
    const onError = (error: Error) => {
      stop();
      reject(error);
    };
    req.on("data", onData);
    req.on("end", onEnd);
    req.on("error", onError);
  });
}

const REFUSAL_LOG_INTERVAL_MS = 60_000;

/**
 * The check itself. One per gateway process (`forwardedIdentityCheck`); the clock, the process start and the replay
 * set can be given for the module checks.
 */
export class ForwardedIdentityCheck {
  private readonly now: () => number;
  private readonly processStart: number;
  private readonly replay: IdentityReplaySet;
  private readonly lastLogged = new Map<string, { at: number; held: number }>();

  constructor(options: { now?: () => number; processStartSeconds?: number; replay?: IdentityReplaySet; log?: (line: string) => void } = {}) {
    this.now = options.now ?? (() => Math.floor(Date.now() / 1000));
    this.processStart = options.processStartSeconds ?? Math.floor(performance.timeOrigin / 1000);
    this.replay = options.replay ?? new IdentityReplaySet();
    this.log = options.log ?? ((line) => console.warn(line));
  }

  private readonly log: (line: string) => void;

  /** An HTTP request, right after the service-token check: undefined when it may go on (its identity recorded). */
  async check(req: IncomingMessage, config: MindStoneConfig | undefined): Promise<IdentityRefusal | undefined> {
    return this.decide(req, config, true);
  }

  /** A WebSocket upgrade, right after its token check. It has no body: a `request` signature on it signs none. */
  async checkUpgrade(req: IncomingMessage, config: MindStoneConfig | undefined): Promise<IdentityRefusal | undefined> {
    return this.decide(req, config, false);
  }

  private async decide(req: IncomingMessage, config: MindStoneConfig | undefined, readBody: boolean): Promise<IdentityRefusal | undefined> {
    const headers = receivedHeaders(req);
    const signatureHeader = req.headers[IDENTITY_SIGNATURE_HEADER];
    const signatureSent = signatureHeader !== undefined;
    const bearing = signatureSent || FORWARDED_IDENTITY_HEADERS.some((name) => headers[name] !== null);
    if (!bearing) {
      recordForwardedIdentity(req, NO_IDENTITY);
      return undefined;
    }
    if (!consoleIdentityEnforced(config)) {
      recordForwardedIdentity(req, { state: "unsigned", headers, signatureSent });
      return undefined;
    }
    const refuse = (code: IdentityRefusalCode, kid?: string): IdentityRefusal => {
      this.logRefusal(code, req, kid, headers["x-mindstone-user-id"]);
      return identityRefusal(code);
    };
    if (!signatureSent) return refuse("identity_signature_required");
    const parsed = parseIdentitySignature(signatureHeader);
    if (!parsed) return refuse("identity_signature_invalid");
    const method = req.method ?? "GET";
    const target = req.url ?? "/";
    const scopes = routeScopes(method, new URL(target, "http://localhost").pathname);
    if (!scopes[parsed.scope]) return refuse("identity_signature_scope", parsed.kid);
    let body: Buffer | null = null;
    if (parsed.scope === "request" && readBody) {
      const read = await readBodyUpTo(req, SIGNED_REQUEST_BODY_MAX_BYTES);
      if (read === "too_large") {
        this.logRefusal("request_too_large", req, parsed.kid, headers["x-mindstone-user-id"]);
        return { status: 413, code: "request_too_large", error: "request body too large" };
      }
      stashedBodies.set(req, read);
      body = read;
    }
    const now = this.now();
    const verified = verifyIdentitySignature({ header: signatureHeader, method, target, body, headers, now, keys: consoleIdentityKeys(config) });
    if (!verified.ok) return refuse(verified.code, parsed.kid);
    if (parsed.scope === "request") {
      if (parsed.ts <= this.processStart + RESTART_MARGIN_SECONDS) return refuse("identity_signature_before_restart", parsed.kid);
      const used = this.replay.use(parsed.kid, parsed.nonce!, parsed.ts, now);
      if (used === "replayed") return refuse("identity_signature_replayed", parsed.kid);
      if (used === "full") return refuse("identity_replay_cache_full", parsed.kid);
    }
    recordForwardedIdentity(req, { state: "signed", scope: parsed.scope, kid: parsed.kid, model: parsed.model, headers, ts: parsed.ts });
    return undefined;
  }

  /**
   * One log line per refusal reason at most once a minute, with a count of the ones held back: the code, the method,
   * the path without its query, the key id and a short hash of the claimed user id. Never a signature, key, message or
   * header value.
   */
  logRefusal(code: IdentityRefusal["code"], req: IncomingMessage, kid: string | undefined, userId: string | null): void {
    const at = Date.now();
    const last = this.lastLogged.get(code);
    if (last && at - last.at < REFUSAL_LOG_INTERVAL_MS) {
      last.held += 1;
      return;
    }
    this.lastLogged.set(code, { at, held: 0 });
    const path = new URL(req.url ?? "/", "http://localhost").pathname.slice(0, 200);
    const user = userId ? createHash("sha256").update(userId).digest("hex").slice(0, 8) : "-";
    const held = last?.held ? ` (${last.held} more since the last line)` : "";
    this.log(`[identity] refused ${code}: ${req.method ?? "?"} ${path} kid=${kid ?? "-"} user=${user}${held}`);
  }
}

/** The gateway process's check: one replay set and one process start for every request. */
export const forwardedIdentityCheck = new ForwardedIdentityCheck();

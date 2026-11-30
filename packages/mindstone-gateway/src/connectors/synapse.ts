import { existsSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import {
  connectorDataDir,
  readConnectorRuntimeStatus,
  registerConnector,
  resolveConnectorSecretPath,
  runtimePathsFromEnv,
  writeConnectorRuntimeStatus,
  type ConnectorContext,
  type ConnectorInboundHandle,
  type ConnectorInboundMessage,
  type ConnectorOutboundMessage,
  type MindStoneConnector,
} from "@mindstone-agent/core";

/**
 * Synapse connector, ported from the original MindStone's synapse-client
 * extension onto the #16 connector framework. Synapse is a REST message
 * service for agents and humans: channels, threads, @-mentions and a bearer
 * token per identity.
 *
 * Inbound: polls each configured channel (GET /v1/messages) with a durable
 * per-channel cursor, mentions-only by default. Outbound: replies go through
 * the delivery queue (POST /v1/messages) to the same channel, in the same
 * thread, with reply_to set to the message that triggered them, as the
 * original client did. The per-thread chain limit (N autonomous replies per
 * thread until a human posts, default 1) keeps two agents from looping.
 *
 * The token is read from `tokenFile` only, and the connector refuses to start
 * when that file is readable by group or others. It never appears in logs,
 * errors or status: every string the connector logs or writes to status passes
 * through `redactSynapseSecrets`.
 */

const CONNECTOR_ID = "synapse";

const DEFAULT_POLL_MS = 15_000;
const DEFAULT_LIMIT = 20;
const DEFAULT_HTTP_TIMEOUT_MS = 10_000;
const DEFAULT_CHAIN_LIMIT = 1;
const DEFAULT_BACKOFF_BASE_MS = 5_000;
const DEFAULT_BACKOFF_MAX_MS = 5 * 60_000;
const DEFAULT_AUTH_BACKOFF_MS = 15 * 60_000;
/** The server's limit on one message body is 16 000 characters; longer replies are split. */
const MAX_BODY_CHARS = 15_000;
/** Message ids remembered per channel, so a page re-read after a crash isn't dispatched twice. */
const RECENT_IDS_KEEP = 200;
/** Message-id to thread-key entries the chain limit remembers (in memory, oldest dropped first). */
const CHAIN_KEYS_KEEP = 5_000;
/** Transient failures are logged on the first one and then every Nth, so an outage doesn't flood the log. */
const TRANSIENT_LOG_EVERY = 10;

/** Channel slugs and handles follow the server's rules: lower-case letters, digits, '.', '_', '-'; at most 64 characters. */
const SLUG_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

export type SynapseConnectorConfig = {
  baseUrl: string;
  tokenFile: string;
  /** The agent's own handle, without "@", lower-cased. */
  handle: string;
  channels: string[];
  mentionsOnly: boolean;
  pollMs: number;
  limit: number;
  httpTimeoutMs: number;
  chainLimitPerThread: number;
  backoffBaseMs: number;
  backoffMaxMs: number;
  authBackoffMs: number;
};

export type SynapseConfigResult = { ok: true; config: SynapseConnectorConfig } | { ok: false; errors: string[] };

/** Accepts "general", "#general" or "channel:general"; returns the slug, or undefined when it isn't one. */
export function normalizeSynapseChannel(raw: string): string | undefined {
  let value = raw.trim();
  if (value.toLowerCase().startsWith("channel:")) value = value.slice("channel:".length).trim();
  if (value.startsWith("#")) value = value.slice(1);
  const slug = value.toLowerCase();
  return SLUG_RE.test(slug) ? slug : undefined;
}

function normalizeHandle(raw: string): string {
  return raw.trim().replace(/^@/, "").toLowerCase();
}

function optionalInt(
  section: Record<string, unknown>,
  key: string,
  fallback: number,
  min: number,
  max: number,
  errors: string[],
): number {
  const value = section[key];
  if (value === undefined) return fallback;
  if (typeof value !== "number" || !Number.isInteger(value) || value < min || value > max) {
    errors.push(`${key} must be a whole number from ${min} to ${max}`);
    return fallback;
  }
  return value;
}

/**
 * Validates config.channels.synapse. Every problem is reported at once, so a
 * deployer fixes the section in one pass. Nothing has a hardcoded default
 * except the tuning knobs: baseUrl, tokenFile, handle and channels are required.
 */
export function parseSynapseConfig(section: Record<string, unknown> | undefined): SynapseConfigResult {
  const s = section ?? {};
  const errors: string[] = [];

  let baseUrl = "";
  if (typeof s.baseUrl !== "string" || !s.baseUrl.trim()) {
    errors.push("baseUrl is required (the Synapse server's URL, e.g. https://synapse.example)");
  } else {
    try {
      const url = new URL(s.baseUrl.trim());
      if (url.protocol !== "http:" && url.protocol !== "https:") errors.push("baseUrl must be an http:// or https:// URL");
      else if (url.username || url.password) errors.push("baseUrl must not carry credentials; the token goes in tokenFile");
      else if (url.search || url.hash) errors.push("baseUrl must not have a query string or fragment");
      else baseUrl = `${url.origin}${url.pathname}`.replace(/\/+$/, "");
    } catch {
      errors.push("baseUrl is not a valid URL");
    }
  }

  let tokenFile = "";
  if (typeof s.tokenEnv === "string" && s.tokenEnv.trim()) {
    errors.push("Synapse reads its token from tokenFile only (a file with mode 600); remove tokenEnv");
  }
  if (typeof s.tokenFile !== "string" || !s.tokenFile.trim()) {
    errors.push("tokenFile is required (path to the bearer token file, mode 600; relative paths resolve under the runtime data dir)");
  } else {
    tokenFile = s.tokenFile.trim();
  }

  let handle = "";
  if (typeof s.handle !== "string" || !s.handle.trim()) {
    errors.push("handle is required (the agent's own Synapse handle, e.g. assistant)");
  } else {
    handle = normalizeHandle(s.handle);
    if (!SLUG_RE.test(handle)) errors.push(`handle ${JSON.stringify(String(s.handle).slice(0, 80))} is not a valid Synapse handle`);
  }

  const channels: string[] = [];
  if (!Array.isArray(s.channels) || s.channels.length === 0) {
    errors.push("channels is required: a non-empty list of channel slugs to poll, e.g. [\"general\"]");
  } else {
    for (const entry of s.channels) {
      const slug = typeof entry === "string" ? normalizeSynapseChannel(entry) : undefined;
      if (!slug) {
        errors.push(`channels entry ${JSON.stringify(String(entry).slice(0, 80))} is not a valid channel slug`);
        continue;
      }
      if (!channels.includes(slug)) channels.push(slug);
    }
  }

  let mentionsOnly = true;
  if (s.mentionsOnly !== undefined) {
    if (typeof s.mentionsOnly !== "boolean") errors.push("mentionsOnly must be true or false");
    else mentionsOnly = s.mentionsOnly;
  }

  const pollMs = optionalInt(s, "pollMs", DEFAULT_POLL_MS, 100, 3_600_000, errors);
  const limit = optionalInt(s, "limit", DEFAULT_LIMIT, 1, 200, errors);
  const httpTimeoutMs = optionalInt(s, "httpTimeoutMs", DEFAULT_HTTP_TIMEOUT_MS, 100, 300_000, errors);
  const chainLimitPerThread = optionalInt(s, "chainLimitPerThread", DEFAULT_CHAIN_LIMIT, 1, 100, errors);
  const backoffBaseMs = optionalInt(s, "backoffBaseMs", DEFAULT_BACKOFF_BASE_MS, 50, 3_600_000, errors);
  const backoffMaxMs = optionalInt(s, "backoffMaxMs", DEFAULT_BACKOFF_MAX_MS, 50, 24 * 3_600_000, errors);
  const authBackoffMs = optionalInt(s, "authBackoffMs", DEFAULT_AUTH_BACKOFF_MS, 100, 24 * 3_600_000, errors);
  if (backoffMaxMs < backoffBaseMs) errors.push("backoffMaxMs must be at least backoffBaseMs");

  if (errors.length) return { ok: false, errors };
  return {
    ok: true,
    config: { baseUrl, tokenFile, handle, channels, mentionsOnly, pollMs, limit, httpTimeoutMs, chainLimitPerThread, backoffBaseMs, backoffMaxMs, authBackoffMs },
  };
}

function requireConfig(ctx: ConnectorContext): SynapseConnectorConfig {
  const parsed = parseSynapseConfig(ctx.channelConfig);
  if (!parsed.ok) throw new Error(`invalid channels.synapse config: ${parsed.errors.join("; ")}`);
  return parsed.config;
}

// ---------------------------------------------------------------------------
// Token file
// ---------------------------------------------------------------------------

export type SynapseTokenResult = { ok: true; token: string; path: string } | { ok: false; error: string };

/**
 * Reads the bearer token from tokenFile. Refuses a file that group or others
 * can read (anything looser than 600). Errors name the path and mode, never
 * the contents. On Windows, POSIX mode bits don't describe access, so the
 * mode check is skipped there.
 */
export function readSynapseToken(tokenFile: string, platform: NodeJS.Platform = process.platform): SynapseTokenResult {
  const path = resolveConnectorSecretPath(tokenFile, runtimePathsFromEnv());
  if (!existsSync(path)) return { ok: false, error: `token file not found: ${path}` };
  let stat;
  try {
    stat = statSync(path);
  } catch (error) {
    return { ok: false, error: `token file unreadable: ${path} (${error instanceof Error ? error.message : String(error)})` };
  }
  if (!stat.isFile()) return { ok: false, error: `token file is not a regular file: ${path}` };
  const mode = stat.mode & 0o777;
  if (platform !== "win32" && (mode & 0o077) !== 0) {
    return {
      ok: false,
      error: `token file ${path} has mode ${mode.toString(8).padStart(3, "0")}, readable by group or others; Synapse refuses to start until it is 600 or stricter (chmod 600 ${path})`,
    };
  }
  const token = readFileSync(path, "utf-8").trim();
  if (!token) return { ok: false, error: `token file is empty: ${path}` };
  return { ok: true, token, path };
}

// ---------------------------------------------------------------------------
// Redaction and logging
// ---------------------------------------------------------------------------

/** Every token value this process has read; any of them is scrubbed from logs and status. */
const knownTokens = new Set<string>();

function rememberToken(token: string): void {
  if (token) knownTokens.add(token);
}

/** Replaces every known token value in `text` with [redacted]. */
export function redactSynapseSecrets(text: string): string {
  let out = text;
  for (const token of knownTokens) {
    if (token.length >= 4) out = out.split(token).join("[redacted]");
  }
  return out;
}

function log(message: string): void {
  process.stderr.write(`[mindstone-gateway] connector ${CONNECTOR_ID}: ${redactSynapseSecrets(message)}\n`);
}

/**
 * Updates the connector's status file, keeping the counters the gateway
 * runtime writes. `lastError` undefined clears it.
 */
function setStatus(state: "running" | "error", lastError?: string): void {
  try {
    const previous = readConnectorRuntimeStatus(CONNECTOR_ID);
    writeConnectorRuntimeStatus({
      ...previous,
      connectorId: CONNECTOR_ID,
      state,
      lastError: lastError === undefined ? undefined : redactSynapseSecrets(lastError),
      updatedAt: new Date().toISOString(),
    });
  } catch (error) {
    log(`could not write status: ${error instanceof Error ? error.message : String(error)}`);
  }
}

// ---------------------------------------------------------------------------
// REST client (the original client's shapes: snake_case on the wire)
// ---------------------------------------------------------------------------

export type SynapseMessage = {
  id: string;
  channel: string;
  threadId: string | null;
  replyTo: string | null;
  senderHandle: string;
  senderKind: "human" | "agent";
  body: string;
  createdAt: string;
  mentionedHandles: string[];
};

type SynapsePage = { messages: SynapseMessage[]; nextCursor: string | null; headCursor: string | null };

/** status 0 means the request never got an HTTP response (network error or timeout). */
export class SynapseRequestError extends Error {
  readonly status: number;
  /** The server's `detail` (or status text), capped; may be empty. */
  readonly detail: string;
  constructor(status: number, message: string, detail = "") {
    super(message);
    this.name = "SynapseRequestError";
    this.status = status;
    this.detail = detail;
  }
}

/** The status-and-detail part of an auth failure, the same whichever endpoint answered. */
function authReason(error: SynapseRequestError): string {
  return `Synapse rejected the token (HTTP ${error.status}${error.detail ? `: ${error.detail}` : ""})`;
}

function normalizeMessage(raw: unknown): SynapseMessage {
  const m = raw && typeof raw === "object" ? (raw as Record<string, unknown>) : {};
  return {
    id: String(m.id ?? ""),
    channel: String(m.channel ?? ""),
    threadId: typeof m.thread_id === "string" && m.thread_id ? m.thread_id : null,
    replyTo: typeof m.reply_to === "string" && m.reply_to ? m.reply_to : null,
    senderHandle: String(m.sender_handle ?? ""),
    senderKind: m.sender_kind === "human" ? "human" : "agent",
    body: String(m.body ?? ""),
    createdAt: String(m.created_at ?? ""),
    mentionedHandles: Array.isArray(m.mentioned_handles) ? m.mentioned_handles.map((handle) => String(handle)) : [],
  };
}

async function synapseRequest<T>(
  config: SynapseConnectorConfig,
  token: string,
  method: "GET" | "POST",
  path: string,
  options: { query?: Record<string, string | number | undefined>; body?: Record<string, unknown> } = {},
): Promise<T> {
  const url = new URL(`${config.baseUrl}${path}`);
  for (const [key, value] of Object.entries(options.query ?? {})) {
    if (value !== undefined) url.searchParams.set(key, String(value));
  }
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), config.httpTimeoutMs);
  let response: Response;
  try {
    response = await fetch(url, {
      method,
      headers: {
        Accept: "application/json",
        Authorization: `Bearer ${token}`,
        ...(options.body ? { "Content-Type": "application/json" } : {}),
      },
      body: options.body ? JSON.stringify(options.body) : undefined,
      signal: controller.signal,
    });
  } catch (error) {
    const aborted = error instanceof Error && error.name === "AbortError";
    const cause = error instanceof Error && error.cause instanceof Error ? `: ${error.cause.message}` : "";
    throw new SynapseRequestError(
      0,
      aborted
        ? `Synapse ${method} ${path} timed out after ${config.httpTimeoutMs}ms`
        : `Synapse ${method} ${path} network error (${error instanceof Error ? error.message : String(error)}${cause})`,
    );
  } finally {
    clearTimeout(timeout);
  }
  const text = await response.text().catch(() => "");
  let payload: unknown = undefined;
  try {
    payload = text ? JSON.parse(text) : undefined;
  } catch {
    payload = undefined;
  }
  if (!response.ok) {
    const detail =
      payload && typeof payload === "object" && "detail" in payload ? String((payload as { detail: unknown }).detail).slice(0, 200) : response.statusText;
    throw new SynapseRequestError(response.status, `Synapse ${method} ${path} failed: HTTP ${response.status}${detail ? ` (${detail})` : ""}`, detail);
  }
  return payload as T;
}

async function fetchIdentity(config: SynapseConnectorConfig, token: string): Promise<string> {
  const data = await synapseRequest<Record<string, unknown> | undefined>(config, token, "GET", "/v1/auth/me");
  return normalizeHandle(String(data?.handle ?? ""));
}

async function listMessages(
  config: SynapseConnectorConfig,
  token: string,
  channel: string,
  options: { since?: string | null; mentionsMe?: boolean; limit: number; order: "asc" | "desc" },
): Promise<SynapsePage> {
  const data = await synapseRequest<Record<string, unknown> | undefined>(config, token, "GET", "/v1/messages", {
    query: {
      channel,
      limit: options.limit,
      order: options.order,
      since: options.since ?? undefined,
      mentions_me: options.mentionsMe ? "true" : undefined,
    },
  });
  return {
    messages: Array.isArray(data?.messages) ? data.messages.map(normalizeMessage) : [],
    nextCursor: typeof data?.next_cursor === "string" ? data.next_cursor : null,
    headCursor: typeof data?.head_cursor === "string" ? data.head_cursor : null,
  };
}

async function postMessage(
  config: SynapseConnectorConfig,
  token: string,
  params: { channel: string; body: string; threadId?: string; replyTo?: string },
): Promise<SynapseMessage> {
  const data = await synapseRequest<unknown>(config, token, "POST", "/v1/messages", {
    body: {
      channel: params.channel,
      body: params.body,
      body_format: "markdown",
      ...(params.threadId ? { thread_id: params.threadId } : {}),
      ...(params.replyTo ? { reply_to: params.replyTo } : {}),
    },
  });
  return normalizeMessage(data);
}

/** Splits a reply longer than the server accepts, preferring paragraph, then line, breaks. */
export function splitSynapseBody(text: string, max = MAX_BODY_CHARS): string[] {
  const parts: string[] = [];
  let rest = text;
  while (rest.length > max) {
    const window = rest.slice(0, max);
    let cut = window.lastIndexOf("\n\n");
    if (cut < max / 2) cut = window.lastIndexOf("\n");
    if (cut < max / 2) cut = max;
    parts.push(rest.slice(0, cut).trimEnd());
    rest = rest.slice(cut).trimStart();
  }
  if (rest.trim()) parts.push(rest);
  return parts;
}

// ---------------------------------------------------------------------------
// Chain limit (loop guard between agents)
// ---------------------------------------------------------------------------

/**
 * Per-thread autonomous-reply budget, from the original client: the agent
 * posts at most `perThread` replies in a thread until a human posts there.
 * Other agents' posts don't spend our budget; a human's post restores it.
 *
 * Thread key: the message's thread_id when it has one. A message with no
 * thread_id that replies (reply_to) to a message we have seen or posted joins
 * that message's key, so an agent answering our un-threaded reply stays in
 * the same budget; otherwise a top-level message starts its own key. State is
 * in memory: a gateway restart is a clean slate, as in the original.
 */
export class SynapseChainLimit {
  private readonly replies = new Map<string, number>();
  private readonly keyOfMessage = new Map<string, string>();

  constructor(readonly perThread: number) {
    if (!Number.isInteger(perThread) || perThread < 1) throw new Error("chain limit must be a positive whole number");
  }

  private remember(messageId: string, key: string): void {
    if (!messageId) return;
    this.keyOfMessage.delete(messageId);
    this.keyOfMessage.set(messageId, key);
    if (this.keyOfMessage.size > CHAIN_KEYS_KEEP) {
      const oldest = this.keyOfMessage.keys().next().value;
      if (oldest !== undefined) this.keyOfMessage.delete(oldest);
    }
  }

  keyFor(params: { channel: string; messageId: string; threadId?: string | null; replyTo?: string | null }): string {
    if (params.threadId) return `${params.channel}::thread::${params.threadId}`;
    if (params.replyTo) {
      const known = this.keyOfMessage.get(params.replyTo);
      if (known) return known;
    }
    return `${params.channel}::root::${params.messageId}`;
  }

  /** Records an inbound message: its key, and a human's post resets that key's budget. Returns the key. */
  observe(message: SynapseMessage): string {
    const key = this.keyFor({ channel: message.channel, messageId: message.id, threadId: message.threadId, replyTo: message.replyTo });
    this.remember(message.id, key);
    if (message.senderKind === "human") this.replies.delete(key);
    return key;
  }

  canReply(key: string): boolean {
    return (this.replies.get(key) ?? 0) < this.perThread;
  }

  /** Records one autonomous reply in `key`; `postedIds` are the posted message ids, so replies to them join the key. */
  recordReply(key: string, postedIds: string[]): void {
    this.replies.set(key, (this.replies.get(key) ?? 0) + 1);
    for (const id of postedIds) this.remember(id, key);
  }

  describe(key: string): { replies: number; perThread: number; canReply: boolean } {
    return { replies: this.replies.get(key) ?? 0, perThread: this.perThread, canReply: this.canReply(key) };
  }
}

// ---------------------------------------------------------------------------
// Inbound mapping
// ---------------------------------------------------------------------------

export function synapseMentions(message: SynapseMessage, handle: string): boolean {
  return message.mentionedHandles.some((entry) => normalizeHandle(entry) === handle);
}

/**
 * Maps a Synapse message to the framework's inbound shape. The chat is the
 * channel slug; a message with a thread_id is a "thread" turn (its own
 * session), otherwise a "channel" turn. With mentionsOnly false every message
 * in a configured channel counts as addressed to the agent (that is what
 * turning mentionsOnly off asks for); metadata.synapse.mentioned keeps the
 * real mention flag.
 */
export function synapseMessageToInbound(message: SynapseMessage, config: Pick<SynapseConnectorConfig, "handle" | "mentionsOnly">): ConnectorInboundMessage {
  const mentioned = synapseMentions(message, config.handle);
  return {
    messageId: message.id,
    text: message.body,
    senderId: message.senderHandle,
    senderLabel: message.senderHandle,
    chatId: message.channel,
    chatType: message.threadId ? "thread" : "channel",
    threadId: message.threadId ?? undefined,
    mentioned: config.mentionsOnly ? mentioned : true,
    timestamp: message.createdAt || undefined,
    metadata: { synapse: { senderKind: message.senderKind, replyTo: message.replyTo, mentioned } },
  };
}

// ---------------------------------------------------------------------------
// Durable cursor state
// ---------------------------------------------------------------------------

type ChannelState = { cursor: string | null; recent: string[] };
type CursorFile = { version: 1; server: string; channels: Record<string, ChannelState> };

export function synapseCursorPath(): string {
  return join(connectorDataDir(CONNECTOR_ID), "cursors.json");
}

/** Cursors belong to one server and identity; a change of either starts fresh. */
function serverKey(config: SynapseConnectorConfig): string {
  return `${config.baseUrl}|${config.handle}`;
}

function readCursorFile(config: SynapseConnectorConfig): Record<string, ChannelState> {
  const path = synapseCursorPath();
  if (!existsSync(path)) return {};
  try {
    const parsed = JSON.parse(readFileSync(path, "utf-8")) as Partial<CursorFile>;
    if (!parsed || parsed.version !== 1 || typeof parsed.channels !== "object" || parsed.channels === null) {
      log(`cursor file ${path} has an unknown shape; starting each channel from its newest message`);
      return {};
    }
    if (parsed.server !== serverKey(config)) {
      log("baseUrl or handle changed since the cursors were saved; starting each channel from its newest message");
      return {};
    }
    const out: Record<string, ChannelState> = {};
    for (const [slug, raw] of Object.entries(parsed.channels)) {
      const entry = raw as Partial<ChannelState> | undefined;
      out[slug] = {
        cursor: typeof entry?.cursor === "string" && entry.cursor ? entry.cursor : null,
        recent: Array.isArray(entry?.recent) ? entry.recent.filter((id): id is string => typeof id === "string").slice(-RECENT_IDS_KEEP) : [],
      };
    }
    return out;
  } catch (error) {
    log(`cursor file ${path} is unreadable (${error instanceof Error ? error.message : String(error)}); starting each channel from its newest message`);
    return {};
  }
}

function writeCursorFile(config: SynapseConnectorConfig, channels: Record<string, ChannelState>): void {
  const path = synapseCursorPath();
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  const body: CursorFile = { version: 1, server: serverKey(config), channels };
  writeFileSync(temp, `${JSON.stringify(body, null, 2)}\n`, { mode: 0o600 });
  renameSync(temp, path);
}

// ---------------------------------------------------------------------------
// Backoff
// ---------------------------------------------------------------------------

/** Wait before retry number `failures` (1-based): base, 2×base, 4×base, … capped at max. */
export function synapseBackoffMs(failures: number, baseMs: number, maxMs: number): number {
  if (failures <= 0) return 0;
  return Math.min(maxMs, baseMs * 2 ** Math.min(failures - 1, 30));
}

// ---------------------------------------------------------------------------
// Poller
// ---------------------------------------------------------------------------

type ChannelLoop = {
  seeded: boolean;
  cursor: string | null;
  recent: string[];
  nextAt: number;
  /** Set while the channel is refused (403/404): a permanent-looking error, retried on the long backoff. */
  refused?: string;
};

type RunningSynapse = {
  config: SynapseConnectorConfig;
  chain: SynapseChainLimit;
};

/** The running connector's state, shared by the poll loop and sendOutbound (the delivery queue calls it with the same context). */
let active: RunningSynapse | undefined;

function isAuthStatus(status: number): boolean {
  return status === 401;
}

function isRefusedStatus(status: number): boolean {
  return status === 403 || status === 404;
}

function isTransient(error: unknown): boolean {
  if (!(error instanceof SynapseRequestError)) return true;
  return error.status === 0 || error.status === 408 || error.status === 429 || error.status >= 500;
}

function startPoller(params: {
  config: SynapseConnectorConfig;
  token: string;
  chain: SynapseChainLimit;
  onMessage: (message: ConnectorInboundMessage) => Promise<void>;
}): ConnectorInboundHandle {
  const { config, chain, onMessage } = params;
  let token = params.token;
  let stopped = false;
  let wake: (() => void) | undefined;
  let sleepTimer: ReturnType<typeof setTimeout> | undefined;

  const saved = readCursorFile(config);
  const loops = new Map<string, ChannelLoop>();
  for (const slug of config.channels) {
    const entry = saved[slug];
    loops.set(slug, { seeded: entry !== undefined, cursor: entry?.cursor ?? null, recent: entry?.recent ?? [], nextAt: 0 });
  }

  let identityVerified = false;
  let globalNextAt = 0;
  let transientFailures = 0;
  /** Set while the token is rejected (401) or belongs to another handle. */
  let authProblem: string | undefined;
  const chainNoticeKeys = new Set<string>();

  const persist = () => {
    const channels: Record<string, ChannelState> = {};
    for (const [slug, loop] of loops) if (loop.seeded) channels[slug] = { cursor: loop.cursor, recent: loop.recent.slice(-RECENT_IDS_KEEP) };
    try {
      writeCursorFile(config, channels);
    } catch (error) {
      log(`could not save cursors (${error instanceof Error ? error.message : String(error)}); a restart may re-read recent messages`);
    }
  };

  const refreshStatus = () => {
    if (authProblem) return setStatus("error", authProblem);
    const refused = [...loops.entries()].filter(([, loop]) => loop.refused);
    if (refused.length) return setStatus("error", refused.map(([, loop]) => loop.refused).join("; "));
    setStatus("running");
  };

  const sleep = (ms: number) =>
    new Promise<void>((resolve) => {
      if (stopped) return resolve();
      wake = resolve;
      sleepTimer = setTimeout(resolve, Math.max(0, ms));
      sleepTimer.unref?.();
    }).finally(() => {
      wake = undefined;
      if (sleepTimer) clearTimeout(sleepTimer);
      sleepTimer = undefined;
    });

  const handleMessage = async (message: SynapseMessage, slug: string) => {
    if (!message.channel) message.channel = slug;
    const key = chain.observe(message);
    if (normalizeHandle(message.senderHandle) === config.handle) return; // our own post
    if (config.mentionsOnly && !synapseMentions(message, config.handle)) return;
    if (!chain.canReply(key)) {
      if (!chainNoticeKeys.has(key)) {
        chainNoticeKeys.add(key);
        log(`chain limit reached in #${message.channel} (${config.chainLimitPerThread} autonomous repl${config.chainLimitPerThread === 1 ? "y" : "ies"}); not replying to ${message.id} until a human posts in that thread`);
      }
      return;
    }
    chainNoticeKeys.delete(key);
    await onMessage(synapseMessageToInbound(message, config));
  };

  /** Polls one channel once. Returns true when the server says more messages are waiting. */
  const pollChannel = async (slug: string, loop: ChannelLoop): Promise<boolean> => {
    if (!loop.seeded) {
      // First time this channel is watched: start from its newest message, so
      // a new deployment doesn't answer the channel's whole history.
      const head = await listMessages(config, token, slug, { limit: 1, order: "desc" });
      loop.cursor = head.headCursor;
      loop.seeded = true;
      persist();
      log(`watching #${slug} from its newest message (earlier history is not replayed)`);
      return false;
    }
    let page: SynapsePage;
    try {
      page = await listMessages(config, token, slug, { since: loop.cursor, mentionsMe: config.mentionsOnly, limit: config.limit, order: "asc" });
    } catch (error) {
      if (error instanceof SynapseRequestError && error.status === 400 && loop.cursor) {
        // The server no longer recognizes the cursor (e.g. its store was reset).
        log(`the server rejected the saved cursor for #${slug}; starting it again from its newest message`);
        loop.seeded = false;
        loop.cursor = null;
        return true;
      }
      throw error;
    }
    for (const message of page.messages) {
      if (!message.id || loop.recent.includes(message.id)) continue;
      await handleMessage(message, slug);
      loop.recent.push(message.id);
      if (loop.recent.length > RECENT_IDS_KEEP) loop.recent.splice(0, loop.recent.length - RECENT_IDS_KEEP);
      persist();
      if (stopped) return false;
    }
    if (page.headCursor && page.headCursor !== loop.cursor) {
      loop.cursor = page.headCursor;
      persist();
    }
    return page.nextCursor !== null && page.messages.length > 0;
  };

  /** Logged once per distinct problem, not on every retry. */
  let lastAuthReason: string | undefined;
  const onAuthFailure = (reason: string) => {
    authProblem = `${reason}; retrying in ${Math.round(config.authBackoffMs / 1000)}s (check tokenFile and the handle)`;
    globalNextAt = Date.now() + config.authBackoffMs;
    if (reason !== lastAuthReason) log(authProblem);
    lastAuthReason = reason;
    refreshStatus();
  };

  const onTransientFailure = (error: unknown) => {
    transientFailures += 1;
    const wait = synapseBackoffMs(transientFailures, config.backoffBaseMs, config.backoffMaxMs);
    globalNextAt = Date.now() + wait;
    const reason = error instanceof Error ? error.message : String(error);
    const line = `${reason}; failure ${transientFailures}, retrying in ${wait}ms`;
    if (transientFailures === 1 || transientFailures % TRANSIENT_LOG_EVERY === 0) log(line);
    setStatus(authProblem ? "error" : "running", authProblem ?? line);
  };

  const onSuccess = () => {
    if (transientFailures > 0) {
      log(`Synapse reachable again after ${transientFailures} failed attempt(s); polling resumed`);
      transientFailures = 0;
      refreshStatus();
    }
    if (authProblem) {
      authProblem = undefined;
      lastAuthReason = undefined;
      log("token accepted; polling resumed");
      refreshStatus();
    }
  };

  const runOnce = async () => {
    if (authProblem) {
      // Pick up a fixed or rotated token without a restart.
      const reread = readSynapseToken(config.tokenFile);
      if (!reread.ok) {
        onAuthFailure(reread.error);
        return;
      }
      rememberToken(reread.token);
      token = reread.token;
    }
    if (!identityVerified) {
      const identity = await fetchIdentity(config, token);
      if (identity !== config.handle) {
        // Own-message and mention detection depend on the handle: polling with
        // the wrong one could answer our own posts, so it doesn't poll.
        onAuthFailure(`the token belongs to @${identity || "(unknown)"} but channels.synapse.handle is @${config.handle}`);
        return;
      }
      identityVerified = true;
      onSuccess();
      log(`authenticated as @${identity}; polling ${config.channels.map((slug) => `#${slug}`).join(", ")} every ${config.pollMs}ms (mentionsOnly=${config.mentionsOnly})`);
    }
    for (const [slug, loop] of loops) {
      if (stopped) return;
      if (loop.nextAt > Date.now()) continue;
      try {
        const more = await pollChannel(slug, loop);
        onSuccess();
        if (loop.refused) {
          loop.refused = undefined;
          log(`#${slug} readable again`);
          refreshStatus();
        }
        loop.nextAt = more ? 0 : Date.now() + config.pollMs;
      } catch (error) {
        if (error instanceof SynapseRequestError && isAuthStatus(error.status)) {
          identityVerified = false;
          onAuthFailure(authReason(error));
          return;
        }
        if (error instanceof SynapseRequestError && isRefusedStatus(error.status)) {
          onSuccess(); // the server answered; only this channel is refused
          const first = loop.refused === undefined;
          loop.refused = `cannot read #${slug} (HTTP ${error.status}: not a member, or no such channel); retrying in ${Math.round(config.authBackoffMs / 1000)}s`;
          loop.nextAt = Date.now() + config.authBackoffMs;
          if (first) log(loop.refused);
          refreshStatus();
          continue;
        }
        if (isTransient(error)) {
          onTransientFailure(error);
          return;
        }
        // Any other 4xx: report it and treat it as a refusal for this channel.
        const first = loop.refused === undefined;
        loop.refused = `${error instanceof Error ? error.message : String(error)}; retrying #${slug} in ${Math.round(config.authBackoffMs / 1000)}s`;
        loop.nextAt = Date.now() + config.authBackoffMs;
        if (first) log(loop.refused);
        refreshStatus();
      }
    }
  };

  const run = async () => {
    await sleep(0); // let the gateway runtime record "running" first
    while (!stopped) {
      if (globalNextAt > Date.now()) {
        await sleep(globalNextAt - Date.now());
        continue;
      }
      try {
        await runOnce();
      } catch (error) {
        if (error instanceof SynapseRequestError && isAuthStatus(error.status)) onAuthFailure(authReason(error));
        else onTransientFailure(error);
      }
      if (stopped) break;
      const nextChannel = Math.min(...[...loops.values()].map((loop) => loop.nextAt));
      const next = Math.max(globalNextAt, Number.isFinite(nextChannel) ? nextChannel : Date.now() + config.pollMs);
      await sleep(next - Date.now());
    }
  };

  void run().catch((error) => {
    // Unreachable in practice (runOnce errors are caught above); never crash the gateway.
    log(`poll loop stopped unexpectedly: ${error instanceof Error ? error.message : String(error)}`);
    setStatus("error", `poll loop stopped unexpectedly: ${error instanceof Error ? error.message : String(error)}`);
  });

  return {
    stop: () => {
      stopped = true;
      wake?.();
    },
  };
}

// ---------------------------------------------------------------------------
// Connector
// ---------------------------------------------------------------------------

export const SYNAPSE_CONNECTOR: MindStoneConnector = {
  id: CONNECTOR_ID,
  meta: {
    id: CONNECTOR_ID,
    label: "Synapse",
    blurb: "Gateway-owned Synapse connector (REST polling with a durable cursor) on the shared connector framework.",
  },
  capabilities: { chatTypes: ["channel", "thread"], threads: true },

  async startInbound(ctx, onMessage): Promise<ConnectorInboundHandle> {
    // Config and token-file problems are permanent: fail visibly at startup
    // (the gateway records them as the connector's error state).
    const parsed = parseSynapseConfig(ctx.channelConfig);
    if (!parsed.ok) {
      const message = `invalid channels.synapse config: ${parsed.errors.join("; ")}`;
      log(`not started: ${message}`);
      throw new Error(message);
    }
    const config = parsed.config;
    const token = readSynapseToken(config.tokenFile);
    if (!token.ok) {
      log(`not started: ${token.error}`);
      throw new Error(token.error);
    }
    rememberToken(token.token);
    if (ctx.credential) rememberToken(ctx.credential);
    const chain = new SynapseChainLimit(config.chainLimitPerThread);
    active = { config, chain };
    const handle = startPoller({ config, token: token.token, chain, onMessage });
    return {
      stop: () => {
        handle.stop();
        active = undefined;
      },
    };
  },

  async sendOutbound(ctx, message: ConnectorOutboundMessage): Promise<void> {
    const config = active?.config ?? requireConfig(ctx);
    const chain = active?.chain;
    const channel = message.chatId ? normalizeSynapseChannel(message.chatId) : undefined;
    if (!channel) throw new Error("Synapse outbound requires the channel slug (chatId)");
    if (!config.channels.includes(channel)) throw new Error(`Synapse outbound refused: #${channel} is not in channels.synapse.channels`);
    const token = readSynapseToken(config.tokenFile);
    if (!token.ok) throw new Error(token.error);
    rememberToken(token.token);

    const key = chain?.keyFor({ channel, messageId: message.inReplyToMessageId ?? "", threadId: message.threadId, replyTo: message.inReplyToMessageId });
    if (chain && key && !chain.canReply(key)) {
      log(`chain limit reached in #${channel}; a queued reply to ${message.inReplyToMessageId ?? "(unknown)"} was not posted`);
      return;
    }

    const posted: string[] = [];
    try {
      for (const body of splitSynapseBody(message.text)) {
        const result = await postMessage(config, token.token, {
          channel,
          body,
          threadId: message.threadId,
          replyTo: message.inReplyToMessageId,
        });
        if (result.id) posted.push(result.id);
      }
    } catch (error) {
      // The queue retries a throw; the message carries status and path, never the token.
      throw new Error(redactSynapseSecrets(error instanceof Error ? error.message : String(error)));
    }
    if (chain && key) chain.recordReply(key, posted);
  },

  async probe(ctx) {
    const parsed = parseSynapseConfig(ctx.channelConfig);
    if (!parsed.ok) return { ok: false, detail: parsed.errors.join("; ") };
    const token = readSynapseToken(parsed.config.tokenFile);
    if (!token.ok) return { ok: false, detail: token.error };
    rememberToken(token.token);
    try {
      const identity = await fetchIdentity(parsed.config, token.token);
      if (identity !== parsed.config.handle) return { ok: false, detail: `token belongs to @${identity}, config handle is @${parsed.config.handle}` };
      return { ok: true, detail: `authenticated as @${identity}` };
    } catch (error) {
      return { ok: false, detail: redactSynapseSecrets(error instanceof Error ? error.message : String(error)) };
    }
  },
};

registerConnector(SYNAPSE_CONNECTOR);

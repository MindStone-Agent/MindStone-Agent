import { existsSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { randomUUID } from "node:crypto";
import {
  connectorAccessPolicyFromChannelConfig,
  connectorChannelKey,
  connectorDataDir,
  connectorSessionKey,
  evaluateConnectorAccess,
  resolveConnectorSendPolicy,
  isConnectorOwnerTurn,
  isConnectorToolSender,
  CONNECTOR_NO_ANSWER_REPLY,
  readConnectorRuntimeStatus,
  registerConnector,
  connectorSecretRefusal,
  resolveConnectorSecretPath,
  runtimePathsFromEnv,
  writeConnectorRuntimeStatus,
  type ConnectorAccessPolicy,
  type ConnectorContext,
  type ConnectorContextMessage,
  type ConnectorInboundContext,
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
 * original client did. Two limits keep agents from looping: the per-thread
 * chain limit (N autonomous replies per thread until an allowlisted human
 * posts in that thread, default 1) and the per-sender limit (N autonomous
 * replies to the same agent in a channel until an allowlisted human posts in
 * that channel, default 3), which also
 * holds when the other agent never threads or sets reply_to.
 *
 * Turns: polling never waits for an agent run. Each accepted mention is
 * queued and started when a slot is free (maxConcurrentTurns, default 2) and
 * no earlier turn in its Gateway session is running, so one session's turns
 * run in arrival order while other sessions' run alongside. turnTimeoutMs
 * (default 10 minutes) bounds each turn through the Gateway's deadline.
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
const DEFAULT_SENDER_CHAIN_LIMIT = 3;
/** How long one turn may run before the Gateway aborts it and posts the fixed no-answer reply. */
const DEFAULT_TURN_TIMEOUT_MS = 600_000;
const MIN_TURN_TIMEOUT_MS = 10_000;
const MAX_TURN_TIMEOUT_MS = 7_200_000;
/** Turns (in different sessions) that may run at once; more wait in arrival order. */
const DEFAULT_MAX_CONCURRENT_TURNS = 2;
const MAX_CONCURRENT_TURNS = 8;
/**
 * A turn whose handler still hasn't settled this long after turnTimeoutMs
 * (capped at turnTimeoutMs itself) gives its slot back, so a handler that
 * never settles can't hold a slot for good. The Gateway's own deadline
 * normally settles it at turnTimeoutMs.
 */
const TURN_RELEASE_GRACE_MS = 60_000;
/** Turns one sender may have queued or running at once. */
const DEFAULT_MAX_TURNS_PER_SENDER = 2;
const MAX_TURNS_PER_SENDER = 20;
/** How often a sender past maxTurnsPerSender is told so: once per this window. */
const SENDER_BUSY_NOTICE_WINDOW_MS = 10 * 60_000;
/** Mentions waiting for a slot, at most; past it the oldest plain (non-owner, non-tool) one is dropped. */
const MAX_WAITING_TURNS = 100;
/** On stop, how long posting the no-answer reply for unfinished turns may take in all. */
const STOP_FALLBACK_BUDGET_MS = 5_000;
/** Ids of the agent's own posts written by turns with tools, kept (newest) for trusting them in later tool turns. */
const TRUSTED_OWN_POSTS_KEEP = 2_000;
/** Immediate re-polls of one channel in a row (the server said "more") before a normal pollMs wait. */
const MAX_IMMEDIATE_REPOLLS = 10;
const DEFAULT_BACKOFF_BASE_MS = 5_000;
const DEFAULT_BACKOFF_MAX_MS = 5 * 60_000;
const DEFAULT_AUTH_BACKOFF_MS = 15 * 60_000;
const DEFAULT_CONTEXT_MESSAGES = 20;
const DEFAULT_CONTEXT_MAX_CHARS = 500;
/** The server's page cap, used for each history page. */
const CONTEXT_THREAD_SCAN = 200;
/** History pages fetched at most (1000 messages): how far back the trigger and a thread's start are looked for. */
const CONTEXT_MAX_PAGES = 5;
/** The server's limit on one message body is 16 000 characters; longer replies are split. */
const MAX_BODY_CHARS = 15_000;
/** Message ids remembered per channel, so a page re-read after a crash isn't dispatched twice. */
const RECENT_IDS_KEEP = 200;
/** Message-id to thread-key entries the chain limit remembers (in memory, oldest dropped first). */
const CHAIN_KEYS_KEEP = 5_000;
/** Transient failures are logged on the first one and then every Nth, so an outage doesn't flood the log. */
const TRANSIENT_LOG_EVERY = 10;

/** Channel slugs: lower-case letters, digits, '.', '_', '-'; at most 64 characters. */
const SLUG_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
/**
 * Handles the server can mention (api/mentions.py): a letter, then letters,
 * digits, '_' or '-'; at most 64 characters; lower-cased. A handle with '.'
 * or a leading digit could never be @-mentioned, so mentions-only mode would
 * never answer.
 */
const HANDLE_RE = /^[a-z][a-z0-9_-]{0,63}$/;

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
  /**
   * Autonomous replies to the same agent sender per channel until an
   * allowlisted human posts in that channel (with mentionsOnly on, until one
   * @-mentions the agent there: the connector sees no other posts).
   */
  chainLimitPerSender: number;
  /**
   * How long one turn may run. Past it the Gateway aborts the run and posts
   * the fixed no-answer reply once; a late answer is never posted. It never
   * holds up polling: polling doesn't wait for turns. The deprecated
   * `dispatchTimeoutMs` maps here.
   */
  turnTimeoutMs: number;
  /**
   * Turns that may run at once, each in a different session. Further
   * mentions wait (owner and tool turns first, otherwise in arrival order);
   * one sender's turns hold at most maxConcurrentTurns - 1 of the slots
   * (when there is more than one), so another sender can always start.
   * Turns in one session always run one at a time, in arrival order.
   */
  maxConcurrentTurns: number;
  /**
   * Turns one sender may have queued or running at once. A mention past it is
   * not taken (logged); a human sender gets one fixed notice per window (an
   * agent sender none: a notice would only feed an agent loop).
   */
  maxTurnsPerSender: number;
  /** A reply starts with "@<sender> " unless it already mentions the sender, so the sender is notified. */
  mentionSenderInReply: boolean;
  backoffBaseMs: number;
  backoffMaxMs: number;
  authBackoffMs: number;
  /** Earlier messages fetched as context for a triggered turn; 0 turns it off. */
  contextMessages: number;
  /** Cap on each quoted earlier message, in characters. */
  contextMaxChars: number;
};

/** `warnings`: accepted settings that should change (a deprecated name), logged at start. */
export type SynapseConfigResult = { ok: true; config: SynapseConnectorConfig; warnings: string[] } | { ok: false; errors: string[] };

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

  // The framework compares allowedSenders with the sender id exactly, and the
  // sender id is the lower-cased handle, so an entry it could never match is
  // refused here rather than silently denying that sender.
  if (Array.isArray(s.allowedSenders)) {
    for (const entry of s.allowedSenders) {
      if (typeof entry !== "string" || entry === "*") continue;
      const normalized = normalizeHandle(entry);
      if (entry !== normalized) {
        errors.push(`allowedSenders entry ${JSON.stringify(entry.slice(0, 80))} would never match; write Synapse handles in lower case without "@" (${JSON.stringify(normalized.slice(0, 80))})`);
      }
    }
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
  // A handle with '.' or a leading digit can't be @-mentioned, so mentions-only
  // mode would never answer. With mentionsOnly false nothing waits for a
  // mention, and such a handle works as it did before.
  if (mentionsOnly && handle && SLUG_RE.test(handle) && !HANDLE_RE.test(handle)) {
    errors.push(
      `handle ${JSON.stringify(String(s.handle).slice(0, 80))} is not a handle Synapse can mention (a letter, then letters, digits, '_' or '-'; at most 64), so mentionsOnly would never answer; use such a handle only with mentionsOnly false`,
    );
  }

  let mentionSenderInReply = true;
  if (s.mentionSenderInReply !== undefined) {
    if (typeof s.mentionSenderInReply !== "boolean") errors.push("mentionSenderInReply must be true or false");
    else mentionSenderInReply = s.mentionSenderInReply;
  }

  const pollMs = optionalInt(s, "pollMs", DEFAULT_POLL_MS, 100, 3_600_000, errors);
  const limit = optionalInt(s, "limit", DEFAULT_LIMIT, 1, 200, errors);
  const httpTimeoutMs = optionalInt(s, "httpTimeoutMs", DEFAULT_HTTP_TIMEOUT_MS, 100, 300_000, errors);
  const chainLimitPerThread = optionalInt(s, "chainLimitPerThread", DEFAULT_CHAIN_LIMIT, 1, 100, errors);
  const chainLimitPerSender = optionalInt(s, "chainLimitPerSender", DEFAULT_SENDER_CHAIN_LIMIT, 1, 100, errors);
  const warnings: string[] = [];
  const maxConcurrentTurns = optionalInt(s, "maxConcurrentTurns", DEFAULT_MAX_CONCURRENT_TURNS, 1, MAX_CONCURRENT_TURNS, errors);
  const maxTurnsPerSender = optionalInt(s, "maxTurnsPerSender", DEFAULT_MAX_TURNS_PER_SENDER, 1, MAX_TURNS_PER_SENDER, errors);
  let turnTimeoutMs = optionalInt(s, "turnTimeoutMs", DEFAULT_TURN_TIMEOUT_MS, MIN_TURN_TIMEOUT_MS, MAX_TURN_TIMEOUT_MS, errors);
  if (s.dispatchTimeoutMs !== undefined) {
    // Deprecated alias. Validated on its old range, so every config that
    // started before still starts, and its value becomes the turn timeout.
    const legacy = optionalInt(s, "dispatchTimeoutMs", DEFAULT_TURN_TIMEOUT_MS, 100, 3_600_000, errors);
    if (s.turnTimeoutMs !== undefined) {
      warnings.push("dispatchTimeoutMs is deprecated and ignored because turnTimeoutMs is set; remove dispatchTimeoutMs");
    } else if (legacy < MIN_TURN_TIMEOUT_MS) {
      // Before turnTimeoutMs, this value only stopped polling from waiting;
      // it never aborted a run. A small one must not become a kill switch.
      turnTimeoutMs = MIN_TURN_TIMEOUT_MS;
      warnings.push(`dispatchTimeoutMs is deprecated; its ${legacy}ms is below the ${MIN_TURN_TIMEOUT_MS}ms minimum turn timeout, so turnTimeoutMs is ${MIN_TURN_TIMEOUT_MS}ms. Rename it to turnTimeoutMs: polling no longer waits for turns, so it only bounds each turn`);
    } else {
      turnTimeoutMs = legacy;
      warnings.push(`dispatchTimeoutMs is deprecated; using it as turnTimeoutMs (${legacy}ms). Rename it to turnTimeoutMs: polling no longer waits for turns, so it only bounds each turn`);
    }
  }
  const backoffBaseMs = optionalInt(s, "backoffBaseMs", DEFAULT_BACKOFF_BASE_MS, 50, 3_600_000, errors);
  const backoffMaxMs = optionalInt(s, "backoffMaxMs", DEFAULT_BACKOFF_MAX_MS, 50, 24 * 3_600_000, errors);
  const authBackoffMs = optionalInt(s, "authBackoffMs", DEFAULT_AUTH_BACKOFF_MS, 100, 24 * 3_600_000, errors);
  const contextMessages = optionalInt(s, "contextMessages", DEFAULT_CONTEXT_MESSAGES, 0, 50, errors);
  const contextMaxChars = optionalInt(s, "contextMaxChars", DEFAULT_CONTEXT_MAX_CHARS, 50, 4000, errors);
  if (backoffMaxMs < backoffBaseMs) errors.push("backoffMaxMs must be at least backoffBaseMs");

  if (errors.length) return { ok: false, errors };
  return {
    ok: true,
    warnings,
    config: {
      baseUrl,
      tokenFile,
      handle,
      channels,
      mentionsOnly,
      pollMs,
      limit,
      httpTimeoutMs,
      chainLimitPerThread,
      chainLimitPerSender,
      turnTimeoutMs,
      maxConcurrentTurns,
      maxTurnsPerSender,
      mentionSenderInReply,
      backoffBaseMs,
      backoffMaxMs,
      authBackoffMs,
      contextMessages,
      contextMaxChars,
    },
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
export function readSynapseToken(tokenFile: string, platform: NodeJS.Platform = process.platform, baseUrl?: string): SynapseTokenResult {
  const paths = runtimePathsFromEnv();
  const path = resolveConnectorSecretPath(tokenFile, paths);
  if (!existsSync(path)) return { ok: false, error: `token file not found: ${path}` };
  // A token file that is a stored secret is read only if Synapse owns it and, with the baseUrl, only if it is bound
  // to that address (the stored secret ownership rule; Synapse's address is the one connector address not pinned).
  const refusal = connectorSecretRefusal(paths.dataDir, "synapse", "tokenFile", path, baseUrl === undefined ? {} : { address: baseUrl });
  if (refusal) return { ok: false, error: refusal };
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

/** Replaces every known token value, and any `extra` ones, in `text` with [redacted]. */
export function redactSynapseSecrets(text: string, ...extra: string[]): string {
  let out = text;
  for (const token of [...extra, ...knownTokens]) {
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

/** status 0 means the request never got an HTTP response (network error, timeout or a refused redirect). */
export class SynapseRequestError extends Error {
  readonly status: number;
  /** The server's `detail` (or status text), token-redacted and then capped; always empty for a 401. */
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

/** Exported for the smoke's unit checks; the connector's only HTTP path. */
export async function synapseRequest<T>(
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
      // Never follow a redirect: it would carry the bearer token to another
      // address (the gateway's policy for any request with a key, #126).
      redirect: "error",
    });
  } catch (error) {
    const aborted = error instanceof Error && error.name === "AbortError";
    const causeMessage = error instanceof Error && error.cause instanceof Error ? error.cause.message : "";
    if (!aborted && /redirect/i.test(causeMessage)) {
      throw new SynapseRequestError(
        0,
        `Synapse ${method} ${path} answered with a redirect, which is refused so the token never goes to another address; set baseUrl to the final URL (usually the https:// one)`,
      );
    }
    const cause = causeMessage ? `: ${causeMessage}` : "";
    throw new SynapseRequestError(
      0,
      redactSynapseSecrets(
        aborted
          ? `Synapse ${method} ${path} timed out after ${config.httpTimeoutMs}ms`
          : `Synapse ${method} ${path} network error (${error instanceof Error ? error.message : String(error)}${cause})`,
        token,
      ),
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
    // A 401's detail is dropped: a server may echo the rejected token there.
    // Every other detail is redacted BEFORE it is capped, so a cap can't cut a
    // token into a prefix the redaction no longer recognizes.
    const raw =
      response.status === 401
        ? ""
        : payload && typeof payload === "object" && "detail" in payload
          ? String((payload as { detail: unknown }).detail)
          : response.statusText;
    const detail = redactSynapseSecrets(raw, token).slice(0, 200);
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
  options: { since?: string | null; before?: string; mentionsMe?: boolean; limit: number; order: "asc" | "desc" },
): Promise<SynapsePage> {
  const data = await synapseRequest<Record<string, unknown> | undefined>(config, token, "GET", "/v1/messages", {
    query: {
      channel,
      limit: options.limit,
      order: options.order,
      since: options.since ?? undefined,
      before: options.before,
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

/** The server's mention parser (api/mentions.py): not after a word character; a letter, then letters, digits, '_' or '-'. */
const MENTION_RE = /(?<![\p{L}\p{N}_])@([a-zA-Z][a-zA-Z0-9_-]{0,63})/gu;

/** The handles `body` mentions, parsed as the server parses them, lower-cased. */
export function synapseMentionedHandles(body: string): string[] {
  return [...new Set([...body.matchAll(MENTION_RE)].map((match) => match[1].toLowerCase()))];
}

/** A body that opens with a block element: a code fence, heading, list item, table row or blockquote. */
const BLOCK_START_RE = /^(?:```|~~~|#{1,6}(?:\s|$)|[-*+]\s|\d+[.)]\s|\||>)/;

/**
 * Starts a reply with "@<sender> " so the sender is notified, unless the body
 * already mentions them (whole handle, case-insensitive), the sender is
 * unknown, isn't a handle the server can mention, or is the agent itself.
 * When the body opens with a block element (a code fence, heading, list,
 * table or blockquote), the mention gets its own line and a blank line, so
 * the block still renders as a block.
 */
export function synapseMentionSender(body: string, sender: string | undefined, ownHandle: string): string {
  const handle = sender ? normalizeHandle(sender) : "";
  if (!handle || !HANDLE_RE.test(handle) || handle === normalizeHandle(ownHandle)) return body;
  if (synapseMentionedHandles(body).includes(handle)) return body;
  return BLOCK_START_RE.test(body.replace(/^[ \t]*\n/, "").trimStart()) ? `@${handle}\n\n${body}` : `@${handle} ${body}`;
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
 * posts at most `perThread` replies in a thread until an allowlisted human
 * posts in that thread. With mentionsOnly on (the default) the connector only
 * sees messages that @-mention the agent, so in practice that means until an
 * allowlisted human @-mentions the agent in that thread. Other agents' posts
 * don't spend our budget; such a human post restores it. The limit only ever
 * blocks a reply to an agent's message, never a reply to a human's.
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

/**
 * Per-sender autonomous-reply budget, the loop guard that doesn't depend on
 * thread keys: at most `perSender` replies to the same agent sender in one
 * channel until an allowlisted human posts in that channel (with mentionsOnly
 * on: until one @-mentions the agent there). An agent that answers with a
 * new top-level message each time starts a fresh thread key, so the
 * per-thread limit alone never stops it; this one does. Only agent senders
 * count; a human sender is never limited and any allowlisted human post the
 * connector sees in the channel
 * restores every agent's budget there. In memory, like the chain limit.
 */
export class SynapseSenderLimit {
  private readonly replies = new Map<string, number>();
  /** Message id -> who sent it, so a queued reply can be charged to that sender. */
  private readonly senderOfMessage = new Map<string, { channel: string; sender: string; agent: boolean }>();

  constructor(readonly perSender: number) {
    if (!Number.isInteger(perSender) || perSender < 1) throw new Error("sender chain limit must be a positive whole number");
  }

  private static key(channel: string, sender: string): string {
    return `${channel}::${sender}`;
  }

  /** Records an inbound message from an allowed sender; a human's post restores every budget in that channel. */
  observe(message: SynapseMessage): void {
    const sender = normalizeHandle(message.senderHandle);
    if (message.id) {
      this.senderOfMessage.delete(message.id);
      this.senderOfMessage.set(message.id, { channel: message.channel, sender, agent: message.senderKind !== "human" });
      if (this.senderOfMessage.size > CHAIN_KEYS_KEEP) {
        const oldest = this.senderOfMessage.keys().next().value;
        if (oldest !== undefined) this.senderOfMessage.delete(oldest);
      }
    }
    if (message.senderKind === "human") {
      const prefix = `${message.channel}::`;
      for (const key of [...this.replies.keys()]) if (key.startsWith(prefix)) this.replies.delete(key);
    }
  }

  /** The sender behind a message id this limit has observed, if any. */
  senderOf(messageId: string | undefined): { channel: string; sender: string; agent: boolean } | undefined {
    return messageId ? this.senderOfMessage.get(messageId) : undefined;
  }

  /** False when replying to the message `messageId` would exceed its sender's budget (agent senders only). */
  canReplyToId(messageId: string | undefined): boolean {
    const who = this.senderOf(messageId);
    if (!who || !who.agent) return true;
    return (this.replies.get(SynapseSenderLimit.key(who.channel, who.sender)) ?? 0) < this.perSender;
  }

  /** Records one autonomous reply to the message `messageId`; charged only when an agent sent it. */
  recordReplyTo(messageId: string | undefined): void {
    const who = this.senderOf(messageId);
    if (!who || !who.agent) return;
    const key = SynapseSenderLimit.key(who.channel, who.sender);
    this.replies.set(key, (this.replies.get(key) ?? 0) + 1);
  }
}

// ---------------------------------------------------------------------------
// Inbound mapping
// ---------------------------------------------------------------------------

export function synapseMentions(message: SynapseMessage, handle: string): boolean {
  return message.mentionedHandles.some((entry) => normalizeHandle(entry) === handle);
}

/** The server-stamped handle as an owner-comparable id: no "@", ASCII-only lower-casing. */
function synapseSenderId(handle: string): string {
  return handle.trim().replace(/^@/, "").replace(/[A-Z]/g, (char) => char.toLowerCase());
}

/**
 * Maps a Synapse message to the framework's inbound shape. The chat is the
 * channel slug; a message with a thread_id is a "thread" turn (its own
 * session), otherwise a "channel" turn. With mentionsOnly false every message
 * in a configured channel counts as addressed to the agent (that is what
 * turning mentionsOnly off asks for); metadata.synapse.mentioned keeps the
 * real mention flag.
 *
 * Owner fields: sender_handle is stamped by the server from the poster's
 * bearer token, never taken from the message body, so the sender is
 * verified. senderId is that handle without "@", ASCII letters lower-cased
 * (so the framework's exact allowlist comparison is case-insensitive in
 * effect); any other character is left alone, so a Unicode lookalike
 * (U+212A KELVIN SIGN) never folds onto an ownerSenders id. chatId is the
 * channel key that ownerChannels entries are compared on (connectorChannelKey).
 */
export function synapseMessageToInbound(message: SynapseMessage, config: Pick<SynapseConnectorConfig, "handle" | "mentionsOnly">): ConnectorInboundMessage {
  const mentioned = synapseMentions(message, config.handle);
  return {
    messageId: message.id,
    text: message.body,
    senderId: synapseSenderId(message.senderHandle),
    senderVerified: true,
    senderLabel: message.senderHandle,
    chatId: connectorChannelKey(message.channel) ?? message.channel,
    chatType: message.threadId ? "thread" : "channel",
    threadId: message.threadId ?? undefined,
    mentioned: config.mentionsOnly ? mentioned : true,
    timestamp: message.createdAt || undefined,
    metadata: { synapse: { senderKind: message.senderKind, replyTo: message.replyTo, mentioned } },
  };
}

/**
 * The messages before `trigger` from newest-first pages, oldest first: up to
 * `count`, from the trigger's thread (its root included) when it is in one,
 * else from the channel. The agent's own posts are kept (they are part of
 * the conversation) and marked fromSelf, without a sender id; an own post
 * is marked trustedSelf only when `isTrustedOwnPost` says a turn with tools
 * wrote it (a plain turn can be asked to echo anything). Every other message
 * carries the verified sender id, so a turn with tools can quote only
 * trusted senders. Own posts are recognized by the same ASCII-only folding
 * as sender ids, so a lookalike handle (U+212A) is never taken for the
 * agent. In a channel's history a thread reply is labelled with its thread.
 * Undefined when the trigger isn't in the pages, so the caller can say the
 * history is unavailable rather than empty.
 *
 * The server has no thread filter, so the pages are the channel's messages
 * (paged back with `before`) and the thread is picked out here.
 */
export function synapseContextFromPage(
  trigger: SynapseMessage,
  newestFirst: SynapseMessage[],
  count: number,
  ownHandle?: string,
  isTrustedOwnPost: (messageId: string) => boolean = () => false,
): ConnectorContextMessage[] | undefined {
  const index = newestFirst.findIndex((message) => message.id === trigger.id);
  if (index < 0) return undefined;
  let earlier = newestFirst.slice(index + 1);
  if (trigger.threadId) earlier = earlier.filter((message) => message.threadId === trigger.threadId || message.id === trigger.threadId);
  const own = ownHandle ? synapseSenderId(ownHandle) : undefined;
  return earlier
    .slice(0, Math.max(0, count))
    .reverse()
    .map((message) => {
      const senderId = synapseSenderId(message.senderHandle);
      const self = own !== undefined && senderId === own;
      return {
        sender: message.senderHandle,
        ...(self ? { fromSelf: true, ...(isTrustedOwnPost(message.id) ? { trustedSelf: true } : {}) } : { senderId }),
        ...(!trigger.threadId && message.threadId ? { thread: message.threadId } : {}),
        timestamp: message.createdAt || undefined,
        text: message.body,
      };
    });
}

/**
 * The ids of the agent's own posts that a turn WITH tools wrote (an owner or
 * tool-sender turn; the Gateway marks such replies metadata.toolTurn). Only
 * these own posts are quoted in a later tool turn. Kept on disk next to the
 * cursors (the newest TRUSTED_OWN_POSTS_KEEP), so a restart neither trusts
 * nor forgets anything silently; an id it doesn't know is not trusted.
 */
export class SynapseTrustedOwnPosts {
  private ids: string[] | undefined;
  private known = new Set<string>();

  static path(): string {
    return join(connectorDataDir(CONNECTOR_ID), "trusted-own-posts.json");
  }

  /** Forget the in-memory copy; the next use reads the file again. */
  reload(): void {
    this.ids = undefined;
  }

  private load(): string[] {
    if (this.ids) return this.ids;
    let ids: string[] = [];
    const path = SynapseTrustedOwnPosts.path();
    if (existsSync(path)) {
      try {
        const parsed = JSON.parse(readFileSync(path, "utf-8")) as { ids?: unknown };
        if (Array.isArray(parsed?.ids)) ids = parsed.ids.filter((id): id is string => typeof id === "string").slice(-TRUSTED_OWN_POSTS_KEEP);
      } catch (error) {
        log(`${path} is unreadable (${error instanceof Error ? error.message : String(error)}); no earlier own post is trusted in tool turns`);
      }
    }
    this.ids = ids;
    this.known = new Set(ids);
    return ids;
  }

  has(messageId: string): boolean {
    this.load();
    return this.known.has(messageId);
  }

  add(messageIds: string[]): void {
    const ids = this.load();
    const fresh = messageIds.filter((id) => id && !this.known.has(id));
    if (!fresh.length) return;
    ids.push(...fresh);
    if (ids.length > TRUSTED_OWN_POSTS_KEEP) ids.splice(0, ids.length - TRUSTED_OWN_POSTS_KEEP);
    this.known = new Set(ids);
    const path = SynapseTrustedOwnPosts.path();
    try {
      mkdirSync(dirname(path), { recursive: true });
      const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
      writeFileSync(temp, `${JSON.stringify({ version: 1, ids }, null, 2)}\n`, { mode: 0o600 });
      renameSync(temp, path);
    } catch (error) {
      log(`could not save ${path} (${error instanceof Error ? error.message : String(error)}); after a restart these own posts are not trusted in tool turns`);
    }
  }
}

const trustedOwnPosts = new SynapseTrustedOwnPosts();

/** Message ids that got the no-answer reply because the connector stopped; a later reply to them is not posted. */
const answeredAtStop = new Set<string>();

/** Message ids that already got a real reply (newest kept); the no-answer reply at stop skips them. */
const answeredReplies = new Set<string>();
const ANSWERED_REPLIES_KEEP = 5_000;

function rememberAnswered(messageId: string | undefined): void {
  if (!messageId) return;
  answeredReplies.delete(messageId);
  answeredReplies.add(messageId);
  if (answeredReplies.size > ANSWERED_REPLIES_KEEP) {
    const oldest = answeredReplies.values().next().value;
    if (oldest !== undefined) answeredReplies.delete(oldest);
  }
}

// ---------------------------------------------------------------------------
// Durable cursor state
// ---------------------------------------------------------------------------

type ChannelState = { cursor: string | null; recent: string[] };
type CursorFile = { version: 1; server: string; channels: Record<string, ChannelState> };

export function synapseCursorPath(): string {
  return join(connectorDataDir(CONNECTOR_ID), "cursors.json");
}

/**
 * Cursors belong to one server, identity and mode; a change of any starts
 * fresh. The mode matters: in mentions-only mode the cursor is the newest
 * *mention*, so turning mentionsOnly off with that cursor would answer every
 * message posted since the last mention.
 */
function serverKey(config: SynapseConnectorConfig): string {
  return `${config.baseUrl}|${config.handle}|mentionsOnly=${config.mentionsOnly}`;
}

/** A Map, not an object: a channel named e.g. "constructor" must not find Object.prototype's. */
function readCursorFile(config: SynapseConnectorConfig): Map<string, ChannelState> {
  const path = synapseCursorPath();
  const out = new Map<string, ChannelState>();
  if (!existsSync(path)) return out;
  try {
    const parsed = JSON.parse(readFileSync(path, "utf-8")) as Partial<CursorFile>;
    if (!parsed || parsed.version !== 1 || typeof parsed.channels !== "object" || parsed.channels === null) {
      log(`cursor file ${path} has an unknown shape; starting each channel from its newest message`);
      return out;
    }
    if (parsed.server !== serverKey(config)) {
      log("baseUrl, handle or mentionsOnly changed since the cursors were saved; starting each channel from its newest message");
      return out;
    }
    for (const [slug, raw] of Object.entries(parsed.channels)) {
      const entry = raw as Partial<ChannelState> | undefined;
      out.set(slug, {
        cursor: typeof entry?.cursor === "string" && entry.cursor ? entry.cursor : null,
        recent: Array.isArray(entry?.recent) ? entry.recent.filter((id): id is string => typeof id === "string").slice(-RECENT_IDS_KEEP) : [],
      });
    }
    return out;
  } catch (error) {
    log(`cursor file ${path} is unreadable (${error instanceof Error ? error.message : String(error)}); starting each channel from its newest message`);
    return new Map();
  }
}

function writeCursorFile(config: SynapseConnectorConfig, channels: Map<string, ChannelState>): void {
  const path = synapseCursorPath();
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  const body: CursorFile = { version: 1, server: serverKey(config), channels: Object.fromEntries(channels) };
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
  /** Immediate re-polls in a row; capped at MAX_IMMEDIATE_REPOLLS before a normal pollMs wait. */
  immediate: number;
  /** Set while the channel is refused (403/404): a permanent-looking error, retried on the long backoff. */
  refused?: string;
};

type RunningSynapse = {
  config: SynapseConnectorConfig;
  chain: SynapseChainLimit;
  senders: SynapseSenderLimit;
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

/**
 * The framework's own access decision, made here first so a post from a
 * sender who isn't allowed can't restore a loop budget. Deliberately the same
 * function and policy, so it is never looser than the framework. Case: the
 * sender id is the lower-cased handle and parseSynapseConfig refuses
 * allowedSenders entries that aren't lower-case handles.
 */
function senderAllowed(policy: ConnectorAccessPolicy, inbound: ConnectorInboundMessage): boolean {
  return evaluateConnectorAccess(policy, inbound).allowed;
}

/** True when the access policy can let nobody in: no allowed or paired senders. */
export function synapseAllowsNobody(channelConfig: Record<string, unknown> | undefined): boolean {
  const policy = connectorAccessPolicyFromChannelConfig(channelConfig);
  return !policy.allowedSenders?.length && !policy.pairedSenders?.length;
}

function startPoller(params: {
  config: SynapseConnectorConfig;
  token: string;
  chain: SynapseChainLimit;
  senders: SynapseSenderLimit;
  access: ConnectorAccessPolicy;
  /** The Gateway config, for the session key turns are ordered by. */
  gatewayConfig: ConnectorContext["config"];
  onMessage: (message: ConnectorInboundMessage) => Promise<void>;
  /**
   * Posts a fixed reply to an inbound message (the busy notice, the no-answer
   * reply at stop). Resolves true only when something was actually posted.
   * Fixed replies never count against the loop budgets.
   */
  notify: (inbound: ConnectorInboundMessage, text: string, options?: { atStop?: boolean }) => Promise<boolean>;
}): ConnectorInboundHandle {
  const { config, chain, senders, access, onMessage } = params;
  let token = params.token;
  let stopped = false;
  let wake: (() => void) | undefined;
  let sleepTimer: ReturnType<typeof setTimeout> | undefined;

  const saved = readCursorFile(config);
  const loops = new Map<string, ChannelLoop>();
  for (const slug of config.channels) {
    const entry = saved.get(slug);
    loops.set(slug, { seeded: entry !== undefined, cursor: entry?.cursor ?? null, recent: entry?.recent ?? [], nextAt: 0, immediate: 0 });
  }

  let identityVerified = false;
  let globalNextAt = 0;
  let transientFailures = 0;
  /** Set while the token is rejected (401) or belongs to another handle. */
  let authProblem: string | undefined;
  const chainNoticeKeys = new Set<string>();
  const senderNoticeKeys = new Set<string>();

  /** Set while context fetches fail, so a failure is logged once, not per turn. */
  let contextFailing = false;
  /** Logged once: the server repeated a page when paging back. */
  let pagingRepeatLogged = false;

  /**
   * The earlier messages for a triggered turn (contextMessages). Same token
   * and request path as the poll; a failure never stops the turn, it only
   * makes the block say the history is unavailable. Pages back (`before`
   * with order=desc, the server's scrollback) up to CONTEXT_MAX_PAGES pages
   * to find the trigger and, in a thread, the thread's earlier messages;
   * when it stops before the thread's start with fewer than wanted, the block
   * is marked partial.
   */
  const fetchContext = async (message: SynapseMessage, slug: string): Promise<ConnectorInboundContext> => {
    const label = `#${slug}${message.threadId ? " (thread)" : ""}`;
    try {
      const pages: SynapseMessage[] = [];
      let before: string | undefined;
      let reachedStart = false;
      for (let n = 0; n < CONTEXT_MAX_PAGES; n += 1) {
        const limit = n === 0 && !message.threadId ? Math.min(CONTEXT_THREAD_SCAN, config.contextMessages + config.limit + 1) : CONTEXT_THREAD_SCAN;
        const page = await listMessages(config, token, slug, { limit, order: "desc", before });
        // A server that ignores `before` (an older Synapse) answers the same
        // newest page again: stop at the first id already seen, keeping what
        // was found (the history may then be partial).
        const seen = new Set(pages.map((entry) => entry.id));
        const repeated = n > 0 && page.messages.some((entry) => seen.has(entry.id));
        if (repeated) {
          if (!pagingRepeatLogged) log(`#${slug}: the server returned a page already seen when paging history back (it may not support \`before\`); stopped paging there and kept the ${pages.length} message(s) already fetched`);
          pagingRepeatLogged = true;
          break;
        }
        pages.push(...page.messages);
        if (!page.nextCursor || page.messages.length === 0) {
          reachedStart = true;
          break;
        }
        const index = pages.findIndex((entry) => entry.id === message.id);
        if (index >= 0) {
          const older = pages.slice(index + 1);
          if (!message.threadId && older.length >= config.contextMessages) break;
          if (message.threadId) {
            if (older.some((entry) => entry.id === message.threadId)) break; // the thread's root: nothing earlier in it
            if (older.filter((entry) => entry.threadId === message.threadId).length >= config.contextMessages) break;
          }
        }
        before = page.nextCursor;
      }
      const earlier = synapseContextFromPage(message, pages, config.contextMessages, config.handle, (id) => trustedOwnPosts.has(id));
      if (!earlier) throw new Error(`the triggering message was not among the newest ${pages.length} messages`);
      const partial =
        Boolean(message.threadId) &&
        !reachedStart &&
        earlier.length < config.contextMessages &&
        !pages.some((entry) => entry.id === message.threadId);
      if (contextFailing) log(`fetching earlier messages for context works again (#${slug})`);
      contextFailing = false;
      return { label, status: "ok", messages: earlier, maxCharsPerMessage: config.contextMaxChars, ...(partial ? { partial: true } : {}) };
    } catch (error) {
      if (!contextFailing) {
        log(`could not fetch earlier messages in #${slug} for context (${error instanceof Error ? error.message : String(error)}); answering without them`);
      }
      contextFailing = true;
      return { label, status: "unavailable", messages: [], maxCharsPerMessage: config.contextMaxChars };
    }
  };

  const persist = () => {
    const channels = new Map<string, ChannelState>();
    for (const [slug, loop] of loops) if (loop.seeded) channels.set(slug, { cursor: loop.cursor, recent: loop.recent.slice(-RECENT_IDS_KEEP) });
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

  // -------------------------------------------------------------------------
  // Turns. The poller never waits for one: `onMessage` covers the whole
  // agent run (minutes, for a tool-heavy agent), so an accepted mention is
  // queued here and polling carries on. One list, these rules:
  //   - at most maxConcurrentTurns turns run at once;
  //   - a turn starts only when no earlier turn in its session is running.
  //     The session is the Gateway's own key (synapseTurnSessionKey: the
  //     same connectorSessionKey call and config the Gateway makes), so
  //     "same session" here is exactly the Gateway's. Scanning in order and
  //     skipping busy sessions keeps each session in arrival order while
  //     other sessions overtake;
  //   - owner and tool-sender turns are scanned first (they have sessions
  //     of their own, so this never reorders a session);
  //   - one sender has at most maxTurnsPerSender turns queued or running; a
  //     mention past it is not taken (logged, one notice per window);
  //   - at most MAX_WAITING_TURNS wait; past it the oldest plain one is
  //     dropped (logged).
  // Otherwise a mention waits until a slot and its session free up. The
  // per-turn deadline is the Gateway's (answerDeadlineMs = turnTimeoutMs),
  // which aborts the run and posts the no-answer reply; a turn starts its
  // clock only when it leaves this list, so waiting never counts against it.
  // -------------------------------------------------------------------------
  type QueuedTurn = { inbound: ConnectorInboundMessage; message: SynapseMessage; slug: string; sessionKey: string; sender: string; priority: boolean };
  const waiting: QueuedTurn[] = [];
  const running = new Set<QueuedTurn>();
  const busySessions = new Set<string>();
  /** Turns running per sender: at most maxConcurrentTurns - 1 each when there is more than one slot. */
  const runningBySender = new Map<string, number>();
  const runningCapPerSender = config.maxConcurrentTurns > 1 ? config.maxConcurrentTurns - 1 : 1;
  /** Turns queued or running per sender (maxTurnsPerSender). */
  const senderLoad = new Map<string, number>();
  /** When each sender was last told they're past maxTurnsPerSender. */
  const busyNoticeAt = new Map<string, number>();
  /** Senders whose busy notice is being posted right now (so a burst doesn't post several). */
  const busyNoticePending = new Set<string>();
  let lastLoad = "0/0";

  const addLoad = (sender: string, delta: number) => {
    const next = (senderLoad.get(sender) ?? 0) + delta;
    if (next > 0) senderLoad.set(sender, next);
    else senderLoad.delete(sender);
  };

  /** Status has no field for these, so the counts go to the log whenever they change. */
  const reportLoad = () => {
    const load = `${running.size}/${waiting.length}`;
    if (load === lastLoad) return;
    lastLoad = load;
    log(`turns: ${running.size} in flight, ${waiting.length} queued (maxConcurrentTurns ${config.maxConcurrentTurns})`);
  };

  /**
   * The loop limits again, as the turn leaves the queue: an earlier turn may
   * have spent the budget while this one waited, and a minutes-long run whose
   * reply sendOutbound would refuse is skipped. Agent senders only: a reply
   * to a human is never held back (the same exemption as sendOutbound).
   */
  const stillWithinLimits = (message: SynapseMessage): boolean => {
    if (message.senderKind === "human") return true;
    const key = chain.keyFor({ channel: message.channel, messageId: message.id, threadId: message.threadId, replyTo: message.replyTo });
    if (!chain.canReply(key)) {
      log(`chain limit reached in #${message.channel} while ${message.id} was queued; its turn is skipped`);
      return false;
    }
    if (!senders.canReplyToId(message.id)) {
      log(`sender limit reached in #${message.channel} while ${message.id} was queued; its turn is skipped`);
      return false;
    }
    return true;
  };

  const startTurn = (turn: QueuedTurn) => {
    running.add(turn);
    busySessions.add(turn.sessionKey);
    runningBySender.set(turn.sender, (runningBySender.get(turn.sender) ?? 0) + 1);
    let released = false;
    let backstop: ReturnType<typeof setTimeout> | undefined;
    const release = () => {
      if (released) return;
      released = true;
      clearTimeout(backstop);
      running.delete(turn);
      busySessions.delete(turn.sessionKey);
      const left = (runningBySender.get(turn.sender) ?? 1) - 1;
      if (left > 0) runningBySender.set(turn.sender, left);
      else runningBySender.delete(turn.sender);
      addLoad(turn.sender, -1);
      pump();
    };
    void (async () => {
      // Context is fetched as the turn starts. It holds only messages from
      // before the trigger, so a turn that waited behind its session does NOT
      // see the replies posted while it waited (they come after its
      // trigger); the session itself carries those. fetchContext never throws.
      if (config.contextMessages > 0) turn.inbound.context = await fetchContext(turn.message, turn.slug);
      // The slot backstop starts after the fetch (up to 5 history pages),
      // so a slow history fetch can't eat into the turn's own time.
      const graceMs = Math.min(TURN_RELEASE_GRACE_MS, config.turnTimeoutMs);
      backstop = setTimeout(() => {
        log(`message ${turn.inbound.messageId} in #${turn.slug}: its turn had not settled ${config.turnTimeoutMs + graceMs}ms after it started; its slot is released (anything it returns later still goes through the send-time limits)`);
        release();
      }, config.turnTimeoutMs + graceMs);
      backstop.unref?.();
      await onMessage(turn.inbound);
    })()
      .catch((error) => log(`message ${turn.inbound.messageId} in #${turn.slug}: turn failed (${error instanceof Error ? error.message : String(error)})`))
      .finally(release);
  };

  /**
   * Starts every waiting turn that may start now: owner and tool turns
   * first, then the rest, each oldest first. A sender already running
   * runningCapPerSender turns waits; so does every later turn in that
   * turn's session (blocked below), so a session never runs out of order.
   */
  function pump(): void {
    if (stopped) return;
    for (const pass of [true, false]) {
      const blocked = new Set<string>();
      for (let i = 0; i < waiting.length && running.size < config.maxConcurrentTurns; ) {
        const turn = waiting[i]!;
        if (turn.priority !== pass || busySessions.has(turn.sessionKey) || blocked.has(turn.sessionKey)) {
          i += 1; // another pass's turn, or an earlier turn in this session is running or waiting
          continue;
        }
        if ((runningBySender.get(turn.sender) ?? 0) >= runningCapPerSender) {
          blocked.add(turn.sessionKey); // this sender holds its share of the slots; later turns in the session stay behind
          i += 1;
          continue;
        }
        waiting.splice(i, 1);
        if (stillWithinLimits(turn.message)) startTurn(turn);
        else addLoad(turn.sender, -1);
      }
    }
    reportLoad();
  }

  /** Queues one accepted mention as a turn; returns at once. */
  const dispatch = (inbound: ConnectorInboundMessage, message: SynapseMessage, slug: string) => {
    const sender = inbound.senderId ?? "";
    const load = senderLoad.get(sender) ?? 0;
    if (load >= config.maxTurnsPerSender) {
      const human = message.senderKind === "human";
      log(`@${sender} already has ${load} turn(s) queued or running (maxTurnsPerSender ${config.maxTurnsPerSender}); message ${message.id} in #${slug} is not taken${human ? "" : " (an agent sender: no notice)"}`);
      // Human senders only: a notice to an agent would only feed a loop.
      const last = busyNoticeAt.get(sender) ?? 0;
      if (human && Date.now() - last >= SENDER_BUSY_NOTICE_WINDOW_MS && !busyNoticePending.has(sender)) {
        busyNoticePending.add(sender);
        void params
          .notify(inbound, SYNAPSE_SENDER_BUSY_NOTICE)
          .then((posted) => {
            if (posted) busyNoticeAt.set(sender, Date.now()); // the window starts only when a notice actually went out
          })
          .catch((error) => log(`could not post the busy notice to @${sender} (${error instanceof Error ? error.message : String(error)})`))
          .finally(() => busyNoticePending.delete(sender));
      }
      return;
    }
    const sessionKey = synapseTurnSessionKey(params.gatewayConfig, inbound);
    const priority =
      isConnectorOwnerTurn({ config: params.gatewayConfig, connectorId: CONNECTOR_ID, message: inbound }) ||
      isConnectorToolSender({ config: params.gatewayConfig, connectorId: CONNECTOR_ID, message: inbound });
    if (waiting.length >= MAX_WAITING_TURNS) {
      const oldestPlain = waiting.findIndex((turn) => !turn.priority);
      if (oldestPlain < 0) {
        // Every waiting turn is an owner or tool turn: none is dropped; the new one is refused.
        log(`${waiting.length} mentions are already waiting, all owner or tool turns; message ${message.id} in #${slug} is not taken`);
        return;
      }
      const [dropped] = waiting.splice(oldestPlain, 1);
      addLoad(dropped!.sender, -1);
      log(`${MAX_WAITING_TURNS} mentions were waiting; the oldest plain one (message ${dropped!.inbound.messageId} in #${dropped!.slug}) is dropped`);
    }
    addLoad(sender, 1);
    waiting.push({ inbound, message, slug, sessionKey, sender, priority });
    pump();
  };

  const handleMessage = (message: SynapseMessage, slug: string) => {
    if (message.channel && message.channel !== slug) {
      // The server only returns the polled channel's messages; anything else
      // is dropped rather than answered in a channel it didn't come from.
      log(`dropped message ${message.id}: polled #${slug} but it says #${message.channel}`);
      return;
    }
    message.channel = slug;
    if (normalizeHandle(message.senderHandle) === config.handle) {
      chain.observe(message); // our own post: remember its thread key only
      return;
    }
    const inbound = synapseMessageToInbound(message, config);
    if (!senderAllowed(access, inbound)) {
      // Not allowed: it must not restore either loop budget. The framework
      // still sees it, so it is counted as denied. No turn runs for it, so
      // it takes no slot and doesn't wait behind one.
      void onMessage(inbound).catch(() => undefined);
      return;
    }
    const key = chain.observe(message);
    senders.observe(message);
    if (config.mentionsOnly && !synapseMentions(message, config.handle)) return;
    if (!chain.canReply(key)) {
      if (!chainNoticeKeys.has(key)) {
        chainNoticeKeys.add(key);
        log(`chain limit reached in #${message.channel} (${config.chainLimitPerThread} autonomous repl${config.chainLimitPerThread === 1 ? "y" : "ies"}); not replying to ${message.id} until an allowlisted human ${config.mentionsOnly ? "@-mentions the agent" : "posts"} in that thread`);
      }
      return;
    }
    chainNoticeKeys.delete(key);
    const senderKey = `${message.channel}::${normalizeHandle(message.senderHandle)}`;
    if (!senders.canReplyToId(message.id)) {
      if (!senderNoticeKeys.has(senderKey)) {
        senderNoticeKeys.add(senderKey);
        log(`sender limit reached in #${message.channel} (${config.chainLimitPerSender} autonomous repl${config.chainLimitPerSender === 1 ? "y" : "ies"} to @${normalizeHandle(message.senderHandle)}); not replying to ${message.id} until an allowlisted human ${config.mentionsOnly ? "@-mentions the agent" : "posts"} in that channel`);
      }
      return;
    }
    senderNoticeKeys.delete(senderKey);
    dispatch(inbound, message, slug);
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
        // The server answers 400 only for a malformed cursor (e.g. a damaged
        // cursor file); a well-formed one is always a valid position.
        log(`the server rejected the saved cursor for #${slug} as malformed; starting it again from its newest message`);
        loop.seeded = false;
        loop.cursor = null;
        return true;
      }
      throw error;
    }
    // Each mention is queued as a turn (never awaited), then its id goes into
    // `recent` and the cursor moves past it: it is never dispatched twice. The
    // limit: a gateway that dies while a turn runs or waits loses that reply
    // (the Gateway's no-answer reply can't be posted by a process that's gone,
    // and the message isn't re-read after the restart).
    for (const message of page.messages) {
      if (!message.id || loop.recent.includes(message.id)) continue;
      handleMessage(message, slug);
      loop.recent.push(message.id);
      if (loop.recent.length > RECENT_IDS_KEEP) loop.recent.splice(0, loop.recent.length - RECENT_IDS_KEEP);
      persist();
      if (stopped) return false;
    }
    const sent = loop.cursor;
    if (page.headCursor && page.headCursor !== loop.cursor) {
      loop.cursor = page.headCursor;
      persist();
    }
    // "More" only when the cursor actually moved: a server that keeps
    // answering the same page with a next_cursor must not cause a tight loop.
    return page.nextCursor !== null && page.messages.length > 0 && page.headCursor !== null && page.headCursor !== sent;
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
      const reread = readSynapseToken(config.tokenFile, process.platform, config.baseUrl);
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
        if (more && loop.immediate < MAX_IMMEDIATE_REPOLLS) {
          loop.immediate += 1;
          loop.nextAt = 0;
        } else {
          loop.immediate = 0;
          loop.nextAt = Date.now() + config.pollMs;
        }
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
    /**
     * Stops polling, then (best effort, within STOP_FALLBACK_BUDGET_MS in
     * all) posts the fixed no-answer reply for every turn still running or
     * waiting, so a restart or redeploy doesn't leave those mentions silent.
     * A later reply to one of them in this process is not posted. What
     * couldn't be posted in time is logged.
     */
    stop: async () => {
      stopped = true;
      wake?.();
      const unfinished = [...running, ...waiting];
      waiting.length = 0;
      if (!unfinished.length) return;
      // Logged first, so a stop cut short still says what it was doing.
      log(`stopping with ${unfinished.length} turn(s) running or queued; posting the no-answer reply`);
      const deadline = Date.now() + STOP_FALLBACK_BUDGET_MS;
      let posted = 0;
      let alreadyAnswered = 0;
      const skipped: string[] = [];
      for (const turn of unfinished) {
        const id = turn.inbound.messageId ?? "";
        if (id && answeredReplies.has(id)) {
          alreadyAnswered += 1; // its real reply already went out
          continue;
        }
        const left = deadline - Date.now();
        if (left <= 0) {
          skipped.push(`${id} (out of time)`);
          continue;
        }
        let timer: ReturnType<typeof setTimeout> | undefined;
        try {
          const sent = await Promise.race([
            params.notify(turn.inbound, CONNECTOR_NO_ANSWER_REPLY, { atStop: true }),
            new Promise<boolean>((_, reject) => {
              timer = setTimeout(() => reject(new Error("out of time")), left);
            }),
          ]);
          if (sent) {
            posted += 1;
            if (id) answeredAtStop.add(id); // a later real reply to it from this process is not posted
          } else {
            skipped.push(`${id} (not posted)`);
          }
        } catch (error) {
          skipped.push(`${id} (${error instanceof Error ? error.message : String(error)})`);
        } finally {
          clearTimeout(timer);
        }
      }
      log(`stopped with ${unfinished.length} turn(s) running or queued: posted the no-answer reply for ${posted}${alreadyAnswered ? `; ${alreadyAnswered} already answered` : ""}${skipped.length ? `; not posted for ${skipped.length}: ${skipped.join(", ")}` : ""}`);
    },
  };
}

/**
 * The session key a Synapse turn is queued under: the Gateway's own
 * (connectorSessionKey with the same config and default agent), so the
 * connector's per-session order is exactly the Gateway's sessions,
 * owner and tool lanes included.
 */
export function synapseTurnSessionKey(gatewayConfig: ConnectorContext["config"], inbound: ConnectorInboundMessage): string {
  return connectorSessionKey({ config: gatewayConfig, connectorId: CONNECTOR_ID, message: inbound });
}

/** Posted (once per sender per window) when a sender is past maxTurnsPerSender. */
export const SYNAPSE_SENDER_BUSY_NOTICE = "I'm still working on your earlier requests, so I didn't take this one. Please ask again once one of them is answered.";


/**
 * Posts one reply (the connector's only send path). Returns the ids of the
 * messages actually posted: empty when the reply was refused (a loop limit,
 * or a mention that already got the no-answer reply at stop). Fixed replies
 * (metadata.fixedNotice: the busy notice, the no-answer reply at stop) never
 * count against the loop budgets and never mark a mention answered.
 */
async function postSynapseReply(ctx: ConnectorContext, message: ConnectorOutboundMessage): Promise<string[]> {
  const config = active?.config ?? requireConfig(ctx);
  const chain = active?.chain;
  const senders = active?.senders;
  const channel = message.chatId ? normalizeSynapseChannel(message.chatId) : undefined;
  if (!channel) throw new Error("Synapse outbound requires the channel slug (chatId)");
  if (!config.channels.includes(channel)) throw new Error(`Synapse outbound refused: #${channel} is not in channels.synapse.channels`);
  // A mention that got the no-answer reply when the connector stopped gets
  // nothing more from this process (its run may still finish meanwhile).
  if (message.inReplyToMessageId && answeredAtStop.has(message.inReplyToMessageId) && message.metadata?.answeredAtStop !== true) {
    log(`a reply to ${message.inReplyToMessageId} was not posted: it already got the no-answer reply when the connector stopped`);
    return [];
  }
  const token = readSynapseToken(config.tokenFile, process.platform, config.baseUrl);
  if (!token.ok) throw new Error(token.error);
  rememberToken(token.token);

  const key = chain?.keyFor({ channel, messageId: message.inReplyToMessageId ?? "", threadId: message.threadId, replyTo: message.inReplyToMessageId });
  // Both limits are for autonomous replies, to an agent's message. A reply
  // to a human's message is never blocked: two overlapping human-triggered
  // runs in one thread both post. A reply whose trigger this run didn't
  // poll (a restart, a proactive send) is still checked.
  const toHuman = senders?.senderOf(message.inReplyToMessageId)?.agent === false;
  if (!toHuman && chain && key && !chain.canReply(key)) {
    log(`chain limit reached in #${channel}; a queued reply to ${message.inReplyToMessageId ?? "(unknown)"} was not posted`);
    return [];
  }
  if (!toHuman && senders && !senders.canReplyToId(message.inReplyToMessageId)) {
    log(`sender limit reached in #${channel}; a queued reply to ${message.inReplyToMessageId ?? "(unknown)"} was not posted`);
    return [];
  }

  // The sender is known only for a message this run polled; a proactive send
  // (or a reply queued before a restart) is posted as written. The mention
  // goes in before splitting, so only the first part carries it.
  const text = config.mentionSenderInReply
    ? synapseMentionSender(message.text, senders?.senderOf(message.inReplyToMessageId)?.sender, config.handle)
    : message.text;
  const posted: string[] = [];
  try {
    for (const body of splitSynapseBody(text)) {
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
  // A fixed reply (the busy notice, the no-answer reply at stop) is not an
  // answer: it spends no loop budget and doesn't mark the mention answered.
  if (message.metadata?.fixedNotice !== true && posted.length > 0) {
    if (chain && key) chain.recordReply(key, posted);
    senders?.recordReplyTo(message.inReplyToMessageId);
    rememberAnswered(message.inReplyToMessageId);
  }
  // A reply a turn WITH tools wrote (the Gateway marks it): its posts may be
  // quoted in later tool turns. Every other own post stays untrusted.
  if (message.metadata?.toolTurn === true) trustedOwnPosts.add(posted);
  return posted;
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
  // A silent mention looks like a dropped message, and Synapse has no delete:
  // a turn with no final text gets one fixed reply, never intermediate text.
  answerEveryTrigger: true,
  // turnTimeoutMs, per turn: past it the Gateway aborts the run and posts the
  // no-answer reply once, and a late result is not posted. The connector
  // starts a turn only when it may run, so the clock never counts queueing.
  answerDeadlineMs(channelConfig) {
    const parsed = parseSynapseConfig(channelConfig);
    return parsed.ok ? parsed.config.turnTimeoutMs : undefined;
  },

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
    for (const warning of parsed.warnings) log(warning);
    const token = readSynapseToken(config.tokenFile, process.platform, config.baseUrl);
    if (!token.ok) {
      log(`not started: ${token.error}`);
      throw new Error(token.error);
    }
    rememberToken(token.token);
    if (ctx.credential) rememberToken(ctx.credential);
    const chain = new SynapseChainLimit(config.chainLimitPerThread);
    const senders = new SynapseSenderLimit(config.chainLimitPerSender);
    active = { config, chain, senders };
    const sendPolicy = resolveConnectorSendPolicy({ connectorDefault: SYNAPSE_CONNECTOR.defaultSendPolicy, channelConfig: ctx.channelConfig });
    if (synapseAllowsNobody(ctx.channelConfig)) {
      log('allowedSenders is empty, so no mentions will be answered (access fails closed); list the sender handles, or ["*"] for everyone in the channels');
    }
    const handle = startPoller({
      config,
      token: token.token,
      chain,
      senders,
      access: connectorAccessPolicyFromChannelConfig(ctx.channelConfig),
      gatewayConfig: ctx.config,
      onMessage,
      notify: async (inbound, text, options) => {
        // Under approval_required nothing is posted without a decision: the
        // fixed replies are skipped too (said in the log).
        if (sendPolicy === "approval_required") {
          log(`sendPolicy is approval_required, so the ${options?.atStop ? "no-answer reply at stop" : "busy notice"} to message ${inbound.messageId ?? "(unknown)"} is not posted`);
          return false;
        }
        const posted = await postSynapseReply(ctx, {
          text,
          chatId: inbound.chatId,
          threadId: inbound.threadId,
          inReplyToMessageId: inbound.messageId,
          metadata: { ...(inbound.chatType ? { chatType: inbound.chatType } : {}), fixedNotice: true, ...(options?.atStop ? { answeredAtStop: true } : {}) },
        });
        return posted.length > 0;
      },
    });
    trustedOwnPosts.reload();
    return {
      stop: async () => {
        await handle.stop();
        active = undefined;
      },
    };
  },

  async sendOutbound(ctx, message: ConnectorOutboundMessage): Promise<void> {
    await postSynapseReply(ctx, message);
  },

  async probe(ctx) {
    const parsed = parseSynapseConfig(ctx.channelConfig);
    if (!parsed.ok) return { ok: false, detail: parsed.errors.join("; ") };
    const token = readSynapseToken(parsed.config.tokenFile, process.platform, parsed.config.baseUrl);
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

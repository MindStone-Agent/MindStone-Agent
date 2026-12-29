/**
 * Which connector start failures are retried, and how (#486).
 *
 * A connector starts once, when the gateway boots (`startConfiguredConnectors`).
 * A short outage, a DNS hiccup or a slow network at that moment used to leave it
 * down until the next restart. This module holds the one rule: a transient start
 * failure (a network error, a timeout, or HTTP 5xx/429/408 from the provider) is
 * retried with backoff, and everything else (a configuration problem, an
 * `invalid_client` answer, any other 4xx) fails fast as before.
 *
 * The classification uses facts the error carries, never its message text: the
 * connectors' HTTP helpers throw `ConnectorHttpError` with the status, their
 * settings checks throw `ConnectorConfigError`, a failed fetch carries Node's
 * error code on `cause`, and a start that talks WebSocket rather than HTTP
 * (Slack, Discord) throws `ConnectorTransientError` for a socket the platform
 * refused or never opened.
 */

/** The HTTP status a provider answered with. The message is the connector's own, unchanged. */
export class ConnectorHttpError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = "ConnectorHttpError";
    this.status = status;
  }
}

/** A setting, credential or host problem: starting again cannot fix it, so it is never retried. */
export class ConnectorConfigError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "ConnectorConfigError";
  }
}

/**
 * A start-time failure with no HTTP answer to read: a WebSocket the platform
 * refused, or one that never opened in time (#486). The REST endpoints answered,
 * so the credential and the settings are fine; the socket is the transient part.
 * Slack and Discord reach their platform this way, so they say exactly this
 * rather than leaving the start "unclassified" and down until the next restart.
 */
export class ConnectorTransientError extends Error {
  /** Read by the classification: this failure is worth another attempt. */
  readonly transient = true;

  constructor(message: string) {
    super(message);
    this.name = "ConnectorTransientError";
  }
}

/** Node's codes for a request that never got an answer. */
const NETWORK_ERROR_CODES = new Set([
  "ECONNREFUSED",
  "ECONNRESET",
  "ECONNABORTED",
  "ENOTFOUND",
  "EAI_AGAIN",
  "ETIMEDOUT",
  "EPIPE",
  "EHOSTUNREACH",
  "EHOSTDOWN",
  "ENETUNREACH",
  "ENETDOWN",
  "UND_ERR_CONNECT_TIMEOUT",
  "UND_ERR_HEADERS_TIMEOUT",
  "UND_ERR_BODY_TIMEOUT",
  "UND_ERR_SOCKET",
  "UND_ERR_CLOSED",
]);

/** HTTP answers a provider gives for "try again later". */
const TRANSIENT_HTTP_STATUSES = new Set([408, 429]);

export type ConnectorStartFailure = {
  /** Whether another attempt can succeed. */
  retry: boolean;
  /** A short label for the log: `http 401`, `config`, `network`, `unclassified`. */
  label: string;
  /** The error's message, before redaction (the caller redacts it). */
  reason: string;
};

function errorChain(error: unknown): unknown[] {
  const chain: unknown[] = [];
  const seen = new Set<unknown>();
  let current: unknown = error;
  while (current !== undefined && current !== null && typeof current === "object" && !seen.has(current)) {
    seen.add(current);
    chain.push(current);
    current = (current as { cause?: unknown }).cause;
  }
  return chain;
}

/**
 * Node's codes for a TLS handshake this gateway won't accept: a self-signed or
 * otherwise untrusted certificate, a name that doesn't match, a protocol the
 * endpoint won't speak. Another attempt meets the same certificate, so these are
 * a configuration verdict (not retried), not a network gap.
 */
function isTlsConfigCode(code: string): boolean {
  return (
    code.startsWith("CERT_") ||
    code.includes("SELF_SIGNED") ||
    code.startsWith("UNABLE_TO_") ||
    code.startsWith("ERR_TLS_") ||
    code.startsWith("ERR_SSL_")
  );
}

/**
 * A request that never got an HTTP answer: a connection/DNS error, an abort or a
 * timeout. Only a code from the list above (or a named abort/timeout) counts:
 * undici reports a self-signed certificate, a refused redirect and an invalid URL
 * as a TypeError too, and retrying those every 5 minutes fixes nothing.
 */
function isNetworkError(error: unknown): boolean {
  for (const link of errorChain(error)) {
    const name = (link as { name?: unknown }).name;
    if (name === "AbortError" || name === "TimeoutError") return true;
    const code = (link as { code?: unknown }).code;
    if (typeof code === "string" && NETWORK_ERROR_CODES.has(code)) return true;
  }
  return false;
}

/** A certificate, protocol or name the gateway won't accept: another attempt can't fix it. */
function isTlsConfigError(error: unknown): boolean {
  for (const link of errorChain(error)) {
    const code = (link as { code?: unknown }).code;
    if (typeof code === "string" && isTlsConfigCode(code)) return true;
  }
  return false;
}

/**
 * A failed start's reason as an operator reads it (#486 review): a failed fetch
 * says only `fetch failed`, and the fact that matters (the refused connection,
 * the certificate, the DNS answer) is the cause's code and message. A cause that
 * is not an Error adds nothing. The text comes back whole and uncapped: the
 * caller redacts it first and caps what is left (#486 review), because redaction
 * matches whole credentials and a cap applied first would keep the half of one
 * that crossed the cut.
 */
function describe(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  const cause = error instanceof Error ? (error as { cause?: unknown }).cause : undefined;
  if (!(cause instanceof Error)) return message;
  const code = (cause as { code?: unknown }).code;
  return `${message}: ${typeof code === "string" ? `${code} ` : ""}${cause.message}`;
}

/**
 * What a failed connector start means: retry it, or fail fast, and the label an
 * operator reads in the log.
 */
export function classifyConnectorStartFailure(error: unknown): ConnectorStartFailure {
  const reason = describe(error);
  if (error instanceof ConnectorHttpError) {
    const retry = error.status >= 500 || TRANSIENT_HTTP_STATUSES.has(error.status);
    return { retry, label: `http ${error.status}`, reason };
  }
  if (error instanceof ConnectorTransientError) return { retry: true, label: "network", reason };
  if (isTlsConfigError(error)) return { retry: false, label: "config", reason };
  if (isNetworkError(error)) return { retry: true, label: "network", reason };
  if (error instanceof ConnectorConfigError) return { retry: false, label: "config", reason };
  return { retry: false, label: "unclassified", reason };
}

/** The gateway's own environment may shorten the schedule; only the smoke test sets it. */
export const CONNECTOR_START_RETRY_ENV = "MINDSTONE_CONNECTOR_START_RETRY_MS";

/** 5 s, 15 s, 1 min, then every 5 min. */
export const CONNECTOR_START_RETRY_MS: readonly number[] = [5_000, 15_000, 60_000, 300_000];

/**
 * How long to wait after the `failedAttempts`-th failed start (1-based): the
 * schedule above, the last entry repeating for every attempt after it.
 */
export function connectorStartRetryDelayMs(failedAttempts: number, env: NodeJS.ProcessEnv = process.env): number {
  const schedule = retrySchedule(env);
  const index = Math.min(Math.max(failedAttempts, 1), schedule.length) - 1;
  return schedule[index]!;
}

/** The shortest and longest wait the override may set, in whole milliseconds. */
const RETRY_OVERRIDE_MIN_MS = 100;
const RETRY_OVERRIDE_MAX_MS = 600_000;

/**
 * The schedule to use, the override only when it is a list of whole milliseconds
 * from 100 to 600000. Anything else (a fraction, 0, a huge value, a stray entry)
 * would otherwise fire about every millisecond or never, so the defaults stand.
 */
function retrySchedule(env: NodeJS.ProcessEnv): number[] {
  const configured = env[CONNECTOR_START_RETRY_ENV];
  if (typeof configured !== "string" || !configured.trim()) return [...CONNECTOR_START_RETRY_MS];
  const entries = configured.split(",").map((entry) => entry.trim());
  const parsed = entries.map((entry) => (/^\d+$/.test(entry) ? Number(entry) : Number.NaN));
  const usable = parsed.every((value) => Number.isInteger(value) && value >= RETRY_OVERRIDE_MIN_MS && value <= RETRY_OVERRIDE_MAX_MS);
  return usable ? parsed : [...CONNECTOR_START_RETRY_MS];
}

/** A wait as an operator reads it: `300ms`, `1.5s`, `1m`, `5m`. */
export function formatConnectorRetryWait(ms: number): string {
  if (ms < 1_000) return `${Math.round(ms)}ms`;
  if (ms < 60_000) return `${Number((ms / 1_000).toFixed(3))}s`;
  return `${Number((ms / 60_000).toFixed(3))}m`;
}

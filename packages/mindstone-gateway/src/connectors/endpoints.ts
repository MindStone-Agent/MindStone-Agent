/**
 * Where each connector may send its credentials, and which of its settings stay on the gateway host. Fixes a
 * credential-exposure issue reported privately (GHSA-95v5-rhf2-g45c).
 *
 * - Endpoint URLs (`apiBaseUrl`, and `tokenUrl` for the Google connectors) carry a token or a client secret, so
 *   each may only be the service's own URL: the connector's default. A local stand-in (a loopback address, any
 *   port and path) is accepted only when the gateway's own environment sets MINDSTONE_CONNECTOR_ALLOW_STUB=1, as
 *   the smoke tests do.
 * - Where a credential is read from (every `…Env` and `…File` setting), the Synapse server and the loopback
 *   connector's spool directory are set on the gateway host: an admin write may only point a token file at the
 *   secret the Console stores for that connector, or remove a setting.
 *
 * Microsoft Teams has its own rules (connectors/teams.ts).
 */

export const CONNECTOR_STUB_ENV = "MINDSTONE_CONNECTOR_ALLOW_STUB";

function stubAllowed(): boolean {
  return process.env[CONNECTOR_STUB_ENV] === "1";
}

/** Each connector's endpoint settings and the one URL each may be (no trailing slash). */
export const CONNECTOR_ENDPOINTS: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  email: { apiBaseUrl: "https://gmail.googleapis.com", tokenUrl: "https://oauth2.googleapis.com/token" },
  calendar: { apiBaseUrl: "https://www.googleapis.com", tokenUrl: "https://oauth2.googleapis.com/token" },
  telegram: { apiBaseUrl: "https://api.telegram.org" },
  slack: { apiBaseUrl: "https://slack.com/api" },
  discord: { apiBaseUrl: "https://discord.com/api/v10" },
};

/** The token files the Console stores for a connector (OnboardingView's connector step), which an admin write may name. */
export const CONSOLE_TOKEN_FILES: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  telegram: { tokenFile: "secrets/telegram-bot.token" },
  slack: { tokenFile: "secrets/slack-bot.token", appTokenFile: "secrets/slack-app.token" },
  discord: { tokenFile: "secrets/discord-bot.token" },
};

/** Settings, beyond `…Env` and `…File`, that an admin write may not change for a connector. */
const HOST_ONLY_SETTINGS: Readonly<Record<string, readonly string[]>> = {
  synapse: ["baseUrl"],
  loopback: ["spoolDir"],
};

/** A table entry by own key only: a channel named "toString" or "__proto__" never reaches Object.prototype. */
function own<T>(table: Readonly<Record<string, T>>, key: string): T | undefined {
  return Object.hasOwn(table, key) ? table[key] : undefined;
}

function isLoopback(url: URL): boolean {
  return url.hostname === "127.0.0.1" || url.hostname === "localhost" || url.hostname === "[::1]";
}

/**
 * Why a connector's endpoint setting can't be used, or undefined: unset uses the default; otherwise it must be the
 * service's own URL exactly (https, that host, no port, credentials, query or fragment, that path; a trailing slash
 * is ignored), or a loopback address with the stub flag. A setting the connector has no rule for is not checked here.
 */
export function connectorEndpointProblem(connectorId: string, field: string, value: unknown): string | undefined {
  const rules = own(CONNECTOR_ENDPOINTS, connectorId);
  const want = rules ? own(rules, field) : undefined;
  if (want === undefined || value === undefined || value === null) return undefined;
  if (typeof value === "string" && !value.trim()) return undefined;
  let url: URL | undefined;
  try {
    url = typeof value === "string" ? new URL(value.trim()) : undefined;
  } catch {
    url = undefined;
  }
  if (url && (url.protocol === "http:" || url.protocol === "https:") && !url.username && !url.password && isLoopback(url) && stubAllowed()) return undefined;
  const expected = new URL(want);
  const ok = url !== undefined && url.protocol === "https:" && !url.username && !url.password && url.port === "" && !url.search && !url.hash
    && url.hostname === expected.hostname && url.pathname.replace(/\/+$/, "") === expected.pathname.replace(/\/+$/, "");
  return ok ? undefined : `channels.${connectorId}.${field} may only be ${want}`;
}

/** The endpoint URL a connector uses for a setting: its default when unset; throws (fails closed) when it isn't allowed. */
export function connectorEndpoint(connectorId: string, field: string, value: unknown, label: string): string {
  const rules = own(CONNECTOR_ENDPOINTS, connectorId);
  const fallback = rules ? own(rules, field) : undefined;
  if (fallback === undefined) throw new Error(`${label}: no endpoint rule for ${connectorId}.${field}`);
  const configured = typeof value === "string" && value.trim() ? value.trim() : undefined;
  const problem = connectorEndpointProblem(connectorId, field, configured);
  if (problem) throw new Error(`${label} ${field} may only be ${fallback} (a loopback stand-in only with ${CONNECTOR_STUB_ENV}=1 on the gateway host)`);
  return configured ?? fallback;
}

/** The token file the Console stores for a connector's setting, or undefined. */
function consoleTokenFile(connectorId: string, key: string): string | undefined {
  const files = own(CONSOLE_TOKEN_FILES, connectorId);
  return files ? own(files, key) : undefined;
}

/** Whether a setting of a connector is one an admin write may not set: a credential ref, or one of its host-only settings. */
function hostOnlySetting(connectorId: string, key: string): boolean {
  return /(Env|File)$/.test(key) || (own(HOST_ONLY_SETTINGS, connectorId) ?? []).includes(key);
}

/**
 * The problems an admin write of one connector's section would bring (Teams excluded): an endpoint setting set to
 * something other than the service's own URL, and a host-only setting given a new value (removing one, or a token
 * file the Console stores for this connector, is allowed). Paths and reasons only, never a value.
 */
export function connectorWriteProblems(connectorId: string, before: unknown, after: unknown): Array<{ path: string; error: string }> {
  if (connectorId === "teams") return [];
  const was = before && typeof before === "object" && !Array.isArray(before) ? (before as Record<string, unknown>) : {};
  const now = after && typeof after === "object" && !Array.isArray(after) ? (after as Record<string, unknown>) : {};
  const problems: Array<{ path: string; error: string }> = [];
  for (const [key, value] of Object.entries(now)) {
    if (value === undefined || value === null || JSON.stringify(value) === JSON.stringify(was[key])) continue;
    const path = `channels.${connectorId}.${key}`;
    const endpoint = connectorEndpointProblem(connectorId, key, value);
    if (endpoint) problems.push({ path, error: endpoint });
    else if (hostOnlySetting(connectorId, key) && consoleTokenFile(connectorId, key) !== value) {
      const console = consoleTokenFile(connectorId, key);
      problems.push({ path, error: `${path} is set on the gateway host${console ? ` (from the Console, only ${console})` : ""}` });
    }
  }
  return problems;
}

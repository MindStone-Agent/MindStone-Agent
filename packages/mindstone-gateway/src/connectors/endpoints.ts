/**
 * Each connector's allowed service URLs, and which of its settings stay on the gateway host (GHSA-95v5-rhf2-g45c).
 *
 * - Endpoint URLs (`apiBaseUrl`, and `tokenUrl` for the Google connectors) may only be the service's own URL: the
 *   connector's default. A local stand-in (a loopback address, any port and path) is accepted only when the gateway's
 *   own environment sets MINDSTONE_CONNECTOR_ALLOW_STUB=1, as the smoke tests do.
 * - Those URLs, where a credential is read from (every `…Env` and `…File` setting) and the loopback connector's spool
 *   directory are set on the gateway host (CONNECTOR_HOST_ONLY_KEYS): an admin write may only point a token file at
 *   the secret the Console stores for that connector, or remove a setting.
 *
 * Microsoft Teams follows the same host-only rules (its stored secret, secrets/teams-app.secret, is the one value an
 * admin write may give its token file); connectors/teams.ts adds its own checks on the values.
 */

import { ConnectorConfigError } from "./start-retry.js";

export const CONNECTOR_STUB_ENV = "MINDSTONE_CONNECTOR_ALLOW_STUB";

function stubAllowed(): boolean {
  return process.env[CONNECTOR_STUB_ENV] === "1";
}

/** Each connector's endpoint settings and the URL each defaults to (no trailing slash). */
export const CONNECTOR_ENDPOINTS: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  email: { apiBaseUrl: "https://gmail.googleapis.com", tokenUrl: "https://oauth2.googleapis.com/token" },
  calendar: { apiBaseUrl: "https://www.googleapis.com", tokenUrl: "https://oauth2.googleapis.com/token" },
  telegram: { apiBaseUrl: "https://api.telegram.org" },
  slack: { apiBaseUrl: "https://slack.com/api" },
  discord: { apiBaseUrl: "https://discord.com/api/v10" },
};

/** Other URLs the service itself documents for a setting: GovSlack's API (docs.slack.dev/govslack). */
export const CONNECTOR_ALTERNATE_ENDPOINTS: Readonly<Record<string, Readonly<Record<string, readonly string[]>>>> = {
  slack: { apiBaseUrl: ["https://slack-gov.com/api"] },
};

/**
 * Operator-only extra endpoints, from the gateway's own environment (never the config file, the admin API or the
 * Console): `MINDSTONE_CONNECTOR_EXTRA_HOSTS`, entries separated by spaces or commas, each `<connector>=<url>` (the
 * connector's apiBaseUrl) or `<connector>.<field>=<url>`, for a self-hosted Telegram Bot API server and the like. A URL
 * must be https (http only on a loopback address), with no credentials, query or fragment; a bad entry is ignored.
 */
export const CONNECTOR_EXTRA_HOSTS_ENV = "MINDSTONE_CONNECTOR_EXTRA_HOSTS";

export type ConnectorExtraEndpoints = { allowed: Array<{ connectorId: string; field: string; url: URL }>; problems: Array<{ index: number; reason: string }> };

/** The extra endpoints the environment allows, and each bad entry's place and reason (never its text). */
export function connectorExtraEndpoints(env: NodeJS.ProcessEnv = process.env): ConnectorExtraEndpoints {
  const value = env[CONNECTOR_EXTRA_HOSTS_ENV];
  const out: ConnectorExtraEndpoints = { allowed: [], problems: [] };
  if (typeof value !== "string" || !value.trim()) return out;
  value.split(/[\s,]+/).filter(Boolean).forEach((entry, position) => {
    const problem = (reason: string) => out.problems.push({ index: position + 1, reason });
    const at = entry.indexOf("=");
    if (at <= 0) return problem("it is not <connector>=<url>");
    const parts = entry.slice(0, at).split(".");
    if (parts.length > 2) return problem("it names no connector endpoint setting");
    const [connectorId, field = "apiBaseUrl"] = parts;
    const rules = own(CONNECTOR_ENDPOINTS, connectorId ?? "");
    if (!rules || !own(rules, field)) return problem("it names no connector endpoint setting");
    let url: URL;
    try {
      url = new URL(entry.slice(at + 1));
    } catch {
      return problem("its URL is not an absolute URL");
    }
    if (url.username || url.password) return problem("its URL has credentials");
    if (url.search || url.hash) return problem("its URL has a query or fragment");
    if (!(url.protocol === "https:" || (url.protocol === "http:" && isLoopback(url)))) return problem("its URL is not https (http only on a loopback address)");
    out.allowed.push({ connectorId: connectorId!, field, url });
  });
  return out;
}

/** Whether a URL is the same endpoint as an allowed one: scheme, host, port and path (a trailing slash ignored). */
function sameEndpoint(url: URL, allowed: URL): boolean {
  return url.protocol === allowed.protocol && url.hostname === allowed.hostname && url.port === allowed.port
    && url.pathname.replace(/\/+$/, "") === allowed.pathname.replace(/\/+$/, "");
}

/**
 * The settings of every connector, Microsoft Teams included, that an admin write may not change, the one list the
 * Console's admin proxy also enforces (mindstone-console api/server/routes/hostOnlyKeys.js). A value equal to the stored one is not a change, so a client that sends a whole
 * section back saves. The smoke compares this list with a committed copy of the Console's
 * (scripts/fixtures/console-host-only-keys.json): a change here fails until the copy is updated, but a change on the
 * Console side is caught only by the Console's own copy of this list, so update both repos together.
 * - `settingKeys`: a connector's service and token URLs, and the loopback connector's spool directory;
 * - `suffixes`: any setting whose name ends with one of these (where a credential is read from);
 * - `consoleTokenFiles`: the token files the Console's cards store for a connector, the only values an admin write may
 *   give those settings.
 */
export const CONNECTOR_HOST_ONLY_KEYS = {
  settingKeys: ["apiBaseUrl", "baseUrl", "openIdMetadataUrl", "spoolDir", "tokenUrl"],
  suffixes: ["Env", "File"],
  consoleTokenFiles: {
    discord: { tokenFile: "secrets/discord-bot.token" },
    slack: { appTokenFile: "secrets/slack-app.token", tokenFile: "secrets/slack-bot.token" },
    teams: { tokenFile: "secrets/teams-app.secret" },
    telegram: { tokenFile: "secrets/telegram-bot.token" },
  },
} as const;

/** The token files the Console stores for a connector, which an admin write may name. */
export const CONSOLE_TOKEN_FILES: Readonly<Record<string, Readonly<Record<string, string>>>> = CONNECTOR_HOST_ONLY_KEYS.consoleTokenFiles;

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
  if (url && !url.username && !url.password && !url.search && !url.hash) {
    const documented = [want, ...((own(CONNECTOR_ALTERNATE_ENDPOINTS, connectorId) ?? {})[field] ?? [])].map((text) => new URL(text));
    if (url.protocol === "https:" && url.port === "" && documented.some((allowed) => sameEndpoint(url!, allowed))) return undefined;
    const extra = connectorExtraEndpoints().allowed.filter((entry) => entry.connectorId === connectorId && entry.field === field);
    if (extra.some((entry) => sameEndpoint(url!, entry.url))) return undefined;
  }
  return `channels.${connectorId}.${field} may only be ${want}`;
}

/** The endpoint URL a connector uses for a setting: its default when unset; throws (fails closed) when it isn't allowed. */
export function connectorEndpoint(connectorId: string, field: string, value: unknown, label: string): string {
  const rules = own(CONNECTOR_ENDPOINTS, connectorId);
  const fallback = rules ? own(rules, field) : undefined;
  if (fallback === undefined) throw new Error(`${label}: no endpoint rule for ${connectorId}.${field}`);
  const configured = typeof value === "string" && value.trim() ? value.trim() : undefined;
  const problem = connectorEndpointProblem(connectorId, field, configured);
  if (problem) throw new ConnectorConfigError(`${label} ${field} may only be ${fallback} (another host only through ${CONNECTOR_EXTRA_HOSTS_ENV}, and a loopback stand-in only with ${CONNECTOR_STUB_ENV}=1, both in the gateway's environment)`);
  return configured ?? fallback;
}

/** The token file the Console stores for a connector's setting, or undefined. */
function consoleTokenFile(connectorId: string, key: string): string | undefined {
  const files = own(CONSOLE_TOKEN_FILES, connectorId);
  return files ? own(files, key) : undefined;
}

/** Whether a setting is one an admin write may not set (CONNECTOR_HOST_ONLY_KEYS). */
function hostOnlySetting(key: string): boolean {
  return (CONNECTOR_HOST_ONLY_KEYS.settingKeys as readonly string[]).includes(key) || CONNECTOR_HOST_ONLY_KEYS.suffixes.some((suffix) => key.endsWith(suffix));
}

/**
 * The problems an admin write of one connector's section would bring: a host-only setting
 * given a new value (removing one, or a token file the Console stores for this connector, is allowed). Paths and
 * reasons only, never a value.
 */
export function connectorWriteProblems(connectorId: string, before: unknown, after: unknown): Array<{ path: string; error: string }> {
  const was = before && typeof before === "object" && !Array.isArray(before) ? (before as Record<string, unknown>) : {};
  const now = after && typeof after === "object" && !Array.isArray(after) ? (after as Record<string, unknown>) : {};
  const problems: Array<{ path: string; error: string }> = [];
  for (const [key, value] of Object.entries(now)) {
    if (value === undefined || value === null || JSON.stringify(value) === JSON.stringify(was[key])) continue;
    const path = `channels.${connectorId}.${key}`;
    if (hostOnlySetting(key) && consoleTokenFile(connectorId, key) !== value) {
      const console = consoleTokenFile(connectorId, key);
      problems.push({ path, error: `${path} is set on the gateway host${console ? ` (from the Console, only ${console})` : ""}` });
    }
  }
  return problems;
}

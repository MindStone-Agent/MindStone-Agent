import { isIP } from "node:net";
import { parseEnterpriseUrl, type EnterpriseHostPolicy } from "../provider/enterprise.js";

/**
 * The MCP addresses the stack itself provides: the deck service that the Docker stack's optional
 * override file (deploy/docker/compose.decks.yml) adds, and any add-on service an operator's compose
 * override adds the same way, each on an internal network with only the gateway. They are plain http
 * to a private name, which the rule for addresses an admin enters refuses, so they are named here and
 * nowhere else:
 * - they come from the gateway's environment (`MINDSTONE_DECKS_MCP_URL` for the deck service,
 *   `MINDSTONE_STACK_MCP_URLS` for a comma-separated list of add-ons), set by the operator's compose
 *   files, never from the config file, the admin API or the Console;
 * - each must be an http URL with a host, no credentials, query or fragment; a list entry's host must
 *   also be a single-label service name (no dots, never an IP address) and the entry has no wildcard;
 * - a server's address is accepted under one only when it is that URL exactly: scheme, host, port and
 *   path, compared as the URL parser normalises them. Nothing else about private addresses changes.
 * The server still has to be added by an admin, and each of its tools allowed with its hash, like any
 * other. A call to one goes through the stack-address check (security/stack-address.ts) and never
 * follows a redirect.
 */
export const MCP_STACK_URL_ENV = "MINDSTONE_DECKS_MCP_URL";
/** The add-ons' list: comma-separated exact addresses (#404). */
export const MCP_STACK_URLS_ENV = "MINDSTONE_STACK_MCP_URLS";

const MAX_STACK_URL_LENGTH = 500;
/** One DNS label as a compose service name can be: letters, digits, "-" and "_", at most 63. */
const SINGLE_LABEL_HOST = /^[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?$/;

/** A stack MCP address the gateway accepts, and what it is called in messages. */
export type McpStackAddress = { url: URL; label: string };
/**
 * A bad list entry: its 1-based place in the list and why. Never its text: a comma inside a credential can cut it
 * into pieces, and any of them may be part of a secret.
 */
export type McpStackAddressProblem = { index: number; reason: string };

/** Why an address with credentials (userinfo before the host) is refused: an add-on's secret is the server's bearer secret. */
const CREDENTIALS_REASON = "credentials in the address aren't allowed; use the add-on's bearer secret";

/** Why a value can't be a stack address under the deck service's rule, or the URL when it can. */
function stackUrlOrReason(value: string): URL | string {
  if (!value) return "it is empty";
  if (value.length > MAX_STACK_URL_LENGTH) return `it is longer than ${MAX_STACK_URL_LENGTH} characters`;
  // "?" or "#" anywhere: the URL parser drops an empty query or fragment, which would hide them.
  if (/[?#]/.test(value)) return "it has a query or fragment";
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return "it is not an absolute URL";
  }
  if (url.protocol !== "http:") return "it is not plain http";
  if (!url.hostname) return "it has no host";
  if (url.username || url.password) return CREDENTIALS_REASON;
  if (url.search || url.hash) return "it has a query or fragment";
  return url;
}

/** The deck service's MCP address as a URL, or undefined when it is unset or not usable as one. */
export function mcpStackUrl(env: NodeJS.ProcessEnv = process.env): URL | undefined {
  const value = env[MCP_STACK_URL_ENV];
  if (typeof value !== "string") return undefined;
  const url = stackUrlOrReason(value);
  return typeof url === "string" ? undefined : url;
}

/**
 * The add-ons' list (`MINDSTONE_STACK_MCP_URLS`), all or nothing (#414 review, the PM's ruling): each entry is trimmed
 * and checked, and if any entry is malformed or carries credentials, the whole list is refused. No address is
 * accepted, and each bad entry is reported by its place and reason only. The list is split on its commas before an
 * entry is read, so a comma inside a credential can cut it into pieces that each look like an entry; refusing the
 * whole list means no such piece is accepted, shown or looked up, whatever the address's spelling. Duplicates count
 * once. Nothing is narrowed or repaired.
 */
export function mcpStackUrlList(env: NodeJS.ProcessEnv = process.env): { addresses: McpStackAddress[]; problems: McpStackAddressProblem[] } {
  const value = env[MCP_STACK_URLS_ENV];
  const addresses: McpStackAddress[] = [];
  const problems: McpStackAddressProblem[] = [];
  if (typeof value !== "string" || value === "") return { addresses, problems };
  value.split(",").forEach((raw, position) => {
    const entry = raw.trim();
    const problem = (reason: string) => problems.push({ index: position + 1, reason });
    // Userinfo ("@" in the authority, before any path), with or without a scheme the parser accepts; any other
    // spelling with credentials is caught below from the parser's own username and password.
    if (/@/.test((entry.includes("//") ? entry.slice(entry.indexOf("//") + 2) : entry).split(/[/\\]/)[0] ?? "")) return problem(CREDENTIALS_REASON);
    if (!entry) return problem("it is empty");
    if (entry.includes("*")) return problem("it has a wildcard: each entry is one exact address");
    const url = stackUrlOrReason(entry);
    if (typeof url === "string") return problem(url);
    if (isIP(url.hostname.replace(/^\[|\]$/g, "")) || url.hostname.startsWith("[")) return problem("its host is an IP address, not a stack service name");
    if (!SINGLE_LABEL_HOST.test(url.hostname)) return problem("its host is not a single-label stack service name (no dots)");
    if (!addresses.some((known) => known.url.href === url.href)) addresses.push({ url, label: `stack MCP service ${url.hostname}` });
  });
  // One bad entry refuses them all.
  if (problems.length > 0) return { addresses: [], problems };
  return { addresses, problems };
}

/**
 * The message for a refused list, or undefined when the list is unset or every entry is good: the bad entries'
 * places and reasons, never their text. The doctor and the gateway's startup log say it.
 */
export function mcpStackUrlListRefusal(env: NodeJS.ProcessEnv = process.env): string | undefined {
  const { problems } = mcpStackUrlList(env);
  if (problems.length === 0) return undefined;
  return `${MCP_STACK_URLS_ENV} is refused, so no add-on address is accepted until it's fixed: ${problems.map((problem) => `entry ${problem.index} (${problem.reason})`).join("; ")}`;
}

/** Every stack MCP address the gateway accepts: the deck service's first, then the add-ons'. */
export function mcpStackAddresses(env: NodeJS.ProcessEnv = process.env): McpStackAddress[] {
  const out: McpStackAddress[] = [];
  const deck = mcpStackUrl(env);
  if (deck) out.push({ url: deck, label: "deck service" });
  for (const entry of mcpStackUrlList(env).addresses) {
    if (!out.some((known) => known.url.href === entry.url.href)) out.push(entry);
  }
  return out;
}

/** The stack MCP address a server's address is exactly, or undefined. */
export function mcpStackAddressFor(value: unknown, env: NodeJS.ProcessEnv = process.env): McpStackAddress | undefined {
  if (typeof value !== "string" || value.length > MAX_STACK_URL_LENGTH) return undefined;
  const stack = mcpStackAddresses(env);
  if (stack.length === 0) return undefined;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return undefined;
  }
  return stack.find((entry) => entry.url.href === url.href);
}

/**
 * An MCP server's address: one of the stack's own addresses exactly, or an address under the rules
 * for the ones an admin enters (`parseEnterpriseUrl`: https to a public host). Checked when a server
 * is added, when its tools are listed and again at every call.
 */
export function parseMcpServerUrl(value: unknown, field: string, policy: EnterpriseHostPolicy = {}, env: NodeJS.ProcessEnv = process.env): { error: string } | URL {
  if (mcpStackAddressFor(value, env)) return new URL(value as string);
  return parseEnterpriseUrl(value, field, policy);
}

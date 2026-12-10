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
/** Why an entry the URL parser reads but that isn't written as "http://<host>..." is refused. */
const NOT_LITERAL_REASON = "it doesn't start with http:// and the host (exactly two slashes)";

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
 * whole list means no such piece is accepted, shown or looked up, in any spelling the URL parser reads as credentials.
 * Duplicates count once. Nothing is narrowed or repaired.
 *
 * Two rules make sure a cut piece is always a bad entry (#414 review, closing pass):
 * 1. Every entry must start with "http://" exactly (any letter case in the scheme, exactly two slashes, then the
 *    host). Credentials sit between the "//" and the "@" that ends them, and the URL parser ends an authority at the
 *    first "/" or "\", so no "/" can fall inside them: a piece that a comma cut from inside a credential can't start
 *    with "http://". It fails this rule, and so does a spelling the parser accepts without "//" ("http:name",
 *    "http:/name", "http:\name", a tab between the slashes).
 * 2. The authority, read right after that "http://" (or, for an entry that fails rule 1, after any scheme and the
 *    slashes, backslashes, tabs and line breaks the parser skips) up to the first "/" or "\", may hold no "@", even
 *    with nothing before it (the parser drops an empty userinfo, but after a comma cut that "@" ended a credential).
 *    This one names the reason; rule 1 alone already refuses every cut piece.
 * Residual: a credential with a raw "/" in it isn't read as one by the parser at all (its authority ends at the "/"):
 * the entry is refused only when what comes before the "/" isn't a valid host and port, and is otherwise accepted as a
 * different address ("http://admin:12/cd@my-addon/mcp" is port 12 on "admin"). Never put credentials in the address.
 */
export function mcpStackUrlList(env: NodeJS.ProcessEnv = process.env): { addresses: McpStackAddress[]; problems: McpStackAddressProblem[] } {
  const value = env[MCP_STACK_URLS_ENV];
  const addresses: McpStackAddress[] = [];
  const problems: McpStackAddressProblem[] = [];
  if (typeof value !== "string" || value === "") return { addresses, problems };
  value.split(",").forEach((raw, position) => {
    const entry = raw.trim();
    const problem = (reason: string) => problems.push({ index: position + 1, reason });
    if (!entry) return problem("it is empty");
    // Rule 2 (above): an "@" in the authority, an empty userinfo included. Never read from the first "//" anywhere in
    // the entry: that can be in the path ("http:@my-addon//mcp").
    const literal = /^http:\/\//i.test(entry);
    const afterScheme = literal ? entry.slice("http://".length) : entry.replace(/^(?:[a-z][a-z0-9+.-]*:)?[/\\\x09\x0a\x0d]*/i, "");
    if ((afterScheme.split(/[/\\]/)[0] ?? "").includes("@")) return problem(CREDENTIALS_REASON);
    if (entry.includes("*")) return problem("it has a wildcard: each entry is one exact address");
    const url = stackUrlOrReason(entry);
    if (typeof url === "string") return problem(url);
    // Rule 1 (above): exactly "http://", then the host.
    if (!literal || /^[\x09\x0a\x0d]*[/\\]/.test(afterScheme)) return problem(NOT_LITERAL_REASON);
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

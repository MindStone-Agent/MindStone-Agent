import { parseEnterpriseUrl, type EnterpriseHostPolicy } from "../provider/enterprise.js";

/**
 * The one MCP address the stack itself provides: the deck service that the
 * Docker stack's optional override file (deploy/docker/compose.decks.yml)
 * adds, on an internal network with only the gateway. It is plain http to a private name, which the rule for addresses an
 * admin enters refuses, so it is named here and nowhere else:
 * - it comes from the gateway's environment (`MINDSTONE_DECKS_MCP_URL`, set by
 *   the stack's compose file), never from the config file or the admin API;
 * - it must be an http URL with a host, no credentials, query or fragment;
 * - a server's address is accepted under it only when it is that URL exactly:
 *   scheme, host, port and path. Nothing else about private addresses changes.
 * The server still has to be added by an admin, and each of its tools allowed
 * with its hash, like any other.
 */
export const MCP_STACK_URL_ENV = "MINDSTONE_DECKS_MCP_URL";

/** The stack's MCP address as a URL, or undefined when it is unset or not usable as one. */
export function mcpStackUrl(env: NodeJS.ProcessEnv = process.env): URL | undefined {
  const value = env[MCP_STACK_URL_ENV];
  // "?" or "#" anywhere: the URL parser drops an empty query or fragment, which would hide them.
  if (typeof value !== "string" || !value || value.length > 500 || /[?#]/.test(value)) return undefined;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return undefined;
  }
  if (url.protocol !== "http:" || !url.hostname || url.username || url.password || url.search || url.hash) return undefined;
  return url;
}

/**
 * An MCP server's address: the stack's own address exactly, or an address
 * under the rules for the ones an admin enters (`parseEnterpriseUrl`: https to
 * a public host). Checked when a server is added, when its tools are listed
 * and again at every call.
 */
export function parseMcpServerUrl(value: unknown, field: string, policy: EnterpriseHostPolicy = {}, env: NodeJS.ProcessEnv = process.env): { error: string } | URL {
  const stack = mcpStackUrl(env);
  if (stack && typeof value === "string" && value.length <= 500) {
    try {
      const url = new URL(value);
      if (url.href === stack.href) return url;
    } catch {
      // Not a URL: the ordinary rule says so.
    }
  }
  return parseEnterpriseUrl(value, field, policy);
}

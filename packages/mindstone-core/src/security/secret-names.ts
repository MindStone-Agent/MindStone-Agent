import { readdirSync } from "node:fs";

/**
 * The names the secrets route writes (a name allow-list; fixes a credential-exposure issue reported privately,
 * GHSA-95v5-rhf2-g45c). Anything else is refused, so a stored secret can never take a name another part of the
 * gateway or the agent runtime loads as a file. Files already stored under other names keep working for reads, and
 * `mindstone doctor` names them (secretNamesDoctorCheck).
 * - `<name>.secret`: the form for new secrets;
 * - the names the Console's own cards write today: the connector tokens, the web search key, each provider's key
 *   (`<provider>.key`, `provider-<provider>.key`), each MCP server's (`mcp-<server>.token`), and the enterprise
 *   endpoints' fields and secret headers.
 */
const SECRET_NAME_ALLOWED: readonly RegExp[] = [
  /^[a-z0-9][a-z0-9-]{0,63}\.secret$/,
  /^(telegram-bot|slack-bot|slack-app|discord-bot)\.token$/,
  /^web-search-brave$/,
  /^[a-z0-9][a-z0-9-]{0,63}\.key$/,
  /^mcp-[a-z0-9][a-z0-9-]{0,31}\.token$/,
  /^enterprise-(azure|bedrock|vertex|openai)\.(bearerTokenSecret|serviceAccountSecret|header-[a-z0-9-]{1,48})$/,
];

/** Whether the secrets route writes a secret under this name (SECRET_NAME_ALLOWED). */
export function secretNameAllowed(name: string): boolean {
  return SECRET_NAME_ALLOWED.some((pattern) => pattern.test(name));
}

/** The names of files in the secrets folder the secrets route wouldn't write today (stored before the allow-list). */
export function nonConformingSecretNames(secretsDir: string): string[] {
  let names: string[];
  try {
    names = readdirSync(secretsDir);
  } catch {
    return [];
  }
  return names.filter((name) => !secretNameAllowed(name)).sort();
}

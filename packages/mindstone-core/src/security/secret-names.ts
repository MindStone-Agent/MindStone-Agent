import { readdirSync, realpathSync } from "node:fs";
import { dirname, isAbsolute, resolve } from "node:path";

/**
 * The names the secrets route writes (a name allow-list, GHSA-95v5-rhf2-g45c). Anything else is refused. Files already stored under other names keep working for reads, and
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
  /^enterprise-(azure|bedrock|vertex|openai)\.(bearerTokenSecret|serviceAccountSecret|header-[a-z0-9-]{1,64})$/,
];

/** Whether the secrets route writes a secret under this name (SECRET_NAME_ALLOWED). */
export function secretNameAllowed(name: string): boolean {
  return SECRET_NAME_ALLOWED.some((pattern) => pattern.test(name));
}

/**
 * Absolute paths of the files holding the gateway's own credentials: the `gateway.auth` and `gateway.admin` token
 * files, a relative one relative to the config's folder (the Docker entrypoint and the native install write
 * `secrets/gateway-token`). The secrets route never writes them under any name.
 */
export function gatewayCredentialFiles(config: unknown, configPath: string): string[] {
  const gateway = (config as { gateway?: { auth?: { tokenFile?: unknown }; admin?: { tokenFile?: unknown } } } | undefined)?.gateway;
  return [gateway?.auth?.tokenFile, gateway?.admin?.tokenFile]
    .filter((file): file is string => typeof file === "string" && file.trim() !== "")
    .map((file) => (isAbsolute(file) ? resolve(file) : resolve(dirname(configPath), file)));
}

/** The real path of a file, or the resolved path when it can't be read. */
function realOrResolved(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

/**
 * The names of files in the secrets folder the secrets route wouldn't write today (stored before the allow-list),
 * leaving out the files in `skip` (the gateway's own credential files, gatewayCredentialFiles), which the route
 * never writes under any name.
 */
export function nonConformingSecretNames(secretsDir: string, skip: readonly string[] = []): string[] {
  let names: string[];
  try {
    names = readdirSync(secretsDir);
  } catch {
    return [];
  }
  const skipped = new Set(skip.map(realOrResolved));
  return names.filter((name) => !secretNameAllowed(name) && !skipped.has(realOrResolved(resolve(secretsDir, name)))).sort();
}
